/// 地址栏联想（0.7.9，纯 Dart）。
///
/// 输入时给候选，来源只有**本地**两份数据：网页收藏与浏览历史。
/// 不做网络搜索建议——多一次往返、多一份隐私面，收益不抵（见规格「明确不做」）。
///
/// 排序规则只有两条，刻意保持简单：
/// 1. 收藏在前、历史在后（收藏是「想再去」最强的信号）；
/// 2. 各自按时间倒序（收藏用 `addedAt`，历史用 `visitedAt`）。
///
/// 匹配是 URL 与标题的**不区分大小写包含**；同一个地址只出一条，且留下的是收藏那条
/// ——收藏带用户自己核过的标题与图标。
library;

/// 一条联想候选。
class UrlSuggestion {
  const UrlSuggestion({
    required this.url,
    required this.title,
    required this.host,
    this.iconUrl,
    this.fromFavorite = false,
  });

  final String url;

  /// 展示标题：标题为空时已回落成域名（构造时就算好，UI 不用再判）。
  final String title;

  /// 域名，候选行右侧的辅助信息。
  final String host;

  /// 收藏时抓到的站点图标；历史没有这个字段。
  final String? iconUrl;

  /// 来自收藏（用于排序与图标）。
  final bool fromFavorite;

  @override
  String toString() =>
      'UrlSuggestion($title, $url, fav=$fromFavorite)';
}

/// 联想条数上限。再多就不是「提示」而是「列表」了。
const int kSuggestionMax = 8;

/// 参与联想的一条已有记录（历史与收藏各转成这个形状）。
class SuggestionSource {
  const SuggestionSource({
    required this.url,
    required this.title,
    this.iconUrl,
    this.at = 0,
    this.fromFavorite = false,
  });

  final String url;
  final String title;
  final String? iconUrl;

  /// 时间戳（毫秒）。越大越新。
  final int at;

  final bool fromFavorite;
}

/// 去重用的归一化键。
///
/// 只比较 `url == url` 是不够的：同一个站点会以 `https://x.com` /
/// `https://x.com/` 两种形态同时出现在收藏与历史里（收藏存的是浏览器给的
/// 原始地址，历史存的是 onPageFinished 的地址），结果下拉里出现两条一模一样的
/// 站点。这里把 scheme 与 host 小写、去掉结尾多余的 `/`、丢掉 fragment，
/// 只用来判重，**不改展示与打开用的原始地址**。
String suggestionKey(String url) {
  final uri = Uri.tryParse(url.trim());
  if (uri == null) return url.trim();
  final scheme = uri.scheme.toLowerCase();
  final host = uri.host.toLowerCase();
  var path = uri.path;
  while (path.endsWith('/') && path.length > 1) {
    path = path.substring(0, path.length - 1);
  }
  if (path == '/') path = '';
  final query = uri.hasQuery ? '?${uri.query}' : '';
  return '$scheme://$host$path$query';
}

/// 标题的展示形态。
///
/// 只有**空标题**才回落成域名。以前连「标题本身是个网址」也回落，
/// 结果搜索结果页（标题被搜索引擎写成 `https://m.baidu.com - 搜索` 这类）
/// 和站点首页在下拉里长得一模一样，看起来像重复条目，其实是两条不同的页面。
/// 真机截图暴露过这个问题：两条 `cn.bing.com` 其实是首页与搜索结果页。
String suggestionLabel(String url, String title) {
  final t = title.trim();
  if (t.isEmpty) return Uri.tryParse(url)?.host ?? url;
  return t;
}

/// 生成候选。
///
/// [query] 会先 trim；空查询直接返回空列表（空输入列出全部等于把首页内容重复一遍）。
List<UrlSuggestion> buildSuggestions({
  required String query,
  required List<SuggestionSource> favorites,
  required List<SuggestionSource> history,
  int limit = kSuggestionMax,
}) {
  final q = query.trim().toLowerCase();
  if (q.isEmpty) return const <UrlSuggestion>[];

  bool hits(SuggestionSource s) =>
      s.url.toLowerCase().contains(q) ||
      s.title.toLowerCase().contains(q) ||
      suggestionLabel(s.url, s.title).toLowerCase().contains(q);

  final favs = favorites.where(hits).toList()
    ..sort((a, b) => b.at.compareTo(a.at));
  final hist = history.where(hits).toList()
    ..sort((a, b) => b.at.compareTo(a.at));

  final out = <UrlSuggestion>[];
  final seen = <String>{};

  // 收藏优先：同一个地址在历史里也命中时，留下收藏这条（带标题与图标）
  for (final s in favs) {
    if (out.length >= limit) break;
    if (!seen.add(suggestionKey(s.url))) continue;
    out.add(UrlSuggestion(
      url: s.url,
      title: suggestionLabel(s.url, s.title),
      host: Uri.tryParse(s.url)?.host ?? '',
      iconUrl: s.iconUrl,
      fromFavorite: true,
    ));
  }
  for (final s in hist) {
    if (out.length >= limit) break;
    if (!seen.add(suggestionKey(s.url))) continue;
    out.add(UrlSuggestion(
      url: s.url,
      title: suggestionLabel(s.url, s.title),
      host: Uri.tryParse(s.url)?.host ?? '',
      iconUrl: s.iconUrl,
    ));
  }
  return out;
}
