import 'dart:convert';
import 'dart:io';

import 'app_paths.dart';
import 'file_browser.dart';
import 'storage_scanner.dart';

class FolderManagerException implements Exception {
  const FolderManagerException(this.message);

  final String message;

  @override
  String toString() => message;
}

class FolderConflictException extends FolderManagerException {
  const FolderConflictException(super.message, {required this.suggestedName});

  final String suggestedName;
}

class FolderMoveOutcome {
  const FolderMoveOutcome({
    required this.path,
    required this.cleanupPending,
    this.warning,
  });

  final String path;
  final bool cleanupPending;
  final String? warning;
}

typedef RenameDirectoryHook = Future<String> Function(String from, String to);

/// 目录管理纯 Dart 实现（0.10.3）
///
/// 所有写操作只接受 `root` 之下的目录，拒绝覆盖、拒绝移动到自身子孙；
/// 同挂载点 rename，跨挂载点走日志 + 隐藏 staging + 校验 + rename + 删源
class FolderManager {
  FolderManager({
    this.journalDir,
    RenameDirectoryHook? moveRenameHook,
  }) : _moveRenameHook = moveRenameHook;

  final String? journalDir;
  final RenameDirectoryHook? _moveRenameHook;

  static const int maxNameLength = 80;
  static const int journalVersion = 1;
  static final RegExp _invalidName = RegExp(r'[/\\:*?"<>|]');

  static String _normPath(String path) =>
      Platform.pathSeparator == '\\' ? path.replaceAll('/', '\\') : path;

  /// 清理非法字符并限制长度；清完为空则报错
  static String normalizeName(String raw) {
    var s = raw.replaceAll(_invalidName, '_').trim();
    while (s.startsWith('.')) {
      s = s.substring(1).trim();
    }
    if (s.isEmpty) {
      throw const FolderManagerException('文件夹名称不能为空');
    }
    if (s.length > maxNameLength) {
      s = s.substring(0, maxNameLength).trim();
    }
    if (s.isEmpty) {
      throw const FolderManagerException('文件夹名称不能为空');
    }
    return s;
  }

  static int _depthUnder(String path, String root) {
    if (sameDirPath(path, root)) return 1;
    if (!isUnderDir(path, root)) return 1 << 20;
    final sep = Platform.pathSeparator;
    final rel = trimDirPath(path).substring(trimDirPath(root).length + 1);
    return 1 + rel.split(sep).where((e) => e.isNotEmpty).length;
  }

  static void _requireUnderRoot(
    String path,
    String root, {
    bool allowRoot = false,
  }) {
    if (root.isEmpty) {
      throw const FolderManagerException('当前没有可用的存储根');
    }
    if (sameDirPath(path, root)) {
      if (allowRoot) return;
      throw const FolderManagerException('不能修改存储根目录');
    }
    if (!isUnderDir(path, root)) {
      throw const FolderManagerException('目标不在当前存储范围内');
    }
  }

  static Future<void> _requireDir(String path) async {
    try {
      final stat = await Directory(path).stat();
      if (stat.type != FileSystemEntityType.directory) {
        throw const FolderManagerException('文件夹不存在或已被移除');
      }
    } catch (e) {
      if (e is FolderManagerException) rethrow;
      throw const FolderManagerException('文件夹不存在或已被移除');
    }
  }

  static Future<bool> _exists(String path) async {
    try {
      return await FileSystemEntity.type(path, followLinks: false) !=
          FileSystemEntityType.notFound;
    } catch (_) {
      return false;
    }
  }

  Future<String> uniqueName(String parent, String base) async {
    parent = _normPath(parent);
    final clean = normalizeName(base);
    var n = 2;
    while (await _exists(joinPath(parent, '${clean}_$n'))) {
      n++;
      if (n > 9999) {
        throw const FolderManagerException('同名文件夹过多，无法自动改名');
      }
    }
    return '${clean}_$n';
  }

