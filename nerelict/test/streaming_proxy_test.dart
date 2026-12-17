import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nerelict/services/media_source.dart';
import 'package:nerelict/services/native_http.dart';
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

  test('渐进式媒体代理保留 HEAD 与 Range 语义', () async {
    await _withHarness((harness) async {
      final proxy = StreamingProxy.instance;
      final source = MediaSource.parse(
        url: '${harness.origin}/case/raw/media.mp4?token=should-not-leak',
        referer: 'https://site.example/watch',
      );
      expect(source.kind, MediaKind.progressive);

      final playback = await proxy.playbackUrl(source);
      final local = Uri.parse(playback.url);
      expect(local.path, '/raw/media.mp4');
      expect(local.queryParameters['u'], source.url);

      final full = await _get(playback.url);
      expect(full.statusCode, HttpStatus.ok);
      expect(full.bytes, _rawBytes);
      expect(full.contentLength, _rawBytes.length);
      expect(full.acceptRanges, 'bytes');
      expect(full.contentType, contains('video/mp4'));

      final ranged = await _get(
        playback.url,
        headers: const <String, String>{'Range': 'bytes=5-12'},
      );
      expect(ranged.statusCode, HttpStatus.partialContent);
      expect(ranged.bytes, _rawBytes.sublist(5, 13));
      expect(ranged.contentRange, 'bytes 5-12/${_rawBytes.length}');
      expect(ranged.contentLength, 8);
      expect(ranged.acceptRanges, 'bytes');

      final head = await _get(playback.url, method: 'HEAD');
      expect(head.statusCode, HttpStatus.ok);
      expect(head.bytes, isEmpty);
      expect(head.contentLength, _rawBytes.length);
      expect(head.acceptRanges, 'bytes');
      expect(head.contentType, contains('video/mp4'));

      final rawIndices = <int>[];
      for (var i = 0; i < harness.requests.length; i++) {
        if (harness.requests[i].path == '/case/raw/media.mp4') {
          rawIndices.add(i);
        }
      }
      expect(rawIndices, hasLength(3));
      expect(
        rawIndices.map((index) => harness.methods[index]),
        <String>['GET', 'GET', 'HEAD'],
      );
      expect(
        rawIndices.map((index) => harness.ranges[index]),
        <String?>[null, 'bytes=5-12', null],
      );
      expect(
        rawIndices.map((index) => harness.requests[index].referer).toSet(),
        <String>{'https://site.example/watch'},
      );
      expect(proxy.errorForSession(playback.sessionId), isNull);
    });
  });

  test('代理按 host 刷新 Cookie 并最多透明重试一次', () async {
    await _withHarness((harness) async {
      final proxy = StreamingProxy.instance;
      String? cookie = 'stale-cookie';
      var replacements = <String?>[];
      var invalidatedHosts = <String>[];
      proxy
        ..cookieResolver = ((_) async => cookie)
        ..cookieInvalidator = ((host) {
          if (host != null) invalidatedHosts.add(host);
          if (replacements.isNotEmpty) cookie = replacements.removeAt(0);
        });

      void armCookies(String? initial, List<String?> next) {
        cookie = initial;
        replacements = List<String?>.of(next);
        invalidatedHosts = <String>[];
      }

      Future<ProxyPlayback> open(String path) {
        return proxy.playbackUrl(
          MediaSource.parse(url: '${harness.origin}$path'),
        );
      }

      List<String?> cookiesFor(String path) {
        return harness.requests
            .where((request) => request.path == path)
            .map((request) => request.cookie)
            .toList();
      }

      armCookies('stale-cookie', <String?>['fresh-cookie']);
      final forbidden = await open('/case/refresh-403/index.m3u8');
      final forbiddenReply = await _get(forbidden.url);
      expect(forbiddenReply.statusCode, HttpStatus.ok);
      expect(cookiesFor('/case/refresh-403/index.m3u8'), <String?>[
        'stale-cookie',
        'fresh-cookie',
      ]);
      expect(invalidatedHosts, <String>['127.0.0.1']);
      expect(proxy.errorForSession(forbidden.sessionId), isNull);

      armCookies('stale-cookie', <String?>['fresh-cookie']);
      final htmlPlaylist = await open('/case/refresh-html/index.m3u8');
      final htmlReply = await _get(htmlPlaylist.url);
      expect(htmlReply.statusCode, HttpStatus.ok);
      expect(cookiesFor('/case/refresh-html/index.m3u8'), <String?>[
        'stale-cookie',
        'fresh-cookie',
      ]);
      expect(invalidatedHosts, <String>['127.0.0.1']);

      armCookies('stale-cookie', <String?>['fresh-cookie']);
      final splitHtml = await open('/case/refresh-split/index.m3u8');
      final splitReply = await _get(splitHtml.url);
      expect(splitReply.statusCode, HttpStatus.ok);
      expect(cookiesFor('/case/refresh-split/index.m3u8'), <String?>[
        'stale-cookie',
        'fresh-cookie',
      ]);
      expect(invalidatedHosts, <String>['127.0.0.1']);

      armCookies('stale-cookie', <String?>['fresh-cookie']);
      final raw = await proxy.playbackUrl(
        MediaSource.parse(
          url: '${harness.origin}/case/refresh-raw/media.mp4',
        ),
      );
      final rawReply = await _get(raw.url);
      expect(rawReply.statusCode, HttpStatus.ok);
      expect(rawReply.bytes, _rawBytes);
      expect(cookiesFor('/case/refresh-raw/media.mp4'), <String?>[
        'stale-cookie',
        'fresh-cookie',
      ]);
      expect(invalidatedHosts, <String>['127.0.0.1']);

      armCookies('stale-cookie', <String?>['stale-cookie']);
      final unchanged = await open('/case/refresh-unchanged/index.m3u8');
      final unchangedReply = await _get(unchanged.url);
      expect(unchangedReply.statusCode, HttpStatus.forbidden);
      expect(
        cookiesFor('/case/refresh-unchanged/index.m3u8'),
        <String?>['stale-cookie'],
      );
      expect(invalidatedHosts, <String>['127.0.0.1']);
      expect(
        proxy.errorForSession(unchanged.sessionId),
        contains('403'),
      );

      armCookies(
        'stale-cookie',
        <String?>['fresh-cookie', 'newer-cookie'],
      );
      final repeated = await open('/case/refresh-repeat/index.m3u8');
      final repeatedReply = await _get(repeated.url);
      expect(repeatedReply.statusCode, HttpStatus.forbidden);
      expect(cookiesFor('/case/refresh-repeat/index.m3u8'), <String?>[
        'stale-cookie',
        'fresh-cookie',
      ]);
      expect(invalidatedHosts, <String>['127.0.0.1', '127.0.0.1']);
      expect(
        proxy.errorForSession(repeated.sessionId),
        contains('403'),
      );
    });
  });

  test('代理逐跳解析重定向并隔离跨源 Cookie 与鉴权头', () async {
    final cdn = await _Harness.start();
    try {
      await _withHarness((harness) async {
        final proxy = StreamingProxy.instance;
        final resolvedUrls = <String>[];
        proxy.cookieResolver = (url) async {
          resolvedUrls.add(url);
          final uri = Uri.parse(url);
          return uri.port == cdn.server.port ? 'cdn-cookie' : 'origin-cookie';
        };
        harness.redirectTarget = '${cdn.origin}/case/cdn/final.m3u8';

        final redirected = await proxy.playbackUrl(
          MediaSource.parse(
            url: '${harness.origin}/case/redirect-hop/start.m3u8',
            referer: 'https://site.example/watch',
            headers: const <String, String>{
              'Authorization': 'Bearer local-test',
              'X-Playback': 'custom-value',
            },
          ),
        );
        final playlistReply = await _get(redirected.url);
        expect(playlistReply.statusCode, HttpStatus.ok);
        expect(
          harness.requests.map((request) => request.path),
          <String>['/case/redirect-hop/start.m3u8', '/case/hop1/index.m3u8'],
        );
        for (final request in harness.requests) {
          expect(request.cookie, 'origin-cookie');
          expect(request.authorization, 'Bearer local-test');
          expect(request.referer, 'https://site.example/watch');
          expect(request.userAgent, isNotEmpty);
        }
        expect(
          harness.xHeaders,
          <String?>['custom-value', 'custom-value'],
        );
        expect(cdn.requests.map((request) => request.path), <String>[
          '/case/cdn/final.m3u8',
        ]);
        final cdnPlaylistRequest = cdn.requests.single;
        expect(cdnPlaylistRequest.cookie, 'cdn-cookie');
        expect(cdnPlaylistRequest.authorization, isNull);
        expect(cdn.xHeaders, <String?>[null]);
        expect(cdnPlaylistRequest.referer, 'https://site.example/watch');

        final segmentLine = utf8
            .decode(playlistReply.bytes)
            .split('\n')
            .map((line) => line.trim())
            .firstWhere((line) => line.startsWith('http://127.0.0.1:'));
        final segmentQuery = Uri.parse(segmentLine).queryParameters;
        expect(segmentQuery['u'], '${cdn.origin}/case/cdn/seg.ts');
        expect(segmentQuery.containsKey('h'), isFalse);
        final segmentReply = await _get(segmentLine);
        expect(segmentReply.statusCode, HttpStatus.ok);
        expect(segmentReply.bytes, _segmentBytes);
        expect(cdn.requests, hasLength(2));
        expect(cdn.requests.last.cookie, 'cdn-cookie');
        expect(cdn.requests.last.authorization, isNull);
        expect(cdn.xHeaders, <String?>[null, null]);

        expect(resolvedUrls, <String>[
          '${harness.origin}/case/redirect-hop/start.m3u8',
          '${harness.origin}/case/hop1/index.m3u8',
          '${cdn.origin}/case/cdn/final.m3u8',
          '${cdn.origin}/case/cdn/seg.ts',
        ]);

        harness.redirectTarget = null;
        harness.externalSegmentOrigin = cdn.origin;
        final sameOrigin = await proxy.playbackUrl(
          MediaSource.parse(
            url: '${harness.origin}/case/hop1/index.m3u8',
            referer: 'https://site.example/watch',
            headers: const <String, String>{
              'Authorization': 'Bearer local-test',
              'X-Playback': 'custom-value',
            },
          ),
        );
        final sameOriginReply = await _get(sameOrigin.url);
        expect(sameOriginReply.statusCode, HttpStatus.ok);
        final originPlaylistRequest = harness.requests.last;
        expect(originPlaylistRequest.cookie, 'origin-cookie');
        expect(originPlaylistRequest.authorization, 'Bearer local-test');
        expect(harness.xHeaders.last, 'custom-value');

        final externalSegmentLine = utf8
            .decode(sameOriginReply.bytes)
            .split('\n')
            .map((line) => line.trim())
            .firstWhere((line) => line.startsWith('http://127.0.0.1:'));
        final externalQuery = Uri.parse(externalSegmentLine).queryParameters;
        expect(
          externalQuery['u'],
          '${cdn.origin}/case/cdn/seg-isolated.ts',
        );
        expect(externalQuery.containsKey('h'), isFalse);

        final beforeExternal = cdn.requests.length;
        final externalReply = await _get(externalSegmentLine);
        expect(externalReply.statusCode, HttpStatus.ok);
        expect(cdn.requests.length, beforeExternal + 1);
        expect(cdn.requests.last.cookie, 'cdn-cookie');
        expect(cdn.requests.last.authorization, isNull);
        expect(cdn.xHeaders.last, isNull);
      });
    } finally {
      await cdn.server.close(force: true);
    }
  });

  test('代理拒绝非 http 重定向并限制重定向跳数', () async {
    await _withHarness((harness) async {
      final proxy = StreamingProxy.instance;

      final fileRedirect = await proxy.playbackUrl(
        MediaSource.parse(
          url: '${harness.origin}/case/redirect-file/index.m3u8',
        ),
      );
      final fileReply = await _get(fileRedirect.url);
      expect(fileReply.statusCode, HttpStatus.badGateway);
      expect(
        harness.requests.map((request) => request.path),
        <String>['/case/redirect-file/index.m3u8'],
      );
      expect(
        proxy.errorForSession(fileRedirect.sessionId),
        contains('响应格式无效'),
      );

      final loop = await proxy.playbackUrl(
        MediaSource.parse(
          url: '${harness.origin}/case/redirect-loop/index.m3u8',
        ),
      );
      final loopReply = await _get(loop.url);
      expect(loopReply.statusCode, HttpStatus.badGateway);
      expect(
        harness.requests
            .where(
                (request) => request.path == '/case/redirect-loop/index.m3u8')
            .length,
        9,
        reason: '初始请求后最多跟随 8 跳，第 9 次仍重定向就必须停止',
      );
      expect(
        proxy.errorForSession(loop.sessionId),
        contains('HTTP 异常'),
      );
    });
  });

  test('客户端中止流式响应不会记作回源失败', () async {
    await _withHarness((harness) async {
      final proxy = StreamingProxy.instance;
      final playback = await proxy.playbackUrl(
        MediaSource.parse(
          url: '${harness.origin}/case/slow-stream/slow.mp4',
        ),
      );
      final client = HttpClient();
      try {
        final request = await client.getUrl(Uri.parse(playback.url));
        final response = await request.close();
        final firstChunk = Completer<void>();
        late StreamSubscription<List<int>> subscription;
        subscription = response.listen(
          (_) {
            if (!firstChunk.isCompleted) firstChunk.complete();
          },
          onError: (_) {
            if (!firstChunk.isCompleted) firstChunk.complete();
          },
        );
        await firstChunk.future.timeout(const Duration(seconds: 2));
        await subscription.cancel();
        client.close(force: true);
      } finally {
        client.close(force: true);
      }
      await harness.slowMediaEnded.future.timeout(const Duration(seconds: 3));
      expect(proxy.errorForSession(playback.sessionId), isNull);
    });
  });

  test('上游中途断开仍写入当前会话诊断', () async {
    await _withHarness((harness) async {
      final proxy = StreamingProxy.instance;
      final playback = await proxy.playbackUrl(
        MediaSource.parse(
          url: '${harness.origin}/case/broken-stream/broken.mp4',
        ),
      );
      await _getIgnoringBodyError(playback.url);
      await _waitUntil(
        () => proxy.errorForSession(playback.sessionId) != null,
        reason: '上游流中途断开应写入会话诊断',
      );
      final reason = proxy.errorForSession(playback.sessionId)!;
      expect(
        reason,
        anyOf(contains('HTTP 异常'), contains('连接失败')),
      );
      expect(reason, contains('/case/broken-stream/broken.mp4'));
    });
  });

  test('原生流按请求号关联、支持 HEAD、单请求取消与错误收敛', () async {
    final previousHttpOverrides = HttpOverrides.current;
    TestWidgetsFlutterBinding.ensureInitialized();
    addTearDown(() => HttpOverrides.global = previousHttpOverrides);
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    const methodChannel = MethodChannel('com.nerelict/nativehttp');
    const eventChannel = EventChannel('com.nerelict/nativehttp_stream');
    final listenReady = Completer<void>();
    final starts = <Map<Object?, Object?>>[];
    final cancelled = <int>[];
    late MockStreamHandlerEventSink events;

    messenger.setMockStreamHandler(
      eventChannel,
      MockStreamHandler.inline(
        onListen: (_, sink) {
          events = sink;
          if (!listenReady.isCompleted) listenReady.complete();
        },
      ),
    );
    messenger.setMockMethodCallHandler(methodChannel, (call) async {
      if (call.method == 'startStream') {
        await listenReady.future;
        starts.add(
          (call.arguments as Map<Object?, Object?>),
        );
        return true;
      }
      if (call.method == 'cancelStream') {
        final arguments = call.arguments as Map<Object?, Object?>;
        cancelled.add((arguments['id'] as num).toInt());
        return true;
      }
      return null;
    });
    addTearDown(() {
      messenger.setMockMethodCallHandler(methodChannel, null);
      messenger.setMockStreamHandler(eventChannel, null);
    });

    final firstFuture = NativeHttp.fetchStream(
      'https://example.test/one',
      const <String, String>{'X-Token': 'one'},
      range: 'bytes=0-1',
      timeout: const Duration(seconds: 7),
    );
    await _waitUntil(
      () => starts.length == 1,
      reason: '第一个原生流应启动',
    );
    final firstId = (starts.first['id'] as num).toInt();

    final secondFuture = NativeHttp.fetchStream(
      'https://example.test/two',
      const <String, String>{'X-Token': 'two'},
      method: 'HEAD',
      timeout: const Duration(seconds: 9),
    );
    await _waitUntil(
      () => starts.length == 2,
      reason: '第二个原生流应启动',
    );
    final secondId = (starts.last['id'] as num).toInt();

    events.success(<String, Object?>{
      'id': firstId,
      'type': 'headers',
      'status': HttpStatus.ok,
      'url': 'https://example.test/one',
      'headers': <String, String>{'Content-Type': 'video/mp4'},
    });
    events.success(<String, Object?>{
      'id': secondId,
      'type': 'headers',
      'status': HttpStatus.partialContent,
      'url': 'https://example.test/two',
      'headers': <String, String>{
        'Content-Type': 'video/mp4',
        'Content-Range': 'bytes 0-11/24',
      },
    });
    events.success(<String, Object?>{
      'id': secondId,
      'type': 'end',
    });

    final second = await secondFuture.timeout(const Duration(seconds: 1));
    expect(second, isNotNull);
    expect(second!.status, HttpStatus.partialContent);
    expect(second.headers['content-range'], 'bytes 0-11/24');
    expect(await second.body.expand((chunk) => chunk).toList(), isEmpty);

    events.success(<String, Object?>{
      'id': firstId,
      'type': 'data',
      'bytes': Uint8List.fromList(<int>[1, 2]),
    });
    events.success(<String, Object?>{
      'id': firstId,
      'type': 'data',
      'bytes': Uint8List.fromList(<int>[3]),
    });
    events.success(<String, Object?>{
      'id': firstId,
      'type': 'end',
    });
    final first = await firstFuture.timeout(const Duration(seconds: 1));
    expect(first, isNotNull);
    expect(first!.headers['content-type'], 'video/mp4');
    expect(
      await first.body.expand((chunk) => chunk).toList(),
      <int>[1, 2, 3],
    );

    expect(starts.first['method'], 'GET');
    expect(starts.first['range'], 'bytes=0-1');
    expect(starts.first['connectTimeoutMs'], 7000);
    expect(starts.first['readTimeoutMs'], 7000);
    expect(starts.last['method'], 'HEAD');
    expect(starts.last.containsKey('range'), isFalse);
    expect(starts.last['connectTimeoutMs'], 9000);

    final stalled = NativeHttp.fetchStream(
      'https://example.test/stalled',
      const <String, String>{},
      timeout: const Duration(milliseconds: 30),
    );
    await _waitUntil(
      () => starts.length == 3,
      reason: '超时请求也应到达原生侧',
    );
    final stalledId = (starts.last['id'] as num).toInt();
    expect(await stalled, isNull);
    await _waitUntil(
      () => cancelled.contains(stalledId),
      reason: '超时应取消对应的原生请求',
    );
    expect(cancelled, <int>[stalledId]);

    final activeFuture = NativeHttp.fetchStream(
      'https://example.test/active',
      const <String, String>{},
      timeout: const Duration(seconds: 5),
    );
    await _waitUntil(
      () => starts.length == 4,
      reason: '主动取消的流也应启动',
    );
    final activeId = (starts.last['id'] as num).toInt();
    events.success(<String, Object?>{
      'id': activeId,
      'type': 'headers',
      'status': HttpStatus.ok,
      'url': 'https://example.test/active',
      'headers': <String, String>{'content-type': 'video/mp4'},
    });
    final active = await activeFuture.timeout(const Duration(seconds: 1));
    expect(active, isNotNull);
    final subscription = active!.body.listen((_) {});
    await subscription.cancel();
    await _waitUntil(
      () => cancelled.contains(activeId),
      reason: '取消正文订阅应只停止对应的原生请求',
    );
    expect(cancelled, <int>[stalledId, activeId]);

    final failingFuture = NativeHttp.fetchStream(
      'https://example.test/failing',
      const <String, String>{},
      timeout: const Duration(seconds: 5),
    );
    await _waitUntil(
      () => starts.length == 5,
      reason: '响应头前失败的流也应启动',
    );
    final failingId = (starts.last['id'] as num).toInt();
    events.success(<String, Object?>{
      'id': failingId,
      'type': 'error',
      'code': 'timeout',
      'message': 'SocketTimeoutException',
    });
    expect(
      await failingFuture.timeout(const Duration(seconds: 1)),
      isNull,
      reason: '响应头到达前失败应交给代理回退 dart:io',
    );
    expect(cancelled, <int>[stalledId, activeId]);

    final bodyErrorFuture = NativeHttp.fetchStream(
      'https://example.test/body-error',
      const <String, String>{},
      timeout: const Duration(seconds: 5),
    );
    await _waitUntil(
      () => starts.length == 6,
      reason: '正文报错的流也应启动',
    );
    final bodyErrorId = (starts.last['id'] as num).toInt();
    events.success(<String, Object?>{
      'id': bodyErrorId,
      'type': 'headers',
      'status': HttpStatus.ok,
      'url': 'https://example.test/body-error',
      'headers': <String, String>{'Content-Type': 'video/mp4'},
    });
    final bodyError = await bodyErrorFuture.timeout(const Duration(seconds: 1));
    expect(bodyError, isNotNull);
    final bodyDrain = bodyError!.body.drain<void>();
    events.success(<String, Object?>{
      'id': bodyErrorId,
      'type': 'error',
      'code': 'io',
      'message': 'IOException',
    });
    await expectLater(bodyDrain, throwsA(isA<NativeHttpException>()));

    events.endOfStream();
    await Future<void>.delayed(Duration.zero);
    HttpOverrides.global = previousHttpOverrides;
  });

  test('原生回源可用时走原生栈并透传方法、超时与响应头', () async {
    await _withHarness((harness) async {
      final proxy = StreamingProxy.instance;
      final seen = <_NativeCall>[];

      // 注入一个假的原生栈：返回一个固定分片的响应，并记录被请求的地址。
      proxy.nativeFetcher = (
        String url,
        Map<String, String> headers, {
        String method = 'GET',
        String? range,
        Duration timeout = const Duration(seconds: 40),
      }) async {
        seen.add(
          _NativeCall(
            url: url,
            method: method,
            headers: Map<String, String>.of(headers),
            range: range,
            timeout: timeout,
          ),
        );
        return (
          status: HttpStatus.ok,
          url: url,
          headers: <String, String>{
            'Content-Type': 'video/mp2t',
            'Content-Length': '${_segmentBytes.length}',
            'Accept-Ranges': 'bytes',
          },
          body: Stream<List<int>>.value(_segmentBytes),
        );
      };

      final playback = await proxy.playbackUrl(
        MediaSource.parse(
          url: '${harness.origin}/case/native/seg.ts',
          referer: 'https://site.example/watch',
        ),
      );
      final reply = await _get(playback.url);
      expect(seen, hasLength(1));
      expect(seen.single.url, '${harness.origin}/case/native/seg.ts');
      expect(seen.single.method, 'GET');
      expect(seen.single.range, isNull);
      expect(seen.single.timeout, const Duration(seconds: 20));
      expect(
        _headerValue(seen.single.headers, 'referer'),
        'https://site.example/watch',
      );
      expect(
        _headerValue(seen.single.headers, 'cookie'),
        'sid=secret',
      );
      expect(harness.requests, isEmpty, reason: '原生栈命中时不应再触达 dart:io 源站');
      expect(reply.statusCode, HttpStatus.ok);
      expect(reply.bytes, _segmentBytes);
      expect(reply.contentType, contains('video/mp2t'));
      expect(reply.acceptRanges, 'bytes');
      expect(reply.contentLength, _segmentBytes.length);
    });
  });

  test('原生回源返回 null 时回退 dart:io 且照常工作', () async {
    await _withHarness((harness) async {
      final proxy = StreamingProxy.instance;
      var nativeCalls = 0;
      proxy.nativeFetcher = (
        String url,
        Map<String, String> headers, {
        String method = 'GET',
        String? range,
        Duration timeout = const Duration(seconds: 40),
      }) async {
        nativeCalls++;
        return null;
      };

      final playback = await proxy.playbackUrl(
        MediaSource.parse(
          url: '${harness.origin}/case/auth/index.m3u8',
          referer: 'https://site.example/watch',
        ),
      );
      final reply = await _get(playback.url);
      expect(reply.statusCode, HttpStatus.ok);
      expect(reply.contentType, contains('mpegurl'));
      expect(nativeCalls, greaterThan(0), reason: '确实先尝试了原生栈');
      expect(harness.requests, isNotEmpty, reason: '回退后仍走 dart:io 源站');
      expect(
        harness.requests.first.cookie,
        'sid=secret',
        reason: '回退后 Cookie 照常携带',
      );
    });
  });

  test('原生回源 HEAD 透传方法、Range、超时与同源鉴权头', () async {
    await _withHarness((harness) async {
      final proxy = StreamingProxy.instance;
      final seen = <_NativeCall>[];
      proxy.nativeFetcher = (
        String url,
        Map<String, String> headers, {
        String method = 'GET',
        String? range,
        Duration timeout = const Duration(seconds: 40),
      }) async {
        seen.add(
          _NativeCall(
            url: url,
            method: method,
            headers: Map<String, String>.of(headers),
            range: range,
            timeout: timeout,
          ),
        );
        return (
          status: HttpStatus.partialContent,
          url: url,
          headers: <String, String>{
            'Content-Type': 'video/mp4',
            'Content-Length': '8',
            'Content-Range': 'bytes 5-12/${_rawBytes.length}',
            'Accept-Ranges': 'bytes',
          },
          body: Stream<List<int>>.empty(),
        );
      };

      final playback = await proxy.playbackUrl(
        MediaSource.parse(
          url: '${harness.origin}/case/native/head.mp4',
          referer: 'https://site.example/watch',
          headers: const <String, String>{'X-Playback': 'native-head'},
        ),
      );
      final reply = await _get(
        playback.url,
        method: 'HEAD',
        headers: const <String, String>{'Range': 'bytes=5-12'},
      );

      expect(seen, hasLength(1));
      expect(seen.single.method, 'HEAD');
      expect(seen.single.range, 'bytes=5-12');
      expect(seen.single.timeout, const Duration(seconds: 20));
      expect(
        _headerValue(seen.single.headers, 'referer'),
        'https://site.example/watch',
      );
      expect(_headerValue(seen.single.headers, 'x-playback'), 'native-head');
      expect(harness.requests, isEmpty);
      expect(reply.statusCode, HttpStatus.partialContent);
      expect(reply.bytes, isEmpty);
      expect(reply.contentType, contains('video/mp4'));
      expect(reply.contentRange, 'bytes 5-12/${_rawBytes.length}');
      expect(reply.contentLength, 8);
      expect(reply.acceptRanges, 'bytes');
    });
  });

  test('原生回源逐跳跟随重定向并隔离跨源请求头', () async {
    final cdn = await _Harness.start();
    try {
      await _withHarness((harness) async {
        final proxy = StreamingProxy.instance;
        final calls = <_NativeCall>[];
        final playlist = utf8.encode(
          '#EXTM3U\n'
          '#EXT-X-TARGETDURATION:6\n'
          '#EXTINF:6.0,\n'
          'seg.ts\n'
          '#EXT-X-ENDLIST\n',
        );
        proxy.cookieResolver = (url) async {
          final uri = Uri.parse(url);
          return uri.port == cdn.server.port ? 'cdn-cookie' : 'origin-cookie';
        };
        proxy.nativeFetcher = (
          String url,
          Map<String, String> headers, {
          String method = 'GET',
          String? range,
          Duration timeout = const Duration(seconds: 40),
        }) async {
          calls.add(
            _NativeCall(
              url: url,
              method: method,
              headers: Map<String, String>.of(headers),
              range: range,
              timeout: timeout,
            ),
          );
          final uri = Uri.parse(url);
          if (uri.path == '/case/redirect-hop/start.m3u8') {
            return (
              status: HttpStatus.found,
              url: url,
              headers: const <String, String>{
                'Location': '../hop1/index.m3u8',
              },
              body: Stream<List<int>>.empty(),
            );
          }
          if (uri.path == '/case/hop1/index.m3u8') {
            return (
              status: HttpStatus.found,
              url: url,
              headers: <String, String>{
                'LOCATION': '${cdn.origin}/case/cdn/final.m3u8',
              },
              body: Stream<List<int>>.empty(),
            );
          }
          if (uri.path == '/case/cdn/final.m3u8') {
            return (
              status: HttpStatus.ok,
              url: url,
              headers: <String, String>{
                'CONTENT-TYPE': 'application/vnd.apple.mpegurl',
                'content-length': '${playlist.length}',
              },
              body: Stream<List<int>>.value(playlist),
            );
          }
          return null;
        };

        final redirected = await proxy.playbackUrl(
          MediaSource.parse(
            url: '${harness.origin}/case/redirect-hop/start.m3u8'
                '?token=must-not-leak',
            referer: 'https://site.example/watch',
            headers: const <String, String>{
              'Authorization': 'Bearer local-test',
              'X-Playback': 'custom-value',
            },
          ),
        );
        final reply = await _get(redirected.url);

        expect(reply.statusCode, HttpStatus.ok);
        expect(
          calls.map((call) => Uri.parse(call.url).path),
          <String>[
            '/case/redirect-hop/start.m3u8',
            '/case/hop1/index.m3u8',
            '/case/cdn/final.m3u8',
          ],
        );
        expect(calls.every((call) => call.method == 'GET'), isTrue);
        expect(
          calls.every(
            (call) => call.timeout == const Duration(seconds: 12),
          ),
          isTrue,
        );
        for (final call in calls.take(2)) {
          expect(_headerValue(call.headers, 'cookie'), 'origin-cookie');
          expect(
            _headerValue(call.headers, 'authorization'),
            'Bearer local-test',
          );
          expect(_headerValue(call.headers, 'x-playback'), 'custom-value');
          expect(
            _headerValue(call.headers, 'referer'),
            'https://site.example/watch',
          );
        }
        final cdnCall = calls.last;
        expect(_headerValue(cdnCall.headers, 'cookie'), 'cdn-cookie');
        expect(_headerValue(cdnCall.headers, 'authorization'), isNull);
        expect(_headerValue(cdnCall.headers, 'x-playback'), isNull);
        expect(
          _headerValue(cdnCall.headers, 'referer'),
          'https://site.example/watch',
        );
        expect(_headerValue(cdnCall.headers, 'user-agent'), isNotEmpty);
        expect(harness.requests, isEmpty);
        expect(cdn.requests, isEmpty);

        final segmentLine = utf8
            .decode(reply.bytes)
            .split('\n')
            .map((line) => line.trim())
            .firstWhere((line) => line.startsWith('http://127.0.0.1:'));
        final query = Uri.parse(segmentLine).queryParameters;
        expect(query['u'], '${cdn.origin}/case/cdn/seg.ts');
        expect(query.containsKey('h'), isFalse);
      });
    } finally {
      await cdn.server.close(force: true);
    }
  });

  test('原生回源正文报错向上传播且不会静默回退重试', () async {
    await _withHarness((harness) async {
      final proxy = StreamingProxy.instance;
      var nativeCalls = 0;
      proxy.nativeFetcher = (
        String url,
        Map<String, String> headers, {
        String method = 'GET',
        String? range,
        Duration timeout = const Duration(seconds: 40),
      }) async {
        nativeCalls++;
        return (
          status: HttpStatus.ok,
          url: url,
          headers: const <String, String>{'content-type': 'video/mp4'},
          body: (() async* {
            yield const <int>[0, 0, 0, 0];
            throw const NativeHttpException('io', 'read_failed');
          })(),
        );
      };

      final playback = await proxy.playbackUrl(
        MediaSource.parse(
          url: '${harness.origin}/case/native/broken.mp4',
        ),
      );
      await _getIgnoringBodyError(playback.url);
      await _waitUntil(
        () => proxy.errorForSession(playback.sessionId) != null,
        reason: '原生正文错误应写入当前会话诊断',
      );
      final reason = proxy.errorForSession(playback.sessionId)!;
      expect(reason, contains('回源异常'));
      expect(reason, contains('/case/native/broken.mp4'));
      expect(nativeCalls, 1);
      expect(harness.requests, isEmpty, reason: '正文已开始后不得重做 dart:io 请求');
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

const List<int> _rawBytes = <int>[
  0x00,
  0x00,
  0x00,
  0x18,
  0x66,
  0x74,
  0x79,
  0x70,
  0x6d,
  0x70,
  0x34,
  0x32,
  0x00,
  0x00,
  0x00,
  0x00,
  0x6d,
  0x70,
  0x34,
  0x31,
  0x69,
  0x73,
  0x6f,
  0x6d,
  0x00,
  0x00,
  0x00,
  0x00,
  0x00,
  0x00,
  0x00,
  0x01,
  0x02,
  0x03,
  0x04,
  0x05,
  0x06,
  0x07,
  0x08,
  0x09,
  0x0a,
  0x0b,
  0x0c,
  0x0d,
  0x0e,
  0x0f,
  0x10,
  0x11,
  0x12,
  0x13,
  0x14,
  0x15,
  0x16,
  0x17,
  0x18,
  0x19,
  0x1a,
  0x1b,
  0x1c,
  0x1d,
  0x1e,
  0x1f,
];

const String _singleSegmentPlaylist = '''
#EXTM3U
#EXT-X-TARGETDURATION:6
#EXTINF:6.0,
seg.ts
#EXT-X-ENDLIST
''';

final List<int> _slowStreamChunk = List<int>.filled(32 * 1024, 0);
const int _slowStreamChunkCount = 20;

class _NativeCall {
  const _NativeCall({
    required this.url,
    required this.method,
    required this.headers,
    required this.range,
    required this.timeout,
  });

  final String url;
  final String method;
  final Map<String, String> headers;
  final String? range;
  final Duration timeout;
}

String? _headerValue(Map<String, String> headers, String name) {
  final wanted = name.toLowerCase();
  for (final entry in headers.entries) {
    if (entry.key.toLowerCase() == wanted) return entry.value;
  }
  return null;
}

Future<void> _withHarness(
  Future<void> Function(_Harness harness) body,
) async {
  final temp = await Directory.systemTemp.createTemp('nerelict_proxy_test_');
  final harness = await _Harness.start();
  final proxy = StreamingProxy.instance;
  final originalCookieResolver = proxy.cookieResolver;
  final originalCookieInvalidator = proxy.cookieInvalidator;
  final originalCacheRootResolver = proxy.cacheRootResolver;
  final originalNativeFetcher = proxy.nativeFetcher;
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
      ..cookieInvalidator = originalCookieInvalidator
      ..nativeFetcher = originalNativeFetcher
      ..cacheSegments = true;
    await harness.server.close(force: true);
    if (await temp.exists()) await temp.delete(recursive: true);
  }
}

class _Harness {
  _Harness(this.server);

  final HttpServer server;
  final List<_CapturedRequest> requests = <_CapturedRequest>[];
  final List<String> methods = <String>[];
  final List<String?> ranges = <String?>[];
  final List<String?> xHeaders = <String?>[];
  final Completer<void> slowStarted = Completer<void>();
  final Completer<void> releaseSlow = Completer<void>();
  final Completer<void> slowMediaEnded = Completer<void>();
  int flakyPlaylistAttempts = 0;
  String? redirectTarget;
  String? externalSegmentOrigin;

  String get origin => 'http://127.0.0.1:${server.port}';

  static Future<_Harness> start() async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final harness = _Harness(server);
    server.listen(harness._handle);
    return harness;
  }

  Future<void> _handle(HttpRequest request) async {
    final path = request.uri.path;
    methods.add(request.method);
    ranges.add(request.headers.value(HttpHeaders.rangeHeader));
    xHeaders.add(request.headers.value('x-playback'));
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
    if (path == '/case/raw/media.mp4') {
      await _writeRaw(request, _rawBytes);
      return;
    }
    if (path == '/case/refresh-403/index.m3u8' ||
        path == '/case/refresh-html/index.m3u8' ||
        path == '/case/refresh-split/index.m3u8') {
      if (request.headers.value(HttpHeaders.cookieHeader) == 'fresh-cookie') {
        await _writePlaylist(response, _singleSegmentPlaylist);
        return;
      }
      if (path == '/case/refresh-403/index.m3u8') {
        response.statusCode = HttpStatus.forbidden;
        response.headers.contentType = ContentType.html;
        response.write('<html>forbidden</html>');
        await response.close();
        return;
      }
      if (path == '/case/refresh-html/index.m3u8') {
        await _writeBytes(
          response,
          utf8.encode('<html><body>login</body></html>'),
          contentType: ContentType.html,
        );
        return;
      }
      await _writeBytes(
        response,
        utf8.encode('<html><body>login</body></html>'),
        contentType: ContentType.binary,
      );
      return;
    }
    if (path == '/case/refresh-unchanged/index.m3u8' ||
        path == '/case/refresh-repeat/index.m3u8') {
      response.statusCode = HttpStatus.forbidden;
      response.headers.contentType = ContentType.html;
      response.write('<html>forbidden</html>');
      await response.close();
      return;
    }
    if (path == '/case/refresh-raw/media.mp4') {
      if (request.headers.value(HttpHeaders.cookieHeader) == 'fresh-cookie') {
        await _writeRaw(request, _rawBytes);
        return;
      }
      await _writeBytes(
        response,
        utf8.encode('<html><body>login</body></html>'),
        contentType: ContentType.html,
      );
      return;
    }
    if (path == '/case/redirect-hop/start.m3u8') {
      response.statusCode = HttpStatus.found;
      response.headers.set(
        HttpHeaders.locationHeader,
        '../hop1/index.m3u8',
      );
      await response.close();
      return;
    }
    if (path == '/case/redirect-file/index.m3u8') {
      response.statusCode = HttpStatus.found;
      response.headers.set(HttpHeaders.locationHeader, 'file:///etc/passwd');
      await response.close();
      return;
    }
    if (path == '/case/redirect-loop/index.m3u8') {
      response.statusCode = HttpStatus.found;
      response.headers.set(HttpHeaders.locationHeader, 'index.m3u8');
      await response.close();
      return;
    }
    if (path == '/case/hop1/index.m3u8') {
      final redirect = redirectTarget;
      if (redirect != null) {
        response.statusCode = HttpStatus.found;
        response.headers.set(HttpHeaders.locationHeader, redirect);
        await response.close();
        return;
      }
      final external = externalSegmentOrigin;
      if (external != null) {
        await _writePlaylist(
          response,
          '#EXTM3U\n'
          '#EXT-X-TARGETDURATION:6\n'
          '#EXTINF:6.0,\n'
          '$external/case/cdn/seg-isolated.ts\n'
          '#EXT-X-ENDLIST\n',
        );
        return;
      }
    }
    if (path == '/case/cdn/final.m3u8') {
      await _writePlaylist(response, _singleSegmentPlaylist);
      return;
    }
    if (path == '/case/cdn/seg.ts' || path == '/case/cdn/seg-isolated.ts') {
      await _writeSegment(request, _segmentBytes);
      return;
    }
    if (path == '/case/slow-stream/slow.mp4') {
      response.statusCode = HttpStatus.ok;
      response.headers.contentType = ContentType('video', 'mp4');
      response.headers.contentLength =
          _slowStreamChunk.length * _slowStreamChunkCount;
      response.bufferOutput = false;
      try {
        for (var i = 0; i < _slowStreamChunkCount; i++) {
          response.add(_slowStreamChunk);
          await response.flush();
          await Future<void>.delayed(const Duration(milliseconds: 25));
        }
        await response.close();
      } catch (_) {
        try {
          await response.close();
        } catch (_) {}
      } finally {
        if (!slowMediaEnded.isCompleted) slowMediaEnded.complete();
      }
      return;
    }
    if (path == '/case/broken-stream/broken.mp4') {
      response.statusCode = HttpStatus.ok;
      response.headers.contentType = ContentType('video', 'mp4');
      response.headers.contentLength = 1024;
      final socket = await response.detachSocket();
      try {
        socket.add(List<int>.filled(32, 0));
        await socket.flush();
        await Future<void>.delayed(const Duration(milliseconds: 30));
      } finally {
        socket.destroy();
      }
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
    required this.contentLength,
    required this.acceptRanges,
  });

  final int statusCode;
  final Uint8List bytes;
  final String? contentType;
  final String? cacheHeader;
  final String? contentRange;
  final int contentLength;
  final String? acceptRanges;
}

Future<_Reply> _get(
  String url, {
  String method = 'GET',
  Map<String, String> headers = const <String, String>{},
}) async {
  final client = HttpClient();
  final normalizedMethod = method.toUpperCase();
  try {
    final request = await client.openUrl(normalizedMethod, Uri.parse(url));
    headers.forEach(request.headers.set);
    final response = await request.close();
    final builder = BytesBuilder(copy: false);
    if (normalizedMethod == 'HEAD') {
      await response.drain<void>();
    } else {
      await for (final chunk in response) {
        builder.add(chunk);
      }
    }
    return _Reply(
      statusCode: response.statusCode,
      bytes: builder.takeBytes(),
      contentType: response.headers.contentType?.value,
      cacheHeader: response.headers.value('x-nerelict-cache'),
      contentRange: response.headers.value(HttpHeaders.contentRangeHeader),
      contentLength: response.headers.contentLength,
      acceptRanges: response.headers.value('accept-ranges'),
    );
  } finally {
    client.close(force: true);
  }
}

Future<void> _getIgnoringBodyError(String url) async {
  final client = HttpClient();
  try {
    final request = await client.getUrl(Uri.parse(url));
    final response = await request.close();
    try {
      await response.drain<void>();
    } catch (_) {}
  } catch (_) {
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

Future<void> _writeRaw(HttpRequest request, List<int> bytes) async {
  final response = request.response;
  response.headers.set('accept-ranges', 'bytes');
  response.headers.contentType = ContentType('video', 'mp4');
  var statusCode = HttpStatus.ok;
  var start = 0;
  var end = bytes.length - 1;
  final range = request.headers.value(HttpHeaders.rangeHeader);
  if (range != null) {
    final match = RegExp(r'^bytes=(\d+)-(\d*)$').firstMatch(range);
    if (match != null) {
      start = int.parse(match.group(1)!);
      final rawEnd = match.group(2)!;
      final requestedEnd = rawEnd.isEmpty ? end : int.parse(rawEnd);
      if (start < 0 || start >= bytes.length || requestedEnd < start) {
        response.statusCode = HttpStatus.requestedRangeNotSatisfiable;
        response.headers.set(
          HttpHeaders.contentRangeHeader,
          'bytes */${bytes.length}',
        );
        response.headers.contentLength = 0;
        await response.close();
        return;
      }
      if (requestedEnd < end) end = requestedEnd;
      statusCode = HttpStatus.partialContent;
      response.headers.set(
        HttpHeaders.contentRangeHeader,
        'bytes $start-$end/${bytes.length}',
      );
    }
  }
  response.statusCode = statusCode;
  response.headers.contentLength = end - start + 1;
  if (request.method.toUpperCase() == 'HEAD') {
    await response.close();
    return;
  }
  response.add(bytes.sublist(start, end + 1));
  await response.close();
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
