import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:nerelict/services/media_source.dart';
import 'package:nerelict/services/streaming_proxy.dart';

void main() {
  test('本地代理校验调用者并复用回源连接', () async {
    await _withHarness((harness) async {
      final proxy = StreamingProxy.instance;
      final source = MediaSource.parse(
        url: '${harness.origin}/case/auth/index.m3u8?token=should-not-leak',
        referer: 'https://site.example/watch',
        headers: const <String, String>{'Authorization': 'Bearer local-test'},
      );
      final playback = await proxy.playbackUrl(source);
      final original = Uri.parse(playback.url);

      expect(original.queryParameters['t'], hasLength(48));
      expect(original.queryParameters['s'], playback.sessionId);

      final noToken = Map<String, String>.of(original.queryParameters)
        ..remove('t');
      final forbiddenResponses = <_Reply>[
        await _get(original.replace(queryParameters: noToken).toString()),
        await _get(original.replace(queryParameters: <String, String>{
          ...original.queryParameters,
          't': '0' * 48,
        }).toString()),
        await _get(original.replace(queryParameters: <String, String>{
          ...original.queryParameters,
          's': '0' * 48,
        }).toString()),
      ];
      expect(
        forbiddenResponses.map((reply) => reply.statusCode),
        everyElement(HttpStatus.forbidden),
      );
      expect(harness.requests, isEmpty, reason: '未通过校验的请求不能触达源站');

      final playlistReply = await _get(playback.url);
      expect(playlistReply.statusCode, HttpStatus.ok);
      expect(playlistReply.contentType, contains('mpegurl'));
      final playlist = utf8.decode(playlistReply.bytes);
      expect(playlist, contains('#EXTM3U'));
      expect(harness.requests.map((request) => request.path), <String>[
        '/case/auth/index.m3u8',
        '/case/auth/final.m3u8',
      ]);

      final firstRequest = harness.requests.first;
      expect(firstRequest.cookie, 'sid=secret');
      expect(firstRequest.authorization, 'Bearer local-test');
      expect(firstRequest.referer, 'https://site.example/watch');
      expect(firstRequest.userAgent, isNotEmpty);

      await _waitUntil(
        () => harness.server.connectionsInfo().idle >= 1,
        reason: '播放列表读取后应保留空闲长连接供分片复用',
      );

      final keyMatch = RegExp(r'URI="([^"]+)"').firstMatch(playlist);
      expect(keyMatch, isNotNull);
      final keyUrl = keyMatch!.group(1)!;
      final segmentUrl = playlist
          .split('\n')
          .map((line) => line.trim())
          .firstWhere(
            (line) =>
                line.startsWith('http://127.0.0.1:') && line.contains('/seg/'),
          );
      for (final rewritten in <String>[keyUrl, segmentUrl]) {
        final query = Uri.parse(rewritten).queryParameters;
        expect(query['t'], original.queryParameters['t']);
        expect(query['s'], playback.sessionId);
        expect(query['h'], isNotEmpty);
        expect(query['u'], startsWith(harness.origin));
      }

      final keyReply = await _get(keyUrl);
      expect(keyReply.statusCode, HttpStatus.ok);
      expect(keyReply.bytes, hasLength(16));

      final beforeSegmentHeaders = harness.requests.length;
      final segmentReply = await _get(segmentUrl);
      expect(segmentReply.statusCode, HttpStatus.ok);
      expect(segmentReply.bytes, _segmentBytes);
      expect(segmentReply.cacheHeader, 'MISS');
      expect(harness.requests.length, beforeSegmentHeaders + 1);
      final keyRequest = harness.requests
          .firstWhere((request) => request.path.endsWith('/key.bin'));
      final segmentRequest = harness.requests.last;
      for (final request in <_CapturedRequest>[keyRequest, segmentRequest]) {
        expect(request.cookie, 'sid=secret');
        expect(request.authorization, 'Bearer local-test');
        expect(request.referer, 'https://site.example/watch');
      }

      await _waitUntil(
        () async => await proxy.cacheSizeBytes() > 0,
        reason: '分片应在响应结束后落入播放缓存',
      );
      final originCount = harness.requests.length;
      final cachedReply = await _get(segmentUrl);
      expect(cachedReply.statusCode, HttpStatus.ok);
      expect(cachedReply.cacheHeader, 'HIT');
      expect(cachedReply.bytes, _segmentBytes);
      expect(harness.requests.length, originCount, reason: '缓存命中不应再次回源');

      final rangedReply = await _get(
        segmentUrl,
        headers: const <String, String>{'Range': 'bytes=0-3'},
      );
      expect(rangedReply.statusCode, HttpStatus.partialContent);
      expect(rangedReply.contentRange, 'bytes 0-3/${_segmentBytes.length}');
      expect(rangedReply.bytes, _segmentBytes.sublist(0, 4));

      await _waitUntil(
        () => harness.server.connectionsInfo().idle == 1,
        reason: '播放列表、密钥与分片应持续复用同一条回源连接',
      );
    });
  });

  test('代理把 403、空响应、HTML 与连接失败写入当前会话', () async {
    await _withHarness((harness) async {
      final proxy = StreamingProxy.instance;

      Future<ProxyPlayback> playbackFor(String path) {
        final source = MediaSource.parse(
          url: '${harness.origin}$path?secret=must-not-leak',
          referer: 'https://site.example/watch',
        );
        return proxy.playbackUrl(source);
      }

      final forbidden = await playbackFor('/case/forbidden/index.m3u8');
      final forbiddenReply = await _get(forbidden.url);
      expect(forbiddenReply.statusCode, HttpStatus.forbidden);
      final forbiddenReason = proxy.errorForSession(forbidden.sessionId)!;
      expect(forbiddenReason, contains('403 text/html'));
      expect(forbiddenReason, contains('/case/forbidden/index.m3u8'));
      expect(forbiddenReason, isNot(contains('must-not-leak')));

      final htmlPlaylist = await playbackFor('/case/html/index.m3u8');
      final htmlPlaylistReply = await _get(htmlPlaylist.url);
      expect(htmlPlaylistReply.statusCode, HttpStatus.badGateway);
      expect(
        proxy.errorForSession(htmlPlaylist.sessionId),
        contains('200 HTML'),
      );

      final emptyPlaylist = await playbackFor('/case/empty/index.m3u8');
      final emptyPlaylistReply = await _get(emptyPlaylist.url);
      expect(emptyPlaylistReply.statusCode, HttpStatus.badGateway);
      expect(
        proxy.errorForSession(emptyPlaylist.sessionId),
        contains('200 空响应'),
      );

      final segmentForbidden =
          await playbackFor('/case/segment-forbidden/index.m3u8');
      final segmentUrls = await harness.rewrittenSegments(
        segmentForbidden.url,
      );
      final forbiddenSegmentUrl = segmentUrls.singleWhere(
        (url) => Uri.parse(url).queryParameters['u']!.endsWith('/seg-403.ts'),
      );
      final healthySegmentUrl = segmentUrls.singleWhere(
        (url) => Uri.parse(url).queryParameters['u']!.endsWith('/seg-ok.ts'),
      );
      final forbiddenSegmentReply = await _get(forbiddenSegmentUrl);
      expect(forbiddenSegmentReply.statusCode, HttpStatus.forbidden);
      final healthySegmentReply = await _get(healthySegmentUrl);
      expect(healthySegmentReply.statusCode, HttpStatus.ok);
      final segmentReason = proxy.errorForSession(segmentForbidden.sessionId)!;
      expect(segmentReason, contains('403 text/html'));
      expect(segmentReason, contains('/case/segment-forbidden/seg-403.ts'));
      expect(segmentReason, isNot(contains('must-not-leak')));
      expect(
        proxy.errorForSession(segmentForbidden.sessionId),
        segmentReason,
        reason: '同会话的其它分片成功不能清掉这个失败目标的诊断',
      );

      final flaky = await playbackFor('/case/flaky/index.m3u8');
      final flakyFailure = await _get(flaky.url);
      expect(flakyFailure.statusCode, HttpStatus.forbidden);
      expect(
        proxy.errorForSession(flaky.sessionId),
        contains('403 text/html'),
      );
      final flakyRetry = await _get(flaky.url);
      expect(flakyRetry.statusCode, HttpStatus.ok);
      expect(
        proxy.errorForSession(flaky.sessionId),
        isNull,
        reason: '同一目标重试成功后会清掉它之前的失败原因',
      );

      final htmlSegment = await playbackFor('/case/html-segment/index.m3u8');
      final splitHtmlUrl = (await harness.rewrittenSegments(
        htmlSegment.url,
      ))
          .single;
      final splitHtmlReply = await _get(splitHtmlUrl);
      expect(splitHtmlReply.statusCode, HttpStatus.badGateway);
      expect(
        proxy.errorForSession(htmlSegment.sessionId),
        contains('200 HTML'),
      );

      final probe = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      final closedPort = probe.port;
      await probe.close();
      final refusedSource = MediaSource.parse(
        url: 'http://127.0.0.1:$closedPort/index.m3u8',
      );
      final refused = await proxy.playbackUrl(refusedSource);
      final refusedReply = await _get(refused.url);
      expect(refusedReply.statusCode, HttpStatus.badGateway);
      expect(
        proxy.errorForSession(refused.sessionId),
        contains('连接失败'),
      );
    });
  });

  test('会话诊断彼此隔离，关闭会话后旧代理地址失效', () async {
    await _withHarness((harness) async {
      final proxy = StreamingProxy.instance;

      final slow = await proxy.playbackUrl(
        MediaSource.parse(url: '${harness.origin}/case/slow/index.m3u8'),
      );
      final slowReply = _get(slow.url);
      await harness.slowStarted.future.timeout(const Duration(seconds: 2));

      final other = await proxy.playbackUrl(
        MediaSource.parse(
            url: '${harness.origin}/case/server-error/index.m3u8'),
      );
      final otherReply = await _get(other.url);
      expect(otherReply.statusCode, HttpStatus.internalServerError);
      expect(
        proxy.errorForSession(other.sessionId),
        contains('500 application/json'),
      );
      expect(proxy.errorForSession(slow.sessionId), isNull);

      harness.releaseSlow.complete();
      final finishedSlow = await slowReply;
      expect(finishedSlow.statusCode, HttpStatus.forbidden);
      expect(
        proxy.errorForSession(slow.sessionId),
        contains('403 application/json'),
      );
      expect(
        proxy.errorForSession(other.sessionId),
        contains('500 application/json'),
        reason: '晚到的旧请求不能覆盖新会话的诊断',
      );

      final beforeClose = harness.requests.length;
      proxy.closeSession(other.sessionId);
      expect(proxy.errorForSession(other.sessionId), isNull);
      final afterClose = await _get(other.url);
      expect(afterClose.statusCode, HttpStatus.forbidden);
      expect(harness.requests.length, beforeClose);
    });
  });

  test('分片组合成播放列表也要求令牌与会话', () async {
    await _withHarness((harness) async {
      final proxy = StreamingProxy.instance;
      final playback = await proxy.playbackUrlForSegments(
        <String>[
          '${harness.origin}/case/auth/seg-000.ts',
          '${harness.origin}/case/auth/seg-001.ts',
        ],
        referer: 'https://site.example/watch',
        headers: const <String, String>{'Authorization': 'Bearer local-test'},
      );
      expect(playback, isNotNull);
      final original = Uri.parse(playback!.url);
      final withoutToken = Map<String, String>.of(original.queryParameters)
        ..remove('t');
      final denied = await _get(
        original.replace(queryParameters: withoutToken).toString(),
      );
      expect(denied.statusCode, HttpStatus.forbidden);
      expect(harness.requests, isEmpty);

      final reply = await _get(playback.url);
      expect(reply.statusCode, HttpStatus.ok);
      final body = utf8.decode(reply.bytes);
      final rewritten = body
          .split('\n')
          .map((line) => line.trim())
          .where((line) => line.startsWith('http://127.0.0.1:'))
          .toList();
      expect(rewritten, hasLength(2));
      for (final line in rewritten) {
        final query = Uri.parse(line).queryParameters;
        expect(query['t'], original.queryParameters['t']);
        expect(query['s'], playback.sessionId);
        expect(query['h'], isNotEmpty);
      }
    });
  });
}

