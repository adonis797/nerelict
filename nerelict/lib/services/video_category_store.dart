import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'video_category_model.dart';

/// 视频用户分类持久化（0.10.4）：SharedPreferences 单键 JSON，懒加载
class VideoCategoryStore extends ChangeNotifier {
  VideoCategoryStore._();

  static final VideoCategoryStore instance = VideoCategoryStore._();
  static const String storageKey = 'nerelict_video_classification_v1';

  List<VideoCategory> _items = <VideoCategory>[];
  bool _loaded = false;
  Future<void>? _loading;

  List<VideoCategory> get categories => List<VideoCategory>.unmodifiable(_items);
  bool get loaded => _loaded;

  Future<void> ensureLoaded() {
    if (_loaded) return Future<void>.value();
    return _loading ??= _load();
  }

  Future<void> _load() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      _items = decodeVideoCategories(prefs.getString(storageKey));
    } catch (_) {
      _items = <VideoCategory>[];
    }
    _loaded = true;
    _loading = null;
    notifyListeners();
  }

  Future<void> _commit(List<VideoCategory> next) async {
    _items = List<VideoCategory>.unmodifiable(next);
    notifyListeners();
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(storageKey, encodeVideoCategories(_items));
    } catch (_) {}
  }

  /// 返回 null 表示成功；否则是可展示的错误
  Future<String?> createCategory(String rawName) async {
    await ensureLoaded();
    final name = normalizeVideoCategoryName(rawName);
    if (name == null) return '分类名称不能为空';
    if (_items.any((e) => e.name.toLowerCase() == name.toLowerCase())) {
      return '已有同名分类';
    }
    final id = 'vc_${DateTime.now().microsecondsSinceEpoch}';
    await _commit(addVideoCategory(_items, id: id, name: name));
    return null;
  }

  Future<String?> renameCategory(String id, String rawName) async {
    await ensureLoaded();
    final name = normalizeVideoCategoryName(rawName);
    if (name == null) return '分类名称不能为空';
    if (_items.any((e) => e.id != id && e.name.toLowerCase() == name.toLowerCase())) {
      return '已有同名分类';
    }
    await _commit(renameVideoCategory(_items, id, name));
    return null;
  }

  Future<void> deleteCategory(String id) async {
    await ensureLoaded();
    await _commit(deleteVideoCategory(_items, id));
  }

  Future<void> setMember(String categoryId, String path, bool member) async {
    await ensureLoaded();
    await _commit(setVideoCategoryMembers(
      _items,
      categoryId,
      <String>[path],
      member,
    ));
  }

  Future<void> setMembers(
    String categoryId,
    Iterable<String> paths,
    bool member,
  ) async {
    await ensureLoaded();
    await _commit(setVideoCategoryMembers(_items, categoryId, paths, member));
  }

  Future<void> retargetFile(String oldPath, String? newPath) async {
    await ensureLoaded();
    final next = retargetVideoCategoryFile(_items, oldPath, newPath);
    if (!identical(next, _items)) await _commit(next);
  }

  Future<void> retargetFolder(String fromDir, String toDir) async {
    await ensureLoaded();
    final next = retargetVideoCategoryFolder(_items, fromDir, toDir);
    if (!identical(next, _items)) await _commit(next);
  }

  Future<void> removeFolder(String dir) async {
    await ensureLoaded();
    final next = removeVideoCategoryFolder(_items, dir);
    if (!identical(next, _items)) await _commit(next);
  }
}
