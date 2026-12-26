import 'dart:convert';

/// 相册偏好与标记（0.10.6，纯 Dart）：收藏 / 隐藏集合 + 分组方式。
class AlbumState {
  AlbumState({
    Set<String>? favorites,
    Set<String>? hidden,
    this.groupBy = 'day',
  })  : favorites = Set<String>.unmodifiable(favorites ?? <String>{}),
        hidden = Set<String>.unmodifiable(hidden ?? <String>{});

  final Set<String> favorites;
  final Set<String> hidden;
  final String groupBy;

  static final AlbumState empty = AlbumState();
}

String encodeAlbumState(AlbumState state) => jsonEncode(<String, Object?>{
      'version': 1,
      'favorites': state.favorites.toList(),
      'hidden': state.hidden.toList(),
      'groupBy': state.groupBy,
    });

AlbumState decodeAlbumState(String? raw) {
  if (raw == null || raw.trim().isEmpty) return AlbumState.empty;
  try {
    final m = Map<String, dynamic>.from(jsonDecode(raw) as Map);
    if ((m['version'] as num?)?.toInt() != 1) return AlbumState.empty;
    Set<String> readSet(dynamic v) => <String>{
          for (final e in (v is List ? v : const <Object?>[]))
            if (e is String && e.isNotEmpty) e,
        };
    final group = m['groupBy'] == 'month' ? 'month' : 'day';
    return AlbumState(
      favorites: readSet(m['favorites']),
      hidden: readSet(m['hidden']),
      groupBy: group,
    );
  } catch (_) {
    return AlbumState.empty;
  }
}

AlbumState setAlbumFavorite(
  AlbumState state,
  Iterable<String> paths,
  bool favorite,
) {
  final targets = paths.where((e) => e.isNotEmpty).toSet();
  if (targets.isEmpty) return state;
  final next = Set<String>.of(state.favorites);
  if (favorite) {
    next.addAll(targets);
  } else {
    next.removeAll(targets);
  }
  return AlbumState(
    favorites: next,
    hidden: state.hidden,
    groupBy: state.groupBy,
  );
}

AlbumState setAlbumHidden(
  AlbumState state,
  Iterable<String> paths,
  bool hidden,
) {
  final targets = paths.where((e) => e.isNotEmpty).toSet();
  if (targets.isEmpty) return state;
  final next = Set<String>.of(state.hidden);
  if (hidden) {
    next.addAll(targets);
  } else {
    next.removeAll(targets);
  }
  return AlbumState(
    favorites: state.favorites,
    hidden: next,
    groupBy: state.groupBy,
  );
}

AlbumState setAlbumGroupBy(AlbumState state, String groupBy) {
  final next = groupBy == 'month' ? 'month' : 'day';
  if (next == state.groupBy) return state;
  return AlbumState(
    favorites: state.favorites,
    hidden: state.hidden,
    groupBy: next,
  );
}

AlbumState _mapAlbumPaths(
  AlbumState state,
  String? Function(String path) map,
) {
  Set<String> mapSet(Set<String> src) {
    final out = <String>{};
    for (final p in src) {
      final next = map(p);
      if (next != null && next.isNotEmpty) out.add(next);
    }
    return out;
  }

  return AlbumState(
    favorites: mapSet(state.favorites),
    hidden: mapSet(state.hidden),
    groupBy: state.groupBy,
  );
}

AlbumState retargetAlbumFile(
  AlbumState state,
  String oldPath,
  String? newPath,
) =>
    _mapAlbumPaths(state, (p) => p == oldPath ? newPath : p);

AlbumState retargetAlbumFolder(
  AlbumState state,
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
  if (from == to) return state;
  return _mapAlbumPaths(state, (p) {
    final n = slash(p);
    if (!n.startsWith('$from/')) return p;
    return '$to${n.substring(from.length)}';
  });
}

AlbumState removeAlbumFolder(AlbumState state, String dir) {
  var from = dir.replaceAll('\\', '/');
  while (from.length > 1 && from.endsWith('/')) {
    from = from.substring(0, from.length - 1);
  }
  return _mapAlbumPaths(state, (p) {
    final n = p.replaceAll('\\', '/');
    return n.startsWith('$from/') ? null : p;
  });
}
