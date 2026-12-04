/// 标签列表的编解码（纯 Dart，不依赖 Flutter）。
///
/// `tab_store.dart` 负责读写 `shared_preferences`，但那个包依赖 Flutter 引擎，
/// 没法用 `dart run` 直接验。所以把「JSON 结构 + 脏数据处理 + 冷启动的活预算」
/// 这三块纯逻辑放在这里，`tool/verify_tab_store.dart` 直接跑它。
///
/// 刻意**不存** `tabState`（活 / 冻结）——那是运行时的内存预算（见 `tab_freeze.dart`），
/// 存下来会让冷启动绕过「最多 5 个活 WebView」这条线。
library;

import 'dart:convert';

import '../models/browser_window.dart';
import 'tab_freeze.dart';
import 'tab_groups.dart';

/// 一次恢复的结果。
class TabRestoreResult {
  const TabRestoreResult({
    required this.tabs,
    required this.activeId,
    required this.status,
    this.groups = const <TabGroup>[],
  });

  const TabRestoreResult.empty()
      : tabs = const <BrowserWindow>[],
        activeId = null,
        groups = const <TabGroup>[],
        status = TabRestoreStatus.empty;

  final List<BrowserWindow> tabs;
  final String? activeId;
  final List<TabGroup> groups;
  final TabRestoreStatus status;

  bool get restored => status == TabRestoreStatus.restored && tabs.isNotEmpty;
}

enum TabRestoreStatus {
  /// 盘上没有记录（首次启动，或用户关光了标签）。
  empty,

  /// 读回来了。
  restored,

  /// 有记录但解析失败：当作没有，不阻塞启动。
  failed,
}

class TabCodec {
  /// 存的是 `{"tabs": [...], "activeId": "w3"}`。
  ///
  /// 用对象而不是裸数组：活动标签也要记住，不然重开之后用户得自己找刚才那一页。
  static const String _kTabs = 'tabs';
  static const String _kActiveIndex = 'activeIndex';
  static const String _kGroups = 'groups';

  // ---- 纯函数部分：编解码，不碰 IO，方便 dart run 直接验 ----

  /// 把一个标签序列化。`tabState` 与 `id` 刻意不写：
  /// id 在恢复时重新编号，`tabState` 是运行时预算。
  static Map<String, Object?> encodeTab(BrowserWindow w) => <String, Object?>{
        'url': w.url,
        'title': w.title,
        'iconUrl': w.iconUrl,
        'scrollY': w.scrollY,
        'createdAt': w.createdAt.millisecondsSinceEpoch,
        // 首页标签没有地址也没有标题，只靠这个字段才认得出是一条合法记录
        if (w.isHome) 'home': true,
        if (w.hasGroup) 'group': w.groupId,
        if (w.isArchived) 'archivedAt': w.archivedAt,
        if (w.lastUsedAt > 0) 'lastUsedAt': w.lastUsedAt,
      };

  /// 反序列化一条。坏条目返回 null（缺地址又没有标题的，恢复出来也没意义）。
  static BrowserWindow? decodeTab(Object? raw, int index) {
    if (raw is! Map) return null;
    try {
      final m = Map<String, Object?>.from(raw);
      final url = (m['url'] as String?)?.trim();
      final title = (m['title'] as String?)?.trim();
      final hasUrl = url != null && url.isNotEmpty;
      final hasTitle = title != null && title.isNotEmpty;
      final isHome = m['home'] == true;
      // 首页标签（url 为空）也是合法状态，但总得有点东西能认出来：
      // 要么有标题，要么明确写了 home 标记
      if (!hasUrl && !hasTitle && !isHome) return null;
      if (hasUrl && !url.startsWith('http')) return null;
      // 盘上的数字可能是字符串（别的版本 / 手改过），转到哪算哪，别因此丢掉整条
      final rawScroll = m['scrollY'];
      final scroll = rawScroll is num
          ? rawScroll.toDouble()
          : double.tryParse('$rawScroll') ?? 0;
      return BrowserWindow(
        // 恢复时重新编号，避免和这一轮新建的 id 撞车
        id: 'r${index + 1}',
        createdAt: DateTime.fromMillisecondsSinceEpoch(
          (m['createdAt'] as num?)?.toInt() ??
              DateTime.now().millisecondsSinceEpoch,
        ),
        url: hasUrl ? url : null,
        title: hasTitle ? title : null,
        iconUrl: m['iconUrl'] as String?,
        scrollY: scroll.isFinite && scroll > 0 ? scroll : 0,
        groupId: (m['group'] as String?)?.trim().isEmpty ?? true
            ? null
            : (m['group'] as String?)?.trim(),
        archivedAt: (m['archivedAt'] as num?)?.toInt(),
        lastUsedAt: (m['lastUsedAt'] as num?)?.toInt() ?? 0,
        // 恢复时一律先标冻结，由调用方按预算把前几个标活
        tabState: TabState.frozen,
      );
    } catch (_) {
      return null;
    }
  }

