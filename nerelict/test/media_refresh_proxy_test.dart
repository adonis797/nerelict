// 0.10.7 集成回归：真实本地 HTTP 服务上验证
// P1 按目标 origin 回放身份、P2 代理内透明换址（渐进式 / HLS 槽位链 /
// 单飞 / TTL 预刷新 / 连续失败闸门）、P3 页面中继 fetcher 注入。
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:nerelict/services/media_source.dart';
import 'package:nerelict/services/media_url_refresh.dart';
import 'package:nerelict/services/streaming_proxy.dart';

typedef _Handler = Future<void> Function(HttpRequest request);

class _Server {
  _Server(this.server);

  final HttpServer server;
  final List<HttpRequestRecord> requests = <HttpRequestRecord>[];

  String get origin => 'http://127.0.0.1:${server.port}';

  static Future<_Server> start(_Handler handler) async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final result = _Server(server);
    server.listen((request) async {
      result.requests.add(
        HttpRequestRecord(
          method: request.method,
          path: request.uri.path,
          query: Map<String, String>.of(request.uri.queryParameters),
          headers: <String, String>{
            for (final name in <String>[
              'authorization',
              'x-a',
              'x-cdn',
              'x-only',
              'origin',
              'referer',
              'range',
              'cookie',
            ])
              if (request.headers.value(name) != null)
                name: request.headers.value(name)!,
          },
        ),
      );
      try {
        await handler(request);
      } catch (error) {
        try {
          request.response.statusCode = 500;
          request.response.write('handler error: $error');
          await request.response.close();
        } catch (_) {}
      }
    });
    return result;
  }
}

class HttpRequestRecord {
  HttpRequestRecord({
    required this.method,
    required this.path,
    required this.query,
    required this.headers,
  });

  final String method;
  final String path;
  final Map<String, String> query;
  final Map<String, String> headers;
}

class _Reply {
  _Reply(this.status, this.bytes, this.body, this.headers);

  final int status;
  final Uint8List bytes;
  final Stream<List<int>> body;
  final Map<String, String> headers;
}

Future<_Reply> _get(
  String url, {
  String method = 'GET',
  Map<String, String> headers = const <String, String>{},
}) async {
  final client = HttpClient();
  try {
    final request = await client.openUrl(method, Uri.parse(url));
    headers.forEach(request.headers.set);
    final response = await request.close();
    final builder = BytesBuilder(copy: false);
    await for (final chunk in response) {
      builder.add(chunk);
    }
    return _Reply(
      response.statusCode,
      builder.takeBytes(),
      const Stream<List<int>>.empty(),
      <String, String>{
        if (response.headers.contentType != null)
          'content-type': response.headers.contentType.toString(),
        if (response.headers.value(HttpHeaders.contentRangeHeader) != null)
          'content-range':
              response.headers.value(HttpHeaders.contentRangeHeader)!,
      },
    );
  } finally {
    client.close(force: true);
  }
}

Future<void> _writeBytes(
  HttpResponse response,
  List<int> bytes, {
  ContentType? type,
  int status = 200,
}) async {
  response.statusCode = status;
  if (type != null) response.headers.contentType = type;
  response.headers.contentLength = bytes.length;
  response.add(bytes);
  await response.close();
}

