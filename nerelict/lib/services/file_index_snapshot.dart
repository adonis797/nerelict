import 'dart:collection';

import 'file_browser.dart';
import 'file_kinds.dart';

/// 文件索引的不可变目录树快照（0.10.2）
///
/// 一次性把扫描结果整理成按目录分桶的邻接表、每目录子树分类计数与预计算小写搜索键
/// UI 只读快照，不再在每次 build 里线性过滤全表；旧快照可被异步扫描安全替换
class FileIndexSnapshot {
  FileIndexSnapshot._({
    required this.files,
    required this.dirs,
    required this.root,
    required this.extraRoots,
    required Map<String, List<LocalFile>> directFiles,
    required Map<String, List<LocalFile>> directDirs,
    required Map<String, List<int>> counts,
    required List<int> rootCounts,
    required Map<String, _SearchKeys> fileKeys,
    required Map<String, String> dirNameLower,
    required Map<String, LocalFile> dirsByPath,
    required Set<String> filePaths,
  })  : _directFiles = directFiles,
        _directDirs = directDirs,
        _counts = counts,
        _rootCounts = rootCounts,
        _fileKeys = fileKeys,
        _dirNameLower = dirNameLower,
        _dirsByPath = dirsByPath,
        _filePaths = filePaths;

  /// 空快照：尚未扫描或已重置
  static final FileIndexSnapshot empty = FileIndexSnapshot.build(
    files: const <LocalFile>[],
    dirs: const <LocalFile>[],
    root: '',
    extraRoots: const <String>[],
  );

  /// 全量文件（含额外下载目录），只含文件
  final List<LocalFile> files;

  /// 主根之下的可浏览目录项，只含目录
  final List<LocalFile> dirs;

  final String root;
  final List<String> extraRoots;

  final Map<String, List<LocalFile>> _directFiles;
  final Map<String, List<LocalFile>> _directDirs;
  final Map<String, List<int>> _counts;
  final List<int> _rootCounts;
  final Map<String, _SearchKeys> _fileKeys;
  final Map<String, String> _dirNameLower;
  final Map<String, LocalFile> _dirsByPath;
  final Set<String> _filePaths;

  static final int kindCount = LocalFileKind.values.length;

  /// 从扫描得到的文件与目录列表构建快照；构建后不再修改输入列表
  factory FileIndexSnapshot.build({
    required List<LocalFile> files,
    required List<LocalFile> dirs,
    required String root,
    required List<String> extraRoots,
  }) {
    final fileList = List<LocalFile>.unmodifiable(
      files.where((f) => !f.isDir),
    );
    final dirList = List<LocalFile>.unmodifiable(
      dirs.where((d) => d.isDir),
    );
    final rootPath = trimDirPath(root);
    final extras = List<String>.unmodifiable(
      extraRoots.where((e) => e.isNotEmpty).map(trimDirPath),
    );

    final directFiles = <String, List<LocalFile>>{};
    final directDirs = <String, List<LocalFile>>{};
    final dirsByPath = <String, LocalFile>{};
    final dirNameLower = <String, String>{};
    final fileKeys = <String, _SearchKeys>{};
    final rootCounts = List<int>.filled(kindCount, 0);

    for (final f in fileList) {
      final index = f.kind.index;
      if (index >= 0 && index < kindCount) rootCounts[index]++;
      final parent = parentDirOf(f.path);
      if (parent != null) {
        (directFiles[trimDirPath(parent)] ??= <LocalFile>[]).add(f);
      }
      fileKeys[f.path] = _SearchKeys.of(f);
    }

    for (final d in dirList) {
      final path = trimDirPath(d.path);
      dirsByPath[path] = d;
      dirNameLower[path] = d.name.toLowerCase();
      final parent = parentDirOf(path);
      if (parent != null) {
        (directDirs[trimDirPath(parent)] ??= <LocalFile>[]).add(d);
      }
    }

    final counts = <String, List<int>>{};
    for (final path in dirsByPath.keys) {
      counts[path] = List<int>.filled(kindCount, 0);
    }
    for (final entry in directFiles.entries) {
      final c = counts[entry.key];
      if (c == null) continue;
      for (final f in entry.value) {
        final index = f.kind.index;
        if (index >= 0 && index < kindCount) c[index]++;
      }
    }
    // 子目录路径一定比父目录长，按长度倒序即可自底向上累加
    final pathsBottomUp = dirsByPath.keys.toList()
      ..sort((a, b) => b.length.compareTo(a.length));
    for (final path in pathsBottomUp) {
      final c = counts[path]!;
      final children = directDirs[path];
      if (children == null) continue;
      for (final child in children) {
        final cc = counts[trimDirPath(child.path)];
        if (cc == null) continue;
        for (var k = 0; k < kindCount; k++) {
          c[k] += cc[k];
        }
      }
    }

    Map<String, List<LocalFile>> freezeFiles(
      Map<String, List<LocalFile>> raw,
    ) =>
        Map<String, List<LocalFile>>.unmodifiable(<String, List<LocalFile>>{
          for (final e in raw.entries)
            e.key: List<LocalFile>.unmodifiable(e.value),
        });

    return FileIndexSnapshot._(
      files: fileList,
      dirs: dirList,
      root: rootPath,
      extraRoots: extras,
      directFiles: freezeFiles(directFiles),
      directDirs: freezeFiles(directDirs),
      counts: Map<String, List<int>>.unmodifiable(<String, List<int>>{
        for (final e in counts.entries)
          e.key: UnmodifiableListView<int>(e.value),
      }),
      rootCounts: UnmodifiableListView<int>(rootCounts),
      fileKeys: Map<String, _SearchKeys>.unmodifiable(fileKeys),
      dirNameLower: Map<String, String>.unmodifiable(dirNameLower),
      dirsByPath: Map<String, LocalFile>.unmodifiable(dirsByPath),
      filePaths: Set<String>.unmodifiable(fileKeys.keys),
    );
  }

