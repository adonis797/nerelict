/// 标签列表落盘（0.7.2）。
///
/// 读写 `shared_preferences`；编解码与脏数据处理在 [TabCodec]（纯 Dart，可 `dart run` 验），
/// 这里只负责「什么时候写、写到哪个键」。
library;

import 'package:shared_preferences/shared_preferences.dart';

import '../models/browser_window.dart';
import 'tab_codec.dart';
import 'tab_groups.dart';

export 'tab_codec.dart';

class TabStore {
  static const String kStorageKey = 'nerelict_tabs_v1';

  Future<TabRestoreResult> load() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(kStorageKey);
      if (raw == null || raw.isEmpty) return const TabRestoreResult.empty();
      return TabCodec.decodeList(raw);
    } catch (_) {
      return const TabRestoreResult(
        tabs: <BrowserWindow>[],
        activeId: null,
        status: TabRestoreStatus.failed,
      );
    }
  }

  /// 写盘。列表为空时**删掉键**，不留一个空数组在盘上。
  Future<void> save(
    List<BrowserWindow> tabs, {
    String? activeId,
    List<TabGroup> groups = const <TabGroup>[],
  }) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      if (tabs.isEmpty) {
        await prefs.remove(kStorageKey);
        return;
      }
      await prefs.setString(
        kStorageKey,
        TabCodec.encodeList(tabs, activeId: activeId, groups: groups),
      );
    } catch (_) {}
  }

  Future<void> clear() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.remove(kStorageKey);
    } catch (_) {}
  }
}
