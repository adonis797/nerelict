import 'dart:io';

import 'package:nerelict/models/media_format_hint.dart';
import 'package:nerelict/services/click_sniff.dart';
import 'package:nerelict/services/session_policy.dart';
import 'package:nerelict/services/sniff_store.dart';
import 'package:nerelict/state/window_registry.dart';

/// 多窗口「能力对等」的纯逻辑断言（`dart run tool/verify_browser_session.dart`）。
///
/// 0.6.0 把嗅探状态从 `AppState` 的单例搬进每个窗口的 `SniffStore`，
/// 并且让多窗口也能开新窗口、下载附件。这里钉住四件事：
/// 窗口之间互不可见、同一种资源不重复、窗口满了怎么降级、换页只清自己。
int _pass = 0;
int _fail = 0;

void check(bool ok, String label) {
  if (ok) {
    _pass++;
    stdout.writeln('  ✓ $label');
  } else {
    _fail++;
    stdout.writeln('  ✗ $label');
  }
}

String sniff(String url, {String kind = 'playlist', String from = 'fetch'}) =>
    '{"url":"$url","kind":"$kind","from":"$from",'
    '"page":"https://site.test/watch","title":""}';

void main() {
  stdout.writeln('=== 1. 窗口之间互不可见 ===');
  final a = SniffStore(label: 'w1');
  final b = SniffStore(label: 'w2');
  check(a.acceptRaw(sniff('https://cdn.test/a/one.m3u8')), 'A 窗口收到一条资源');
  check(a.count == 1, 'A 计数为 1');
  check(b.count == 0, 'B 不受影响（0.5.3 的全局单例问题不再存在）');
  check(b.isEmpty, 'B 仍是空的');
  check(b.acceptRaw(sniff('https://cdn.test/b/two.m3u8')), 'B 也能自己收');
  check(a.count == 1 && b.count == 1, '两份列表各一条，互不覆盖');
  check(a.items.first.url.contains('/a/one.m3u8'), 'A 里是自己的那条');
  check(b.items.first.url.contains('/b/two.m3u8'), 'B 里是自己的那条');

  stdout.writeln('=== 2. 同一地址在各自窗口里各自计数 ===');
  check(b.acceptRaw(sniff('https://cdn.test/other/third.m3u8')),
      '同一窗口再收一条不同目录的');
  check(a.count == 1 && b.count == 2, 'A 仍 1 条、B 变 2 条（互不影响）');
  check(a.acceptRaw(sniff('https://cdn.test/b/two.m3u8')),
      'A 收下 B 也有的地址');
  check(a.count == 2 && b.count == 2, '各窗口自己计数，不去重别人的');

  stdout.writeln('=== 3. 窗口内去重 ===');
  final c = SniffStore(label: 'w3');
  c.acceptRaw(sniff('https://cdn.test/same.m3u8'));
  c.acceptRaw(sniff('https://cdn.test/same.m3u8'));
  check(c.count == 1, '同一地址重复上报仍只有一条');
  check(c.items.single.url.contains('same.m3u8'), '留下的就是那条');
  c.acceptRaw(sniff('https://cdn.test/same.m3u8?sign=2'));
  check(c.count == 1, '换签名 / query 仍算同一条（规范化去重）');

  stdout.writeln('=== 4. 换页只清自己 ===');
  final d = SniffStore(label: 'w4');
  final e = SniffStore(label: 'w5');
  d.acceptRaw(sniff('https://cdn.test/a.m3u8'));
  d.acceptClick('{"t":"click","id":1}');
  e.acceptRaw(sniff('https://cdn.test/b.m3u8'));
  d.resetPage();
  check(d.isEmpty, 'D 换页后清空');
  check(d.lastClick == null, 'D 的点击归因一起清掉');
  check(e.count == 1, 'E 的资源还在（不被别人的换页顶掉）');
  check(e.items.first.url.contains('b.m3u8'), 'E 的还是 E 自己的那条');

  stdout.writeln('=== 5. 跨域候选与横幅 ===');
  final f = SniffStore();
  f.acceptClick('{"t":"iframe","id":2,"url":"https://player.test/embed/1"}');
  check(f.hints.length == 1, '跨域播放器进候选列表');
  f.acceptClick('{"t":"iframe","id":3,"url":"https://player.test/embed/1"}');
  check(f.hints.length == 1, '同址候选不重复');
  f.acceptRaw(sniff('https://cdn.test/latest.m3u8'));
  check(f.latest != null, '有资源就有「最新一条」给横幅');
  f.dismissBanner();
  check(f.latest == null && f.count == 1, 'dismiss 只收横幅、不动列表');
  f.clearHints();
  check(f.hints.isEmpty, '候选可以被手动清空');
  final fCount = f.count;
  f.clear();
  check(f.count == 0 && fCount == 1, 'clear 清空列表');

  stdout.writeln('=== 6. 点击消息分流 ===');
  check(routeClickMessage('{"t":"hit","id":1,"url":"https://cdn.test/v.m3u8"}') ==
          ClickRoute.media,
      'hit 走媒体状态机');
  check(routeClickMessage('{"t":"shield","kind":"layer"}') == ClickRoute.media,
      'shield 也归媒体（提示用）');
  check(routeClickMessage('{"t":"blank","url":"https://site.test/a"}') ==
          ClickRoute.blank,
      'blank 去开新窗口');
  check(routeClickMessage('{"t":"attach","url":"https://site.test/a.zip"}') ==
          ClickRoute.attach,
      'attach 去下载');
  check(routeClickMessage('not-json') == ClickRoute.ignore, '坏消息直接丢');
  check(routeClickMessage('{"t":"blank"}') == ClickRoute.ignore,
      'blank 缺地址按丢弃处理（不能拿空地址开窗）');
  check(routeClickMessage('{"t":"attach","url":"ftp://a/b.zip"}') ==
          ClickRoute.ignore,
      '非 http(s) 的附件不接');

  stdout.writeln('=== 7. blank 不改当前窗口的资源 ===');
  final g = SniffStore();
  g.acceptRaw(sniff('https://cdn.test/keep.m3u8'));
  final gBefore = g.revision;
  final blankEvent = ClickSniffEvent.parse(
      '{"t":"blank","url":"https://site.test/next"}');
  check(blankEvent?.type == ClickEventType.blank, 'blank 能被解析');
  g.acceptClick('{"t":"blank","url":"https://site.test/next"}');
  check(g.count == 1, '列表还是 1 条');
  check(g.lastClick == null, 'blank 不当作一次点击归因');
  check(g.revision > gBefore, '但会让 UI 重建一次（版本号前进）');

  stdout.writeln('=== 8. 窗口满额降级（走真实的 WindowRegistry）===');
  // 这里刻意不再用一份「策略函数」自证：0.6.0 第一版写的 decideWindowOpen 没人调用，
  // 测试过了但线上不走那条路。现在直接断言真正执行的开窗入口。
  final registry = WindowRegistry();
  final first = registry.open('https://site.test/a.html');
  check(first.ok && first.id != null, '第一个窗口正常打开');
  final dup = registry.open('https://site.test/a.html');
  check(dup.ok && dup.reused, '同址再点只复用，不产生第二个实例');
  check(registry.count == 1, '窗口数仍是 1');
  for (var i = 2; i <= WindowRegistry.maxWindows; i++) {
    registry.open('https://site.test/p$i.html');
  }
  check(registry.count == WindowRegistry.maxWindows,
      '开满 ${WindowRegistry.maxWindows} 个');
  final overflow = registry.open('https://site.test/overflow.html');
  check(!overflow.ok, '第 ${WindowRegistry.maxWindows + 1} 个开不出来');
  check(
      overflow.message != null &&
          overflow.message!.contains('${WindowRegistry.maxWindows}'),
      '提示文案带上限数字（调用方据此 toast，不静默失败）');
  check(registry.count == WindowRegistry.maxWindows, '标签数没有越过上限');
  final reuseAtFull = registry.open('https://site.test/a.html');
  check(reuseAtFull.ok && reuseAtFull.reused,
      '满额时同址仍只复用，不再多开');

  stdout.writeln('=== 9. 附件扩展名 ===');
  for (final ext in kAttachmentExtensions) {
    check(isAttachmentUrl('https://site.test/files/a.$ext'), '.$ext 命中');
  }
  check(isAttachmentUrl('https://site.test/a.ZIP'), '扩展名大小写不敏感');
  check(isAttachmentUrl('https://site.test/download.pdf?token=1'),
      '带查询串也能认出来');
  check(!isAttachmentUrl('https://site.test/v.mp4'), '视频直链不算附件');
  check(!isAttachmentUrl('https://site.test/noext'), '没有扩展名不猜');
  check(!isAttachmentUrl('https://site.test/'), '根路径不算');
  check(!isAttachmentUrl('javascript:void(0)'), 'javascript: 不算');
  check(!isAttachmentUrl('ftp://site.test/a.zip'), '非 http(s) 不算');
  check(isAttachmentUrl('https://site.test/a.b.c.pdf'), '多点文件名取最后一段');

  stdout.writeln('=== 10. 附件命名 ===');
  check(attachmentFileName('https://site.test/a.zip', title: '压缩包') ==
          '压缩包.zip',
      '链接文字当基名、扩展名来自地址');
  check(attachmentFileName('https://site.test/a.zip', title: '') == 'a.zip',
      '没有链接文字就用地址里的文件名');
  check(attachmentFileName('https://site.test/a.zip', title: 'a.zip') ==
          'a.zip',
      '基名已经带后缀时不再叠一层');
  check(attachmentFileName('https://site.test/a.pdf', title: '报告/2026:终版') ==
          '报告 2026 终版.pdf',
      '非法字符替换成空格');
  check(attachmentFileName('https://site.test/a.apk', title: 'x' * 90).length <=
          70,
      '过长标题被截断');
  check(attachmentFileName('https://site.test/a.doc').endsWith('.doc'),
      '没有标题也能落成带后缀的文件名');

  stdout.writeln('=== 11. 未知格式保留但不可播放 ===');
  final unknownCandidate = SniffStore();
  check(
    unknownCandidate.acceptRaw(
      '{"t":"candidate","url":"https://cdn.test/noext",'
      '"kind":"playlist","formatHint":"unknown","from":"fetch",'
      '"page":"https://site.test/watch","title":""}',
    ),
    '显式 unknown 候选仍进入列表',
  );
  check(unknownCandidate.count == 1, 'unknown 候选不会被提前丢弃');
  check(
    unknownCandidate.items.single.formatHint == MediaFormatHint.unknown,
    'unknown 格式提示原样保留',
  );
  check(!unknownCandidate.items.single.isPlayable, 'unknown 条目标记为不可播放');
  check(unknownCandidate.items.single.kindLabel == '未知', 'unknown 展示为“未知”');
  final unknownRequest = SniffStore();
  check(
    unknownRequest.acceptRaw(
      '{"t":"request","requestUrl":"https://cdn.test/opaque",'
      '"effectiveUrl":"https://cdn.test/opaque","kind":"playlist",'
      '"manifest":true,"manifestKind":"binary","from":"fetch",'
      '"page":"https://site.test/watch","title":""}',
    ),
    '未知 manifestKind 请求仍进入列表',
  );
  check(
    unknownRequest.items.single.formatHint == MediaFormatHint.unknown &&
        !unknownRequest.items.single.isPlayable,
    '未知清单不会被猜成 HLS 或可播放资源',
  );

  stdout.writeln('');
  if (_fail == 0) {
    stdout.writeln('全部通过：$_pass 项断言');
  } else {
    stdout.writeln('失败 $_fail 项 / 共 ${_pass + _fail} 项');
    exitCode = 1;
  }
}