const List<int> _segmentBytes = <int>[
  0x47,
  0x40,
  0x11,
  0x10,
  0x00,
  0x42,
  0xf0,
  0x25,
  0x00,
  0x01,
  0xc1,
  0x00,
  0x00,
  0x00,
  0x01,
  0xe0,
];

Future<void> _withHarness(
  Future<void> Function(_Harness harness) body,
) async {
  final temp = await Directory.systemTemp.createTemp('nerelict_proxy_test_');
  final harness = await _Harness.start();
  final proxy = StreamingProxy.instance;
  final originalCookieResolver = proxy.cookieResolver;
  final originalCacheRootResolver = proxy.cacheRootResolver;
  proxy
    ..cacheRootResolver = (() async => temp)
    ..cookieResolver = ((_) async => 'sid=secret')
    ..cacheSegments = true;
  try {
    await body(harness);
  } finally {
    await proxy.clearCache();
    await proxy.stop();
    proxy
      ..cacheRootResolver = originalCacheRootResolver
      ..cookieResolver = originalCookieResolver
      ..cacheSegments = true;
    await harness.server.close(force: true);
    if (await temp.exists()) await temp.delete(recursive: true);
  }
}

class _Harness {
  _Harness(this.server);

  final HttpServer server;
  final List<_CapturedRequest> requests = <_CapturedRequest>[];
  final Completer<void> slowStarted = Completer<void>();
  final Completer<void> releaseSlow = Completer<void>();
  int flakyPlaylistAttempts = 0;