  bool _isRootScope(String dir) {
    final d = trimDirPath(dir);
    return root.isEmpty || d.isEmpty || sameDirPath(d, root);
  }

  /// 当前目录的直接子目录（目录恒由 UI 再按所选维度排序）
  List<LocalFile> directDirsOf(String dir) =>
      _directDirs[trimDirPath(dir)] ?? const <LocalFile>[];

  /// 当前目录的直接文件
  List<LocalFile> directFilesOf(String dir) =>
      _directFiles[trimDirPath(dir)] ?? const <LocalFile>[];

  /// 当前目录整棵子树的分类计数；根级为全盘口径（含额外下载目录）
  List<int> countsFor(String dir) {
    if (_isRootScope(dir)) return _rootCounts;
    return _counts[trimDirPath(dir)] ?? _zeroCounts;
  }

  int totalInScope(String dir) {
    var total = 0;
    for (final n in countsFor(dir)) {
      total += n;
    }
    return total;
  }

  /// 当前目录子树里的全部文件；根级直接返回全量文件（含额外下载目录）
  List<LocalFile> scopeFilesOf(String dir) {
    if (_isRootScope(dir)) return files;
    final out = <LocalFile>[];
    final stack = <String>[trimDirPath(dir)];
    final seen = <String>{};
    while (stack.isNotEmpty) {
      final p = stack.removeLast();
      if (!seen.add(p)) continue;
      out.addAll(_directFiles[p] ?? const <LocalFile>[]);
      final children = _directDirs[p];
      if (children != null) {
        for (final child in children) {
          stack.add(trimDirPath(child.path));
        }
      }
    }
    return out;
  }

  /// 当前目录子树里的全部子孙目录（不含当前目录自身）；根级返回全部目录项
  List<LocalFile> scopeDirsOf(String dir) {
    if (_isRootScope(dir)) return dirs;
    final out = <LocalFile>[];
    final stack = <String>[];
    final seen = <String>{};
    void pushChildren(String p) {
      final children = _directDirs[p];
      if (children == null) return;
      for (final child in children) {
        final path = trimDirPath(child.path);
        if (seen.add(path)) {
          out.add(child);
          stack.add(path);
        }
      }
    }

    pushChildren(trimDirPath(dir));
    while (stack.isNotEmpty) {
      pushChildren(stack.removeLast());
    }
    return out;
  }

  bool matchesQuery(LocalFile file, String queryLower) {
    final keys = _fileKeys[file.path];
    if (keys == null) return _SearchKeys.of(file).matches(queryLower);
    return keys.matches(queryLower);
  }

  bool dirMatchesName(LocalFile dir, String queryLower) {
    final lower =
        _dirNameLower[trimDirPath(dir.path)] ?? dir.name.toLowerCase();
    return lower.contains(queryLower);
  }

  bool hasDir(String path) => _dirsByPath.containsKey(trimDirPath(path));

  /// 当前快照内的全部文件路径集合（供元数据缓存做保留裁剪，避免每次 build 重建）
  Set<String> get filePaths => _filePaths;

  /// 当前目录失效后最近一个仍存在的上级；只认主根目录树
  String? nearestExistingDir(String? dir) {
    if (dir == null || dir.isEmpty) return null;
    final d = trimDirPath(dir);
    if (root.isEmpty || sameDirPath(d, root)) return null;
    for (final extra in extraRoots) {
      if (!sameDirPath(d, extra) && !isUnderDir(d, extra)) continue;
      var cur = d;
      while (isUnderDir(cur, extra)) {
        if (_dirsByPath.containsKey(cur)) return cur;
        final parent = parentDirOf(cur);
        if (parent == null || sameDirPath(parent, extra)) return extra;
        cur = parent;
      }
      return extra;
    }
    if (!isUnderDir(d, root)) return null;
    var cur = d;
    while (isUnderDir(cur, root)) {
      if (_dirsByPath.containsKey(cur)) return cur;
      final parent = parentDirOf(cur);
      if (parent == null || sameDirPath(parent, root)) return null;
      cur = parent;
    }
    return null;
  }

  static final List<int> _zeroCounts =
      List<int>.unmodifiable(List<int>.filled(kindCount, 0));
}

class _SearchKeys {
  const _SearchKeys({
    required this.name,
    required this.path,
    required this.typeLabel,
    required this.kindLabel,
    required this.extension,
  });

  factory _SearchKeys.of(LocalFile f) => _SearchKeys(
        name: f.name.toLowerCase(),
        path: f.path.toLowerCase(),
        typeLabel: f.typeLabel.toLowerCase(),
        kindLabel: f.kind.label.toLowerCase(),
        extension: f.extension.toLowerCase(),
      );

  final String name;
  final String path;
  final String typeLabel;
  final String kindLabel;
  final String extension;

  bool matches(String q) =>
      name.contains(q) ||
      path.contains(q) ||
      typeLabel.contains(q) ||
      kindLabel.contains(q) ||
      extension.contains(q);
}
