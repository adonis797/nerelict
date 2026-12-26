import 'dart:io';

import 'file_kinds.dart';

/// 目录浏览的纯 Dart 导航层（0.10.1）。
///
/// 文件页的目录浏览只依赖 [FileIndex] 里现成的两份列表：`files` 与 `dirs`。
/// 这里集中放「路径怎么比、当前目录直接有哪些项、某一层以下有哪些文件、
/// 面包屑怎么切、目录没了退到哪」这些纯字符串 / 集合运算，不碰磁盘、不依赖 Flutter，
/// `tool/verify_v1001.dart` 可以直接 `dart run` 断言。
///
/// 路径分隔符一律取 [Platform.pathSeparator]：设备是 `/`，测试机 Windows 是 `\`。
/// 比较按去尾分隔符后的原样字符串做（Android 的存储路径区分大小写）。

/// 面包屑第一段的文案（内部存储根）。
const String kStorageRootLabel = '内部存储';

/// 额外根（应用下载目录）在面包屑里的文案。
const String kExtraRootLabel = '下载目录';

/// 去掉末尾多余的路径分隔符；文件系统根（`/`、`C:\`）保持原样。
String trimDirPath(String path) {
  final sep = Platform.pathSeparator;
  var s = path;
  while (s.length > 1 && s.endsWith(sep)) {
    // Windows 盘符根 `C:\`：再剪就成了 `C:`，不是合法的目录前缀
    if (sep == '\\' && s.length == 3 && s[1] == ':') break;
    s = s.substring(0, s.length - 1);
  }
  return s;
}

/// 拼一个直接子项路径，自动处理父目录末尾有没有分隔符。
String joinDirPath(String dir, String name) {
  final sep = Platform.pathSeparator;
  final base = trimDirPath(dir);
  if (base.endsWith(sep)) return '$base$name';
  return '$base$sep$name';
}

/// 上一级目录；已经是文件系统根时返回 null。
String? parentDirOf(String path) {
  final sep = Platform.pathSeparator;
  final s = trimDirPath(path);
  if (s.isEmpty) return null;
  if (s == sep) return null;
  if (sep == '\\' && s.length == 3 && s[1] == ':' && s[2] == '\\') return null;
  final i = s.lastIndexOf(sep);
  if (i < 0) return null;
  if (i == 0) return s.substring(0, 1);
  if (sep == '\\' && i == 2 && s[1] == ':') return s.substring(0, 3);
  return s.substring(0, i);
}

/// 路径最后一段（目录名 / 文件名）。根路径返回原样。
String baseNameOfPath(String path) {
  final sep = Platform.pathSeparator;
  final s = trimDirPath(path);
  final i = s.lastIndexOf(sep);
  if (i < 0) return s;
  if (i >= s.length - 1) return s;
  return s.substring(i + 1);
}

/// 两个路径是否指向同一个目录（只忽略末尾分隔符）。
bool sameDirPath(String a, String b) => trimDirPath(a) == trimDirPath(b);

/// [path] 是否严格位于 [dir] 之下（不含 [dir] 自身）。
bool isUnderDir(String path, String dir) {
  final sep = Platform.pathSeparator;
  final p = trimDirPath(path);
  final d = trimDirPath(dir);
  if (d.isEmpty || p == d) return false;
  final prefix = d.endsWith(sep) ? d : '$d$sep';
  return p.length > prefix.length && p.startsWith(prefix);
}

/// [child] 是否是 [parent] 的直接子项（中间没有别的目录层级）。
bool isDirectChildOf(String child, String parent) {
  if (!isUnderDir(child, parent)) return false;
  final sep = Platform.pathSeparator;
  final c = trimDirPath(child);
  final d = trimDirPath(parent);
  final prefix = d.endsWith(sep) ? d : '$d$sep';
  final rest = c.substring(prefix.length);
  return rest.isNotEmpty && !rest.contains(sep);
}

/// 面包屑的一段：文案 + 可跳转到的绝对路径。
class DirCrumb {
  const DirCrumb({required this.label, required this.path});

  final String label;
  final String path;
}