  String get origin => 'http://127.0.0.1:${server.port}';

  static Future<_Harness> start() async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final harness = _Harness(server);
    server.listen(harness._handle);
    return harness;
  }

  Future<void> _handle(HttpRequest request) async {
    final path = request.uri.path;
    requests.add(
      _CapturedRequest(
        path: path,
        cookie: request.headers.value(HttpHeaders.cookieHeader),
        authorization: request.headers.value(HttpHeaders.authorizationHeader),
        referer: request.headers.value(HttpHeaders.refererHeader),
        userAgent: request.headers.value(HttpHeaders.userAgentHeader),
      ),
    );
    final response = request.response;

    if (path == '/case/auth/index.m3u8') {
      response.statusCode = HttpStatus.found;
      response.headers.set(HttpHeaders.locationHeader, '/case/auth/final.m3u8');
      await response.close();
      return;
    }
    if (path == '/case/auth/final.m3u8') {
      await _writePlaylist(response, '''
#EXTM3U
#EXT-X-VERSION:3
#EXT-X-TARGETDURATION:6
#EXT-X-KEY:METHOD=AES-128,URI="key.bin"
#EXTINF:6.0,
seg-000.ts
#EXT-X-ENDLIST
''');
      return;
    }
    if (path == '/case/auth/key.bin') {
      await _writeBytes(response, List<int>.filled(16, 0x2a));
      return;
    }
    if (path == '/case/auth/seg-000.ts') {
      await _writeSegment(request, _segmentBytes);
      return;
    }
    if (path == '/case/forbidden/index.m3u8') {
      response.statusCode = HttpStatus.forbidden;
      response.headers.contentType = ContentType.html;
      response.write('<html>forbidden</html>');
      await response.close();
      return;
    }
    if (path == '/case/html/index.m3u8') {
      await _writeBytes(
        response,
        <int>[
          0xef,
          0xbb,
          0xbf,
          ...utf8.encode('  \n<!doctype html><title>login</title>'),
        ],
        contentType: ContentType.binary,
      );
      return;
    }
    if (path == '/case/empty/index.m3u8') {
      response.statusCode = HttpStatus.ok;
      response.headers.contentType = ContentType.binary;
      response.headers.contentLength = 0;
      await response.close();
      return;
    }
    if (path == '/case/segment-forbidden/index.m3u8') {
      await _writePlaylist(response, '''
#EXTM3U
#EXT-X-TARGETDURATION:6
#EXTINF:6.0,
seg-403.ts
#EXTINF:6.0,
seg-ok.ts
#EXT-X-ENDLIST
''');
      return;
    }
    if (path == '/case/segment-forbidden/seg-403.ts') {
      response.statusCode = HttpStatus.forbidden;
      response.headers.contentType = ContentType.html;
      response.write('<html>denied</html>');
      await response.close();
      return;
    }
    if (path == '/case/segment-forbidden/seg-ok.ts') {
      await _writeSegment(request, _segmentBytes);
      return;
    }
    if (path == '/case/html-segment/index.m3u8') {
      await _writePlaylist(response, '''
#EXTM3U
#EXT-X-TARGETDURATION:6
#EXTINF:6.0,
split.ts
#EXT-X-ENDLIST
''');
      return;
    }
    if (path == '/case/flaky/index.m3u8') {
      if (flakyPlaylistAttempts++ == 0) {
        response.statusCode = HttpStatus.forbidden;
        response.headers.contentType = ContentType.html;
        response.write('<html>try again</html>');
        await response.close();
        return;
      }
      await _writePlaylist(response, '''
#EXTM3U
#EXT-X-TARGETDURATION:6
#EXTINF:6.0,
seg-ok.ts
#EXT-X-ENDLIST
''');
      return;
    }
    if (path == '/case/html-segment/split.ts') {
      response.statusCode = HttpStatus.ok;
      response.bufferOutput = false;
      response.add(utf8.encode('${' ' * 8192}\r\n'));
      await response.flush();
      await Future<void>.delayed(const Duration(milliseconds: 40));
      response.add(utf8.encode('\uFEFF\t<html><body>login</body></html>'));
      await response.close();
      return;
    }
    if (path == '/case/slow/index.m3u8') {
      if (!slowStarted.isCompleted) slowStarted.complete();
      await releaseSlow.future;
      response.statusCode = HttpStatus.forbidden;
      response.headers.contentType = ContentType.json;
      response.write('{"error":"blocked"}');
      await response.close();
      return;
    }
    if (path == '/case/server-error/index.m3u8') {
      response.statusCode = HttpStatus.internalServerError;
      response.headers.contentType = ContentType.json;
      response.write('{"error":"upstream"}');
      await response.close();
      return;
    }
    if (path == '/case/auth/seg-001.ts') {
      await _writeSegment(request, _segmentBytes);
      return;
    }

    response.statusCode = HttpStatus.notFound;
    await response.close();
  }

  Future<List<String>> rewrittenSegments(
    String playlistUrl,
  ) async {
    final reply = await _get(playlistUrl);
    expect(reply.statusCode, HttpStatus.ok);
    final body = utf8.decode(reply.bytes);
    return body
        .split('\n')
        .map((line) => line.trim())
        .where((line) => line.startsWith('http://127.0.0.1:'))
        .toList();
  }
}

