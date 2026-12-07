// 运行：dart run tool/verify_long_press.dart
// 覆盖 0.7.10 的长按消息解析与判定（纯 Dart）：
// kind 白名单、非 http(s) 丢弃、缺 url 丢弃、text 截断、pageUrl 缺省、脏输入一律 null、
// 以及「只认 a / img」这条来自第 0 步探针的硬约束。
import 'dart:convert';
import 'dart:io';

import 'package:nerelict/services/long_press.dart';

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

String msg(Map<String, Object?> m) => jsonEncode(m);

void main() {
  stdout.writeln('=== 1. kind 白名单 ===');
  var e = parseLongPress(msg({
    't': 'longpress',
    'kind': 'link',
    'url': 'https://a.example/p?q=1',
    'text': '链接文字',
    'page': 'https://src.example/',
  }));
  check(e != null && e.kind == LongPressKind.link, 'link 能解析');
  check(e!.url == 'https://a.example/p?q=1', 'url 原样保留（含查询串）');
  check(e.text == '链接文字', 'text 保留');
  check(e.pageUrl == 'https://src.example/', 'pageUrl 保留');
  check(e.isLink && !e.isImage, 'isLink / isImage 判断正确');

  e = parseLongPress(msg({
    't': 'longpress',
    'kind': 'image',
    'url': 'https://a.example/i.png',
  }));
  check(e != null && e.kind == LongPressKind.image && e.isImage, 'image 能解析');

  check(parseLongPress(msg({'kind': 'video', 'url': 'https://a.example/v.mp4'})) == null,
      'kind=video 丢弃（视频走既有浮标）');
  check(parseLongPress(msg({'kind': 'text', 'url': 'https://a.example/'})) == null,
      'kind=text 丢弃（文字走原生选择）');
  check(parseLongPress(msg({'kind': '', 'url': 'https://a.example/'})) == null,
      'kind 为空丢弃');
  check(parseLongPress(msg({'url': 'https://a.example/'})) == null, '缺 kind 丢弃');
  check(parseLongPress(msg({'kind': 'LINK', 'url': 'https://a.example/'})) == null,
      'kind 大小写敏感（JS 侧只发小写，不做容错）');

  stdout.writeln('=== 2. 地址校验 ===');
  check(parseLongPress(msg({'kind': 'link', 'url': ''})) == null, '空 url 丢弃');
  check(parseLongPress(msg({'kind': 'link'})) == null, '缺 url 丢弃');
  check(parseLongPress(msg({'kind': 'link', 'url': 123})) == null, 'url 不是字符串丢弃');
  check(parseLongPress(msg({'kind': 'link', 'url': 'javascript:alert(1)'})) == null,
      'javascript: 丢弃');
  check(parseLongPress(msg({'kind': 'link', 'url': 'data:text/html,x'})) == null,
      'data: 丢弃');
  check(parseLongPress(msg({'kind': 'link', 'url': 'mailto:a@b.c'})) == null,
      'mailto: 丢弃');
  check(parseLongPress(msg({'kind': 'link', 'url': '/relative/path'})) == null,
      '相对地址丢弃（JS 侧应已解析成绝对地址）');
  check(parseLongPress(msg({'kind': 'link', 'url': 'http://a.example/'})) != null,
      'http 通过');
  check(parseLongPress(msg({'kind': 'link', 'url': 'https://a.example/'})) != null,
      'https 通过');

  stdout.writeln('=== 3. 缺省与截断 ===');
  e = parseLongPress(msg({'kind': 'link', 'url': 'https://a.example/'}))!;
  check(e.pageUrl == '', 'pageUrl 缺省为空串（不是 null）');
  check(e.text == '', 'text 缺省为空串');
  check(e.displayLabel == 'a.example', '无文字时标题回落域名');

  final long = 'x' * 200;
  e = parseLongPress(msg({
    'kind': 'link',
    'url': 'https://a.example/',
    'text': long,
  }))!;
  check(e.text.length == kLongPressTextMax + 1, '超长 text 截断到 $kLongPressTextMax 字 + 省略号');
  check(e.text.endsWith('…'), '截断处加省略号');
  check(parseLongPress(msg({
    'kind': 'link',
    'url': 'https://a.example/',
    'text': 'x' * kLongPressTextMax,
  }))!.text.length == kLongPressTextMax, '刚好等于上限时不再加省略号');

  stdout.writeln('=== 4. 脏输入 ===');
  check(parseLongPress('') == null, '空串 → null');
  check(parseLongPress('不是 JSON') == null, '非 JSON → null');
  check(parseLongPress('[]') == null, '数组 → null');
  check(parseLongPress('123') == null, '数字 → null');
  check(parseLongPress('null') == null, 'null 字面量 → null');
  check(parseLongPress('"字符串"') == null, '字符串字面量 → null');
  check(parseLongPress('{') == null, '截断的 JSON → null');

  stdout.writeln('=== 5. 标签判定（第 0 步探针的硬约束）===');
  // 探针结论：长按文字时系统菜单与选择手柄都依赖 contextmenu 默认行为，
  // 一刀切 preventDefault 会把「长按选中文字」弄坏
  check(shouldHandleLongPress('a'), 'a 接管');
  check(shouldHandleLongPress('A'), 'A 接管（大小写不敏感）');
  check(shouldHandleLongPress('img'), 'img 接管');
  check(shouldHandleLongPress('IMG'), 'IMG 接管');
  check(shouldHandleLongPress(' a '), '带空白也认（trim）');
  check(!shouldHandleLongPress('p'), 'p 不接管（文字选择必须留给原生）');
  check(!shouldHandleLongPress('div'), 'div 不接管');
  check(!shouldHandleLongPress('span'), 'span 不接管');
  check(!shouldHandleLongPress('video'), 'video 不接管（浮标优先）');
  check(!shouldHandleLongPress('input'), 'input 不接管');
  check(!shouldHandleLongPress(''), '空标签名不接管');

  stdout.writeln('=== 6. 脚本自身的约束 ===');
  final js = File('lib/services/long_press_js.dart').readAsStringSync();
  check(js.contains("window.__ssLongPressInjected"), '脚本有重复注入保护');
  check(js.contains('var HOLD_MS = 500'), '长按判定 500ms');
  check(js.contains('var MOVE_LIMIT = 10'), '位移上限 10px');
  check(js.contains("a[href]") && js.contains("closest('img')"),
      '只认 a[href] 与 img（closest 覆盖后代）');
  check(js.contains('if (!hitOf(e.target)) return;'),
      'contextmenu 里命中不了就放行默认行为');
  check(js.contains('insideVideo'), '视频优先给浮标，本脚本不管');
  check(js.contains("t: 'longpress'"), '走既有 ClickChannel 上报');
  check(!js.contains('fetch(') && !js.contains('XMLHttpRequest'),
      '不 Hook 网络（与嗅探脚本互不干扰）');

  // click_sniff_js 的 preventDefault 计数不能被动（并进去就得改断言 = 放松护栏）
  final click = File('lib/services/click_sniff_js.dart').readAsStringSync();
  final n = 'preventDefault'.allMatches(click).length;
  check(n == 3, 'click_sniff_js 的 preventDefault 仍是 3 次（实测 $n）');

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