/// 当前目录在面包屑里的完整链条。
///
/// - 根或 [dir] 为空：`[内部存储]`；
/// - 主根之下：`内部存储 › Download › xxx`；
/// - 额外根（下载目录）之下：`下载目录 › …`（额外根更具体，先判）；
/// - 不在任何已知根下：`内部存储 › <末段>`，末段指向原路径，至少还能看出在哪。
List<DirCrumb> breadcrumbOf(
  String? dir, {
  required String root,
  List<String> extraRoots = const <String>[],
}) {
  final sep = Platform.pathSeparator;
  final r = trimDirPath(root);
  if (r.isEmpty) return const <DirCrumb>[];
  final rootCrumb = DirCrumb(label: kStorageRootLabel, path: r);
  if (dir == null || dir.isEmpty) return <DirCrumb>[rootCrumb];
  final d = trimDirPath(dir);
  if (sameDirPath(d, r)) return <DirCrumb>[rootCrumb];

  List<DirCrumb> chain(String label, String basePath) {
    final base = trimDirPath(basePath);
    final crumbs = <DirCrumb>[DirCrumb(label: label, path: base)];
    final rel = d.substring(base.endsWith(sep) ? base.length : base.length + 1);
    var acc = base;
    for (final part in rel.split(sep)) {
      if (part.isEmpty) continue;
      acc = joinDirPath(acc, part);
      crumbs.add(DirCrumb(label: part, path: acc));
    }
    return crumbs;
  }

  for (final e in extraRoots) {
    if (e.isEmpty) continue;
    final b = trimDirPath(e);
    if (sameDirPath(d, b)) {
      return <DirCrumb>[DirCrumb(label: kExtraRootLabel, path: b)];
    }
    if (isUnderDir(d, b)) return chain(kExtraRootLabel, b);
  }
  if (isUnderDir(d, r)) return chain(kStorageRootLabel, r);
  return <DirCrumb>[rootCrumb, DirCrumb(label: baseNameOfPath(d), path: d)];
}

/// 当前目录的直接子目录（只取 `isDir` 的条目，保持输入顺序）。
List<LocalFile> childDirsOf(Iterable<LocalFile> dirs, String dir) {
  final out = <LocalFile>[];
  for (final d in dirs) {
    if (d.isDir && isDirectChildOf(d.path, dir)) out.add(d);
  }
  return out;
}

/// 当前目录的直接文件（只取非目录条目，保持输入顺序）。
List<LocalFile> childFilesOf(Iterable<LocalFile> files, String dir) {
  final out = <LocalFile>[];
  for (final f in files) {
    if (!f.isDir && isDirectChildOf(f.path, dir)) out.add(f);
  }
  return out;
}

/// 宫格计数与筛选的作用范围：当前目录整棵子树里的文件。
///
/// [dir] 等于 [root] 时返回全部文件——根级口径与 0.10.0 的全盘计数一致，
/// 也就自然包含额外根（应用下载目录）里的成品；进入子目录后只算该目录以下的。
List<LocalFile> scopeFilesOf(
  Iterable<LocalFile> files, {
  required String dir,
  required String root,
}) {
  final r = trimDirPath(root);
  final d = trimDirPath(dir);
  final all = <LocalFile>[];
  for (final f in files) {
    if (f.isDir) continue;
    if (r.isEmpty || d.isEmpty || d == r) {
      all.add(f);
    } else if (isUnderDir(f.path, d)) {
      all.add(f);
    }
  }
  return all;
}

/// 搜索时目录命中的范围：当前目录子树里的全部子孙目录（不含当前目录自己）。
List<LocalFile> scopeDirsOf(
  Iterable<LocalFile> dirs, {
  required String dir,
  required String root,
}) {
  final r = trimDirPath(root);
  final d = trimDirPath(dir);
  final out = <LocalFile>[];
  for (final x in dirs) {
    if (!x.isDir) continue;
    if (r.isEmpty || d.isEmpty || d == r) {
      out.add(x);
    } else if (isUnderDir(x.path, d)) {
      out.add(x);
    }
  }
  return out;
}

/// 重扫后当前目录可能已经不存在：往上找到最近一个仍在索引里的目录。
///
/// 返回值为新的 `_browseDir`：`null` 表示退到根；仍存在则返回规范化后的路径。
/// 只接受主根子树里的目录——额外根子树不产出目录项，留在那里也只能回根。
String? nearestExistingDir(
  String? dir, {
  required String root,
  required Iterable<LocalFile> dirs,
  List<String> extraRoots = const <String>[],
}) {
  if (dir == null || dir.isEmpty) return null;
  final r = trimDirPath(root);
  if (r.isEmpty) return null;
  final d = trimDirPath(dir);
  if (sameDirPath(d, r)) return null;

  final known = <String>{
    for (final x in dirs)
      if (x.isDir) trimDirPath(x.path),
  };

  for (final e in extraRoots) {
    if (e.isEmpty) continue;
    final b = trimDirPath(e);
    if (!sameDirPath(d, b) && !isUnderDir(d, b)) continue;
    var cur = d;
    while (isUnderDir(cur, b)) {
      if (known.contains(cur)) return cur;
      final p = parentDirOf(cur);
      if (p == null || sameDirPath(p, b)) return b;
      cur = p;
    }
    return b;
  }

  if (!isUnderDir(d, r)) return null;
  var cur = d;
  while (isUnderDir(cur, r)) {
    if (known.contains(cur)) return cur;
    final p = parentDirOf(cur);
    if (p == null || sameDirPath(p, r)) return null;
    cur = p;
  }
  return null;
}
