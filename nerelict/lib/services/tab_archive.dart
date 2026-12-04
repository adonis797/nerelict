/// 闲置标签归档（0.7.3，纯 Dart）。
///
/// 与冻结的区别要说清楚，否则很容易做重：
/// - **冻结**（`tab_freeze.dart`）：腾内存。自动、按 LRU、用户不感知，唤醒是即时的。
/// - **归档**：腾视线。定期把「很久没动」的标签从主网格收进底部一行，
///   用户看得见「有 N 个收起来了」，也可能自己手动归档 / 恢复。
///
/// 归档的标签**不占 `maxTabs` 名额**——那正是归档的意义。它同时是冻结的
/// （不占活的 WebView 预算），但这两件事互不依赖。
library;

/// 闲置多久算「该收起来了」。7 天：短了会把「明天还要看」的收走，
/// 长了等于没有。
const Duration kArchiveIdleFor = Duration(days: 7);

/// 归档判定需要的一个标签信息（只取判定用得上的字段，便于纯函数测试）。
class ArchiveCandidate {
  const ArchiveCandidate({
    required this.id,
    required this.lastUsedAt,
    this.isActive = false,
    this.archived = false,
    this.isHome = false,
    this.hasGroup = false,
  });

  final String id;

  /// 最后一次被用到的时刻（0 表示没记录）。
  final int lastUsedAt;

  /// 当前正在看的那个：永远不归档。
  final bool isActive;

  /// 已经在归档区了：不重复处理。
  final bool archived;

  /// 空白首页标签：收起来没有价值，反而让用户找不到「新标签」入口。
  final bool isHome;

  /// 属于某个组的：组是用户主动整理的，不该被自动收走。
  final bool hasGroup;
}

/// 该归档哪些标签。
///
/// [now] 用来算「闲置多久」；[idleFor] 默认 [kArchiveIdleFor]。
/// 返回的 id 顺序与输入一致（稳定，便于断言与调试）。
List<String> pickArchivable(
  List<ArchiveCandidate> tabs, {
  required DateTime now,
  Duration idleFor = kArchiveIdleFor,
  bool autoEnabled = true,
}) {
  if (!autoEnabled) return const <String>[];
  final cutoff = now.millisecondsSinceEpoch - idleFor.inMilliseconds;
  final result = <String>[];
  for (final t in tabs) {
    if (t.archived || t.isActive || t.isHome || t.hasGroup) continue;
    // 没记录过使用时间的当作「刚用过」，不归档——宁可少收，不要误收
    if (t.lastUsedAt <= 0 || t.lastUsedAt > cutoff) continue;
    result.add(t.id);
  }
  return result;
}

/// 归档数量上限：再多就只是把主网格挪到下面，没有意义。
const int kArchiveMax = 50;

/// 归档超限时该丢掉哪些（最久没用的先丢）。
List<String> trimArchive(
  List<String> archivedIds, {
  required Map<String, int> lastUsedAt,
  int limit = kArchiveMax,
}) {
  if (archivedIds.length <= limit) return const <String>[];
  final sorted = <String>[...archivedIds]
    ..sort((a, b) => (lastUsedAt[a] ?? 0).compareTo(lastUsedAt[b] ?? 0));
  return sorted.take(archivedIds.length - limit).toList(growable: false);
}

/// 归档区的标题文案：数量进标题，展开与否由 UI 决定。
String archiveSummary(int count) =>
    count <= 0 ? '没有归档的标签' : '已归档 $count 个';
