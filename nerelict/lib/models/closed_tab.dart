/// 最近关闭的标签快照（0.7.9）。
///
/// 只存「恢复一张卡片 + 重新加载」需要的字段：地址、标题、图标、关闭时刻，
/// 以及关闭前是不是冻结态。**不存 WebView 的返回栈与滚动位置**——
/// 那两样在进程内才有意义，跨进程恢复也拿不回来（与 0.7.2 的取舍一致）。
///
/// 纯 Dart，不引 `package:flutter`，`tool/verify_closed_tabs.dart` 可 `dart run`。
library;

/// 一条被关闭的标签。
class ClosedTab {
  const ClosedTab({
    required this.url,
    required this.title,
    required this.closedAt,
    this.iconUrl,
    this.frozen = false,
  });

  /// 关闭时的地址。空白首页标签没有地址，这种不入栈（没有可恢复的内容）。
  final String url;

  final String title;

  /// 关闭时刻（毫秒）。栈按它排序，落盘也存它。
  final int closedAt;

  final String? iconUrl;

  /// 关闭前是否已冻结。恢复时照原样放回去，避免一恢复就并发建 WebView。
  final bool frozen;

  /// 展示标题：标题为空或是网址时回落域名。
  String get displayTitle {
    final t = title.trim();
    if (t.isEmpty || t.startsWith('http')) {
      return Uri.tryParse(url)?.host ?? url;
    }
    return t;
  }

  String get host => Uri.tryParse(url)?.host ?? '';

  Map<String, Object?> toJson() => <String, Object?>{
        'url': url,
        'title': title,
        'closedAt': closedAt,
        if (iconUrl != null) 'iconUrl': iconUrl,
        if (frozen) 'frozen': true,
      };

  /// 坏数据只跳过这一条，不让整个栈读不出来。
  static ClosedTab? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final url = raw['url'];
    final closedAt = raw['closedAt'];
    if (url is! String || url.isEmpty || closedAt is! int) return null;
    return ClosedTab(
      url: url,
      title: raw['title'] is String ? raw['title'] as String : '',
      closedAt: closedAt,
      iconUrl: raw['iconUrl'] is String && (raw['iconUrl'] as String).isNotEmpty
          ? raw['iconUrl'] as String
          : null,
      frozen: raw['frozen'] == true,
    );
  }
}

/// 最近关闭最多留几条。再长就成了「历史」，与浏览历史重复。
const int kClosedTabsMax = 5;

/// 往栈里推一条，返回新栈（最新的在前）。
///
/// 同一地址再次关闭时**替换**旧记录而不是并存：用户关心的是「刚才关掉的那个」，
/// 同址两条只会让人分不清该点哪个。
List<ClosedTab> pushClosedTab(
  List<ClosedTab> current,
  ClosedTab tab, {
  int limit = kClosedTabsMax,
}) {
  final next = <ClosedTab>[
    tab,
    ...current.where((e) => e.url != tab.url),
  ];
  if (next.length > limit) next.removeRange(limit, next.length);
  return next;
}

/// 栈的序列化（落盘用）。
List<Object?> encodeClosedTabs(List<ClosedTab> tabs) =>
    tabs.map((e) => e.toJson()).toList();

/// 反序列化：坏条目逐条跳过，整体不是 List 时返回空表。
List<ClosedTab> decodeClosedTabs(Object? raw, {int limit = kClosedTabsMax}) {
  if (raw is! List) return const <ClosedTab>[];
  final out = <ClosedTab>[];
  for (final item in raw) {
    final t = ClosedTab.fromJson(item);
    if (t != null) out.add(t);
    if (out.length >= limit) break;
  }
  return out;
}