  /// 把整个列表编码成一个 JSON 字符串。
  static String encodeList(
    List<BrowserWindow> tabs, {
    String? activeId,
    List<TabGroup> groups = const <TabGroup>[],
  }) {
    // 存下标而不是 id：恢复时 id 会重新编号，存 id 一定对不上
    final index = activeId == null
        ? -1
        : tabs.indexWhere((t) => t.id == activeId);
    return jsonEncode(<String, Object?>{
      _kTabs: tabs.map(encodeTab).toList(),
      _kActiveIndex: index,
      if (groups.isNotEmpty)
        _kGroups: groups.map((g) => g.toJson()).toList(),
    });
  }

  /// 解析一个 JSON 字符串。解析失败返回空结果并把状态标成 [TabRestoreStatus.failed]。
  static TabRestoreResult decodeList(String raw) {
    if (raw.trim().isEmpty) return const TabRestoreResult.empty();
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return const TabRestoreResult.empty();
      final list = decoded[_kTabs];
      if (list is! List) return const TabRestoreResult.empty();
      final tabs = <BrowserWindow>[];
      for (var i = 0; i < list.length && tabs.length < maxTabs; i++) {
        final tab = decodeTab(list[i], tabs.length);
        if (tab != null) tabs.add(tab);
      }
      if (tabs.isEmpty) return const TabRestoreResult.empty();
      // 存的是下标：恢复时 id 重新编号，按下标取才稳
      final rawIndex = decoded[_kActiveIndex];
      final index = rawIndex is num ? rawIndex.toInt() : -1;
      final activeId = index >= 0 && index < tabs.length
          ? tabs[index].id
          : tabs.first.id;
      final rawGroups = decoded[_kGroups];
      final groups = <TabGroup>[
        if (rawGroups is List)
          for (final g in rawGroups)
            if (TabGroup.fromJson(g) != null) TabGroup.fromJson(g)!,
      ];
      return TabRestoreResult(
        tabs: tabs,
        activeId: activeId,
        groups: groups,
        status: TabRestoreStatus.restored,
      );
    } catch (_) {
      return const TabRestoreResult(
        tabs: <BrowserWindow>[],
        activeId: null,
        groups: <TabGroup>[],
        status: TabRestoreStatus.failed,
      );
    }
  }

  /// 按「前 [maxLive] 个活、其余冻结」排一遍。
  ///
  /// 冷启动不预加载：活标签只是「有资格持有 WebView」，真正建 WebView 是在
  /// 用户点进去的时候（见 `browser_windows_page.dart`）。
  static List<BrowserWindow> applyLiveBudget(
    List<BrowserWindow> tabs, {
    String? activeId,
    int budget = maxLive,
  }) {
    // 当前标签优先占一个活位：它是用户重开应用后最可能点的那一个
    final live = <String>{};
    if (activeId != null && tabs.any((t) => t.id == activeId)) {
      live.add(activeId);
    }
    for (final t in tabs) {
      if (live.length >= budget) break;
      live.add(t.id);
    }
    return <BrowserWindow>[
      for (final t in tabs)
        t.copyWith(tabState: live.contains(t.id) ? TabState.live : TabState.frozen),
    ];
}

}
