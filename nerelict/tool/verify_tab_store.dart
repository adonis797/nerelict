// 运行：dart run tool/verify_tab_store.dart
// 覆盖 0.7.2 的标签落盘（纯 Dart，不依赖 Flutter 引擎与设备）：
// 编解码往返、脏数据、上限截断、空列表不落盘、冻结态不写进 JSON、
// 冷启动「前 5 个活」的预算。
import 'dart:convert';
import 'dart:io';

import 'package:nerelict/models/browser_window.dart';
import 'package:nerelict/services/tab_freeze.dart';
import 'package:nerelict/services/tab_codec.dart';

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

BrowserWindow tab(
  String id, {
  String? url,
  String? title,
  double scrollY = 0,
  TabState state = TabState.live,
  String? iconUrl,
}) =>
    BrowserWindow(
      id: id,
      createdAt: DateTime.fromMillisecondsSinceEpoch(1700000000000),
      url: url,
      title: title,
      scrollY: scrollY,
      tabState: state,
      iconUrl: iconUrl,
    );

void main() {
  stdout.writeln('=== 1. 单条编解码 ===');
  final a = tab('w1',
      url: 'https://a.example/p', title: '标题', scrollY: 240, iconUrl: 'https://a.example/i.png');
  final encoded = TabCodec.encodeTab(a);
  check(encoded['url'] == 'https://a.example/p', '地址写进 JSON');
  check(encoded['title'] == '标题', '标题写进 JSON');
  check(encoded['scrollY'] == 240.0, '滚动位置写进 JSON');
  check(encoded['iconUrl'] == 'https://a.example/i.png', '图标写进 JSON');
  check(!encoded.containsKey('tabState'), '冻结态不进 JSON（那是运行时预算）');
  check(!encoded.containsKey('id'), 'id 不进 JSON（恢复时重新编号）');

  final back = TabCodec.decodeTab(encoded, 0);
  check(back != null, '能解回来');
  check(back!.url == a.url && back.title == a.title && back.iconUrl == a.iconUrl,
      '地址 / 标题 / 图标往返一致');
  check(back.scrollY == 240, '滚动位置往返一致');
  check(back.createdAt.millisecondsSinceEpoch == 1700000000000,
      '创建时间往返一致');
  check(back.id != 'w1' && back.id.startsWith('r'), '恢复时重新编号');
  check(back.isFrozen, '解码后一律先标冻结（由预算决定谁活）');

  stdout.writeln('=== 2. 脏数据 ===');
  check(TabCodec.decodeTab(null, 0) == null, 'null 跳过');
  check(TabCodec.decodeTab('字符串', 0) == null, '非 Map 跳过');
  check(TabCodec.decodeTab(<String, Object?>{}, 0) == null, '空对象跳过');
  check(TabCodec.decodeTab(<String, Object?>{'title': ''}, 0) == null,
      '既没地址又没标题的跳过');
  check(TabCodec.decodeTab(<String, Object?>{'url': 'javascript:alert(1)'}, 0) ==
      null,
      '非 http(s) 地址跳过');
  final homeOnly = TabCodec.decodeTab(<String, Object?>{'title': '新标签页'}, 0);
  check(homeOnly != null && homeOnly.isHome, '只有标题的首页标签保留');
  final homeFlag = TabCodec.decodeTab(<String, Object?>{'home': true}, 0);
  check(homeFlag != null && homeFlag.isHome, '带 home 标记的首页标签保留');
  check(TabCodec.encodeTab(tab('w9')).containsKey('home'),
      '首页标签编码时写上 home 标记');
  final negativeScroll =
      TabCodec.decodeTab(<String, Object?>{'url': 'https://a/x', 'scrollY': -5}, 0);
  check(negativeScroll!.scrollY == 0, '负数滚动位置归零');
  final nanScroll = TabCodec.decodeTab(
      <String, Object?>{'url': 'https://a/x', 'scrollY': 'NaN'}, 0);
  check(nanScroll!.scrollY == 0, '非数字滚动位置归零');

  stdout.writeln('=== 3. 整表编解码 ===');
  final tabs = <BrowserWindow>[
    tab('w1', url: 'https://a.example/1', title: '一'),
    tab('w2', url: 'https://b.example/2', title: '二'),
    tab('w3'),
  ];
  final raw = TabCodec.encodeList(tabs, activeId: 'w2');
  final decoded = TabCodec.decodeList(raw);
  check(decoded.status == TabRestoreStatus.restored, '状态是已恢复');
  check(decoded.tabs.length == 3, '3 条都回来了');
  check(decoded.tabs[0].title == '一' && decoded.tabs[1].title == '二',
      '顺序不变');
  check(decoded.tabs[2].isHome, '首页标签也回来了');
  check(decoded.activeId == decoded.tabs[1].id,
      '活动标签跟着恢复（存的是恢复后的 id，指向同一个位置）');

  stdout.writeln('=== 4. 上限截断 ===');
  final many = <BrowserWindow>[
    for (var i = 0; i < 30; i++) tab('w$i', url: 'https://x.example/$i'),
  ];
  final truncated = TabCodec.decodeList(TabCodec.encodeList(many));
  check(truncated.tabs.length == maxTabs, '超过 $maxTabs 条时截断到上限');
  check(truncated.tabs.first.url == 'https://x.example/0', '保留前面那些');

  stdout.writeln('=== 5. 空与坏输入 ===');
  check(TabCodec.decodeList('').status == TabRestoreStatus.empty, '空串当作没有记录');
  check(TabCodec.decodeList('[]').status == TabRestoreStatus.empty,
      '裸数组当作没有记录（格式不对）');
  check(TabCodec.decodeList('{"tabs":[]}').status == TabRestoreStatus.empty,
      '空列表当作没有记录');
  check(TabCodec.decodeList('{坏掉的').status == TabRestoreStatus.failed,
      '解析失败标成 failed，不抛异常');
  check(TabCodec.decodeList('{"tabs":[1,2,3]}').status == TabRestoreStatus.empty,
      '全是坏条目时当作没有记录');
  final mixed = TabCodec.decodeList(jsonEncode(<String, Object?>{
    'tabs': <Object?>[
      <String, Object?>{'url': 'https://ok.example/'},
      '坏',
      <String, Object?>{},
    ],
  }));
  check(mixed.tabs.length == 1, '坏条目跳过、好条目留下');
  check(mixed.activeId == mixed.tabs.first.id,
      '活动标签不在列表里时回落到第一个');

  stdout.writeln('=== 6. 冷启动的活预算 ===');
  final twenty = <BrowserWindow>[
    for (var i = 0; i < 20; i++) tab('w$i', url: 'https://y.example/$i'),
  ];
  final budget = TabCodec.applyLiveBudget(twenty, activeId: 'w7');
  final live = budget.where((t) => !t.isFrozen).toList();
  check(live.length == maxLive, '只留 $maxLive 个活的');
  check(live.any((t) => t.id == 'w7'), '当前标签一定在活的里面');
  check(budget.first.id == 'w0' && budget.last.id == 'w19',
      '预算不放乱原顺序（活动标签不挪位置）');
  check(budget.length == 20, '标签总数不变（不是只留 5 个）');
  check(budget.where((t) => t.isFrozen).length == 15, '其余 15 个冻结');
  final noActive = TabCodec.applyLiveBudget(twenty);
  check(noActive.where((t) => !t.isFrozen).length == maxLive,
      '没有活动标签时也按预算取前几个');
  final fewTabs = TabCodec.applyLiveBudget(twenty.take(2).toList());
  check(fewTabs.every((t) => !t.isFrozen), '不足预算时全部是活的');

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
