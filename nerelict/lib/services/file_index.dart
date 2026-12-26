import 'dart:io';

import 'file_browser.dart';
import 'file_index_cache.dart';
import 'file_index_snapshot.dart';
import 'file_kinds.dart';
import 'storage_scan_worker.dart';

/// 全盘文件的常驻索引（0.10.2：目录树快照 + 后台 Isolate + 版本化缓存）
///
/// 设计约束：
/// - **结果常驻内存**，页面切换只读已有不可变快照，零 IO；
/// - **扫描离开 UI isolate**：由 [StorageScanWorker] 分批回传，worker 不可用时无缝回退；
/// - **冷启动 stale-while-revalidate**：先恢复同 key 磁盘缓存立即展示，再后台重扫校验；
/// - **单飞**：同一时刻只跑一轮，重复调用共享同一个 Future；
/// - **纯 Dart**：不依赖 Flutter，`tool/verify_*` 可以直接 `dart run`。
class FileIndex {
  FileIndex._();

  static final FileIndex instance = FileIndex._();

  /// 仅供回归脚本构造独立实例；应用内只用 [instance]
  factory FileIndex.createForTest() => FileIndex._();

  /// 上次完整扫描多久之后算过期
  static const Duration ttl = Duration(minutes: 10);

  FileIndexSnapshot _snapshot = FileIndexSnapshot.empty;
  bool _scanning = false;
  bool _truncated = false;
  bool _incomplete = false;
  int _errors = 0;
  DateTime? _scannedAt;
  int _revision = 0;
  bool _dirty = true;

  String? _root;
  List<String> _extraRoots = const <String>[];
  String? _cachePath;
  String? _cacheTriedKey;
  bool _cancel = false;
  int _generation = 0;
  StorageScanJob? _job;
  Future<void>? _inflight;

  final List<void Function()> _listeners = <void Function()>[];

  /// 当前不可变目录树快照
  FileIndexSnapshot get snapshot => _snapshot;

  /// 已扫到的文件（增量时是当前进度快照）
  List<LocalFile> get files => _snapshot.files;

  /// 主根之下的可浏览目录项（增量时与 [files] 同一份快照）
  List<LocalFile> get dirs => _snapshot.dirs;

  /// 这一轮扫描用的根（文件行显示相对目录时用它做前缀）
  String? get root => _root;

  /// 额外根（下载目录）
  List<String> get extraRoots => _extraRoots;
  bool get scanning => _scanning;
  bool get truncated => _truncated;
  bool get incomplete => _incomplete;
  int get errors => _errors;
  DateTime? get scannedAt => _scannedAt;

  /// 最近一次完整扫描是否真的走后台 Isolate；回退时为 false
  bool? get lastScanUsedWorker => _lastScanUsedWorker;
  bool? _lastScanUsedWorker;

  /// 每次整轮扫描落地或命中缓存加一。界面用它判断列表是否需要重排。
  int get revision => _revision;

  /// 有没有拿到过结果（缓存命中或完整扫描）。首次扫描前为 false。
  bool get hasResult => _scannedAt != null;

  void addListener(void Function() listener) => _listeners.add(listener);

  void removeListener(void Function() listener) => _listeners.remove(listener);

  void _notify() {
    for (final listener in List<void Function()>.of(_listeners)) {
      listener();
    }
  }

  /// 文件系统里的东西变了（下载完成、删除、重命名）：下次进来重扫
  void markDirty() {
    _dirty = true;
  }

  /// 该不该重新扫
  bool get needsScan {
    if (_scannedAt == null) return true;
    if (_dirty) return true;
    return DateTime.now().difference(_scannedAt!) > ttl;
  }

  String _keyFor(String root, List<String> extraRoots, String? cachePath) {
    final r = trimDirPath(root);
    final extras = extraRoots.map(trimDirPath).join('|');
    return '$r\u0000$extras\u0000${cachePath ?? ''}';
  }

