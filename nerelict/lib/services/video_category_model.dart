import 'dart:convert';

/// 用户自建的视频分类（0.10.4）
class VideoCategory {
  const VideoCategory({
    required this.id,
    required this.name,
    required this.paths,
  });

  final String id;
  final String name;

  /// 属于该分类的本地视频路径（去重、保持加入顺序）
  final List<String> paths;

  VideoCategory copyWith({String? name, List<String>? paths}) => VideoCategory(
        id: id,
        name: name ?? this.name,
        paths: paths ?? this.paths,
      );

  Map<String, Object?> toJson() => <String, Object?>{
        'id': id,
        'name': name,
        'paths': paths,
      };

  static VideoCategory? fromJson(dynamic raw) {
    try {
      final m = Map<String, dynamic>.from(raw as Map);
      final id = m['id'] as String? ?? '';
      final name = m['name'] as String? ?? '';
      if (id.isEmpty || name.trim().isEmpty) return null;
      final seen = <String>{};
      final paths = <String>[];
      for (final p in (m['paths'] as List? ?? const <Object?>[])) {
        if (p is String && p.isNotEmpty && seen.add(p)) paths.add(p);
      }
      return VideoCategory(id: id, name: name.trim(), paths: paths);
    } catch (_) {
      return null;
    }
  }
}

String encodeVideoCategories(List<VideoCategory> items) => jsonEncode(
      <String, Object?>{
        'version': 1,
        'categories': items.map((e) => e.toJson()).toList(),
      },
    );

List<VideoCategory> decodeVideoCategories(String? raw) {
  if (raw == null || raw.trim().isEmpty) return <VideoCategory>[];
  try {
    final root = jsonDecode(raw);
    final List<dynamic> list;
    if (root is Map) {
      final v = root['version'];
      if (v != null && v != 1) return <VideoCategory>[];
      list = root['categories'] as List<dynamic>? ?? const <dynamic>[];
    } else if (root is List) {
      list = root;
    } else {
      return <VideoCategory>[];
    }
    final seen = <String>{};
    final out = <VideoCategory>[];
    for (final e in list) {
      final c = VideoCategory.fromJson(e);
      if (c != null && seen.add(c.id)) out.add(c);
    }
    return out;
  } catch (_) {
    return <VideoCategory>[];
  }
}

/// 分类名称规范化：压缩空白、去首尾，最多 24 字；空名称返回 null
String? normalizeVideoCategoryName(String raw) {
  final s = raw.trim().replaceAll(RegExp(r'\s+'), ' ');
  if (s.isEmpty) return null;
  if (s.length <= 24) return s;
  return s.substring(0, 24).trim();
}

List<VideoCategory> addVideoCategory(
  List<VideoCategory> items, {
  required String id,
  required String name,
}) {
  final clean = normalizeVideoCategoryName(name);
  if (clean == null) return items;
  if (items.any((e) => e.id == id || e.name.toLowerCase() == clean.toLowerCase())) {
    return items;
  }
  return <VideoCategory>[
    ...items,
    VideoCategory(id: id, name: clean, paths: const <String>[]),
  ];
}

List<VideoCategory> renameVideoCategory(
  List<VideoCategory> items,
  String id,
  String rawName,
) {
  final clean = normalizeVideoCategoryName(rawName);
  if (clean == null) return items;
  if (items.any((e) => e.id != id && e.name.toLowerCase() == clean.toLowerCase())) {
    return items;
  }
  return <VideoCategory>[
    for (final e in items) e.id == id ? e.copyWith(name: clean) : e,
  ];
}

List<VideoCategory> deleteVideoCategory(
  List<VideoCategory> items,
  String id,
) =>
    items.where((e) => e.id != id).toList(growable: false);

List<VideoCategory> setVideoCategoryMembers(
  List<VideoCategory> items,
  String categoryId,
  Iterable<String> paths,
  bool member,
) {
  final targets = paths.where((e) => e.isNotEmpty).toSet();
  if (targets.isEmpty) return items;
  return <VideoCategory>[
    for (final c in items)
      if (c.id == categoryId)
        c.copyWith(paths: member
            ? <String>[...c.paths, ...targets.where((p) => !c.paths.contains(p))]
            : c.paths.where((p) => !targets.contains(p)).toList(growable: false))
      else
        c,
  ];
}

List<VideoCategory> mapVideoCategoryPaths(
  List<VideoCategory> items,
  String? Function(String path) map,
) {
  var changed = false;
  final out = <VideoCategory>[];
  for (final c in items) {
    final seen = <String>{};
    final paths = <String>[];
    for (final p in c.paths) {
      final next = map(p);
      if (next == null || next.isEmpty) {
        changed = true;
        continue;
      }
      if (next != p) changed = true;
      if (seen.add(next)) paths.add(next);
    }
    out.add(changed ? c.copyWith(paths: paths) : c);
  }
  return changed ? out : items;
}

List<VideoCategory> retargetVideoCategoryFile(
  List<VideoCategory> items,
  String oldPath,
  String? newPath,
) =>
    mapVideoCategoryPaths(items, (p) => p == oldPath ? newPath : p);

List<VideoCategory> retargetVideoCategoryFolder(
  List<VideoCategory> items,
  String fromDir,
  String toDir,
) {
  String slash(String p) => p.replaceAll('\\', '/');
  String trimSlash(String p) {
    var s = slash(p);
    while (s.length > 1 && s.endsWith('/')) {
      s = s.substring(0, s.length - 1);
    }
    return s;
  }

  final from = trimSlash(fromDir);
  final to = trimSlash(toDir);
  if (from == to) return items;
  return mapVideoCategoryPaths(items, (p) {
    final n = slash(p);
    if (!n.startsWith('$from/')) return p;
    return '$to${n.substring(from.length)}';
  });
}

List<VideoCategory> removeVideoCategoryFolder(
  List<VideoCategory> items,
  String dir,
) {
  var from = dir.replaceAll('\\', '/');
  while (from.length > 1 && from.endsWith('/')) {
    from = from.substring(0, from.length - 1);
  }
  return mapVideoCategoryPaths(items, (p) {
    final n = p.replaceAll('\\', '/');
    return n.startsWith('$from/') ? null : p;
  });
}
