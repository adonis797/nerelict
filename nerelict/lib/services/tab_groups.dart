/// 标签分组（0.7.3，纯 Dart）。
///
/// 组是「用户给标签起的抽屉」：有名字与颜色，可以折叠、可以整组关闭。
/// 与腾出内存的**冻结**（`tab_freeze.dart`，自动、按 LRU、用户不感知）不是一回事——
/// 分组只影响「标签页里怎么摆」，不碰 WebView 的生命周期。
///
/// 组靠 id 识别，不靠名字：同名组允许存在（顶多是用户自己的事），
/// 但 id 必须稳定，否则标签会挂到别的组上。
library;

/// 一个标签组。
class TabGroup {
  const TabGroup({
    required this.id,
    required this.name,
    required this.color,
  });

  final String id;
  final String name;

  /// 组色，存成 ARGB 整数（避免把 Flutter 的 `Color` 带进纯 Dart 层）。
  final int color;

  TabGroup copyWith({String? name, int? color}) => TabGroup(
        id: id,
        name: name ?? this.name,
        color: color ?? this.color,
      );

  Map<String, Object?> toJson() => <String, Object?>{
        'id': id,
        'name': name,
        'color': color,
      };

  static TabGroup? fromJson(Object? raw) {
    if (raw is! Map) return null;
    try {
      final m = Map<String, Object?>.from(raw);
      final id = (m['id'] as String?)?.trim();
      final name = (m['name'] as String?)?.trim();
      if (id == null || id.isEmpty) return null;
      return TabGroup(
        id: id,
        name: (name == null || name.isEmpty) ? '未命名分组' : name,
        color: (m['color'] as num?)?.toInt() ?? kTabGroupColors.first,
      );
    } catch (_) {
      return null;
    }
  }
}

/// 可选的组色。与主题的强调色盘同族，保证在深色与浅色下都能读。
const List<int> kTabGroupColors = <int>[
  0xFF4C8DFF, // 蓝
  0xFF7C5CFF, // 紫
  0xFF3DDC97, // 绿
  0xFFF5A524, // 橙
  0xFFEE5A9B, // 粉
  0xFF00B8D9, // 青
];

/// 一组卡片的分组（用于渲染）。
class TabGroupBucket {
  const TabGroupBucket({
    required this.groupId,
    required this.name,
    required this.color,
    required this.tabIds,
    this.collapsed = false,
  });

  /// 未分组用空串。
  final String groupId;
  final String name;
  final int color;
  final List<String> tabIds;
  final bool collapsed;

  bool get isUngrouped => groupId.isEmpty;
  bool get isCollapsed => collapsed && tabIds.isNotEmpty;
  int get count => tabIds.length;
}

/// 未分组的展示名。
const String kUngroupedLabel = '未分组';

/// 把标签按组归拢。
///
/// [tabGroupIds] 是「标签 id → 组 id」；没有映射或映射到不存在的组一律算未分组。
/// 结果顺序：先按 [groups] 的定义顺序（只保留真的有标签的组），最后是未分组。
List<TabGroupBucket> bucketize({
  required List<String> tabIds,
  required Map<String, String?> tabGroupIds,
  required List<TabGroup> groups,
  Set<String> collapsedGroupIds = const <String>{},
}) {
  final known = <String, TabGroup>{
    for (final g in groups) g.id: g,
  };
  final buckets = <TabGroupBucket>[];
  final ungrouped = <String>[];

  for (final g in groups) {
    final ids = tabIds
        .where((id) => tabGroupIds[id] == g.id)
        .toList(growable: false);
    if (ids.isEmpty) continue;
    buckets.add(TabGroupBucket(
      groupId: g.id,
      name: g.name,
      color: g.color,
      tabIds: ids,
      collapsed: collapsedGroupIds.contains(g.id),
    ));
  }
  for (final id in tabIds) {
    final gid = tabGroupIds[id];
    if (gid == null || gid.isEmpty || !known.containsKey(gid)) {
      ungrouped.add(id);
    }
  }
  if (ungrouped.isNotEmpty) {
    buckets.add(TabGroupBucket(
      groupId: '',
      name: kUngroupedLabel,
      color: 0xFF8A94A6,
      tabIds: ungrouped,
    ));
  }
  return buckets;
}

/// 标签当前显示在哪一组的名下（用于卡片上的组标）。
String? groupNameOf(
  String tabId,
  Map<String, String?> tabGroupIds,
  List<TabGroup> groups,
) {
  final gid = tabGroupIds[tabId];
  if (gid == null || gid.isEmpty) return null;
  for (final g in groups) {
    if (g.id == gid) return g.name;
  }
  return null;
}

/// 新建组时挑一个没被占用的 id。
String nextGroupId(Set<String> existing) {
  var n = existing.length + 1;
  while (existing.contains('g$n')) {
    n++;
  }
  return 'g$n';
}
