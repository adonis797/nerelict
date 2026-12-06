/// 最近关闭标签的栈与落盘（0.7.9）。
///
/// 与 0.7.2 的标签落盘同一套风格：`shared_preferences` + JSON 字符串 + 版本化键名，
/// 键不同名（`nerelict_closed_tabs_v1`），互不影响。
///
/// 落盘失败只丢「重启后还能恢复」这个能力，**不影响本次会话内恢复**，
/// 也不该让启动失败——读写都包在 try 里。
library;

import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

import '../models/closed_tab.dart';

/// 落盘键。版本化：将来结构变了换 v2，旧键留着不读。
const String kClosedTabsKey = 'nerelict_closed_tabs_v1';

/// 最近关闭的内存栈 + 读写。
class ClosedTabStore {
  ClosedTabStore({int limit = kClosedTabsMax}) : _limit = limit;

  final int _limit;
  List<ClosedTab> _items = const <ClosedTab>[];
  bool _loaded = false;

  /// 最新的在前。
  List<ClosedTab> get items => List<ClosedTab>.unmodifiable(_items);

  bool get isEmpty => _items.isEmpty;
  int get length => _items.length;

  /// 是否已经从盘上读过（UI 偶尔需要知道「现在空」是不是真的空）。
  bool get loaded => _loaded;

  /// 从盘上读一次。读不到 / 读到坏数据都当空表，不抛。
  Future<void> load() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(kClosedTabsKey);
      if (raw != null && raw.isNotEmpty) {
        _items = decodeClosedTabs(jsonDecode(raw), limit: _limit);
      }
    } catch (_) {
      _items = const <ClosedTab>[];
    } finally {
      _loaded = true;
    }
  }

  /// 推入一条并落盘。空白首页（没有地址）不入栈。
  Future<void> push(ClosedTab tab) async {
    if (tab.url.isEmpty) return;
    _items = pushClosedTab(_items, tab, limit: _limit);
    await _persist();
  }

  /// 取走一条（恢复后从栈里移除）。返回被取走的那条，没有则 null。
  Future<ClosedTab?> take(String url) async {
    final index = _items.indexWhere((e) => e.url == url);
    if (index < 0) return null;
    final removed = _items[index];
    final next = <ClosedTab>[..._items]..removeAt(index);
    _items = next;
    await _persist();
    return removed;
  }

  /// 清空（设置里「清除数据」或用户点「清空」）。
  Future<void> clear() async {
    _items = const <ClosedTab>[];
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.remove(kClosedTabsKey);
    } catch (_) {}
  }

  Future<void> _persist() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      if (_items.isEmpty) {
        await prefs.remove(kClosedTabsKey);
      } else {
        await prefs.setString(kClosedTabsKey, jsonEncode(encodeClosedTabs(_items)));
      }
    } catch (_) {
      // 落盘失败不影响内存栈：本次会话仍能恢复，只是重启后没了
    }
  }
}