  Future<String> createFolder({
    required String parent,
    required String name,
    required String root,
  }) async {
    parent = _normPath(parent);
    root = _normPath(root);
    _requireUnderRoot(parent, root, allowRoot: true);
    await _requireDir(parent);
    final clean = normalizeName(name);
    final target = joinPath(parent, clean);
    final depth = _depthUnder(target, root);
    if (depth > kStorageScanMaxDepth) {
      throw const FolderManagerException('目录层级已达上限，不能再深层新建');
    }
    if (await _exists(target)) {
      throw FolderConflictException(
        '当前目录已有同名文件夹',
        suggestedName: await uniqueName(parent, clean),
      );
    }
    try {
      await Directory(target).create(recursive: false);
      return target;
    } catch (e) {
      throw FolderManagerException('新建文件夹失败：$e');
    }
  }

  Future<String> renameFolder({
    required String source,
    required String newName,
    required String root,
  }) async {
    source = _normPath(source);
    root = _normPath(root);
    _requireUnderRoot(source, root);
    await _requireDir(source);
    final parent = parentDirOf(source);
    if (parent == null) {
      throw const FolderManagerException('无法定位上级目录');
    }
    final oldName = baseNameOfPath(source);
    final clean = normalizeName(newName);
    final target = joinPath(parent, clean);
    if (clean == oldName) return trimDirPath(source);
    if (await _exists(target)) {
      throw FolderConflictException(
        '当前目录已有同名文件夹',
        suggestedName: await uniqueName(parent, clean),
      );
    }
    try {
      final moved = await Directory(source).rename(target);
      return trimDirPath(moved.path);
    } catch (e) {
      throw FolderManagerException('重命名失败：$e');
    }
  }

  Future<FolderMoveOutcome> moveFolder({
    required String source,
    required String targetParent,
    required String root,
    String? desiredName,
  }) async {
    source = _normPath(source);
    targetParent = _normPath(targetParent);
    root = _normPath(root);
    _requireUnderRoot(source, root);
    _requireUnderRoot(targetParent, root, allowRoot: true);
    await _requireDir(source);
    await _requireDir(targetParent);
    if (sameDirPath(targetParent, source) || isUnderDir(targetParent, source)) {
      throw const FolderManagerException('不能把文件夹移动到自身或子目录里');
    }
    final name = desiredName == null
        ? baseNameOfPath(source)
        : normalizeName(desiredName);
    final target = joinPath(targetParent, name);
    if (sameDirPath(target, source)) {
      return FolderMoveOutcome(path: trimDirPath(source), cleanupPending: false);
    }
    final maxRel = await _maxChildDirDepth(Directory(source));
    final targetDepth = _depthUnder(target, root) + maxRel;
    if (targetDepth > kStorageScanMaxDepth) {
      throw const FolderManagerException('目标位置太深，移动后会超过扫描层级上限');
    }
    if (await _exists(target)) {
      throw FolderConflictException(
        '目标位置已有同名文件夹',
        suggestedName: await uniqueName(targetParent, name),
      );
    }

    final from = trimDirPath(source);
    try {
      final hook = _moveRenameHook;
      if (hook != null) {
        await hook(from, target);
      } else {
        await Directory(from).rename(target);
      }
      return FolderMoveOutcome(path: trimDirPath(target), cleanupPending: false);
    } catch (_) {
      // 落到跨挂载点安全复制流程
    }
    return _moveByCopy(from, trimDirPath(target), root);
  }

  Future<int> _maxChildDirDepth(Directory dir, {int depth = 0}) async {
    var maxDepth = depth;
    try {
      await for (final e in dir.list(followLinks: false)) {
        if (e is Directory) {
          final d = await _maxChildDirDepth(e, depth: depth + 1);
          if (d > maxDepth) maxDepth = d;
        }
      }
    } catch (_) {}
    return maxDepth;
  }