class _CapturedRequest {
  const _CapturedRequest({
    required this.path,
    required this.cookie,
    required this.authorization,
    required this.referer,
    required this.userAgent,
  });

  final String path;
  final String? cookie;
  final String? authorization;
  final String? referer;
  final String? userAgent;
}

class _Reply {
  const _Reply({
    required this.statusCode,
    required this.bytes,
    required this.contentType,
    required this.cacheHeader,
    required this.contentRange,
  });

  final int statusCode;
  final Uint8List bytes;
  final String? contentType;
  final String? cacheHeader;
  final String? contentRange;
}

Future<_Reply> _get(
  String url, {
  Map<String, String> headers = const <String, String>{},
}) async {
  final client = HttpClient();
  try {
    final request = await client.getUrl(Uri.parse(url));
    headers.forEach(request.headers.set);
    final response = await request.close();
    final builder = BytesBuilder(copy: false);
    await for (final chunk in response) {
      builder.add(chunk);
    }
    return _Reply(
      statusCode: response.statusCode,
      bytes: builder.takeBytes(),
      contentType: response.headers.contentType?.value,
      cacheHeader: response.headers.value('x-nerelict-cache'),
      contentRange: response.headers.value(HttpHeaders.contentRangeHeader),
    );
  } finally {
    client.close(force: true);
  }
}

