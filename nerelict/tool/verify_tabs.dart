// 运行：dart run tool/verify_tabs.dart
// 覆盖 0.7.1 的标签容量与冻结策略（纯 Dart，不依赖 Flutter 引擎与设备）：
// 20 个上限、5 个活的判定、冻结候选是最久未用者、播放中的标签被跳过、
// 唤醒后排到队尾、scrollY / frozen 的模型读写。
import 'dart:io';

import 'package:nerelict/models/browser_window.dart';
import 'package:nerelict/services/tab_freeze.dart';
import 'package:nerelict/state/window_registry.dart';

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

void main() {
  stdout.writeln('=== 1. 容量常量 ===');
  check(maxTabs == 20, '标签总数上限是 20');
  check(maxLive == 5, '同时持有 WebView 的上限是 5');
  check(WindowRegistry.maxWindows == maxTabs, '注册表的上限取自 tab_freeze');
  check(WindowRegistry.maxLiveTabs == maxLive, '活的标签上限取自 tab_freeze');
  check(canOpenTab(19) && !canOpenTab(20) && !canOpenTab(21),
      'canOpenTab 以 20 为界');
  check(tabLimitMessage().contains('20'), '上限文案带数字');
  check(kFrozenLabel == '已暂停', '冻结卡片标「已暂停」');

  stdout.writeln('=== 2. 不需要冻结时原样返回 ===');
  final few = planFreeze(
    liveIds: <String>['w1', 'w2', 'w3'],
    protectedIds: const <String>{},
  );
  check(few.toFreeze.isEmpty && few.allowed, '活的不超预算时不动任何人');
  final exact = planFreeze(
    liveIds: <String>['w1', 'w2', 'w3', 'w4'],
    protectedIds: const <String>{},
  );
  check(exact.toFreeze.isEmpty && exact.allowed, '新建后刚好 5 个也不冻');

  stdout.writeln('=== 3. 超预算时冻最久未用的 ===');
  final over = planFreeze(
    liveIds: <String>['w1', 'w2', 'w3', 'w4', 'w5'],
    protectedIds: const <String>{},
  );
  check(over.needsFreeze && over.allowed, '活的满 5 个时允许新建');
  check(over.toFreeze.length == 1 && over.toFreeze.first == 'w1',
      '只冻一个，且是最久未用的那端');

  stdout.writeln('=== 4. 跳过被保护的标签 ===');
  final protectedPlan = planFreeze(
    liveIds: <String>['w1', 'w2', 'w3', 'w4', 'w5'],
    protectedIds: const <String>{'w1'},
  );
  check(protectedPlan.toFreeze.length == 1 && protectedPlan.toFreeze.first == 'w2',
      '最久未用的那个在播放，就冻下一个');
  final allProtected = planFreeze(
    liveIds: <String>['w1', 'w2'],
    protectedIds: const <String>{'w1', 'w2'},
    budget: 2,
  );
  check(!allProtected.needsFreeze && !allProtected.allowed,
      '全都在用且已满：不允许再占一个活位');

  stdout.writeln('=== 5. 批量让位 ===');
  final many = planFreeze(
    liveIds: <String>['w1', 'w2', 'w3', 'w4', 'w5', 'w6', 'w7'],
    protectedIds: const <String>{},
  );
  check(many.toFreeze.length == 3,
      '活 7 个、要腾 1 个位置时冻 3 个（回到 5 个活）');
  check(!many.toFreeze.contains('w7'), '刚用的那个不会被冻');

  stdout.writeln('=== 6. 注册表：活的计数与 LRU 顺序 ===');
  final reg = WindowRegistry();
  for (var i = 0; i < 7; i++) {
    reg.open('https://t$i.example/');
  }
  check(reg.count == 7, '开了 7 个标签');
  check(reg.liveCount == 7, '未冻结时全是活的');
  reg.activate('w1'); // 用一下最早的，它应该排到队尾
  final lru = reg.liveIdsLeastRecentlyUsed;
  check(lru.last == 'w1', '刚激活的标签排到队尾');
  check(lru.first != 'w1', '最久未用的不是刚激活的那个');
  reg.markFrozen('w2');
  check(reg.liveCount == 6, '冻结一个后活的少一个');
  check(!reg.liveIdsLeastRecentlyUsed.contains('w2'), '冻结的不进活列表');
  check(reg.byId('w2')!.isFrozen, '冻结状态写进快照');
  check(reg.byId('w2')!.url != null, '冻结后地址仍在（快照不丢）');
  reg.markLive('w2');
  check(!reg.byId('w2')!.isFrozen && reg.liveCount == 7, '唤醒后回到活列表');

  stdout.writeln('=== 7. 20 个上限 ===');
  final twenty = WindowRegistry();
  for (var i = 0; i < 20; i++) {
    check(twenty.open('https://n$i.example/').ok, '第 ${i + 1} 个标签可创建');
  }
  check(twenty.isFull, '到 20 个后 isFull');
  final denied = twenty.open('https://n21.example/');
  check(!denied.ok, '第 21 个被拒绝');
  check((denied.message ?? '').contains('20'), '提示带上限数字');
  check(twenty.count == 20, '拒绝不新增标签');
  check(!twenty.openBlank().ok, '空白标签同样受 20 上限约束');

  stdout.writeln('=== 8. 模型：frozen / scrollY ===');
  final t = DateTime.fromMillisecondsSinceEpoch(1700000000000);
  final base = BrowserWindow(id: 'x', createdAt: t, url: 'https://a.example/p');
  check(!base.isFrozen && base.scrollY == 0, '默认是活的、滚动位置为 0');
  final frozen = base.copyWith(tabState: TabState.frozen, scrollY: 420.5);
  check(frozen.isFrozen && frozen.scrollY == 420.5, '可以标成冻结并记滚动位置');
  check(frozen.url == base.url && frozen.createdAt == base.createdAt,
      '冻结不改地址与创建时间');
  final round = BrowserWindow.fromJson(frozen.toJson());
  check(round.isFrozen && round.scrollY == 420.5, '冻结状态与滚动位置能往返');
  check(BrowserWindow.fromJson(<String, Object?>{'id': 'y'}).isFrozen == false,
      '缺字段时默认是活的');
  check(
      BrowserWindow.fromJson(<String, Object?>{'id': 'y', 'tabState': 99})
              .tabState ==
          TabState.live,
      '越界的枚举值回落到活');

  stdout.writeln('=== 9. 注册表：scrollY 与冻结并存 ===');
  final scrollReg = WindowRegistry();
  final op = scrollReg.open('https://s.example/');
  check(scrollReg.setScrollY(op.id!, 300), '记下滚动位置');
  check(scrollReg.byId(op.id!)!.scrollY == 300, '读回来是 300');
  check(!scrollReg.setScrollY(op.id!, 300), '值没变时不重复通知');
  check(!scrollReg.setScrollY(op.id!, -20) && scrollReg.byId(op.id!)!.scrollY == 300,
      '负数忽略');
  check(scrollReg.setScrollY(op.id!, double.nan) == false, 'NaN 忽略');
  scrollReg.markFrozen(op.id!);
  check(scrollReg.byId(op.id!)!.scrollY == 300, '冻结后滚动位置不丢');
  scrollReg.markLive(op.id!);
  check(scrollReg.byId(op.id!)!.scrollY == 300, '唤醒后滚动位置还在');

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
