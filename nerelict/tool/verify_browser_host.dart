// 运行：dart run tool/verify_browser_host.dart
//
// 0.8.3：`BrowserHost` 曾经把 `_activeId` 只在 `register` 里 `??=` 一次，
// `activate` 写好了却没有调用点，于是它永远停在第一个建 WebView 的标签上，
// `AppState.sniffed` 读的一直是那个标签的列表（⚡ 面板串台）。
//
// 这里覆盖判定本身（`active_session_rule.dart` 是纯 Dart，可单独跑）；
// 「有没有真的接上调用」由 `verify_v35` 第 56 节断言源码里的调用点。
import 'dart:io';

import 'package:nerelict/state/active_session_rule.dart';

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

String? pick({
  String? current,
  String? preferred,
  List<String> registered = const <String>[],
}) =>
    resolveActiveSessionId(
      current: current,
      preferred: preferred,
      registered: registered,
    );

void main() {
  stdout.writeln('=== 1. 偏好优先：刚激活 / 刚就绪的那个说了算 ===');
  check(pick(current: 'a', preferred: 'b', registered: ['a', 'b']) == 'b',
      '切到 b：活动会话跟着变成 b（0.8.3 之前会停在 a）');
  check(pick(current: 'b', preferred: 'a', registered: ['a', 'b']) == 'a',
      '再切回 a：跟着回去');
  check(pick(current: null, preferred: 'a', registered: ['a']) == 'a',
      '第一次就绪：直接指向它');

  stdout.writeln('=== 2. 偏好无效时不乱跳 ===');
  check(pick(current: 'a', preferred: 'x', registered: ['a', 'b']) == 'a',
      'preferred 还没登记（view 未 initState）：保持当前，不指向不存在的会话');
  check(pick(current: 'x', preferred: 'y', registered: ['a', 'b']) == 'a',
      '当前指针已失效、偏好也无效：退回第一个登记项');
  check(pick(current: 'a', preferred: null, registered: ['a', 'b']) == 'a',
      '没有偏好：保持当前');

  stdout.writeln('=== 3. 空与兜底 ===');
  check(pick(registered: []) == null, '一个会话都没有：null（回退到兜底 store）');
  check(pick(current: 'a', registered: []) == null,
      '当前指向的会话已经不在列表里：不能返回它');

  stdout.writeln('=== 4. 全组合：结果必须是「已登记集合里的元素」或 null ===');
  var combos = 0;
  var bogus = 0;
  for (final current in <String?>[null, 'a', 'b', 'gone']) {
    for (final preferred in <String?>[null, 'a', 'b', 'gone']) {
      for (final registered in <List<String>>[
        <String>[],
        <String>['a'],
        <String>['b'],
        <String>['a', 'b'],
        <String>['b', 'a'],
      ]) {
        combos++;
        final r = pick(
          current: current,
          preferred: preferred,
          registered: registered,
        );
        if (r != null && !registered.contains(r)) bogus++;
      }
    }
  }
  check(combos == 80, '穷举 80 种组合（current × preferred × registered）');
  check(bogus == 0, '任何组合都不会把活动指针指向未登记的会话');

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
