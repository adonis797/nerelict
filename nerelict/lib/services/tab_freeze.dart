/// 标签容量与冻结策略（纯 Dart，不碰 WebView）。
///
/// 0.7.1 把“标签数”与“活 WebView 数”解耦：
/// - 标签可以开到 [maxTabs] 个，每个只占一份快照（url / title / icon / scrollY / 缩略图）；
/// - 真正持有 WebView 的最多 [maxLive] 个，超出的按**最久未用**冻结。
///
/// 冻结与关闭标签走同一条卸载路径（换 `NavigationDelegate` 再载 `about:blank`），
/// 区别只在“标签还在不在”。所以策略层只回答两个问题：现在该冻谁、还能不能新建。
///
/// 放在这里而不是 UI 里的原因：凑不出 20 个真 WebView 也能用 `dart run` 验。
library;

/// 标签总数上限。超过就拒绝新建，不静默失败。
const int maxTabs = 20;

/// 同时持有 WebView 的上限。每个都是真实的 Android WebView 实例，
/// 无节制常驻会直接推高内存，低端机还会被系统回收后台实例。
const int maxLive = 5;

/// 冷启动时保活几个：活动标签 + 最近用过的两个（0.8.7）。
///
/// 只保当前那一个时（0.7.2），重启后切任何标签都要重载；保 3 个是多数人
/// 一次会话的常用标签数。**恢复时就用这个预算**，别先按 [maxLive] 标活再裁——
/// 中间只要建一次树，就会多建几个 WebView 并开始加载，随即被销毁。
const int kColdStartLive = 3;

/// 一次冻结判定的结果。
class FreezePlan {
  const FreezePlan({required this.toFreeze, required this.allowed});

  /// 该被冻结的标签 id；不需要冻结时为空。
  final List<String> toFreeze;

  /// 是否允许这次操作（新建 / 唤醒）。上限已满且没有可冻结的标签时为 false。
  final bool allowed;

  bool get needsFreeze => toFreeze.isNotEmpty;
}

/// 挑出该冻结的标签。
///
/// [liveIds] 是当前持有 WebView 的标签，按**最久未用在前**排好（见
/// `WindowRegistry.leastRecentlyUsed`）。[protectedIds] 是不许冻的标签
/// （正在播放、正在加载、当前活动标签）。
///
/// [incoming] 是这次要让“活”的数量增加几个（新建 1 个、唤醒 1 个）。
/// 返回值里的 `toFreeze` 保证让“活”的数量不超过 [maxLive]。
FreezePlan planFreeze({
  required List<String> liveIds,
  required Set<String> protectedIds,
  int incoming = 1,
  int budget = maxLive,
}) {
  final allowedLive = budget - incoming;
  if (liveIds.length <= allowedLive) {
    return const FreezePlan(toFreeze: <String>[], allowed: true);
  }
  final victims = <String>[];
  var live = liveIds.length;
  for (final id in liveIds) {
    if (live <= allowedLive) break;
    if (protectedIds.contains(id)) continue;
    victims.add(id);
    live--;
  }
  // 能冻的都冻了还是超：说明活着的全是被保护的，这次操作得让位
  return FreezePlan(toFreeze: victims, allowed: live <= allowedLive);
}

/// 还能不能新建标签。[count] 是标签总数（含冻结的）。
bool canOpenTab(int count, {int limit = maxTabs}) => count < limit;

/// 新建被拒绝时给用户看的话。
String tabLimitMessage({int limit = maxTabs}) => '最多 $limit 个标签，请先关闭一个';

/// 冻结一张卡片时用的说明文案。
const String kFrozenLabel = '已暂停';

/// 唤醒冻结标签时给的一句提示：reload 是必然的，先说清楚。
const String kFrozenWakeHint = '正在恢复标签…';
