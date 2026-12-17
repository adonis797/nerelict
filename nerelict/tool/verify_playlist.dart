// 运行：dart run tool/verify_playlist.dart
//
// 播放列表是纯 Dart 的有界队列 + 游标（0.9.0）。连播最容易出错的地方都在边界上：
// 末尾会不会绕回第一条、重复地址会不会放两遍、上限截断有没有静默、
// 单点一条之后队列有没有被清掉。这里逐条钉住。
import 'dart:io';

import 'package:nerelict/models/media_format_hint.dart';
import 'package:nerelict/services/playlist.dart';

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

PlaylistItem item(String url, [String title = '']) =>
    PlaylistItem(url: url, title: title);

void main() {
  stdout.writeln('=== 1. 建队与去重 ===');
  final q = Playlist();
  q.replaceAll(<PlaylistItem>[
    item('a', 'A'),
    item('b', 'B'),
    item('a', 'A2'), // 重复：保留第一次出现的位置
    item('c', 'C'),
  ]);
  check(q.length == 3, '同地址只留一次（4 条进、3 条留）');
  check(q.items[0].url == 'a' && q.items[1].url == 'b' && q.items[2].url == 'c',
      '顺序按第一次出现的位置');
  check(q.items[0].title == 'A', '重复项保留最早的那条（标题不被后来的覆盖）');
  check(q.index == 0 && q.current?.url == 'a', '默认从第 0 条开始');

  stdout.writeln('=== 2. 上/下一个：到底不环绕 ===');
  check(q.hasPrev == false, '开头没有上一条');
  check(q.hasNext, '开头还有下一条');
  check(q.next()?.url == 'b' && q.index == 1, 'next 前进一条');
  check(q.next()?.url == 'c' && q.index == 2, '再前进到末尾');
  check(q.next() == null && q.index == 2, '末尾再 next 返回 null，游标不动（不绕回第一条）');
  check(q.hasPrev && q.prev()?.url == 'b', 'prev 回退一条');
  check(q.prev()?.url == 'a' && q.index == 0, '回退到开头');
  check(q.prev() == null && q.index == 0, '开头再 prev 返回 null，游标不动');

  stdout.writeln('=== 3. 指定起点与越界 ===');
  final q2 = Playlist()..replaceAll(<PlaylistItem>[item('a'), item('b'), item('c')], startAt: 2);
  check(q2.index == 2 && q2.current?.url == 'c', 'replaceAll 支持指定起点');
  final q3 = Playlist()..replaceAll(<PlaylistItem>[item('a'), item('b')], startAt: 99);
  check(q3.index == 1, '起点越界时夹到末条，不会把游标顶到队列外');
  check(q3.seekTo(0) && q3.current?.url == 'a', 'seekTo 可跳转');
  check(!q3.seekTo(9) && q3.index == 0, 'seekTo 越界返回 false 且不动游标');

  stdout.writeln('=== 4. 追加（加入播放列表）===');
  final q4 = Playlist();
  check(q4.add(item('a')) && q4.index == 0, '空队列追加第一条时游标落到它');
  check(!q4.add(item('a')), '重复追加返回 false');
  check(q4.add(item('b')) && q4.index == 0, '追加不影响游标');
  check(q4.length == 2, '长度正确');

  stdout.writeln('=== 5. 上限与截断标记 ===');
  final many = <PlaylistItem>[
    for (var i = 0; i < Playlist.maxItems + 5; i++) item('u$i'),
  ];
  final q5 = Playlist()..replaceAll(many);
  check(q5.length == Playlist.maxItems, '超过上限只留 ${Playlist.maxItems} 条');
  check(q5.truncated, '截断会记下来（UI 才能说明白，不静默少放）');
  final full = Playlist()..replaceAll(many.take(Playlist.maxItems).toList());
  check(!full.truncated, '没超上限时不打截断标记');
  check(!full.add(item('extra')), '已满时 add 返回 false');

  stdout.writeln('=== 6. 清空 ===');
  q5.clear();
  check(q5.isEmpty && q5.index == -1 && q5.current == null && !q5.truncated,
      'clear 之后队列、游标、截断标记都归零');

  stdout.writeln('=== 7. 空输入不炸 ===');
  final q6 = Playlist()..replaceAll(const <PlaylistItem>[]);
  check(q6.isEmpty && q6.index == -1 && !q6.hasNext && !q6.hasPrev,
      '空列表建队后所有判定都安全');
  check(!q6.seekTo(0) && q6.next() == null && q6.prev() == null,
      '空队列上的 seek / next / prev 都返回安全值');
  check(!q6.add(const PlaylistItem(url: '')), '空地址不会被加进队列');

  stdout.writeln('=== 8. 格式提示与临时头随队列透传 ===');
  final hinted = PlaylistItem(
    url: 'https://cdn.test/noext',
    formatHint: MediaFormatHint.hls,
    headers: const <String, String>{'X-Token': 'temp'},
    ephemeralHeaders: true,
  );
  final q7 = Playlist()..replaceAll(<PlaylistItem>[hinted]);
  check(q7.current?.formatHint == MediaFormatHint.hls,
      '无后缀队列项保留显式 HLS 提示');
  check(q7.current?.ephemeralHeaders == true, '队列项保留自动头临时标记');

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
