import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'album_state_model.dart';

/// 相册收藏 / 隐藏 / 分组持久化（0.10.6），SharedPreferences 单键 JSON 懒加载。
class AlbumStore extends ChangeNotifier {
  AlbumStore._();

  static final AlbumStore instance = AlbumStore._();
  static const String storageKey = 'nerelict_album_state_v1';

  AlbumState _state = AlbumState.empty;
  bool _loaded = false;
  Future<void>? _loading;

  bool get loaded => _loaded;
  Set<String> get favorites => _state.favorites;
  Set<String> get hidden => _state.hidden;
  String get groupBy => _state.groupBy;

  bool isFavorite(String path) => _state.favorites.contains(path);
  bool isHidden(String path) => _state.hidden.contains(path);

  Future<void> ensureLoaded() {
    if (_loaded) return Future<void>.value();
    return _loading ??= _load();
  }

  Future<void> _load() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      _state = decodeAlbumState(prefs.getString(storageKey));
    } catch (_) {
      _state = AlbumState.empty;
    }
    _loaded = true;
    _loading = null;
    notifyListeners();
  }

  Future<void> _commit(AlbumState next) async {
    if (identical(next, _state)) return;
    _state = next;
    notifyListeners();
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(storageKey, encodeAlbumState(_state));
    } catch (_) {}
  }

  /// 全选中的照片都已收藏时取消，否则全部收藏
  Future<void> toggleFavorites(Iterable<String> paths) async {
    await ensureLoaded();
    final list = paths.toList(growable: false);
    if (list.isEmpty) return;
    final all = list.every(_state.favorites.contains);
    await _commit(setAlbumFavorite(_state, list, !all));
  }

  Future<void> setFavorite(Iterable<String> paths, bool favorite) async {
    await ensureLoaded();
    await _commit(setAlbumFavorite(_state, paths, favorite));
  }

  /// 全选中的照片都已隐藏时取消隐藏，否则全部隐藏
  Future<void> toggleHidden(Iterable<String> paths) async {
    await ensureLoaded();
    final list = paths.toList(growable: false);
    if (list.isEmpty) return;
    final all = list.every(_state.hidden.contains);
    await _commit(setAlbumHidden(_state, list, !all));
  }

  Future<void> setHidden(Iterable<String> paths, bool hidden) async {
    await ensureLoaded();
    await _commit(setAlbumHidden(_state, paths, hidden));
  }

  Future<void> setGroupBy(String groupBy) async {
    await ensureLoaded();
    await _commit(setAlbumGroupBy(_state, groupBy));
  }

  Future<void> retargetFile(String oldPath, String? newPath) async {
    await ensureLoaded();
    await _commit(retargetAlbumFile(_state, oldPath, newPath));
  }

  Future<void> retargetFolder(String fromDir, String toDir) async {
    await ensureLoaded();
    await _commit(retargetAlbumFolder(_state, fromDir, toDir));
  }

  Future<void> removeFolder(String dir) async {
    await ensureLoaded();
    await _commit(removeAlbumFolder(_state, dir));
  }
}