Future<void> _withProxy(
    Future<void> Function(StreamingProxy proxy) body) async {
  final temp = await Directory.systemTemp.createTemp('nerelict_refresh_test_');
  final proxy = StreamingProxy.instance;
  final savedCookieResolver = proxy.cookieResolver;
  final savedCookieInvalidator = proxy.cookieInvalidator;
  final savedCacheRoot = proxy.cacheRootResolver;
  final savedNativeFetcher = proxy.nativeFetcher;
  final savedRefresher = proxy.mediaRefresher;
  final savedTextFetcher = proxy.refreshTextFetcher;
  final savedMinInterval = proxy.refreshMinInterval;
  final savedMaxStreak = proxy.maxRefreshFailureStreak;
  final savedMargin = proxy.refreshProactiveMargin;
  final savedClock = proxy.clock;
  proxy
    ..cacheRootResolver = (() async => temp)
    ..cookieResolver = ((_) async => 'sid=test-cookie')
    ..cookieInvalidator = ((_) {})
    ..cacheSegments = true
    ..nativeFetcher = null
    ..mediaRefresher = null
    ..refreshTextFetcher = null
    ..refreshMinInterval = const Duration(milliseconds: 800)
    ..maxRefreshFailureStreak = 2
    ..refreshProactiveMargin = const Duration(seconds: 3)
    ..clock = () => DateTime.now().toUtc();
  try {
    await body(proxy);
  } finally {
    try {
      await proxy.clearCache();
    } catch (_) {}
    await proxy.stop();
    proxy
      ..cookieResolver = savedCookieResolver
      ..cookieInvalidator = savedCookieInvalidator
      ..cacheRootResolver = savedCacheRoot
      ..nativeFetcher = savedNativeFetcher
      ..mediaRefresher = savedRefresher
      ..refreshTextFetcher = savedTextFetcher
      ..refreshMinInterval = savedMinInterval
      ..maxRefreshFailureStreak = savedMaxStreak
      ..refreshProactiveMargin = savedMargin
      ..clock = savedClock
      ..cacheSegments = true;
    try {
      if (await temp.exists()) await temp.delete(recursive: true);
    } catch (_) {}
  }
}

List<String> _localLines(String text) => text
    .split('\n')
    .map((line) => line.trim())
    .where((line) => line.startsWith('http://127.0.0.1:'))
    .toList();

