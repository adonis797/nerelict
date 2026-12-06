// 运行：dart run tool/verify_closed_tabs.dart
// 覆盖 0.7.9 的「最近关闭」（纯 Dart 部分）：入栈顺序、上限、去重、序列化往返、
// 坏数据回落。落盘（shared_preferences）由真机验，不进这里——
// 那个包会把 Flutter 引擎拉进来，`dart run` 跑不了。
import 'dart:convert';
import 'dart:io';

import 'package:nerelict/models/closed_tab.dart';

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

ClosedTab tab(String url, {String title = '', int at = 0, bool frozen = false}) =>
    ClosedTab(url: url, title: title, closedAt: at, frozen: frozen);

void main() {
  stdout.writeln('=== 1. 入栈顺序 ===');
  var stack = <ClosedTab>[];
  stack = pushClosedTab(stack, tab('https://a.example/', title: 'A', at: 1));
  check(stack.length == 1 && stack.first.url == 'https://a.example/', '推入第一条');
  stack = pushClosedTab(stack, tab('https://b.example/', title: 'B', at: 2));
  check(stack.length == 2, '推入第二条');
  check(stack.first.url == 'https://b.example/', '最新的在栈顶（前）');

  stdout.writeln('=== 2. 同址去重 ===');
  stack = pushClosedTab(stack, tab('https://a.example/', title: 'A2', at: 3));
  check(stack.length == 2, '同址再关不新增一条');
  check(stack.first.url == 'https://a.example/', '同址记录被移到栈顶');
  check(stack.first.title == 'A2', '标题更新为新的');

  stdout.writeln('=== 3. 上限 ===');
  var big = <ClosedTab>[];
  for (var i = 0; i < 8; i++) {
    big = pushClosedTab(big, tab('https://s$i.example/', at: i));
  }
  check(big.length == kClosedTabsMax, '最多 $kClosedTabsMax 条');
  check(big.first.url == 'https://s7.example/', '最新那条还在');
  check(!big.any((e) => e.url == 'https://s0.example/'), '最旧的被丢掉');

  stdout.writeln('=== 4. 序列化往返 ===');
  final frozenTab = ClosedTab(
    url: 'https://f.example/p',
    title: '冻结过的',
    closedAt: 1700000000000,
    iconUrl: 'https://f.example/i.png',
    frozen: true,
  );
  final json = frozenTab.toJson();
  final back = ClosedTab.fromJson(json);
  check(back != null, '能读回来');
  check(back!.url == frozenTab.url, 'url 不丢');
  check(back.title == frozenTab.title, 'title 不丢');
  check(back.closedAt == frozenTab.closedAt, 'closedAt 不丢');
  check(back.iconUrl == frozenTab.iconUrl, 'iconUrl 不丢');
  check(back.frozen, '冻结态不丢');

  final plain = tab('https://p.example/', title: '普通');
  check(ClosedTab.fromJson(plain.toJson())!.frozen == false, '默认非冻结');

  stdout.writeln('=== 5. 整栈编解码 ===');
  final encoded = encodeClosedTabs(<ClosedTab>[frozenTab, plain]);
  check(encoded.length == 2, '编码出两条');
  final round = decodeClosedTabs(jsonDecode(jsonEncode(encoded)));
  check(round.length == 2, '解码回两条');
  check(round.first.url == frozenTab.url, '顺序保持');
  check(decodeClosedTabs(null).isEmpty, 'null 回空表');
  check(decodeClosedTabs('不是列表').isEmpty, '非列表回空表');
  check(decodeClosedTabs(<Object?>[]).isEmpty, '空列表回空表');

  stdout.writeln('=== 6. 坏数据逐条跳过 ===');
  final mixed = decodeClosedTabs(jsonDecode(jsonEncode(<Object?>[
    <String, Object?>{'url': 'https://ok1.example/', 'closedAt': 1},
    <String, Object?>{'url': 'https://bad.example/'}, // 缺 closedAt
    <String, Object?>{'closedAt': 5}, // 缺 url
    <String, Object?>{'url': '', 'closedAt': 3}, // 空 url
    '整条不是对象',
    <String, Object?>{'url': 'https://ok2.example/', 'closedAt': 6},
  ])));
  check(mixed.length == 2, '只留下两条合法的');
  check(mixed.first.url == 'https://ok1.example/', '合法条目顺序保持');

  stdout.writeln('=== 7. 解码也受上限约束 ===');
  final manyRaw = jsonDecode(jsonEncode(<Object?>[
    for (var i = 0; i < 20; i++) <String, Object?>{'url': 'https://m$i.example/', 'closedAt': i},
  ]));
  check(decodeClosedTabs(manyRaw).length == kClosedTabsMax, '超过上限时截断');

  stdout.writeln('=== 8. 展示字段 ===');
  check(frozenTab.displayTitle == '冻结过的', '有标题时用标题');
  check(tab('https://h.example/').displayTitle == 'h.example', '空标题回落域名');
  check(tab('https://h.example/', title: 'https://x.example/').displayTitle == 'h.example',
      '标题是网址时回落域名');
  check(frozenTab.host == 'f.example', 'host 可用');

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