Future<void> _writePlaylist(HttpResponse response, String body) async {
  final bytes = utf8.encode(body);
  response.statusCode = HttpStatus.ok;
  response.headers.contentType =
      ContentType('application', 'vnd.apple.mpegurl', charset: 'utf-8');
  response.headers.contentLength = bytes.length;
  response.add(bytes);
  await response.close();
}

Future<void> _writeBytes(
  HttpResponse response,
  List<int> bytes, {
  ContentType? contentType,
}) async {
  response.statusCode = HttpStatus.ok;
  if (contentType != null) response.headers.contentType = contentType;
  response.headers.contentLength = bytes.length;
  response.add(bytes);
  await response.close();
}

Future<void> _writeSegment(HttpRequest request, List<int> bytes) async {
  final response = request.response;
  final range = request.headers.value(HttpHeaders.rangeHeader);
  if (range != null) {
    final match = RegExp(r'^bytes=(\d+)-(\d+)$').firstMatch(range);
    if (match != null) {
      final start = int.parse(match.group(1)!);
      final end = int.parse(match.group(2)!);
      final part = bytes.sublist(start, end + 1);
      response.statusCode = HttpStatus.partialContent;
      response.headers.set(
        HttpHeaders.contentRangeHeader,
        'bytes $start-$end/${bytes.length}',
      );
      response.headers.contentType = ContentType('video', 'mp2t');
      response.headers.contentLength = part.length;
      response.add(part);
      await response.close();
      return;
    }
  }
  await _writeBytes(
    response,
    bytes,
    contentType: ContentType('video', 'mp2t'),
  );
}

Future<void> _waitUntil(
  FutureOr<bool> Function() condition, {
  required String reason,
}) async {
  final deadline = DateTime.now().add(const Duration(seconds: 2));
  while (DateTime.now().isBefore(deadline)) {
    if (await condition()) return;
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
  fail(reason);
}