  bool _sameExtras(List<String> a, List<String> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (!sameDirPath(a[i], b[i])) return false;
    }
    return true;
  }

  /// 尝试从磁盘缓存恢复同 key 快照。成功时立即通知并返回 true
  ///
  /// 只负责恢复展示，不会把它当作已验证结果：调用方仍需重扫（`_dirty` 保持 true）
  Future<bool> restoreCached({
    required String root,
    List<String> extraRoots = const <String>[],
    required String cachePath,
    DateTime? now,
  }) async {
    if (root.isEmpty || _scannedAt != null) return false;
    final cached = await FileIndexCache.read(cachePath);
    if (cached == null) return false;
    if (!sameDirPath(cached.root, root)) return false;
    if (!_sameExtras(cached.extraRoots, extraRoots)) return false;
    final age = (now ?? DateTime.now()).difference(cached.scannedAt);
    if (age > FileIndexCache.maxAge) return false;
    _root = root;
    _extraRoots = List<String>.of(extraRoots);
    _snapshot = FileIndexSnapshot.build(
      files: cached.files,
      dirs: cached.dirs,
      root: root,
      extraRoots: extraRoots,
    );
    _truncated = cached.truncated;
    _incomplete = cached.incomplete;
    _errors = cached.errors;
    _scannedAt = cached.scannedAt;
    _dirty = true;
    _revision++;
    _notify();
    return true;
  }

  /// 确保有一份可用结果：缓存命中先展示，再在后台校验重扫
  ///
  /// [force] 为 true 时忽略 TTL / dirty，用于菜单里的“重新扫描”
  Future<void> ensureFresh({
    required String root,
    List<String> extraRoots = const <String>[],
    String? cachePath,
    bool force = false,
  }) {
    final rootChanged = _root != root;
    _root = root;
    _extraRoots = List<String>.of(extraRoots);
    _cachePath = cachePath;
    if (rootChanged) {
      _dirty = true;
      _cacheTriedKey = null;
    }
    final running = _inflight;
    if (running != null) return running;
    final future = _ensureThenScan(root, force);
    _inflight = future;
    future.whenComplete(() {
      if (identical(_inflight, future)) _inflight = null;
    });
    return future;
  }

  Future<void> _ensureThenScan(String root, bool force) async {
    if (root.isEmpty) return;
    final cachePath = _cachePath;
    if (cachePath != null &&
        _scannedAt == null &&
        _snapshot.files.isEmpty &&
        _snapshot.dirs.isEmpty) {
      final key = _keyFor(root, _extraRoots, cachePath);
      if (_cacheTriedKey != key) {
        _cacheTriedKey = key;
        final ok = await restoreCached(
          root: root,
          extraRoots: _extraRoots,
          cachePath: cachePath,
        );
        if (ok) {
          _dirty = true;
          _notify();
        }
      }
    }
    if (!force && !needsScan) return;
    await _startScan(root, List<String>.of(_extraRoots));
  }

  Future<void> _startScan(String root, List<String> extraRoots) async {
    final gen = ++_generation;
    final cachePath = _cachePath;
    _scanning = true;
    _dirty = false;
    _cancel = false;
    _notify();

    final job = StorageScanWorker.instance.scan(
      root: root,
      extraRoots: extraRoots,
      cachePath: cachePath,
      onChunk: (partialFiles, partialDirs) {
        if (gen != _generation || _cancel) return;
        _snapshot = FileIndexSnapshot.build(
          files: partialFiles,
          dirs: partialDirs,
          root: root,
          extraRoots: extraRoots,
        );
        _notify();
      },
    );
    _job = job;

    try {
      final outcome = await job.result;
      if (gen != _generation || _cancel) {
        if (gen == _generation) {
          _cancel = false;
          _scanning = false;
          _dirty = true;
          _job = null;
          _notify();
        }
        return;
      }
      if (outcome.cancelled) {
        _cancel = false;
        _scanning = false;
        _dirty = true;
        _job = null;
        _notify();
        return;
      }
      final result = outcome.result;
      _snapshot = FileIndexSnapshot.build(
        files: result.files,
        dirs: result.dirs,
        root: root,
        extraRoots: extraRoots,
      );
      _truncated = result.truncated;
      _incomplete = !result.complete;
      _errors = result.errors;
      _scannedAt = outcome.scannedAt;
      _dirty = false;
      _scanning = false;
      _job = null;
      _lastScanUsedWorker = outcome.usedWorker;
      _revision++;
      _notify();
    } catch (_) {
      if (gen == _generation) {
        _scanning = false;
        _dirty = true;
        _job = null;
        _notify();
      }
    }
  }

  /// 放弃当前这一轮。已扫到的部分快照会保留，下次访问仍会重扫
  void cancel() {
    if (!_scanning) return;
    _cancel = true;
    _job?.cancel();
  }

  /// 改名 / 删除之后就地更新快照里的那一条，并清理失去文件支撑的祖先目录
  void applyMove(String from, String? to) {
    final old = _snapshot.files;
    final index = old.indexWhere((f) => f.path == from);
    if (index < 0) return;
    final next = old.toList();
    if (to == null) {
      next.removeAt(index);
    } else {
      final file = next[index];
      final cut = to.lastIndexOf(Platform.pathSeparator);
      final name = cut >= 0 ? to.substring(cut + 1) : to;
      next[index] = LocalFile(
        path: to,
        name: name,
        size: file.size,
        modifiedAt: file.modifiedAt,
        kind: LocalFile.kindOf(name),
        isDir: file.isDir,
      );
    }
    final nextDirs = _pruneDirsAfterMove(from, next, _snapshot.dirs);
    _snapshot = FileIndexSnapshot.build(
      files: next,
      dirs: nextDirs,
      root: _root ?? _snapshot.root,
      extraRoots: _extraRoots.isEmpty ? _snapshot.extraRoots : _extraRoots,
    );
    _notify();
  }

  /// 目录操作后就地重建快照：新建文件夹（0.10.3）
  void applyFolderAdded(LocalFile dir) {
    if (!dir.isDir) return;
    final path = trimDirPath(dir.path);
    if (_snapshot.dirs.any((d) => sameDirPath(d.path, path))) return;
    _snapshot = FileIndexSnapshot.build(
      files: _snapshot.files,
      dirs: <LocalFile>[..._snapshot.dirs, dir],
      root: _root ?? _snapshot.root,
      extraRoots: _extraRoots.isEmpty ? _snapshot.extraRoots : _extraRoots,
    );
    _notify();
  }

  /// 目录重命名 / 移动后就地改写整棵子树的路径（0.10.3）
  void applyFolderPathChange(String from, String to) {
    final oldDir = trimDirPath(from);
    final newDir = trimDirPath(to);
    if (sameDirPath(oldDir, newDir)) return;

    LocalFile rewrite(LocalFile f) {
      final p = trimDirPath(f.path);
      if (!isUnderDir(p, oldDir) && !sameDirPath(p, oldDir)) return f;
      final next = sameDirPath(p, oldDir)
          ? newDir
          : '$newDir${p.substring(oldDir.length)}';
      return LocalFile(
        path: next,
        name: baseNameOfPath(next),
        size: f.size,
        modifiedAt: f.modifiedAt,
        kind: f.kind,
        isDir: f.isDir,
      );
    }

    _snapshot = FileIndexSnapshot.build(
      files: <LocalFile>[for (final f in _snapshot.files) rewrite(f)],
      dirs: <LocalFile>[for (final d in _snapshot.dirs) rewrite(d)],
      root: _root ?? _snapshot.root,
      extraRoots: _extraRoots.isEmpty ? _snapshot.extraRoots : _extraRoots,
    );
    _notify();
  }

  /// 目录删除 / 移入回收站后就地移除整棵子树（0.10.3）
  void applyFolderRemoved(String dir) {
    final target = trimDirPath(dir);
    bool under(LocalFile f) =>
        isUnderDir(trimDirPath(f.path), target) ||
        sameDirPath(trimDirPath(f.path), target);
    _snapshot = FileIndexSnapshot.build(
      files: <LocalFile>[
        for (final f in _snapshot.files)
          if (!under(f)) f,
      ],
      dirs: <LocalFile>[
        for (final d in _snapshot.dirs)
          if (!under(d)) d,
      ],
      root: _root ?? _snapshot.root,
      extraRoots: _extraRoots.isEmpty ? _snapshot.extraRoots : _extraRoots,
    );
    _notify();
  }

  List<LocalFile> _pruneDirsAfterMove(
    String from,
    List<LocalFile> remaining,
    List<LocalFile> oldDirs,
  ) {
    if (oldDirs.isEmpty) return oldDirs;
    final affected = <String>{};
    for (var p = parentDirOf(from); p != null; p = parentDirOf(p)) {
      affected.add(trimDirPath(p));
    }
    if (affected.isEmpty) return oldDirs;
    final stillUsed = <String>{};
    for (final f in remaining) {
      var p = parentDirOf(f.path);
      while (p != null) {
        final normalized = trimDirPath(p);
        if (affected.contains(normalized)) stillUsed.add(normalized);
        p = parentDirOf(p);
      }
    }
    return oldDirs
        .where((d) =>
            !affected.contains(trimDirPath(d.path)) ||
            stillUsed.contains(trimDirPath(d.path)))
        .toList(growable: false);
  }

  /// 清空索引，下次访问必定重扫；用于“所有文件权限”状态变化
  void reset() {
    _cancel = true;
    _job?.cancel();
    _job = null;
    _generation++;
    _scanning = false;
    _snapshot = FileIndexSnapshot.empty;
    _root = null;
    _extraRoots = const <String>[];
    _cachePath = null;
    _cacheTriedKey = null;
    _scannedAt = null;
    _truncated = false;
    _incomplete = false;
    _errors = 0;
    _dirty = true;
    _lastScanUsedWorker = null;
    _revision++;
    _inflight = null;
    _notify();
  }
}
