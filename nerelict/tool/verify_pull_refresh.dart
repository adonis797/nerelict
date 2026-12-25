// 运行：dart run tool/verify_pull_refresh.dart
//
// 下拉刷新是一段注入脚本，行为只能在真机上试；这里盯的是**结构约束**——
// 它必须：只在页面顶部响应、松手才 post、给页面自己的滚动让路（passive）、
// 并且重复注入只装一次。这几条一旦被改坏，真机上就是“滚到中段也会刷新”
// 或者“下拉一次刷两遍”，靠肉眼很难复现。
import 'dart:io';

import 'package:nerelict/services/pull_refresh_js.dart';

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
  final js = kPullRefreshJs;

  stdout.writeln('=== 1. 只在页面顶部响应 ===');
  check(js.contains('function atTop(from)'), '有“是否在顶部”判定（入参是触摸起点）');
  check(js.contains('document.scrollingElement') &&
      js.contains('scrollTop <= 0'),
      '判定读 scrollingElement / documentElement 的 scrollTop');
  check(js.contains('if (!e.touches || e.touches.length !== 1 || !atTop(startEl))'),
      'touchstart 不在顶部就直接放弃（不记录起点）');
  check(js.contains('if (!atTop(startEl)) { pulling = false; startY = null; hideSoon(0); return; }'),
      'touchmove 中途被滚走也放弃（惯性滚动不算下拉）');

  stdout.writeln('=== 1b. 顶部判定要看内层滚动容器（0.8.8）===');
  check(js.contains('function atTop(from)') && js.contains('var el = from;'),
      'atTop 从触摸起点开始向上找');
  check(js.contains('while (el && el !== document.documentElement)') &&
      js.contains('if (el.scrollTop > 0) return false;') &&
      js.contains('el = el.parentElement;'),
      '逐层检查 ancestor 的 scrollTop（内层 div 滚动时文档级永远是 0）');
  check(js.contains('startEl = e.target || null;'),
      'touchstart 记下起点元素，供后面几处复用');

  stdout.writeln('=== 2. 松手才触发，且只发一次 ===');
  check(js.contains("PullChannel.postMessage('pull')"), '向上 post 的只有一条 pull');
  check(js.indexOf('THRESHOLD') < js.indexOf('post()'),
      '阈值判定在 post 之前');
  check(js.contains('var hit = dy >= THRESHOLD && atTop(startEl);') &&
      js.contains('if (hit) {'),
      'touchend 里才用 hit 决定是否刷新');
  check(js.split("'pull'").length == 2,
      '全文只有一处发 pull（不会连发两次）');

  stdout.writeln('=== 3. 手势全部 passive，不阻断页面 ===');
  final passive = "passive: true, capture: true".allMatches(js).length;
  check(passive >= 4, '四类 touch 监听都是 passive + capture（实际 $passive 处）');
  check(!js.contains('preventDefault'),
      '不调用 preventDefault（passive 下调用无效还会报错）');

  stdout.writeln('=== 4. 幂等与清理 ===');
  check(js.contains('if (window.__ssPullInjected) return;') &&
      js.contains('window.__ssPullInjected = true;'),
      '脚本只装一次');
  check(js.contains('touchcancel'),
      'touchcancel 也收尾（来电 / 手势打断不会留下提示条）');
  check(js.contains('clearTimeout(hideTimer)'),
      '多次下拉不会堆一串定时器');
  check(js.contains("z-index:2147483647") && js.contains('pointer-events:none'),
      '提示条置顶且不吃触摸');

  stdout.writeln('=== 5. 阈值与文案 ===');
  check(js.contains('var THRESHOLD = 72;'), '阈值是常量 72px');
  check(js.contains("'松开刷新'") && js.contains("'下拉刷新'") && js.contains("'正在刷新'"),
      '三句提示文案齐全（下拉 / 松开 / 正在刷新）');

  stdout.writeln('=== 6. 0.9.17 下拉头部动画 ===');
  check(js.contains('function ensureHead()') && js.contains('data-ss-pull-ring'),
      '头部是自绘圆盘（圆环子节点），不再是单行文字条');
  check(js.contains('function place(dy)') && js.contains("head.style.transform = 'translateY('"),
      '按下拉距离跟手平移（translateY）');
  check(js.contains('function setArrow(rotate)') && js.contains("'rotate('"),
      '箭头随进度旋转');
  check(js.contains('function setRing(progress)') && js.contains('borderColor'),
      '圆环进度随下拉变化');
  check(js.contains('@keyframes sspullspin') && js.contains('setSpin('),
      '刷新中显示 CSS 旋转弧（@keyframes 不引外部资源）');
  check(js.contains('var MAX_PULL = 96;') && js.contains('Math.min(MAX_PULL, dy)'),
      '最大跟手位移有上限（96px）');
  check(!js.contains('http://') && !js.contains('https://'),
      '动画不引任何外部资源');
  check(js.contains('pointer-events:none') && js.contains("'will-change:transform,opacity'"),
      '提示层仍不吃触摸');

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