void main() {
  test('P1：清单与分片跨 CDN 子域时按目标 origin 回放各自的身份', () async {
    late _Server cdn;
    late _Server origin;
    cdn = await _Server.start((request) async {
      final res = request.response;
      if (request.uri.path == '/v/variant.m3u8') {
        final text = '#EXTM3U\n'
            '#EXT-X-TARGETDURATION:6\n'
            '#EXTINF:6,\n'
            'seg.ts?cdn=1\n'
            '#EXT-X-ENDLIST\n';
        await _writeBytes(
          res,
          utf8.encode(text),
          type: ContentType('application', 'vnd.apple.mpegurl'),
        );
        return;
      }
      if (request.uri.path == '/v/seg.ts') {
        await _writeBytes(res, utf8.encode('CDN-SEG'),
            type: ContentType.binary);
        return;
      }
      res.statusCode = 404;
      await res.close();
    });
    origin = await _Server.start((request) async {
      final res = request.response;
      if (request.uri.path == '/master.m3u8') {
        final text = '#EXTM3U\n'
            '#EXT-X-STREAM-INF:BANDWIDTH=1000\n'
            '${cdn.origin}/v/variant.m3u8?cdn=1\n';
        await _writeBytes(
          res,
          utf8.encode(text),
          type: ContentType('application', 'vnd.apple.mpegurl'),
        );
        return;
      }
      res.statusCode = 404;
      await res.close();
    });
    try {
      await _withProxy((proxy) async {
        final playback = await proxy.playbackUrl(
          MediaSource.parse(
            url: '${origin.origin}/master.m3u8?sig=1',
            referer: 'https://www.example.com/watch/1',
            headers: const <String, String>{
              'Authorization': 'Bearer origin-auth',
              'X-A': 'origin-only',
            },
            originHeaders: <String, Map<String, String>>{
              cdn.origin: const <String, String>{
                'X-CDN': 'cdn-observed',
                'Origin': 'https://www.example.com',
              },
              origin.origin: const <String, String>{
                'X-A': 'aggregate-stale',
                'X-Only': 'aggregate-observed',
              },
            },
          ),
        );
        final master = await _get(playback.url);
        expect(master.status, 200, reason: '源站清单应正常返回');
        final variantLine = _localLines(utf8.decode(master.bytes)).single;
        final variantQuery = Uri.parse(variantLine).queryParameters;
        expect(variantQuery['c'], 'child:0');
        expect(variantQuery['u'], '${cdn.origin}/v/variant.m3u8?cdn=1');
        expect(variantQuery['h'], isNotNull,
            reason: 'CDN origin 观测到过身份，子清单本地地址应带令牌');

        final variant = await _get(variantLine);
        expect(variant.status, 200, reason: 'CDN 子清单应经代理取回');
        final segmentLine = _localLines(utf8.decode(variant.bytes)).single;
        final segmentQuery = Uri.parse(segmentLine).queryParameters;
        expect(segmentQuery['c'], 'child:0/seg:0');
        expect(segmentQuery['u'], '${cdn.origin}/v/seg.ts?cdn=1');

        final segment = await _get(segmentLine);
        expect(segment.status, 200);
        expect(utf8.decode(segment.bytes), 'CDN-SEG');

        // 源站：带源站自己的头，没带 CDN 的观测头
        final originReq =
            origin.requests.firstWhere((r) => r.path == '/master.m3u8');
        expect(originReq.headers['authorization'], 'Bearer origin-auth');
        expect(originReq.headers['x-a'], 'origin-only');
        expect(originReq.headers['x-only'], 'aggregate-observed');
        expect(originReq.headers['x-cdn'], isNull);
        // CDN：带 CDN 自己的头，绝不能带源站的 Authorization / X-A
        expect(cdn.requests, hasLength(2));
        for (final req in cdn.requests) {
          expect(req.headers['x-cdn'], 'cdn-observed');
          expect(req.headers['origin'], 'https://www.example.com');
          expect(req.headers['authorization'], isNull);
          expect(req.headers['x-a'], isNull);
          expect(req.headers['x-only'], isNull);
          expect(req.headers['referer'], 'https://www.example.com/watch/1');
          expect(req.headers['cookie'], 'sid=test-cookie');
        }
      });
    } finally {
      await origin.server.close(force: true);
      await cdn.server.close(force: true);
    }
  });

  test('P2：渐进式直链 403 时在代理内换址并用原 Range 重试', () async {
    final media = <int>[10, 11, 12, 13, 14, 15, 16, 17];
    final server = await _Server.start((request) async {
      final res = request.response;
      final sig = request.uri.queryParameters['sig'];
      if (sig != 'new') {
        res.statusCode = 403;
        res.headers.contentType = ContentType.text;
        res.write('Request has expired');
        await res.close();
        return;
      }
      final range = request.headers.value('range');
      if (range == 'bytes=2-5') {
        res.statusCode = 206;
        res.headers.set('content-range', 'bytes 2-5/${media.length}');
        res.headers.contentType = ContentType('video', 'mp4');
        res.headers.contentLength = 4;
        res.add(media.sublist(2, 6));
        await res.close();
        return;
      }
      await _writeBytes(res, media, type: ContentType('video', 'mp4'));
    });
    try {
      await _withProxy((proxy) async {
        final reasons = <MediaRefreshReason>[];
        proxy.mediaRefresher = (source, {required reason}) async {
          reasons.add(reason);
          return source.withUrl('${server.origin}/media.mp4?sig=new');
        };
        final playback = await proxy.playbackUrl(
          MediaSource.parse(url: '${server.origin}/media.mp4?sig=old'),
        );
        final reply = await _get(
          playback.url,
          headers: const <String, String>{'Range': 'bytes=2-5'},
        );
        expect(reply.status, 206, reason: '换址成功后应把 206 交给播放器');
        expect(reply.bytes, media.sublist(2, 6));
        expect(reply.headers['content-range'], 'bytes 2-5/8');
        expect(reasons, <MediaRefreshReason>[MediaRefreshReason.forbidden]);
        final refreshes = server.requests
            .where((r) => r.path == '/media.mp4' && r.query['sig'] == 'new')
            .toList();
        expect(refreshes, hasLength(1));
        expect(refreshes.single.headers['range'], 'bytes=2-5',
            reason: '用新地址重试时 Range 必须原样保留');
        expect(proxy.failureForSession(playback.sessionId), isNull);
      });
    } finally {
      await server.server.close(force: true);
    }
  });

  test('P2：并发 403 只触发一次换址', () async {
    final gate = Completer<void>();
    final server = await _Server.start((request) async {
      final res = request.response;
      final sig = request.uri.queryParameters['sig'];
      if (sig != 'new') {
        res.statusCode = 403;
        res.headers.contentType = ContentType.text;
        res.write('Forbidden');
        await res.close();
        return;
      }
      await _writeBytes(res, utf8.encode('OK-$sig'), type: ContentType.binary);
    });
    try {
      await _withProxy((proxy) async {
        var refreshCalls = 0;
        proxy.mediaRefresher = (source, {required reason}) async {
          refreshCalls++;
          await gate.future;
          return source.withUrl('${server.origin}/v.mp4?sig=new');
        };
        final playback = await proxy.playbackUrl(
          MediaSource.parse(url: '${server.origin}/v.mp4?sig=old'),
        );
        final a = _get(playback.url);
        final b = _get(playback.url);
        // 让两个请求都先撞上旧地址的 403，再放行唯一一次换址
        await Future<void>.delayed(const Duration(milliseconds: 120));
        gate.complete();
        final replies = await Future.wait<_Reply>(<Future<_Reply>>[a, b]);
        expect(refreshCalls, 1, reason: '并发 403 共享同一个 inFlight 换址');
        expect(replies.map((r) => r.status), everyElement(200));
        expect(
            replies.map((r) => utf8.decode(r.bytes)), everyElement('OK-new'));
      });
    } finally {
      await server.server.close(force: true);
    }
  });

  test('P2：HLS 分片换址沿槽位链从新顶层清单找回同一个分片', () async {
    var active = 'old';
    final server = await _Server.start((request) async {
      final res = request.response;
      final parts = request.uri.pathSegments;
      final gen = parts.length > 1 ? parts[1] : '';
      final sig = request.uri.queryParameters['sig'];
      if (gen != active || sig != active) {
        res.statusCode = 403;
        res.headers.contentType = ContentType.text;
        res.write('Forbidden: token expired');
        await res.close();
        return;
      }
      if (parts.last == 'master.m3u8') {
        final text = '#EXTM3U\n'
            '#EXT-X-STREAM-INF:BANDWIDTH=1000\n'
            'variant.m3u8?sig=$gen\n';
        await _writeBytes(
          res,
          utf8.encode(text),
          type: ContentType('application', 'vnd.apple.mpegurl'),
        );
        return;
      }
      if (parts.last == 'variant.m3u8') {
        final text = '#EXTM3U\n'
            '#EXT-X-TARGETDURATION:6\n'
            '#EXT-X-MEDIA-SEQUENCE:0\n'
            '#EXTINF:6,\n'
            'seg0.ts?sig=$gen\n'
            '#EXTINF:6,\n'
            'seg1.ts?sig=$gen\n'
            '#EXT-X-ENDLIST\n';
        await _writeBytes(
          res,
          utf8.encode(text),
          type: ContentType('application', 'vnd.apple.mpegurl'),
        );
        return;
      }
      if (parts.last == 'seg0.ts' || parts.last == 'seg1.ts') {
        final payload = '${parts.last == 'seg0.ts' ? 'SEG0' : 'SEG1'}-$gen';
        final range = request.headers.value('range');
        if (range == 'bytes=0-3') {
          res.statusCode = 206;
          res.headers.set('content-range', 'bytes 0-3/${payload.length}');
          res.headers.contentType = ContentType('video', 'mp2t');
          res.headers.contentLength = 4;
          res.add(utf8.encode(payload.substring(0, 4)));
          await res.close();
          return;
        }
        await _writeBytes(res, utf8.encode(payload),
            type: ContentType('video', 'mp2t'));
        return;
      }
      res.statusCode = 404;
      await res.close();
    });
    try {
      await _withProxy((proxy) async {
        proxy.refreshMinInterval = const Duration(seconds: 30);
        proxy.cacheSegments = false;
        var refreshCalls = 0;
        proxy.mediaRefresher = (source, {required reason}) async {
          refreshCalls++;
          return source.withUrl('${server.origin}/hls/new/master.m3u8?sig=new');
        };
        final playback = await proxy.playbackUrl(
          MediaSource.parse(
              url: '${server.origin}/hls/old/master.m3u8?sig=old'),
        );
        final master = await _get(playback.url);
        expect(master.status, 200);
        final variantLine = _localLines(utf8.decode(master.bytes)).single;
        expect(Uri.parse(variantLine).queryParameters['c'], 'child:0');

        final variant = await _get(variantLine);
        expect(variant.status, 200);
        final segLines = _localLines(utf8.decode(variant.bytes));
        expect(segLines, hasLength(2));
        final seg0Query = Uri.parse(segLines[0]).queryParameters;
        final seg1Query = Uri.parse(segLines[1]).queryParameters;
        expect(seg0Query['c'], 'child:0/seg:0');
        expect(seg1Query['c'], 'child:0/seg:1');
        expect(seg1Query['u'], '${server.origin}/hls/old/seg1.ts?sig=old');

        final first = await _get(segLines[0]);
        expect(first.status, 200);
        expect(utf8.decode(first.bytes), 'SEG0-old');

        // 服务端轮换签名：old 全部 403，只有 new 的清单 / 分片可用
        active = 'new';
        final second = await _get(
          segLines[1],
          headers: const <String, String>{'Range': 'bytes=0-3'},
        );
        expect(refreshCalls, 1, reason: '403 触发一次换址，再沿槽位链找回分片');
        expect(second.status, 206, reason: '换址后保留 Range，返回 206');
        expect(utf8.decode(second.bytes), 'SEG1');
        expect(second.headers['content-range'], 'bytes 0-3/8');

        final paths =
            server.requests.map((r) => '${r.path}?${r.query['sig']}').toList();
        expect(paths, contains('/hls/new/master.m3u8?new'));
        expect(paths, contains('/hls/new/variant.m3u8?new'));
        final newSeg1 = server.requests
            .where(
                (r) => r.path == '/hls/new/seg1.ts' && r.query['sig'] == 'new')
            .toList();
        expect(newSeg1, hasLength(1));
        expect(newSeg1.single.headers['range'], 'bytes=0-3');

        // 同代次里另一个旧分片再过期：直接用缓存槽位表定位，不再换址
        final third = await _get(segLines[0]);
        expect(third.status, 200);
        expect(utf8.decode(third.bytes), 'SEG0-new');
        expect(refreshCalls, 1, reason: '同一刷新代次复用槽位缓存，不重复取顶层清单');
      });
    } finally {
      await server.server.close(force: true);
    }
  });

  test('P2：新地址仍 403 时按连续失败闸门停止换址', () async {
    final server = await _Server.start((request) async {
      final res = request.response;
      res.statusCode = 403;
      res.headers.contentType = ContentType.text;
      res.write('Forbidden');
      await res.close();
    });
    try {
      await _withProxy((proxy) async {
        proxy.refreshMinInterval = Duration.zero;
        proxy.maxRefreshFailureStreak = 2;
        var refreshCalls = 0;
        proxy.mediaRefresher = (source, {required reason}) async {
          refreshCalls++;
          return source.withUrl('${server.origin}/v.mp4?sig=n$refreshCalls');
        };
        final playback = await proxy.playbackUrl(
          MediaSource.parse(url: '${server.origin}/v.mp4?sig=old'),
        );
        for (var i = 0; i < 5; i++) {
          final reply = await _get(playback.url);
          expect(reply.status, 403, reason: '第 ${i + 1} 次请求仍然被拒，不伪造成功');
        }
        expect(refreshCalls, 3, reason: '首轮 + 连续失败 2 次后闸门关闭；后续请求不再换址');
        final failure = proxy.failureForSession(playback.sessionId);
        expect(failure?.statusCode, 403);
        expect(failure?.isForbidden, isTrue);
      });
    } finally {
      await server.server.close(force: true);
    }
  });

  test('P2：URL 自带 Expires 临近时在发请求前预刷新', () async {
    final now = DateTime.utc(2030, 1, 1, 0, 0, 0);
    final expSeconds =
        now.add(const Duration(seconds: 10)).millisecondsSinceEpoch ~/ 1000;
    final server = await _Server.start((request) async {
      final res = request.response;
      if (request.uri.queryParameters['sig'] == 'fresh') {
        await _writeBytes(res, utf8.encode('FRESH'), type: ContentType.binary);
        return;
      }
      res.statusCode = 403;
      res.write('should not hit old url');
      await res.close();
    });
    try {
      await _withProxy((proxy) async {
        proxy.clock = () => now;
        proxy.refreshProactiveMargin = const Duration(seconds: 30);
        final reasons = <MediaRefreshReason>[];
        proxy.mediaRefresher = (source, {required reason}) async {
          reasons.add(reason);
          return source.withUrl('${server.origin}/ttl.mp4?sig=fresh');
        };
        final playback = await proxy.playbackUrl(
          MediaSource.parse(
            url: '${server.origin}/ttl.mp4?sig=old&Expires=$expSeconds',
          ),
        );
        final reply = await _get(playback.url);
        expect(reply.status, 200);
        expect(utf8.decode(reply.bytes), 'FRESH');
        expect(reasons, <MediaRefreshReason>[MediaRefreshReason.expiring]);
        expect(server.requests.map((r) => r.query['sig']).toList(),
            <String>['fresh'],
            reason: '快过期的旧地址不应再被请求');
      });
    } finally {
      await server.server.close(force: true);
    }
  });

  test('P3：注入 relayFetcher 后该会话的回源走页面中继而不是 dart:io', () async {
    await _withProxy((proxy) async {
      final calls = <String>[];
      final playlist = '#EXTM3U\n'
          '#EXT-X-TARGETDURATION:6\n'
          '#EXTINF:6,\n'
          'https://relay.example/seg.ts?x=1\n'
          '#EXT-X-ENDLIST\n';
      Future<
          ({
            int status,
            String url,
            Map<String, String> headers,
            Stream<List<int>> body,
          })?> relay(
        String url,
        Map<String, String> headers, {
        String method = 'GET',
        String? range,
        Duration timeout = const Duration(seconds: 40),
      }) async {
        calls.add(url);
        if (url == 'https://relay.example/index.m3u8') {
          expect(headers['User-Agent'], isNotEmpty);
          return (
            status: 200,
            url: url,
            headers: const <String, String>{
              'content-type': 'application/vnd.apple.mpegurl',
            },
            body: Stream<List<int>>.value(utf8.encode(playlist)),
          );
        }
        if (url == 'https://relay.example/seg.ts?x=1') {
          return (
            status: 200,
            url: url,
            headers: const <String, String>{'content-type': 'video/mp2t'},
            body: Stream<List<int>>.value(utf8.encode('RELAY-SEG')),
          );
        }
        return null;
      }

      final playback = await proxy.playbackUrl(
        MediaSource.parse(url: 'https://relay.example/index.m3u8'),
        relayFetcher: relay,
      );
      final manifest = await _get(playback.url);
      expect(manifest.status, 200);
      final segmentLine = _localLines(utf8.decode(manifest.bytes)).single;
      final segment = await _get(segmentLine);
      expect(segment.status, 200);
      expect(utf8.decode(segment.bytes), 'RELAY-SEG');
      expect(calls, <String>[
        'https://relay.example/index.m3u8',
        'https://relay.example/seg.ts?x=1',
      ]);
    });
  });
}
