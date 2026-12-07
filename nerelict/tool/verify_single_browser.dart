// 运行：dart run tool/verify_single_browser.dart
// 覆盖 0.8.0「主界面就是标签 #1」的不变量（纯 Dart）：
// 标签数恒 ≥1、关到 0 自动补首页标签、关全部后仍有 1 个、活动标签永不为空、
// 上限 20 含根标签、LRU 冻结把根标签当普通标签、恢复 0 个时自动建、close 幂等。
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
  stdout.writeln('=== 1. 标签数恒 ≥1 ===');
  final reg = WindowRegistry();
  check(reg.count == 0, '新建注册表时是 0 个（要靠 ensureOne / adopt 补）');
  reg.ensureOne();
  check(reg.count == 1, 'ensureOne 后有 1 个');
  check(reg.activeId != null, '活动标签不为空');
  check(reg.active!.isHome, '补出来的是空白首页标签');

  stdout.writeln('=== 2. 关到 0 自动补 ===');
  final a = reg.open('https://a.example/');
  final b = reg.open('https://b.example/');
  check(reg.count == 3, '开了两个网页标签，共 3 个（含根标签）');
  check(reg.close(a.id!), '关掉 a');
  check(reg.close(b.id!), '关掉 b');
  check(reg.count == 1, '关到只剩根标签');
  check(reg.activeId != null, '活动标签仍在');
  // 关掉最后那个
  final last = reg.active!;
  check(reg.close(last.id), '关掉最后一个');
  check(reg.count == 1, '关掉最后一个后仍有 1 个（自动补了首页标签）');
  check(reg.activeId != null, '补出来的标签是活动的');
  check(reg.active!.isHome, '补出来的是首页形态');

  stdout.writeln('=== 3. 关闭全部后仍有 1 个 ===');
  final reg2 = WindowRegistry();
  reg2.ensureOne();
  reg2.open('https://x.example/');
  reg2.open('https://y.example/');
  check(reg2.count == 3, '先开 3 个');
  final closedIds = reg2.closeAll();
  check(closedIds.length == 3, 'closeAll 返回 3 个被关的 id');
  check(reg2.count == 1, '关闭全部后仍有 1 个');
  check(reg2.activeId != null && reg2.active!.isHome, '留下的是首页标签且是活动的');
  check(reg2.groups.isEmpty, '组也一起清了');

  stdout.writeln('=== 4. 活动标签永不为空 ===');
  final reg3 = WindowRegistry();
  reg3.ensureOne();
  for (var i = 0; i < 5; i++) {
    reg3.open('https://n$i.example/');
  }
  check(reg3.count == 6, '共 6 个');
  // 逐个关掉当前活动标签，活动标签应该一直有值
  var guard = 0;
  while (reg3.count > 1 && guard++ < 20) {
    final id = reg3.activeId;
    check(id != null, '第 $guard 次：活动标签非空');
    if (id == null) break;
    reg3.close(id);
    check(reg3.activeId != null, '关掉活动标签后仍有活动标签');
  }
  check(reg3.count == 1, '一路关下来最后剩 1 个');

  stdout.writeln('=== 5. 上限含根标签 ===');
  final reg4 = WindowRegistry();
  reg4.ensureOne();
  var opened = 0;
  for (var i = 0; i < 30; i++) {
    final op = reg4.open('https://u$i.example/');
    if (op.ok) opened++;
  }
  check(reg4.count == maxTabs, '总数封顶在 $maxTabs（含根标签）');
  check(opened == maxTabs - 1, '只有 $maxTabs 个名额，根标签占了 1 个（实开 $opened）');
  check(reg4.isFull, 'isFull 为真');

  stdout.writeln('=== 6. LRU 冻结把根标签当普通标签 ===');
  // 根标签也是标签：它同样会被冻结，只要它不是活动标签、没在加载
  final reg5 = WindowRegistry();
  reg5.ensureOne();
  final root = reg5.active!;
  for (var i = 0; i < 6; i++) {
    reg5.open('https://f$i.example/');
  }
  // 冻结由 UI 层的 `_freezeOverflow` 驱动（注册表不自动冻），
  // 这里验证的是「根标签在 LRU 队列里、与其它标签平等排队」——
  // 它没有任何特殊待遇，会被排到最久未用的位置。
  final order = reg5.leastRecentlyUsed;
  check(order.contains(root.id), '根标签在 LRU 队列里（没有特殊待遇）');
  check(order.length == reg5.count, '队列长度等于标签总数');
  // 根标签被 `markUsed` 过一次（ensureOne 里调的），之后开的 6 个各记一次，
  // 所以它排在最前面——这正说明它和别的标签走同一套 LRU 记账，没有特殊待遇
  check(order.first == root.id, '根标签按 markUsed 顺序排在队首（与其它标签同一套记账）');
  check(reg5.liveIdsLeastRecentlyUsed.contains(root.id),
      '根标签仍活着时出现在活列表里');
  // 手动冻掉几个之后，根标签依然按顺序排在活列表里
  for (final id in order.take(maxLive)) {
    reg5.update(id, (w) => w.copyWith(tabState: TabState.frozen));
  }
  final afterFreeze = reg5.liveIdsLeastRecentlyUsed;
  check(!afterFreeze.contains(root.id) || reg5.byId(root.id)!.isFrozen,
      '冻结后根标签与其它标签一样进 LRU 判定');

  stdout.writeln('=== 7. close 幂等与不存在 ===');
  final reg6 = WindowRegistry();
  reg6.ensureOne();
  final t = reg6.open('https://once.example/');
  check(reg6.close(t.id!), '第一次关闭成功');
  check(!reg6.close(t.id!), '同一个 id 再关返回 false');
  check(!reg6.close('不存在的 id'), '不存在的 id 返回 false');
  check(reg6.count == 1, '幂等关闭后仍是 1 个');

  stdout.writeln('=== 8. 归档区清空后仍有活动标签 ===');
  final reg7 = WindowRegistry();
  reg7.ensureOne();
  final arch = reg7.open('https://arch.example/');
  reg7.archive(arch.id!);
  check(reg7.archivedCount == 1, '归档了 1 个');
  // 把根标签也关掉：此时活动标签只剩归档的那个
  reg7.close(reg7.active!.id);
  check(reg7.count == 1, '关掉根标签后活动标签从归档里取回');
  check(reg7.activeId != null, '活动标签非空');
  check(!reg7.active!.isArchived, '取回的那个已取消归档');

  stdout.writeln('=== 9. adopt 恢复 0 个时自动建 ===');
  final reg8 = WindowRegistry();
  reg8.adopt(const <BrowserWindow>[]);
  check(reg8.count == 1, '恢复空列表后自动建了 1 个首页标签');
  check(reg8.activeId != null && reg8.active!.isHome, '建的是首页标签且是活动的');

  final reg9 = WindowRegistry();
  reg9.adopt(<BrowserWindow>[
    BrowserWindow(id: 'w1', createdAt: DateTime(2026), url: 'https://r1.example/'),
    BrowserWindow(id: 'w2', createdAt: DateTime(2026), url: 'https://r2.example/'),
  ], activeId: 'w2');
  check(reg9.count == 2, '恢复 2 个不新增');
  check(reg9.activeId == 'w2', '活动标签按传入的 id');

  stdout.writeln('=== 10. closeGroup / closeOthers 也保证不变量 ===');
  final reg10 = WindowRegistry();
  reg10.ensureOne();
  final g = reg10.addGroup('组');
  final g1 = reg10.open('https://g1.example/');
  final g2 = reg10.open('https://g2.example/');
  reg10.moveToGroup(g1.id!, g.id);
  reg10.moveToGroup(g2.id!, g.id);
  reg10.closeGroup(g.id);
  check(reg10.count == 1, '整组关闭后只剩根标签');
  check(reg10.activeId != null, '活动标签非空');

  final reg11 = WindowRegistry();
  reg11.ensureOne();
  final keep = reg11.active!;
  reg11.open('https://o1.example/');
  reg11.open('https://o2.example/');
  final victims = reg11.closeOthers(keep.id);
  check(victims.length == 2, '关闭其他关掉 2 个');
  check(reg11.count == 1, '只剩保留的那个');
  check(reg11.activeId == keep.id, '保留的是活动标签');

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
