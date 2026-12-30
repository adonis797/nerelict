// 0.10.7 回归：短时签名换址（P0/P2）、按目标 origin 回放身份（P1）与
// 页面中继协议（P3）。纯 Dart，可 `dart run tool/verify_media_refresh.dart`。
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:nerelict/models/media_format_hint.dart';
import 'package:nerelict/models/download_task.dart';
import 'package:nerelict/models/sniffed_media.dart' as sniffed;
import 'package:nerelict/services/header_policy.dart';
import 'package:nerelict/services/log_fingerprint.dart';
import 'package:nerelict/services/media_source.dart';
import 'package:nerelict/services/media_url_refresh.dart';
import 'package:nerelict/services/playlist_rewriter.dart';
import 'package:nerelict/services/proxy_diagnostics.dart';
import 'package:nerelict/services/sniff_store.dart';
import 'package:nerelict/services/sniff_request_log.dart';
import 'package:nerelict/services/webview_relay.dart';
import 'package:nerelict/services/webview_console_log.dart';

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

String get projectRoot =>
    File.fromUri(Platform.script).parent.parent.path.replaceAll('\\', '/');

String read(String path) {
  final f = File('$projectRoot/$path');
  return f.existsSync() ? f.readAsStringSync() : '';
}

Future<void> main() async {
  stdout.writeln('=== 1. 按目标 origin 的请求身份（P1） ===');
  {
    final srcUri = Uri.parse('https://cdn.example.com/v/index.m3u8?token=a');
    final source = MediaSource.parse(
      url: srcUri.toString(),
      referer: 'https://www.example.com/watch/1',
      headers: const <String, String>{'X-Primary': 'one'},
      originHeaders: const <String, Map<String, String>>{
        'https://cdn.example.com': <String, String>{
          'X-Cdn': 'cdn-secret',
          'Origin': 'https://www.example.com',
          'X-Primary': 'aggregate-stale',
        },
        'https://api.example.com': <String, String>{
          'Authorization': 'Bearer api-only',
        },
        'https://evil.example.net': <String, String>{'Cookie': 'nope'},
      },
    );
    final cdn = source.headersFor(srcUri);
    check(cdn['X-Primary'] == 'one' && cdn['X-Cdn'] == 'cdn-secret',
        '主 origin 合并 customHeaders 与按 origin 观测到的头');
    check(cdn['Origin'] == 'https://www.example.com', '跨域 Origin 原样回放');
    check(cdn['X-Primary'] == 'one', '本 URL 精确头优先于按 origin 聚合的最新头（不被别的请求覆盖）');
    final api = source.headersFor(
      Uri.parse('https://api.example.com/video/1'),
    );
    check(
        api['Authorization'] == 'Bearer api-only' && !api.containsKey('X-Cdn'),
        '另一个 origin 只取自己的 Authorization，不串用 CDN 的头');
    final other =
        source.headersFor(Uri.parse('https://cdn.example.com:8443/x'));
    check(other.isEmpty, '端口不同的 origin 不命中（默认端口归一）');
    final headers = source.headers;
    check(
        headers['X-Cdn'] == 'cdn-secret' &&
            headers['Referer']!.contains('watch'),
        '直连 ExoPlayer 的 headers 同样带上本 origin 的观测头');
    final fresh =
        source.withUrl('https://cdn.example.com/v/index.m3u8?token=b');
    check(
      fresh.customHeaders['X-Primary'] == 'one' &&
          fresh.headersByOrigin[
                  canonicalOriginKey('https://api.example.com')] !=
              null &&
          fresh.referer == source.referer &&
          fresh.kind == source.kind,
      'withUrl 换址保留标题 / 来源页 / 身份表 / 格式提示',
    );
    check(
        originKeyOf(Uri.parse('https://Example.COM/a')) ==
            'https://example.com:443',
        'originKeyOf 补齐默认端口并小写化');
  }

  stdout.writeln('=== 2. 嗅探存储：跨域重定向不再整批丢头 ===');
  {
    final store = SniffStore();
    final msg = jsonEncode(<String, dynamic>{
      't': 'request',
      'requestId': 7,
      'requestUrl': 'https://api.example.com/play?id=1',
      'effectiveUrl': 'https://cdn.example.net/hls/index.m3u8?sig=1',
      'headerOrigin': 'https://api.example.com',
      'headers': <String, String>{'Authorization': 'Bearer api-token-7'},
      'contentType': 'application/vnd.apple.mpegurl',
      'manifest': true,
      'manifestKind': 'media',
      'crossOriginRedirect': true,
      'page': 'https://www.example.com/watch/1',
      'title': 't',
      'from': 'xhr',
      'status': 200,
    });
    check(store.acceptRaw(msg), '跨域重定向的媒体请求仍进入嗅探列表');
    final item =
        store.findMedia('https://cdn.example.net/hls/index.m3u8?sig=1');
    check(item != null, 'findMedia 按最终地址找到条目');
    final byOrigin = item!.headersByOriginFor(item.url);
    check(
      byOrigin[canonicalOriginKey('https://api.example.com')]
              ?['Authorization'] ==
          'Bearer api-token-7',
      'Authorization 记在发起请求的 origin（api.example.com）名下',
    );
    check(
      !byOrigin.containsKey(canonicalOriginKey('https://cdn.example.net')),
      '没有把 api 的凭证记到最终落地的 CDN origin 名下',
    );
    check(
        item.requestHeaders.isEmpty, '主地址（CDN）自己的 requestHeaders 仍为空，不误用别域凭证');

    final same = SniffStore();
    same.acceptRaw(jsonEncode(<String, dynamic>{
      't': 'request',
      'requestId': 8,
      'requestUrl': 'https://api.example.com/play?id=2',
      'effectiveUrl': 'https://api.example.com/final.m3u8',
      'headerOrigin': 'https://api.example.com',
      'headers': <String, String>{'Authorization': 'Bearer same-origin'},
      'contentType': 'application/vnd.apple.mpegurl',
      'manifest': true,
      'manifestKind': 'media',
      'crossOriginRedirect': false,
      'credentials': 'same-origin',
      'page': 'https://www.example.com/watch/1',
      'title': 't',
      'from': 'fetch',
      'status': 200,
    }));
    final sameItem = same.findMedia('https://api.example.com/final.m3u8');
    check(sameItem?.requestHeaders['Authorization'] == 'Bearer same-origin',
        '同源重定向仍按最终完整地址可查 requestHeaders（向后兼容）');
    check(
        sameItem?.credentialsByOriginFor('https://api.example.com/final.m3u8')[
                canonicalOriginKey('https://api.example.com')] ==
            'same-origin',
        'fetch 的 credentials 模式随记录落到目标 origin 名下');
  }

  stdout.writeln('=== 2b. 候选选择：带精确自定义头的 XHR 清单优先 ===');
  {
    final store = SniffStore();
    final primary = 'https://cdn.example.net/v/master.m3u8?token=body';
    final xhrPlaylist = 'https://cdn.example.net/v/media.m3u8?token=xhr';
    store.acceptRaw(jsonEncode(<String, dynamic>{
      't': 'request',
      'requestId': 21,
      'requestUrl': primary,
      'effectiveUrl': primary,
      'headerOrigin': 'https://www.example.com',
      'headers': <String, String>{},
      'contentType': 'application/vnd.apple.mpegurl',
      'manifest': true,
      'manifestKind': 'master',
      'crossOriginRedirect': false,
      'page': 'https://www.example.com/watch/1',
      'title': 't',
      'from': 'body',
      'status': 200,
    }));
    store.acceptRaw(jsonEncode(<String, dynamic>{
      't': 'request',
      'requestId': 22,
      'requestUrl': xhrPlaylist,
      'effectiveUrl': xhrPlaylist,
      'headerOrigin': 'https://cdn.example.net',
      'headers': <String, String>{
        'Origin': 'https://www.example.com',
        'X-Cdn-App': 'web',
        'X-Cdn-Auth': 'sig-abc',
      },
      'contentType': 'application/vnd.apple.mpegurl',
      'manifest': true,
      'manifestKind': 'media',
      'crossOriginRedirect': false,
      'credentials': 'same-origin',
      'page': 'https://www.example.com/watch/1',
      'title': 't',
      'from': 'xhr',
      'status': 200,
    }));
    final ref = store.findMedia(primary);
    check(ref != null && ref.url == primary && ref.requestHeaders.isEmpty,
        'body 扫出来的主清单本身没有精确请求头');
    final picked = ref == null ? null : store.preferredPlaybackFor(ref);
    check(
        picked != null &&
            picked.candidate.url == xhrPlaylist &&
            picked.item.url == xhrPlaylist,
        '同组兄弟条目里的 XHR 清单胜出（跨条目选择带精确头的 URL）');
    check(
        picked?.candidate.headers['X-Cdn-Auth'] == 'sig-abc' &&
            picked?.candidate.headers['Origin'] == 'https://www.example.com' &&
            picked?.candidate.source == 'xhr' &&
            picked?.candidate.isPrimary == true,
        '选中的候选与它自己的精确头配对（来源 xhr），不拿聚合头补别的 URL');

    final item = sniffed.SniffedMedia(
      url: 'https://cdn.example.net/v/index.m3u8?token=body',
      pageUrl: 'https://www.example.com/watch/1',
      source: 'body',
      kind: sniffed.MediaKind.playlist,
      formatHint: MediaFormatHint.hls,
    );
    item.addVariant('https://cdn.example.net/v/index.m3u8?token=xhr');
    item.noteObservedUrl(item.url, 'body');
    item.noteObservedUrl(
        'https://cdn.example.net/v/index.m3u8?token=xhr', 'xhr');
    item.mergeHeaders(
      const <String, String>{
        'Origin': 'https://www.example.com',
        'X-Cdn-App': 'web',
        'X-Cdn-Auth': 'sig-variant',
      },
      url: 'https://cdn.example.net/v/index.m3u8?token=xhr',
      requestId: 7,
    );
    final vp = item.pickPlaybackSource();
    check(
        vp.url == 'https://cdn.example.net/v/index.m3u8?token=xhr' &&
            vp.headers['X-Cdn-Auth'] == 'sig-variant' &&
            !vp.isPrimary &&
            vp.score > 0,
        '同条目变体带自定义精确头时优先于空头主地址');
    final summary = item.debugCandidateSummary();
    check(
        summary.contains('primary:') &&
            summary.contains('variant:') &&
            summary.contains('/xhr/') &&
            summary.contains('x-cdn-auth(len=11,fp=') &&
            !summary.contains('sig-variant'),
        '候选摘要带 URL 尾段 / 来源 / 精确头指纹，不打印头值');
  }

  stdout.writeln('=== 3. 通用取址器：flashvars 配方（原 P0 的 rule34video 逻辑） ===');
  {
    final calls = <String>[];
    final stale = MediaSource.parse(
      url: 'https://cdn.example.com/get_file/1/a/720p.mp4/?v-acctoken=old',
      title: '示例标题',
      referer: 'https://site.example/video/1/',
      headers: const <String, String>{'X-Keep': 'yes'},
      formatHint: MediaFormatHint.progressive,
    );
    const html = '<html><script>var flashvars = {'
        "'video_url': 'https://cdn.example.com/get_file/1/a/720p.mp4/?v-acctoken=new&t=1',"
        "'video_url_text': '720p', video_title: 'T'};</script></html>";
    final fresh = await MediaUrlRefresher.instance.refresh(
      stale,
      reason: MediaRefreshReason.forbidden,
      fetcher: (url, headers) async {
        calls.add(url);
        return const MediaTextResponse(status: 200, body: html);
      },
    );
    check(calls.length == 1 && calls.single == stale.referer,
        '刷新只回来源页取一次 flashvars');
    check(fresh != null && fresh.url.contains('v-acctoken=new'),
        '换出同文件名的新 token 地址');
    check(
        fresh?.customHeaders['X-Keep'] == 'yes' &&
            fresh?.referer == stale.referer &&
            fresh?.title == '示例标题',
        '换址保留鉴权头 / 来源页 / 标题');

    final unchanged = await MediaUrlRefresher.instance.refresh(
      stale,
      fetcher: (url, headers) async => MediaTextResponse(
        status: 200,
        body: html.replaceAll('v-acctoken=new&t=1', 'v-acctoken=old'),
      ),
    );
    check(unchanged == null, '新地址与旧地址相同视为没换到，不触发重试');
    final failed = await MediaUrlRefresher.instance.refresh(
      stale,
      fetcher: (url, headers) async => const MediaTextResponse(
        status: 403,
        body: 'Forbidden',
      ),
    );
    check(failed == null, '来源页取不到（403）返回 null，交给原错误流程');
    check(
      await MediaUrlRefresher.instance.refresh(
            MediaSource.parse(url: 'https://cdn.example.com/v.mp4'),
            fetcher: (url, headers) async => const MediaTextResponse(
              status: 200,
              body: html,
            ),
          ) ==
          null,
      '没有 v-acctoken / 来源页的来源不做 flashvars 刷新',
    );
  }

  stdout.writeln('=== 4. 通用取址器：iwara 配方 ===');
  {
    final requested = <String>[];
    final stale = MediaSource.parse(
      url:
          'https://acheron.iwara.tv/view?hash=old&filename=f_720.mp4&expires=1',
      title: '示例',
      referer: 'https://www.iwara.tv/video/abc123/title',
      formatHint: MediaFormatHint.progressive,
    );
    final fresh = await MediaUrlRefresher.instance.refresh(
      stale,
      fetcher: (url, headers) async {
        requested.add(url);
        if (url == 'https://api.iwara.tv/video/abc123') {
          return const MediaTextResponse(
            status: 200,
            body: '{"id":"abc123","fileUrl":"https://filesq.iwara.tv/file/x"}',
          );
        }
        if (url == 'https://filesq.iwara.tv/file/x') {
          return const MediaTextResponse(
            status: 200,
            body:
                '[{"name":"720","src":{"view":"//acheron.iwara.tv/view?hash=new&filename=f_720.mp4&expires=99"}}]',
          );
        }
        return null;
      },
    );
    check(
      requested.length == 2 &&
          requested[0] == 'https://api.iwara.tv/video/abc123' &&
          requested[1] == 'https://filesq.iwara.tv/file/x',
      '按 api → fileUrl → sources 顺序取址',
    );
    check(fresh != null && fresh.url.contains('hash=new'), '换出同分辨率的新 view 地址');
    final notIwara = await MediaUrlRefresher.instance.refresh(
      MediaSource.parse(
        url: 'https://cdn.example.com/v.mp4',
        referer: 'https://www.iwara.tv/video/abc123/title',
        formatHint: MediaFormatHint.progressive,
      ),
      fetcher: (url, headers) async {
        requested.add('unexpected');
        return null;
      },
    );
    check(notIwara == null && !requested.contains('unexpected'),
        '非 iwara /view 地址不走 iwara 配方');
  }

  stdout.writeln('=== 5. 有效期提示（供 P2 提前换址） ===');
  {
    final secs = DateTime.utc(2030, 1, 1, 0, 0, 10);
    final expSec = signedUrlExpiry(Uri.parse(
        'https://cdn.example/v.m3u8?Expires=${secs.millisecondsSinceEpoch ~/ 1000}&Signature=abc'));
    check(expSec == secs, 'Expires 秒级时间戳可解析');
    final ms = secs.millisecondsSinceEpoch;
    final expMs =
        signedUrlExpiry(Uri.parse('https://cdn.example/v.m3u8?expires=$ms'));
    check(expMs == secs, '毫秒级时间戳可解析');
    String b64(Map<String, dynamic> m) =>
        base64Url.encode(utf8.encode(jsonEncode(m))).replaceAll('=', '');
    final jwt = '${b64({'alg': 'HS256'})}.${b64({'exp': ms ~/ 1000})}.sig';
    final expJwt =
        signedUrlExpiry(Uri.parse('https://cdn.example/v.m3u8?token=$jwt'));
    check(expJwt == secs, 'JWT 形态的 token 也能读出 exp');
    check(
        signedUrlExpiry(Uri.parse('https://cdn.example/v.m3u8?sig=abc')) ==
            null,
        '读不到有效期返回 null（不做无依据的预刷新）');
    final remaining = signedUrlRemaining(
      Uri.parse(
          'https://cdn.example/v.m3u8?expires=${secs.millisecondsSinceEpoch ~/ 1000}'),
      now: DateTime.utc(2030, 1, 1, 0, 0, 4),
    );
    check(remaining == const Duration(seconds: 6), 'signedUrlRemaining 计算剩余寿命');
  }

  stdout.writeln('=== 6. 槽位改写：刷新后能定位同一个分片 / 密钥 / 子清单 ===');
  {
    final master = '#EXTM3U\n'
        '#EXT-X-STREAM-INF:BANDWIDTH=1000\n'
        '720p.m3u8?token=old\n'
        '#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="a",URI="audio.m3u8?token=old"\n';
    final m = rewritePlaylistUrisSlotted(
      master,
      Uri.parse('https://cdn.example/v/master.m3u8?token=old'),
      'https://www.example/watch',
      (path, abs, ref, slot) => 'P($path|$slot)',
    );
    check(m.isMaster, '含 #EXT-X-STREAM-INF 且无 #EXTINF 识别为 master');
    check(
        m.slots['child:0'] == 'https://cdn.example/v/720p.m3u8?token=old' &&
            m.slots['child:1'] == 'https://cdn.example/v/audio.m3u8?token=old',
        'master 变体与独立音轨各自拿到 child 槽位');
    check(
        m.text.contains('P(/hls|child:0)') &&
            m.text.contains('P(/hls|child:1)'),
        '改写输出带同一槽位，代理可拼出子链');

    const media = '#EXTM3U\n'
        '#EXT-X-MEDIA-SEQUENCE:10\n'
        '#EXT-X-KEY:METHOD=AES-128,URI="key.bin?k=old"\n'
        '#EXT-X-MAP:URI="init.mp4?m=old"\n'
        '#EXTINF:6,\n'
        'seg10.ts?s=old\n'
        '#EXT-X-DISCONTINUITY\n'
        '#EXT-X-KEY:METHOD=AES-128,URI="key2.bin?k=old"\n'
        '#EXTINF:6,\n'
        'seg11.ts?s=old\n'
        '#EXT-X-ENDLIST\n';
    const base = 'https://cdn.example/v/index.m3u8?sig=old';
    final md = rewritePlaylistUrisSlotted(
      media,
      Uri.parse(base),
      null,
      (path, abs, ref, slot) => 'P($path|$slot)',
    );
    check(
        md.slots['seg:10'] == 'https://cdn.example/v/seg10.ts?s=old' &&
            md.slots['seg:11'] == 'https://cdn.example/v/seg11.ts?s=old',
        '分片槽位按 #EXT-X-MEDIA-SEQUENCE + 序号编号，跨不连续点仍稳定');
    check(
        md.slots['key:0'] == 'https://cdn.example/v/key.bin?k=old' &&
            md.slots['key:1'] == 'https://cdn.example/v/key2.bin?k=old',
        '轮换密钥各自一个键槽位');
    check(md.slots['map:0'] == 'https://cdn.example/v/init.mp4?m=old',
        'init 段有独立 map 槽位，不占用分片序号');
    check(!md.isMaster, '含 #EXTINF 的是媒体播放列表');
    // 模拟刷新：新清单里所有签名都变了，按槽位仍找回“同一个”资源
    final freshMd = rewritePlaylistUrisSlotted(
      media
          .replaceAll('token=old', 'token=new')
          .replaceAll('sig=old', 'sig=new')
          .replaceAll('k=old', 'k=new')
          .replaceAll('m=old', 'm=new')
          .replaceAll('s=old', 's=new')
          .replaceAll('seg10.ts', 'hashA/seg10.ts')
          .replaceAll('seg11.ts', 'hashB/seg11.ts'),
      Uri.parse('https://cdn.example/v/index.m3u8?sig=new'),
      null,
      (path, abs, ref, slot) => abs,
    );
    check(freshMd.slots['seg:11']!.contains('hashB/seg11.ts?s=new'),
        '刷新后的 seg:11 指向新签名的同一分片');
    check(freshMd.slots['seg:10']!.contains('hashA/seg10.ts?s=new'),
        '刷新后的 seg:10 指向新签名的同一分片');
    final plain = rewritePlaylistUris(
      media,
      Uri.parse(base),
      null,
      (path, abs, ref) => path,
    );
    check(plain.split('\n').where((l) => l == '/seg').length == 2,
        '旧 rewritePlaylistUris 行为不变（按行返回 /seg）');
  }

  stdout.writeln('=== 7. 结构化失败记录 ===');
  {
    const forbidden = ProxyFailure(
      kind: ProxyFailureKind.http,
      target: 'https://cdn.example/v.m3u8',
      detail: '403 text/plain（cdn.example/v.m3u8）',
      statusCode: 403,
      contentType: 'text/plain',
    );
    check(forbidden.isForbidden && forbidden.statusCode == 403,
        'ProxyFailure 直接给出 403 判定，不再靠正则猜错误文本');
    const timeout = ProxyFailure(
      kind: ProxyFailureKind.transport,
      target: 'https://cdn.example/v.m3u8',
      detail: '超时',
    );
    check(!timeout.isForbidden && timeout.statusCode == null, '传输失败不会被误判为 403');
  }

  stdout.writeln('=== 8. 页面中继协议（P3 WebViewRelay） ===');
  {
    final sent = <String>[];
    final okDiags = <String>[];
    late final WebViewRelay relay;
    relay = WebViewRelay((js) async {
      sent.add(js);
      if (!js.contains('__nerelictRelayStart(')) return;
      final match = RegExp(r'"id":(\d+)').firstMatch(js);
      if (match == null) return;
      final id = int.parse(match.group(1)!);
      scheduleMicrotask(() {
        relay.onMessage(jsonEncode(<String, dynamic>{
          't': 'relay',
          'id': id,
          'k': 'attempt',
          'label': 'same-origin',
          'outcome': 'HTTP 206 (accepted)',
        }));
        relay.onMessage(jsonEncode(<String, dynamic>{
          't': 'relay',
          'id': id,
          'k': 'head',
          'status': 206,
          'url': 'https://cdn.example/v.mp4',
          'headers': <String, String>{
            'content-type': 'video/mp4',
            'content-range': 'bytes 0-5/10',
          },
        }));
        relay.onMessage(jsonEncode(<String, dynamic>{
          't': 'relay',
          'id': id,
          'k': 'chunk',
          'seq': 0,
          'b': base64Encode(<int>[0, 1, 2]),
        }));
        relay.onMessage(jsonEncode(<String, dynamic>{
          't': 'relay',
          'id': id,
          'k': 'chunk',
          'seq': 1,
          'b': base64Encode(<int>[3, 4, 5]),
        }));
        relay.onMessage(jsonEncode(<String, dynamic>{
          't': 'relay',
          'id': id,
          'k': 'end',
        }));
      });
    }, onDiagnostic: okDiags.add);
    final response = await relay.fetch(
      'https://cdn.example/v.mp4',
      const <String, String>{'X-Test': '1'},
      range: 'bytes=0-5',
      credentials: 'same-origin',
    );
    check(response != null && response.status == 206,
        '中继返回 fetch 的状态码（不经 dart:io）');
    check(response?.headers['content-range'] == 'bytes 0-5/10',
        '中继透传响应头（Content-Range 等）');
    final body = response == null
        ? const <int>[]
        : await response.body.fold<List<int>>(<int>[], (a, b) => a..addAll(b));
    check(body.join(',') == '0,1,2,3,4,5', 'base64 分块按序还原为原始字节');
    await Future<void>.delayed(const Duration(milliseconds: 10));
    check(
        sent.any(
            (js) => js.contains('__nerelictRelayAck(') && js.contains(', 1)')),
        '收到分块后逐块 ACK，给 JS 侧背压');
    check(
        sent.first.contains('"range":"bytes=0-5"') &&
            sent.first.contains('"X-Test":"1"') &&
            sent.first.contains('"credentials":"same-origin"'),
        '启动消息带上 Range、观测到的鉴权头与原凭据模式');
    check(
      okDiags.any((d) =>
          d.contains('中继请求 host=cdn.example') &&
          d.contains('x-test(len=1,fp=') &&
          !d.contains('"X-Test"') &&
          !d.contains('X-Test')),
      '中继启动日志记 host、头名与自定义头指纹（长度 + FNV），不记头值',
    );
    check(
      okDiags.any((d) =>
          d.contains('中继尝试 host=cdn.example') &&
          d.contains('same-origin => HTTP 206 (accepted)')),
      '每一轮组合的尝试结果（HTTP 状态 / 错误）单独进日志，不被最后一条掩盖',
    );

    // 响应头之前失败：fetch 返回 null（代理可回退原栈）
    final relayDiags = <String>[];
    var failStarts = 0;
    late WebViewRelay failing;
    failing = WebViewRelay((js) async {
      if (js.contains('__nerelictRelayStart(')) failStarts++;
      final m = RegExp(r'"id":(\d+)').firstMatch(js);
      if (js.contains('__nerelictRelayStart(') && m != null) {
        scheduleMicrotask(() {
          failing.onMessage(jsonEncode(<String, dynamic>{
            't': 'relay',
            'id': int.parse(m.group(1)!),
            'k': 'err',
            'message': 'Failed to fetch',
          }));
        });
      }
    }, onDiagnostic: relayDiags.add);
    check(await failing.fetch('https://cdn.example/x', const {}) == null,
        '响应头之前中继失败返回 null，不抛异常打断回源');
    check(
        relayDiags.isNotEmpty &&
            relayDiags.last.contains('cdn.example') &&
            relayDiags.last.contains('Failed to fetch') &&
            failing.lastDiagnostic == relayDiags.last,
        '中继失败带 host 与 JS 原因的诊断，供日志 / 错误卡展示');
    final startsAfterFail = failStarts;
    check(
      await failing.fetch('https://cdn.example/y.m3u8', const {}) == null &&
          failStarts == startsAfterFail &&
          relayDiags.any((d) => d.contains('冷却中')),
      '响应头前失败按 host 冷却，ExoPlayer 重试期间不重复打多种组合',
    );
    failing.clearUnavailableHosts();
    await failing.fetch('https://cdn.example/z.m3u8', const {});
    check(failStarts == startsAfterFail + 1, '手动“用网页方式重试”清冷却后会重新发起中继');

    final script = kWebViewRelayJs;
    check(
      script.contains("addMode('same-origin')") &&
          script.contains("addMode('omit')") &&
          script.contains("addMode('include')") &&
          script.contains('credentials: mode') &&
          script.contains('var attempts = [];') &&
          script.contains("name: '+minimal'") &&
          script.contains("tried.join('|')") &&
          script.contains('function reportAttempt(') &&
          script.contains("k: 'attempt'") &&
          script.contains("'HTTP ' + res.status + ' (accepted)'") &&
          script.contains("'HTTP ' + res.status + ' (next)'") &&
          script.contains("'; origin=' + pageOrigin") &&
          script.contains('window === window.top') &&
          script.contains('ReadableStream') == false &&
          script.contains('res.body.getReader()') &&
          script.contains('__nerelictRelayAck') &&
          script.contains('__nerelictRelayAbort'),
      '中继 JS：凭据模式 × 额外头 / 空头组合逐个尝试，失败记录 origin / top / tried',
    );
    check(
        !script.contains('document.cookie') && !script.contains('localStorage'),
        '中继 JS 不主动读取页面存储，只用 fetch 自带会话');
    check(
        relayKeepAliveInvokeJs(true)
                .contains('window.__ssRelayKeepAlive(true)') &&
            relayKeepAliveInvokeJs(false)
                .contains('window.__ssRelayKeepAlive(false)') &&
            kRelayKeepAliveJs.contains('el.__ssRelayPrevMuted'),
        '静音保活脚本可开 / 关，并还原接管前的静音状态');
    const corsRaw = "Access to fetch at "
        "'https://cdn.example/v/0123456789abcdef0123456789abcdef.m3u8?token=supersecrettoken' "
        "from origin 'https://www.example.com' has been blocked by CORS policy: "
        "No 'Access-Control-Allow-Origin' header is present.";
    final corsLine = consoleMessageForLog(corsRaw);
    check(
      corsLine != null &&
          corsLine.contains('CORS policy') &&
          corsLine.contains('https://cdn.example/…') &&
          corsLine.contains('https://www.example.com/…') &&
          !corsLine.contains('supersecrettoken') &&
          !corsLine.contains('0123456789abcdef') &&
          !corsLine.contains('.m3u8'),
      '控制台 CORS 错误保留原因，签名 URL 只留 host（路径 / token 全部脱敏）',
    );
    check(
      consoleMessageForLog('Refused to connect to x because it violates the '
                  'Content Security Policy directive: connect-src') !=
              null &&
          consoleMessageForLog('hello world, normal log') == null &&
          consoleMessageForLog('plain failure without keywords',
                  isError: true) !=
              null,
      '控制台只保留 error 级或 CORS / CSP 相关行，普通日志丢弃',
    );
    final headDigest = describeHeadersForLog(<String, String>{
      'Authorization': 'Bearer test-token',
      'Origin': 'https://www.example.com',
      'X-Cdn-Auth': 'token-1',
    });
    check(
      headDigest.contains('authorization(len=') &&
          headDigest.contains('x-cdn-auth(len=7,fp=') &&
          headDigest.contains('origin') &&
          !headDigest.contains('test-token') &&
          !headDigest.contains('token-1') &&
          logFingerprint('token-1') == logFingerprint('token-1') &&
          logFingerprint('token-1') != logFingerprint('token-2'),
      '请求头指纹：自定义头给长度 + 稳定 FNV（可比较是否换了值），值不入日志',
    );
  }

  stdout.writeln('=== 9. 接线与源码护栏 ===');
  {
    final player = read('lib/ui/player_page.dart');
    final proxy = read('lib/services/streaming_proxy.dart');
    final session = read('lib/services/browser_session.dart');
    final sniffer = read('lib/services/sniffer_js.dart');
    final store = read('lib/services/sniff_store.dart');
    final main = read('lib/main.dart');
    final app = read('lib/state/app_state.dart');
    check(
        player.contains('MediaUrlRefresher.instance.refresh(') &&
            player.contains('MediaRefreshReason.beforePlayback') &&
            player.contains('MediaRefreshReason.forbidden'),
        '播放页：起播前 JIT 取址 + 403 回源换址都经 MediaUrlRefresher');
    check(
        app.contains('_downloadLooksForbidden(') &&
            app.contains('retriedAfterRefresh') &&
            app.contains('MediaRefreshReason.forbidden') &&
            app.contains('resume: resume || retriedAfterRefresh'),
        '下载器：启动 / 续传前取址，途中 401/403 再按配方换址并续传重跑一次');
    check(
      player.contains('_refreshSourceThenRetry') &&
          player.indexOf('_refreshSourceThenRetry(message)') <
              player.indexOf('PlaybackFallbackAction.fallbackDirect'),
      '播放页：403 先换址，再谈回退直连',
    );
    check(
      player.contains('retryFetcher = _relayFetcher()') == false &&
          player.contains('relayFetcher = _relayFetcher()') &&
          player.contains('relayFetcher: relayFetcher'),
      '播放页：页面中继作为代理的 relayFetcher 注入',
    );
    check(
        player.contains('credentials: mode') &&
            player.contains('_relayCredentials') &&
            app.contains('credentialsByOrigin: credentialsByOrigin') &&
            read('lib/models/sniffed_media.dart')
                .contains('credentialsByOriginFor(') &&
            sniffer.contains(
                "credentials: this.withCredentials ? 'include' : 'same-origin'") &&
            sniffer.contains('init.credentials'),
        '凭据模式：嗅探记录 fetch/XHR 的原 credentials，播放请求按 origin 传给中继');
    check(
        player.contains('_retryViaWebViewRelay(') &&
            player.contains('await _setRelayKeepAlive(true)') &&
            player.contains('setRelayKeepAlive(false)') &&
            session.contains('Future<void> setRelayKeepAlive(bool on)') &&
            session.contains('relayKeepAliveInvokeJs(on)'),
        '中继前让来源页静音保活，失败 / 关播放器时释放并还原静音');
    check(
        player.contains('_relayRetryAction') &&
            player.contains('onRelayRetry: _relayRetryAction') &&
            read('lib/ui/player_error_view.dart').contains('onRelayRetry') &&
            read('lib/ui/player_error_view.dart').contains('用网页方式重试'),
        '错误卡提供第二个动作“用网页方式重试”，只要求源标签仍可用');
    check(
        player.contains('_relayDiagnostic()') &&
            player.contains('中继：') &&
            read('lib/services/webview_relay.dart')
                .contains('lastDiagnostic') &&
            proxy.contains('relay upstream') &&
            proxy.contains('relay unavailable'),
        '中继失败原因进日志 / 错误卡（host、状态码、尝试过的凭据模式）');
    check(
      proxy.contains('Future<MediaSource?> _refreshSessionSource(') &&
          proxy.contains('state.inFlight') &&
          proxy.contains('_freshTargetFor(') &&
          proxy.contains('_resolveChain(') &&
          proxy.contains('rewritePlaylistUrisSlotted(') &&
          proxy.contains('refreshMinInterval') &&
          proxy.contains('maxRefreshFailureStreak') &&
          proxy.contains('signedUrlExpiry(source.uri)'),
      '代理 P2：单飞换址 / 槽位重解析 / 限速与失败闸门 / TTL 提示',
    );
    check(
      session.contains("'RelayChannel'") &&
          session.contains('WebViewRelay(') &&
          session.contains('bool get relayReady'),
      'BrowserSession 挂 RelayChannel 与 WebViewRelay',
    );
    check(
      sniffer.contains('fanoutFrames') &&
          sniffer.contains('w.__ssSniffSource') &&
          session.contains('window.__ssSniffSource = '),
      '嗅探：同源 iframe 扇出注入，page 取子框架自身地址',
    );
    check(
      sniffer.contains('withOrigin: true') &&
          sniffer.contains("var withOrigin = { Origin: pageOrigin };"),
      '嗅探：跨域 fetch / XHR 补记浏览器必然发送的 Origin',
    );
    check(
      store.contains('_capturedHeadersFor') &&
          store.contains('canonicalOriginKey(owner)') &&
          read('lib/models/sniffed_media.dart').contains('headersByOriginFor('),
      '嗅探存储：按观测时的目标 origin 绑定头，并提供整张 origin 表',
    );
    check(main.contains('installNativeMediaRefresh()'), '启动时注入原生文本 fetcher');
    check(
      read('lib/services/streaming_proxy.dart')
              .contains('_relayFetchers[sessionId]') &&
          proxy.contains('relayFetcher'),
      '代理：页面中继按播放会话隔离',
    );
    check(
      player.contains(
              "'forbidden on native stacks, retry via webview relay'") &&
          player.contains("'native stacks failed, retry via webview relay'") &&
          player.contains('if (!_relayTried && _canUseWebViewRelay)'),
      '播放页：代理与直连失败（403 / 超时 / 挑战）即试中继，自动只一次，手动可再试',
    );
    check(
      read('android/app/src/main/kotlin/com/nerelict/nerelict/MainActivity.kt')
              .contains('NATIVE_HTTP_STREAM_CHANNEL') &&
          !session.contains('clearCache()'),
      '未触碰原生 HTTP 通道契约；关标签清理路径保持原护栏',
    );
    check(
        session.contains("logD('WebConsole'") &&
            session.contains('consoleMessageForLog(') &&
            session.contains('setOnConsoleMessage(') &&
            read('lib/services/webview_console_log.dart').contains('cors') &&
            read('lib/services/webview_console_log.dart')
                .contains('connect-src'),
        'WebView 控制台错误进日志：CORS / CSP / 混合内容关键词过滤，URL 与 token 脱敏');
    check(
        read('lib/services/webview_relay.dart').contains('hostCooldown') &&
            read('lib/services/webview_relay.dart')
                .contains('_unavailableHosts') &&
            read('lib/services/webview_relay.dart')
                .contains('clearUnavailableHosts()') &&
            player.contains('clearUnavailableHosts()') &&
            read('lib/services/webview_relay.dart').contains('中继请求 host=') &&
            read('lib/services/webview_relay.dart').contains('headers='),
        '中继按 host 冷却（手动重试可清），失败不再被 ExoPlayer 每轮重试放大；启动日志只记头名');
    check(
        sniffer.contains('function currentGen()') &&
            !sniffer.contains('var GEN = window.__ssGen') &&
            sniffer.contains('gen: currentGen()') &&
            sniffer.contains('w.__ssGen = currentGen()') &&
            session.contains('generation == 0 || generation == pageGeneration'),
        '文档开始嗅探：代次在发消息 / 扇出时现读，早期 gen=0 记录按当前页接收');
    final earlyHooks = read('lib/services/webview_early_hooks.dart');
    final tabsPage = read('lib/ui/browser_windows_page.dart');
    final activity = read(
        'android/app/src/main/kotlin/com/nerelict/nerelict/MainActivity.kt');
    final gradle = read('android/app/build.gradle.kts');
    check(
        earlyHooks.contains("MethodChannel('com.nerelict/webview_hooks')") &&
            earlyHooks.contains("'installDocumentStart'") &&
            earlyHooks.contains('sniffer_js.dart') &&
            tabsPage.contains('WebViewEarlyHooks.install()') &&
            activity.contains('WebViewCompat.addDocumentStartJavaScript') &&
            activity.contains('WebViewFeature.DOCUMENT_START_SCRIPT') &&
            activity.contains('collectWebViews(') &&
            activity.contains('earlyHookedWebViews') &&
            gradle.contains('androidx.webkit:webkit:1.15.0'),
        '原生 document-start 注入：decorView 递归找 WebView、WeakHashMap 去重、注册后的新文档才生效，失败回退旧注入');
    final reqLine = describeSniffRequestForLog(
      requestUrl: 'https://yd-jhph-hls.bustvg.cn/v/index.m3u8?token=old',
      effectiveUrl: 'https://yd-jhph-hls.bustvg.cn/v/index.m3u8?token=new',
      headers: const <String, String>{
        'X-Cdn-App': 'web',
        'X-Cdn-Auth': 'abcdef0123456789abcdef0123456789',
        'Origin': 'https://91porna.com',
      },
      from: 'xhr',
      pageUrl: 'https://91porna.com/video/1',
      frameOrigin: 'https://91porna.com',
      top: true,
      early: true,
      manifest: true,
    );
    final reqCross = describeSniffRequestForLog(
      requestUrl: 'https://api.example.com/play?id=1',
      effectiveUrl: 'https://cdn.example.net/v/index.m3u8?sig=2',
      headers: const <String, String>{},
      from: 'fetch',
      pageUrl: 'https://www.example.com/watch',
      frameOrigin: 'https://frame.example.com',
      top: false,
      early: false,
      manifest: true,
      crossOriginRedirect: true,
    );
    check(
        reqLine.contains('from=xhr kind=playlist effHost=yd-jhph-hls.bustvg.cn '
                'reqHost=yd-jhph-hls.bustvg.cn pageHost=91porna.com '
                'originHost=91porna.com top=1 early=1') &&
            reqLine.contains('x-cdn-app(len=3,fp=') &&
            reqLine.contains('x-cdn-auth(len=32,fp=') &&
            !reqLine.contains('abcdef0123456789') &&
            reqCross
                .contains('effHost=cdn.example.net reqHost=api.example.com') &&
            reqCross.contains(
                'pageHost=www.example.com originHost=frame.example.com') &&
            reqCross.contains('top=0 early=0 crossOriginRedirect=1') &&
            reqCross.contains('headers=(无)'),
        '嗅探请求摘要：from / kind / 目标与发起 host / page / frame origin / top / early / 重定向 / 头指纹');
    check(
        sniffer.contains("t: 'early'") &&
            sniffer.contains('var IS_TOP = false') &&
            sniffer.contains('top: IS_TOP') &&
            sniffer.contains('origin: FRAME_ORIGIN') &&
            sniffer.contains('early: EARLY') &&
            session.contains("type == 'early'") &&
            session.contains('early document-start script ran') &&
            session.contains('_logRequestRecord(data);') &&
            session.contains("logD('Sniff', 'req \$line')") &&
            session.contains('_sniffReqLogSeen.length >= 80') &&
            player.contains('origins=[\$originLines]'),
        '早期脚本回报执行 frame；请求记录按媒体 / 自定义头去重写 Sniff 日志（上限 80）；播放器开播记精确头 / origin 表指纹');
  }

  stdout.writeln('=== 10. 下载链路取流身份（0.11.0 批次 0） ===');
  {
    const primary = 'https://cdn.example.net/v/index.m3u8?token=1';
    const segUrl = 'https://seg.example.net/a.ts';
    final headersByOrigin = <String, Map<String, String>>{
      'https://cdn.example.net': <String, String>{
        'Origin': 'https://www.example.com',
        'X-Cdn-App': 'web',
        'X-Cdn-Auth': 'sig-primary-origin',
      },
      'https://seg.example.net': <String, String>{
        'Origin': 'https://www.example.com',
        'X-Cdn-Auth': 'sig-seg',
      },
    };
    final exact = <String, String>{
      'Origin': 'https://www.example.com',
      'X-Cdn-App': 'web',
      'X-Cdn-Auth': 'sig-exact',
    };
    final primaryHeaders = HeaderPolicy.authHeadersFor(
      targetUrl: primary,
      primaryUrl: primary,
      exactHeaders: exact,
      headersByOrigin: headersByOrigin,
    );
    check(
        primaryHeaders['X-Cdn-Auth'] == 'sig-exact' &&
            primaryHeaders['X-Cdn-App'] == 'web',
        '同 origin：目标请求用主地址精确头覆盖 origin 观测头');
    final segHeaders = HeaderPolicy.authHeadersFor(
      targetUrl: segUrl,
      primaryUrl: primary,
      exactHeaders: exact,
      headersByOrigin: headersByOrigin,
    );
    check(
        segHeaders['X-Cdn-Auth'] == 'sig-seg' &&
            !segHeaders.containsKey('X-Cdn-App') &&
            segHeaders['Origin'] == 'https://www.example.com',
        '跨 origin 分片只用该 origin 自己的观测头，主地址精确头不跨域泄露');
    final otherHeaders = HeaderPolicy.authHeadersFor(
      targetUrl: 'https://other.example.net/a.ts',
      primaryUrl: primary,
      exactHeaders: exact,
      headersByOrigin: headersByOrigin,
    );
    check(otherHeaders.isEmpty, '未观测 origin 不发送页面鉴权头');
    final legacyHeaders = HeaderPolicy.authHeadersFor(
      targetUrl: segUrl,
      primaryUrl: primary,
      exactHeaders: exact,
      headersByOrigin: const <String, Map<String, String>>{},
    );
    check(
        legacyHeaders['X-Cdn-Auth'] == 'sig-exact' &&
            legacyHeaders['X-Cdn-App'] == 'web',
        '旧任务 / 手动调用无 origin 表时保留原行为：精确头照旧对所有目标生效');

    final creds = HeaderPolicy.sanitizeCredentialsByOrigin(<String, String>{
      'https://cdn.example.net': 'same-origin',
      'https://seg.example.net:443': 'INCLUDE',
      'https://bad.example': 'bad-mode',
      'not-a-url': 'include',
    });
    check(
        creds.length == 2 &&
            creds['https://cdn.example.net:443'] == 'same-origin' &&
            creds['https://seg.example.net:443'] == 'include',
        '凭据模式表归一 origin / 小写并丢弃非法模式');

    final task = DownloadTask(id: 't1', url: primary, title: 'demo')
      ..requestHeaders = HeaderPolicy.sanitize(exact)
      ..headersByOrigin = HeaderPolicy.sanitizeByOrigin(headersByOrigin)
      ..credentialsByOrigin = creds;
    final raw = jsonDecode(jsonEncode(task.toJson())) as Map<String, dynamic>;
    final restored = DownloadTask.fromJson(raw);
    final cdnOrigin = canonicalOriginKey('https://cdn.example.net');
    final segOrigin = canonicalOriginKey('https://seg.example.net');
    check(
        restored != null &&
            restored.requestHeaders['X-Cdn-Auth'] == 'sig-exact' &&
            restored.headersByOrigin[cdnOrigin]?['X-Cdn-Auth'] ==
                'sig-primary-origin' &&
            restored.headersByOrigin[segOrigin]?['X-Cdn-Auth'] == 'sig-seg' &&
            restored.credentialsByOrigin[cdnOrigin] == 'same-origin',
        'DownloadTask 持久化精确头 / origin 头表 / 凭据模式，恢复后身份不丢');
    final legacy = DownloadTask.fromJson(<String, dynamic>{
      'id': 'old',
      'url': primary,
      'title': 'old',
      'status': 'paused',
    });
    check(
        legacy != null &&
            legacy.requestHeaders.isEmpty &&
            legacy.headersByOrigin.isEmpty &&
            legacy.credentialsByOrigin.isEmpty,
        '旧任务 JSON 无新字段时向前兼容（默认空表）');

    final sheet = read('lib/ui/sniff_sheet.dart');
    final picker = read('lib/ui/variant_picker.dart');
    final downloader = read('lib/services/hls_downloader.dart');
    final app = read('lib/state/app_state.dart');
    final taskFile = read('lib/models/download_task.dart');
    check(
        sheet.contains('_pickDownloadCandidate(') &&
            sheet.contains('store.preferredPlaybackFor(media)') &&
            sheet.contains(
                'headersByOrigin: item.headersByOriginFor(candidate.url)') &&
            sheet.contains(
                'credentialsByOrigin: item.credentialsByOriginFor(candidate.url)') &&
            sheet
                .contains('_pickDownloadCandidate(widget.store, m, \'batch\')'),
        '嗅探面板单个 / 批量下载都选中带精确头的候选并带 origin 头表 / 凭据模式');
    check(
        picker.contains('headersByOrigin: headersByOrigin') &&
            picker.contains('credentialsByOrigin: credentialsByOrigin') &&
            picker.contains('headersByOrigin: headersByOrigin,') &&
            app.contains('..headersByOrigin = HeaderPolicy.sanitizeByOrigin') &&
            app.contains('..credentialsByOrigin =') &&
            app.contains('headersByOrigin: headersByOrigin,') &&
            taskFile.contains("'headersByOrigin': headersByOrigin") &&
            taskFile.contains("'credentialsByOrigin': credentialsByOrigin"),
        '任务入队 / 清晰度探测 / 持久化均传递候选身份');
    check(
        downloader
                .contains('_taskAuthHeaders(DownloadTask task, String url)') &&
            downloader.contains('HeaderPolicy.authHeadersFor(') &&
            downloader.contains('_taskAuthHeaders(task, task.url)') &&
            downloader.contains('_taskAuthHeaders(task, url)') &&
            RegExp(r'_taskAuthHeaders\(task, url\)')
                    .allMatches(downloader)
                    .length >=
                4 &&
            downloader.contains('headersByOrigin: task.headersByOrigin') &&
            downloader.contains('headersByOrigin: headersByOrigin,') &&
            downloader.contains('exactHeaders: headers,') &&
            downloader.contains('_minimalHeaders(referer, extra)') &&
            downloader.contains('_fetchTextViaClient(url, referer, extra)') &&
            downloader
                .contains('_fetchBytesViaClient(url, referer, range, extra)'),
        'HlsDownloader 直链 / 清单 / 分片 / probeMaster / 原生与 dart:io 兜底都按目标 URL 带精确头 + origin 表');
  }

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