  Future<FolderMoveOutcome> _moveByCopy(
    String source,
    String target,
    String root,
  ) async {
    final parent = parentDirOf(target);
    if (parent == null) {
      throw const FolderManagerException('无法定位目标上级目录');
    }
    final id = '${DateTime.now().microsecondsSinceEpoch}_$pid';
    final staging = joinPath(parent, '.nerelict_move_$id');
    final manifest = await _scanManifest(source);
    final journal = _MoveJournal(
      id: id,
      root: root,
      source: source,
      target: target,
      staging: staging,
      phase: 'copying',
      dirs: manifest.dirs,
      files: manifest.files,
    );
    await _writeJournal(journal);
    try {
      await Directory(staging).create(recursive: false);
      for (final rel in manifest.dirs) {
        if (rel.isEmpty) continue;
        await Directory(joinPath(staging, rel)).create(recursive: true);
      }
      for (final entry in manifest.files.entries) {
        final src = File(joinPath(source, entry.key));
        final dst = File(joinPath(staging, entry.key));
        await dst.parent.create(recursive: true);
        await src.copy(dst.path);
      }
      if (!await _verifyManifest(staging, manifest)) {
        throw const FolderManagerException('复制校验未通过，已保留源文件夹');
      }
      journal.phase = 'committing';
      await _writeJournal(journal);
      await Directory(staging).rename(target);
    } catch (e) {
      try {
        if (await _exists(staging)) {
          await Directory(staging).delete(recursive: true);
        }
      } catch (_) {}
      await _removeJournal(id);
      if (e is FolderManagerException) rethrow;
      throw FolderManagerException('移动失败：$e');
    }

    journal.phase = 'cleanup';
    await _writeJournal(journal);
    var cleanupPending = false;
    try {
      await Directory(source).delete(recursive: true);
      await _removeJournal(id);
    } catch (_) {
      cleanupPending = true;
    }
    return FolderMoveOutcome(
      path: target,
      cleanupPending: cleanupPending,
      warning: cleanupPending ? '已复制到新位置，但旧位置有文件未能清理，将在下次操作时重试' : null,
    );
  }

  Future<({List<String> dirs, Map<String, int> files})> _scanManifest(
    String root,
  ) async {
    final dirs = <String>[];
    final files = <String, int>{};
    Future<void> walk(Directory dir, String rel) async {
      dirs.add(rel);
      await for (final e in dir.list(followLinks: false)) {
        final name = baseNameOfPath(e.path);
        final childRel = rel.isEmpty ? name : joinPath(rel, name);
        if (e is Directory) {
          await walk(e, childRel);
        } else if (e is File) {
          final st = await e.stat();
          files[childRel] = st.size;
        } else {
          throw const FolderManagerException('文件夹内包含不支持的符号链接或特殊文件');
        }
      }
    }

    await walk(Directory(root), '');
    return (dirs: dirs, files: files);
  }

  Future<bool> _verifyManifest(
    String root,
    ({List<String> dirs, Map<String, int> files}) expected,
  ) async {
    try {
      final actual = await _scanManifest(root);
      if (actual.dirs.length != expected.dirs.length ||
          actual.files.length != expected.files.length) {
        return false;
      }
      final dirSet = expected.dirs.toSet();
      if (!actual.dirs.every(dirSet.contains)) return false;
      for (final entry in expected.files.entries) {
        if (actual.files[entry.key] != entry.value) return false;
      }
      return true;
    } catch (_) {
      return false;
    }
  }

  Future<void> _writeJournal(_MoveJournal journal) async {
    final dir = journalDir;
    if (dir == null) return;
    final d = Directory(dir);
    if (!await d.exists()) await d.create(recursive: true);
    final target = joinPath(dir, '${journal.id}.json');
    final tmp = joinPath(dir, '${journal.id}.json.tmp');
    final bytes = utf8.encode(jsonEncode(journal.toJson()));
    await File(tmp).writeAsBytes(bytes, flush: true);
    final t = File(tmp);
    try {
      await t.rename(target);
    } catch (_) {
      final f = File(target);
      if (await f.exists()) await f.delete();
      await t.rename(target);
    }
  }

