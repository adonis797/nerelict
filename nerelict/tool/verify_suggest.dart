// 运行：dart run tool/verify_suggest.dart
// 覆盖 0.7.9 的地址栏联想（纯 Dart）：匹配、去重、排序、截断、空查询。
import 'dart:io';

import 'package:nerelict/services/url_suggest.dart';

int passed = 0;
final List<String> failures = <String>[];

void check(bool ok, String label) {
  if (ok) {
    passed++;
    stdout.writeln('  ✓ $label');
  } else {
    failures.add(label);
    stdout.writeln('  ✗ $label');
  }
}

SuggestionSource src(
  String url,
  String title, {
  String? icon,
  int at = 0,
  bool fav = false,
}) =>
    SuggestionSource(url: url, title: title, iconUrl: icon, at: at, fromFavorite: fav);

List<String> urls(List<UrlSuggestion> list) => list.map((e) => e.url).toList();

void main() {
  stdout.writeln('=== 1. 基础匹配 ===');
  final favs = <SuggestionSource>[
    src('https://cn.bing.com/', '必应搜索', icon: 'https://cn.bing.com/i.ico', at: 100, fav: true),
    src('https://m.baidu.com/', '百度一下', at: 200, fav: true),
  ];
  final hist = <SuggestionSource>[
    src('https://cn.bing.com/search?q=flutter', 'flutter 搜索结果', at: 300),
    src('https://github.com/', 'GitHub', at: 150),
    src('https://flutter.dev/', 'Flutter 官网', at: 250),
  ];

  var r = buildSuggestions(query: 'flutter', favorites: favs, history: hist);
  check(r.length == 2, '按标题匹配命中 2 条（历史 2 条）');
  check(urls(r).contains('https://flutter.dev/'), '标题命中的 Flutter 官网在内');
  check(urls(r).contains('https://cn.bing.com/search?q=flutter'), 'URL 命中的也在内');

  r = buildSuggestions(query: 'BING', favorites: favs, history: hist);
  check(r.any((e) => e.url.contains('bing')), '大小写不敏感（BING 能匹配 bing）');

  r = buildSuggestions(query: '百度', favorites: favs, history: hist);
  check(r.length == 1 && r.first.url == 'https://m.baidu.com/', '中文标题能匹配');

  stdout.writeln('=== 2. 空查询与无匹配 ===');
  check(buildSuggestions(query: '', favorites: favs, history: hist).isEmpty,
      '空查询返回空列表');
  check(buildSuggestions(query: '   ', favorites: favs, history: hist).isEmpty,
      '只有空格也当空查询');
  check(buildSuggestions(query: 'zzz没有这个', favorites: favs, history: hist).isEmpty,
      '无匹配返回空（不显示空下拉）');

  stdout.writeln('=== 3. 收藏优先 + 去重 ===');
  // 同一个地址既在收藏又在历史：只出一条，且是收藏那条（带图标与用户核过的标题）
  r = buildSuggestions(query: 'bing', favorites: favs, history: hist);
  final bingItems = r.where((e) => e.url == 'https://cn.bing.com/').toList();
  check(bingItems.length == 1, '同地址只出一条');
  check(bingItems.first.fromFavorite, '留下的是收藏那条');
  check(bingItems.first.title == '必应搜索', '用收藏的标题，不用历史的');
  check(bingItems.first.iconUrl != null, '收藏那条带图标');

  r = buildSuggestions(query: 'flutter', favorites: favs, history: hist);
  check(r.first.fromFavorite == false, '只有历史命中时都来自历史');
  // 历史内部按 at 降序：搜索结果 at=300 比 Flutter 官网 at=250 更新，应排在前面
  check(urls(r).indexOf('https://cn.bing.com/search?q=flutter') <
          urls(r).indexOf('https://flutter.dev/'),
      '历史内部按时间倒序（新的在前）');

  stdout.writeln('=== 4. 排序：收藏永远在前 ===');
  final favLow = <SuggestionSource>[
    src('https://a.example/', 'test a', at: 1, fav: true),
  ];
  final histHigh = <SuggestionSource>[
    src('https://b.example/', 'test b', at: 9999),
  ];
  r = buildSuggestions(query: 'test', favorites: favLow, history: histHigh);
  check(r.length == 2, '两条都在');
  check(r.first.url == 'https://a.example/', '收藏排前面（即使时间更早）');
  check(r.last.url == 'https://b.example/', '历史排后面');

  stdout.writeln('=== 5. 截断 ===');
  final many = <SuggestionSource>[
    for (var i = 0; i < 20; i++) src('https://s$i.example/', 'site $i', at: i),
  ];
  r = buildSuggestions(query: 'site', favorites: const <SuggestionSource>[], history: many);
  check(r.length == kSuggestionMax, '最多 $kSuggestionMax 条');
  check(r.first.url == 'https://s19.example/', '截断时保留最新的（at 最大）');

  stdout.writeln('=== 6. 标题回落 ===');
  check(suggestionLabel('https://x.example/', '') == 'x.example', '空标题回落域名');
  // 真机复现过：搜索结果页的标题被搜索引擎写成网址，若回落成域名，
  // 就和站点首页长得一样，看着像重复条目
  check(suggestionLabel('https://x.example/search?q=a', 'https://y.example - 搜索') ==
          'https://y.example - 搜索',
      '标题以 http 开头但后面还有内容时保留标题（搜索页曾是 host）');
  check(suggestionLabel('https://x.example/', '正常标题') == '正常标题', '正常标题保留');
  r = buildSuggestions(
    query: 'x.example',
    favorites: const <SuggestionSource>[],
    history: <SuggestionSource>[src('https://x.example/', '')],
  );
  check(r.isNotEmpty && r.first.title == 'x.example', '候选的 title 已回落成域名');
  check(r.first.host == 'x.example', 'host 字段可用');

  stdout.writeln('=== 7. 归一化去重（尾斜杠 / scheme / 大小写 / fragment）===');
  check(suggestionKey('https://x.com') == suggestionKey('https://x.com/'),
      '尾斜杠不影响判重');
  check(suggestionKey('https://X.COM/') == suggestionKey('https://x.com/'),
      'host 大小写不影响判重');
  check(suggestionKey('https://x.com/#top') == suggestionKey('https://x.com/'),
      'fragment 不参与判重');
  check(suggestionKey('https://x.com/a') != suggestionKey('https://x.com/b'),
      '不同路径仍是两条');
  check(suggestionKey('https://x.com/p?q=1') == suggestionKey('https://x.com/p/?q=1'),
      '查询串参与判重，路径尾斜杠不影响');

  // 真机复现过：同一个站点以两种形态同时出现在收藏与历史里
  final realDup = buildSuggestions(
    query: 'bing',
    favorites: <SuggestionSource>[
      src('https://cn.bing.com/', '搜索 - Microsoft 必应', fav: true, at: 2),
    ],
    history: <SuggestionSource>[
      src('https://cn.bing.com', 'cn.bing.com', at: 1),
    ],
  );
  check(realDup.length == 1, '同站点的两种形态只出一条（真机曾出现两条）');
  check(realDup.first.fromFavorite, '留下的仍是收藏那条');

  stdout.writeln('=== 8. 边界 ===');
  check(buildSuggestions(query: 'a', favorites: const [], history: const []).isEmpty,
      '两边都空时返回空');
  r = buildSuggestions(
    query: 'dup',
    favorites: <SuggestionSource>[src('https://d.example/', 'dup1', fav: true)],
    history: <SuggestionSource>[src('https://d.example/', 'dup2')],
  );
  check(r.length == 1, '空历史/收藏不炸，重复仍只一条');

  stdout.writeln('');
  if (failures.isEmpty) {
    stdout.writeln('全部通过：$passed 项断言');
  } else {
    stdout.writeln('通过 $passed 项，失败 ${failures.length} 项：');
    for (final f in failures) {
      stdout.writeln('  - $f');
    }
    exitCode = 1;
  }
}
