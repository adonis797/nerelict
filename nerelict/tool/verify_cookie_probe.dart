// 运行：dart run tool/verify_cookie_probe.dart
//
// 0.8.3：探针以前是“一个静态 `_reader` + 一槽读数”——每个标签都来 attach
// 自己的读法，**任意**标签 dispose 就 attach(null)、**任意**页面开始加载就
// clear()，多标签下等于废掉。现在读法由调用方带进来，读数按 host 存，
// 换页只作废当前 host。这里覆盖新的语义（纯 Dart）。
import 'dart:io';

import 'package:nerelict/services/page_cookie_probe.dart';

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

Future<int?> Function() reads(int? value) => () async => value;

Future<void> main() async {
  stdout.writeln('=== 1. 读数按 host 各存一份（多标签的核心）===');
  PageCookieProbe.clear();
  await PageCookieProbe.refresh('a.com', reads(42));
  check(PageCookieProbe.lengthFor('a.com') == 42, 'a.com 读到 42');
  await PageCookieProbe.refresh('b.com', reads(7));
  check(PageCookieProbe.lengthFor('b.com') == 7, 'b.com 独立读到 7');
  check(PageCookieProbe.lengthFor('a.com') == 42,
      'b 的读数不会盖掉 a 的（以前只有一槽，会互相覆盖）');
  check(PageCookieProbe.lengthFor('c.com') == null, '没读过的 host 返回 null');
  check(PageCookieProbe.lengthFor('A.COM') == 42, 'host 比较忽略大小写');

  stdout.writeln('=== 2. 换页只作废当前 host ===');
  PageCookieProbe.clear('a.com');
  check(PageCookieProbe.lengthFor('a.com') == null, 'a.com 的读数被作废');
  check(PageCookieProbe.lengthFor('b.com') == 7,
      'b 的读数还在（以前 clear() 一把清空，别的标签跟着遭殃）');

  stdout.writeln('=== 3. 失败不改读数 ===');
  await PageCookieProbe.refresh('b.com', () async => throw StateError('boom'));
  check(PageCookieProbe.lengthFor('b.com') == 7, '读法抛异常：保留旧值，不当成没有 Cookie');
  await PageCookieProbe.refresh('b.com', reads(null));
  check(PageCookieProbe.lengthFor('b.com') == 7, '读不到（null）：同样保留旧值');
  await PageCookieProbe.refresh('', reads(1));
  check(PageCookieProbe.lastHost == 'b.com', '空 host 直接忽略，不污染最近读数');

  stdout.writeln('=== 4. 最近一次读数的镜像 ===');
  await PageCookieProbe.refresh('c.com', reads(3));
  check(PageCookieProbe.lastLength == 3 && PageCookieProbe.lastHost == 'c.com',
      'lastLength / lastHost 跟着最新一次读数走（下载器判跨域要用）');

  stdout.writeln('=== 5. host 表有上限（0.8.6）===');
  PageCookieProbe.clear();
  for (var i = 0; i < 40; i++) {
    await PageCookieProbe.refresh('h$i.com', reads(i));
  }
  check(PageCookieProbe.lengthFor('h39.com') == 39, '最新的 host 还在');
  check(PageCookieProbe.lengthFor('h0.com') == null,
      '最早的 host 被淘汰（不会只增不减）');
  // 40 条写进去、上限 32：h0..h7 被淘汰，h8 是最早留下的一条
  check(PageCookieProbe.lengthFor('h7.com') == null &&
      PageCookieProbe.lengthFor('h8.com') == 8,
      '淘汰按写入顺序：保留 h8 起的 32 条');
  await PageCookieProbe.refresh('h39.com', reads(40));
  check(PageCookieProbe.lengthFor('h39.com') == 40,
      '重复读同一个 host 只是更新，不占新条目');

  stdout.writeln('=== 6. 复位 ===');
  PageCookieProbe.clear();
  check(PageCookieProbe.lastLength == null &&
      PageCookieProbe.lastHost.isEmpty &&
      PageCookieProbe.lengthFor('b.com') == null,
      'clear() 不带参数：全部清空（测试 / 复位用）');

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