  Future<void> _removeJournal(String id) async {
    final dir = journalDir;
    if (dir == null) return;
    try {
      final f = File(joinPath(dir, '$id.json'));
      if (await f.exists()) await f.delete();
    } catch (_) {}
  }

  /// 恢复上次未完成的跨挂载点移动；只有目标校验完整才允许继续清理源
  Future<int> recoverPending() async {
    final dir = journalDir;
    if (dir == null) return 0;
    final d = Directory(dir);
    if (!await d.exists()) return 0;
    var recovered = 0;
    await for (final e in d.list(followLinks: false)) {
      if (e is! File || !e.path.endsWith('.json')) continue;
      try {
        final raw = jsonDecode(await e.readAsString()) as Map<String, dynamic>;
        final j = _MoveJournal.fromJson(raw);
        if (j.version != journalVersion) continue;
        if (!trimDirPath(j.target).startsWith(trimDirPath(j.root))) continue;
        final expected = (dirs: j.dirs, files: j.files);
        final targetOk =
            await _exists(j.target) && await _verifyManifest(j.target, expected);
        if (j.phase == 'cleanup' ||
            (targetOk && (j.phase == 'committing' || !await _exists(j.staging)))) {
          if (!targetOk) continue;
          if (await _exists(j.source)) {
            await Directory(j.source).delete(recursive: true);
          }
          await e.delete();
          recovered++;
        } else if (j.phase == 'copying' ||
            j.phase == 'copied' ||
            j.phase == 'committing') {
          // 尚未提交目标：保留源，清理不完整 staging
          if (await _exists(j.staging)) {
            await Directory(j.staging).delete(recursive: true);
          }
          await e.delete();
          recovered++;
        }
      } catch (_) {
        // 单份日志异常保留现场，不擅自删源
      }
    }
    return recovered;
  }

  static Future<({int files, int dirs, int bytes})> measureFolder(
    String path,
  ) async {
    path = _normPath(path);
    var files = 0;
    var dirs = 0;
    var bytes = 0;
    Future<void> walk(Directory dir) async {
      dirs++;
      await for (final e in dir.list(followLinks: false)) {
        if (e is Directory) {
          await walk(e);
        } else if (e is File) {
          final st = await e.stat();
          files++;
          bytes += st.size;
        }
      }
    }

    await walk(Directory(path));
    return (files: files, dirs: dirs, bytes: bytes);
  }
}

class _MoveJournal {
  _MoveJournal({
    required this.id,
    required this.root,
    required this.source,
    required this.target,
    required this.staging,
    required this.phase,
    required this.dirs,
    required this.files,
  });

  final String id;
  final String root;
  final String source;
  final String target;
  final String staging;
  String phase;
  final List<String> dirs;
  final Map<String, int> files;
  int get version => FolderManager.journalVersion;

  Map<String, Object?> toJson() => <String, Object?>{
        'version': version,
        'id': id,
        'root': root,
        'source': source,
        'target': target,
        'staging': staging,
        'phase': phase,
        'dirs': dirs,
        'files': <List<Object>>[
          for (final e in files.entries) <Object>[e.key, e.value],
        ],
      };

  static _MoveJournal fromJson(Map<String, dynamic> raw) {
    final files = <String, int>{};
    for (final item in (raw['files'] as List? ?? const <Object?>[])) {
      if (item is List && item.length >= 2) {
        files['${item[0]}'] = (item[1] as num).toInt();
      }
    }
    return _MoveJournal(
      id: raw['id'] as String? ?? '',
      root: raw['root'] as String? ?? '',
      source: raw['source'] as String? ?? '',
      target: raw['target'] as String? ?? '',
      staging: raw['staging'] as String? ?? '',
      phase: raw['phase'] as String? ?? '',
      dirs: <String>[
        for (final d in (raw['dirs'] as List? ?? const <Object?>[]))
          if (d is String) d,
      ],
      files: files,
    );
  }
}
