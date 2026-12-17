// 0.9.9 点击接管离线真机夹具。
//
// 用法：
//   dart run tool/serve_takeover_fixture.dart
//   dart run tool/serve_takeover_fixture.dart --self-test
//
// 同进程启动主站与跨域副站（端口不同即不同源），内置一段 1.7KB 的 H.264
// MP4 与 692B 的 MP3，并把 MP3 封进两段 MPEG-TS，供 HLS 离线播放。页面不向
// 终端输出 URL、请求头值或令牌；只记录不含敏感信息的 `requestAt`、
// `pauseObservedAt` 等事件及脱敏后的 HTTP 结果。
import 'dart:async';
import 'dart:convert';
import 'dart:io';

const String defaultHost = '127.0.0.1';
const int defaultPort = 8899;
const int defaultCrossPort = 8898;
const String defaultToken = 'fixture-token-0.9.9';
const String _mp4Route = 'normal-mp4';
const String _toneRoute = 'tone-mp3';

// 公开合成样例：blue.mp4（1775B）与 tone.mp3（692B）。
const String _bundledMp4Base64 =
    'AAAAJGZ0eXBpc29tAAACAGlzb21pc282aXNvMmF2YzFtcDQxAAAC7W1vb3YAAABsbXZoZAAAAAAAAAAAAAAAAAAAA+gAAAAAAAEA'
    'AAEAAAAAAAAAAAAAAAABAAAAAAAAAAAAAAAAAAAAAQAAAAAAAAAAAAAAAAAAQAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA'
    'AAIAAAHwdHJhawAAAFx0a2hkAAAAAwAAAAAAAAAAAAAAAQAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAABAAAAAAAAAAAAAAAAAAAA'
    'AQAAAAAAAAAAAAAAAAAAQAAAAABAAAAAQAAAAAABjG1kaWEAAAAgbWRoZAAAAAAAAAAAAAAAAAAAQAAAAAAAVcQAAAAAAC1oZGxy'
    'AAAAAAAAAAB2aWRlAAAAAAAAAAAAAAAAVmlkZW9IYW5kbGVyAAAAATdtaW5mAAAAFHZtaGQAAAABAAAAAAAAAAAAAAAkZGluZgAA'
    'ABxkcmVmAAAAAAAAAAEAAAAMdXJsIAAAAAEAAAD3c3RibAAAAKtzdHNkAAAAAAAAAAEAAACbYXZjMQAAAAAAAAABAAAAAAAAAAAA'
    'AAAAAAAAAABAAEAASAAAAEgAAAAAAAAAARRMYXZjNjMuMS4xMDIgbGlieDI2NAAAAAAAAAAAAAAAABj//wAAADVhdmNDAWQACv/h'
    'ABhnZAAKrNlEJsBEAAADAAQAAAMAIDxIllgBAAZo6+PLIsD9+PgAAAAAEHBhc3AAAAABAAAAAQAAABBzdHRzAAAAAAAAAAAAAAAQ'
    'c3RzYwAAAAAAAAAAAAAAFHN0c3oAAAAAAAAAAAAAAAAAAAAQc3RjbwAAAAAAAAAAAAAAKG12ZXgAAAAgdHJleAAAAAAAAAABAAAA'
    'AQAAAAAAAAAAAAAAAAAAAGF1ZHRhAAAAWW1ldGEAAAAAAAAAIWhkbHIAAAAAAAAAAG1kaXJhcHBsAAAAAAAAAAAAAAAALGlsc3QA'
    'AAAkqXRvbwAAABxkYXRhAAAAAQAAAABMYXZmNjMuMS4xMDIAAACQbW9vZgAAABBtZmhkAAAAAAAAAAEAAAB4dHJhZgAAACR0Zmhk'
    'AAAAOQAAAAEAAAAAAAADEQAAEAAAAALdAQEAAAAAABR0ZmR0AQAAAAAAAAAAAAAAAAAAOHRydW4AAAoFAAAABAAAAJgCAAAAAAAC'
    '3QAAIAAAAAAOAABAAAAAAAwAABAAAAAADAAAEAAAAAMLbWRhdAAAAq0GBf//qdxF6b3m2Ui3lizYINkj7u94MjY0IC0gY29yZSAx'
    'NjUgcjMyMjIgYjM1NjA1YSAtIEguMjY0L01QRUctNCBBVkMgY29kZWMgLSBDb3B5bGVmdCAyMDAzLTIwMjUgLSBodHRwOi8vd3d3'
    'LnZpZGVvbGFuLm9yZy94MjY0Lmh0bWwgLSBvcHRpb25zOiBjYWJhYz0xIHJlZj0zIGRlYmxvY2s9MTowOjAgYW5hbHlzZT0weDM6'
    'MHgxMTMgbWU9aGV4IHN1Ym1lPTcgcHN5PTEgcHN5X3JkPTEuMDA6MC4wMCBtaXhlZF9yZWY9MSBtZV9yYW5nZT0xNiBjaHJvbWFf'
    'bWU9MSB0cmVsbGlzPTEgOHg4ZGN0PTEgY3FtPTAgZGVhZHpvbmU9MjEsMTEgZmFzdF9wc2tpcD0xIGNocm9tYV9xcF9vZmZzZXQ9'
    'LTIgdGhyZWFkcz0xIGxvb2thaGVhZF90aHJlYWRzPTEgc2xpY2VkX3RocmVhZHM9MCBucj0wIGRlY2ltYXRlPTEgaW50ZXJsYWNl'
    'ZD0wIGJsdXJheV9jb21wYXQ9MCBjb25zdHJhaW5lZF9pbnRyYT0wIGJmcmFtZXM9MyBiX3B5cmFtaWQ9MiBiX2FkYXB0PTEgYl9i'
    'aWFzPTAgZGlyZWN0PTEgd2VpZ2h0Yj0xIG9wZW5fZ29wPTAgd2VpZ2h0cD0yIGtleWludD0yNTAga2V5aW50X21pbj00IHNjZW5l'
    'Y3V0PTQwIGludHJhX3JlZnJlc2g9MCByY19sb29rYWhlYWQ9NDAgcmM9Y3JmIG1idHJlZT0xIGNyZj0yMy4wIHFjb21wPTAuNjAg'
    'cXBtaW49MCBxcG1heD02OSBxcHN0ZXA9NCBpcF9yYXRpbz0xLjQwIGFxPTE6MS4wMACAAAAAKGWIhAAS//7oyfzLLXnmdRqJlloP'
    'laccwj0dI/65B2ZLyCHBWQeLicEAAAAKQZojbEEP/qpX3gAAAAhBnkF4gj8B1QAAAAgBnmJqQQ8CxgAAAENtZnJhAAAAK3RmcmEB'
    'AAAAAAAAAQAAAAAAAAABAAAAAAAAIAAAAAAAAAADEQEBAQAAABBtZnJvAAAAAAAAAEM=';

const String _bundledMp3Base64 =
    'SUQzBAAAAAAAIlRTU0UAAAAOAAADTGF2ZjYzLjEuMTAyAAAAAAAAAAAAAAD/4xjEAArIAuW5QQAC/0d22wAB8HwfPxACAIS4Pg/r'
    'B8Hz7igIXFwfD+UDFHn+UdoD/KO4f5T39CrAAUAUCgYAAAAyLxAij/r/4xjEDxCxQsW5kygAJdMi9/kCJkBjAglQAPsSEzA6PImI'
    'h0OoY3/4RAEARIPB4od//8OmBoShIGv/EoSBoSnQav//////////4xjEBw7YpkgB3gAA//////hoRgAGAWAIX6BoBxgZg3GEiD0Y'
    'TYuhiW3OGPwK8Ye4NBgkglAIDsLgDgICEuCyS/WygADVjQT/4xjEBg1gom5YDjpi78/I/8NaIv8zpQECiMHhDNwabM8AvAwVJ8wf'
    'Qyqlpv7tn9Lv7f/X++n/7v///7q1///2QIIxAAQh+PD/4xjECw7opjQAB7JIChgcgPmEUDgYt43Z4/ajm4CLGYngOhhDggmCMBkb'
    'EBlogQJAXS///t/r////////Wv//69yoQ4KMOAz/4xjECg1opjgABv5ExIpMJXDANEwAcLSMDIVJDAYQjogAtwAAoGAGgEYGAHx4'
    'AkKwAdQmj////13AAAD2Di3t///QJg1IGLn/4xjEDw1gooJZVQACBQoGBwmBh0hgcFZ4Gsg4HqDmjjJs2QMP7dv9X+3/7v6f////'
    'b/61/xlBwHhlP8ZgqCEgaskXA9S8Pu7/4xjEFBGROqABlFAAOgDq3hBgnQAwAByt5Bf/wA4AsTxXC/J///IxbJ1H5Oo//8Lg+XDw'
    'f//AZoPjTRP//caVBd3AA//9VVb/4xjECAyIlrh5xgAAf9qqqn/1RIkSliQMFJORBSR6JQVDuVBZ9YKswVBY9gqDT5UFn4Kg0HcJ'
    'KkxBTUU0LjCqqqqqqqqqqqo=';

int _configuredPort(String name, int fallback) {
  final raw = Platform.environment[name]?.trim();
  final parsed = int.tryParse(raw ?? '');
  if (parsed == null || parsed < 1 || parsed > 65535) return fallback;
  return parsed;
}

String _stampValue(double ms) => ms.toStringAsFixed(1);

class _TestResponse {
  _TestResponse({
    required this.status,
    required this.headers,
    required this.bytes,
  });

  final int status;
  final HttpHeaders headers;
  final List<int> bytes;

  String get text => utf8.decode(bytes, allowMalformed: true);
}

class FixtureServer {
  FixtureServer({
    this.host = defaultHost,
    this.primaryPort = defaultPort,
    this.crossPort = defaultCrossPort,
    this.token = defaultToken,
    void Function(String line)? onLog,
  }) : _onLog = onLog ?? stdout.writeln;

  final String host;
  final int primaryPort;
  final int crossPort;
  final String token;
  final void Function(String line) _onLog;
  final Stopwatch _clock = Stopwatch();
  final List<Map<String, Object?>> recordedEvents = <Map<String, Object?>>[];

  HttpServer? _primary;
  HttpServer? _cross;
  late List<int> _mp4;
  late List<int> _mp3;
  late List<int> _tsFirst;
  late List<int> _tsSecond;
  late String _playlist;
  int get livePrimaryPort => _primary!.port;
  int get liveCrossPort => _cross!.port;

  Future<void> start() async {
    _clock.start();
    _mp4 = base64Decode(_bundledMp4Base64);
    _mp3 = base64Decode(_bundledMp3Base64);
    if (_mp4.length != 1775 || _mp3.length != 692) {
      throw StateError('内置媒体长度不符：${_mp4.length}/${_mp3.length}');
    }
    final frames = _extractMp3Frames(_mp3);
    _tsFirst = _buildMpegTs(ptsTicks: 0, frames: frames, repeats: 4);
    _tsSecond = _buildMpegTs(
      ptsTicks: 233280,
      frames: frames,
      repeats: 4,
    );
    _playlist = _makePlaylist(
      'first.ts',
      'second.ts',
    );
    _primary = await HttpServer.bind(host, primaryPort);
    try {
      _cross = await HttpServer.bind(host, crossPort);
    } catch (_) {
      await _primary!.close(force: true);
      rethrow;
    }
    _primary!.listen((req) => _dispatch(req, cross: false));
    _cross!.listen((req) => _dispatch(req, cross: true));
    _onLog(
      '[+0.0ms] READY primary=http://$host:${_primary!.port}/ '
      'cross=http://$host:${_cross!.port}/ '
      '（端口不同即跨源，手机需分别 adb reverse）',
    );
  }

  Future<void> close() async {
    await _primary?.close(force: true);
    await _cross?.close(force: true);
    _primary = null;
    _cross = null;
  }

  String _stamp() {
    final elapsed = _clock.elapsedMicroseconds / 1000;
    return '+$elapsed.toStringAsFixed(1)ms';
  }

  Future<void> _dispatch(HttpRequest req, {required bool cross}) async {
    final path = req.uri.path;
    if (path == '/__fixture/event') {
      await _handleEvent(req);
      return;
    }
    _prepare(req, cross: cross);
    if (req.method == 'OPTIONS') {
      req.response.statusCode = HttpStatus.noContent;
      await _closeQuietly(req);
      return;
    }
    final route = _safeRoute(path, cross: cross);
    final tokenSeen = req.headers.value('x-token') != null;
    try {
      if (cross) {
        await _routeCross(req, path);
      } else {
        await _routePrimary(req, path);
      }
    } catch (_) {
      try {
        req.response.statusCode = HttpStatus.internalServerError;
        req.response.headers.contentType = ContentType.text;
        if (req.method != 'HEAD') req.response.write('fixture error');
      } catch (_) {}
    }
    await _closeQuietly(req);
    _onLog(
      '[${_stamp()}] HTTP route=$route status=${req.response.statusCode} '
      'tokenSeen=$tokenSeen',
    );
  }

  Future<void> _closeQuietly(HttpRequest req) async {
    try {
      await req.response.close();
    } catch (_) {}
  }

  void _prepare(HttpRequest req, {required bool cross}) {
    final h = req.response.headers;
    h.set(HttpHeaders.cacheControlHeader, 'no-store');
    h.set('x-content-type-options', 'nosniff');
    if (cross) {
      h.set('access-control-allow-origin', '*');
      h.set(
        'access-control-allow-headers',
        'X-Token, Authorization, Content-Type, Range',
      );
      h.set('access-control-allow-methods', 'GET, HEAD, POST, OPTIONS');
      h.set(
        'access-control-expose-headers',
        'Content-Range, Content-Length, X-Fixture-Token-Seen',
      );
    }
  }

  String _safeRoute(String path, {required bool cross}) {
    if (cross) {
      switch (path) {
        case '/cross.m3u8':
          return 'cross-body-hls';
        case '/redirect-target.m3u8':
          return 'cross-redirect-hls';
        case '/cross-0.ts':
        case '/cross-1.ts':
          return 'cross-segment';
        case '/favicon.ico':
          return 'favicon';
        default:
          return 'unknown';
      }
    }
    switch (path) {
      case '/':
        return 'index';
      case '/fixture.js':
        return 'fixture-js';
      case '/fixture.css':
        return 'fixture-css';
      case '/preload.html':
        return 'preload';
      case '/normal.html':
        return 'normal';
      case '/secure.html':
        return 'secure';
      case '/body.html':
        return 'body';
      case '/redirect.html':
        return 'redirect';
      case '/delayed.html':
        return 'delayed';
      case '/compete.html':
        return 'compete';
      case '/ambiguous.html':
        return 'ambiguous';
      case '/spa.html':
      case '/spa-step':
        return 'spa';
      case '/pagehide.html':
        return 'pagehide';
      case '/pagehide-target.html':
        return 'pagehide-target';
      case '/pause-fail.html':
        return 'pause-fail';
      case '/pause-delay.html':
        return 'pause-delay';
      case '/media/normal.mp4':
        return _mp4Route;
      case '/media/tone.mp3':
        return _toneRoute;
      case '/media/first.ts':
        return 'delayed-first-ts';
      case '/media/second.ts':
        return 'delayed-second-ts';
      case '/media/second.m3u8':
        return 'delayed-hls';
      case '/stream/preload.m3u8':
        return 'preload-hls';
      case '/stream/ad.m3u8':
        return 'ad-hls';
      case '/stream/a.m3u8':
        return 'hls-a';
      case '/stream/b.m3u8':
        return 'hls-b';
      case '/stream/after-push.m3u8':
        return 'after-push-hls';
      case '/stream/after-pop.m3u8':
        return 'after-pop-hls';
      case '/stream/after-pagehide.m3u8':
        return 'after-pagehide-hls';
      case '/stream/pause-fail.m3u8':
        return 'pause-fail-hls';
      case '/stream/pause-delay.m3u8':
        return 'pause-delay-hls';
      case '/stream/secure':
        return 'secure-hls';
      case '/stream/secure-0.ts':
      case '/stream/secure-1.ts':
        return 'secure-segment';
      case '/same-body.m3u8':
        return 'body-same-hls';
      case '/api/body-same':
        return 'body-same-api';
      case '/api/body-cross':
        return 'body-cross-api';
      case '/redirect/cross':
        return 'redirect-cross';
      default:
        return 'unknown';
    }
  }

  Future<void> _routePrimary(HttpRequest req, String path) async {
    switch (path) {
      case '/':
        _sendHtml(req, _indexPage());
        return;
      case '/fixture.js':
        _sendText(req, _fixtureJs(), ContentType('text', 'javascript'));
        return;
      case '/fixture.css':
        _sendText(req, _fixtureCss(), ContentType('text', 'css'));
        return;
      case '/preload.html':
        _sendHtml(req, _preloadPage());
        return;
      case '/normal.html':
        _sendHtml(req, _normalPage());
        return;
      case '/secure.html':
        _sendHtml(req, _securePage());
        return;
      case '/body.html':
        _sendHtml(req, _bodyPage());
        return;
      case '/redirect.html':
        _sendHtml(req, _redirectPage());
        return;
      case '/delayed.html':
        _sendHtml(req, _delayedPage());
        return;
      case '/compete.html':
        _sendHtml(req, _competePage());
        return;
      case '/ambiguous.html':
        _sendHtml(req, _ambiguousPage());
        return;
      case '/spa.html':
      case '/spa-step':
        _sendHtml(req, _spaPage());
        return;
      case '/pagehide.html':
        _sendHtml(req, _pageHidePage());
        return;
      case '/pagehide-target.html':
        _sendHtml(req, _pageHideTargetPage());
        return;
      case '/pause-fail.html':
        _sendHtml(req, _pauseFailPage());
        return;
      case '/pause-delay.html':
        _sendHtml(req, _pauseDelayPage());
        return;
      case '/media/normal.mp4':
        _sendBytes(req, _mp4, ContentType('video', 'mp4'));
        return;
      case '/media/tone.mp3':
        _sendBytes(req, _mp3, ContentType('audio', 'mpeg'));
        return;
      case '/media/first.ts':
        _sendBytes(req, _tsFirst, ContentType('video', 'mp2t'));
        return;
      case '/media/second.ts':
        _sendBytes(req, _tsSecond, ContentType('video', 'mp2t'));
        return;
      case '/media/second.m3u8':
      case '/stream/preload.m3u8':
      case '/stream/ad.m3u8':
      case '/stream/a.m3u8':
      case '/stream/b.m3u8':
      case '/stream/after-push.m3u8':
      case '/stream/after-pop.m3u8':
      case '/stream/after-pagehide.m3u8':
      case '/stream/pause-fail.m3u8':
      case '/stream/pause-delay.m3u8':
        _sendManifest(req, _playlist);
        return;
      case '/stream/secure':
        if (!_tokenMatches(req)) {
          _sendForbidden(req);
          return;
        }
        _sendManifest(
          req,
          _makePlaylist('secure-0.ts', 'secure-1.ts'),
        );
        return;
      case '/stream/secure-0.ts':
        if (!_tokenMatches(req)) {
          _sendForbidden(req);
          return;
        }
        _sendBytes(req, _tsFirst, ContentType('video', 'mp2t'));
        return;
      case '/stream/secure-1.ts':
        if (!_tokenMatches(req)) {
          _sendForbidden(req);
          return;
        }
        _sendBytes(req, _tsSecond, ContentType('video', 'mp2t'));
        return;
      case '/same-body.m3u8':
        if (!_tokenMatches(req)) {
          _sendForbidden(req);
          return;
        }
        _sendManifest(req, _playlist);
        return;
      case '/api/body-same':
        if (!_tokenMatches(req)) {
          _sendForbidden(req);
          return;
        }
        _sendJson(
          req,
          <String, Object?>{
            'url': '${_primaryOrigin(req)}/same-body.m3u8',
          },
        );
        return;
      case '/api/body-cross':
        if (!_tokenMatches(req)) {
          _sendForbidden(req);
          return;
        }
        _sendJson(
          req,
          <String, Object?>{
            'url': '${_crossOrigin(req)}/cross.m3u8',
          },
        );
        return;
      case '/redirect/cross':
        req.response.statusCode = HttpStatus.found;
        req.response.headers.set(
          HttpHeaders.locationHeader,
          '${_crossOrigin(req)}/redirect-target.m3u8',
        );
        req.response.headers.contentLength = 0;
        return;
      case '/favicon.ico':
        req.response.statusCode = HttpStatus.noContent;
        return;
      default:
        _sendNotFound(req);
        return;
    }
  }

  Future<void> _routeCross(HttpRequest req, String path) async {
    switch (path) {
      case '/cross.m3u8':
        if (req.headers.value('x-token') != null) {
          _sendForbidden(req);
          return;
        }
        _sendManifest(req, _makePlaylist('cross-0.ts', 'cross-1.ts'));
        return;
      case '/redirect-target.m3u8':
        req.response.headers.set(
          'x-fixture-token-seen',
          req.headers.value('x-token') == null ? 'false' : 'true',
        );
        _sendManifest(req, _makePlaylist('cross-0.ts', 'cross-1.ts'));
        return;
      case '/cross-0.ts':
        if (req.headers.value('x-token') != null) {
          _sendForbidden(req);
          return;
        }
        _sendBytes(req, _tsFirst, ContentType('video', 'mp2t'));
        return;
      case '/cross-1.ts':
        if (req.headers.value('x-token') != null) {
          _sendForbidden(req);
          return;
        }
        _sendBytes(req, _tsSecond, ContentType('video', 'mp2t'));
        return;
      case '/favicon.ico':
        req.response.statusCode = HttpStatus.noContent;
        return;
      default:
        _sendNotFound(req);
        return;
    }
  }

  bool _tokenMatches(HttpRequest req) => req.headers.value('x-token') == token;

  String _requestHost(HttpRequest req) {
    final raw =
        req.headers.value(HttpHeaders.hostHeader) ?? '$host:${_primary?.port}';
    if (raw.startsWith('[')) {
      final end = raw.indexOf(']');
      if (end > 0) return raw.substring(0, end + 1);
    }
    final colon = raw.lastIndexOf(':');
    return colon > 0 ? raw.substring(0, colon) : raw;
  }

  String _primaryOrigin(HttpRequest req) =>
      'http://${_requestHost(req)}:${_primary!.port}';

  String _crossOrigin(HttpRequest req) =>
      'http://${_requestHost(req)}:${_cross!.port}';

  void _sendText(HttpRequest req, String body, ContentType type) {
    req.response.headers.contentType = type;
    final bytes = utf8.encode(body);
    req.response.headers.contentLength = bytes.length;
    if (req.method != 'HEAD') req.response.add(bytes);
  }

  void _sendHtml(HttpRequest req, String body) =>
      _sendText(req, body, ContentType.html);

  void _sendJson(HttpRequest req, Object body) =>
      _sendText(req, jsonEncode(body), ContentType.json);

  void _sendManifest(HttpRequest req, String body) => _sendText(
        req,
        body,
        ContentType('application', 'vnd.apple.mpegurl'),
      );

  void _sendForbidden(HttpRequest req) {
    req.response.statusCode = HttpStatus.forbidden;
    _sendText(
      req,
      'fixture forbidden\n',
      ContentType.text,
    );
  }

  void _sendNotFound(HttpRequest req) {
    req.response.statusCode = HttpStatus.notFound;
    _sendText(req, 'fixture not found\n', ContentType.text);
  }

  void _sendBytes(HttpRequest req, List<int> bytes, ContentType type) {
    req.response.headers.contentType = type;
    req.response.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
    final range = _parseByteRange(
        req.headers.value(HttpHeaders.rangeHeader), bytes.length);
    if (range == null && req.headers.value(HttpHeaders.rangeHeader) != null) {
      req.response.statusCode = HttpStatus.requestedRangeNotSatisfiable;
      req.response.headers.set(
        HttpHeaders.contentRangeHeader,
        'bytes */${bytes.length}',
      );
      req.response.headers.contentLength = 0;
      return;
    }
    var start = 0;
    var end = bytes.length - 1;
    if (range != null) {
      start = range.start;
      end = range.end;
      req.response.statusCode = HttpStatus.partialContent;
      req.response.headers.set(
        HttpHeaders.contentRangeHeader,
        'bytes $start-$end/${bytes.length}',
      );
    }
    final count = end - start + 1;
    req.response.headers.contentLength = count;
    if (req.method != 'HEAD') {
      req.response.add(bytes.sublist(start, end + 1));
    }
  }

  Future<void> _handleEvent(HttpRequest req) async {
    try {
      var raw = '';
      if (req.method == 'GET') {
        raw = req.uri.queryParameters['d'] ?? '';
      } else if (req.method == 'POST') {
        if ((req.contentLength > 4096)) {
          req.response.statusCode = HttpStatus.requestEntityTooLarge;
          await _closeQuietly(req);
          return;
        }
        raw = await utf8.decoder.bind(req).join().timeout(
              const Duration(seconds: 2),
            );
        if (raw.length > 4096) {
          req.response.statusCode = HttpStatus.requestEntityTooLarge;
          await _closeQuietly(req);
          return;
        }
      } else {
        req.response.statusCode = HttpStatus.methodNotAllowed;
        await _closeQuietly(req);
        return;
      }
      final decoded = jsonDecode(raw);
      if (decoded is! Map) {
        req.response.statusCode = HttpStatus.badRequest;
        await _closeQuietly(req);
        return;
      }
      final kind = '${decoded['kind'] ?? ''}';
      final route = '${decoded['route'] ?? 'media'}';
      final at = decoded['at'];
      if (!RegExp(r'^[a-zA-Z][a-zA-Z0-9-]{0,31}$').hasMatch(kind) ||
          !RegExp(r'^[a-z0-9-]{1,32}$').hasMatch(route) ||
          at is! num ||
          !at.isFinite ||
          at < 0) {
        req.response.statusCode = HttpStatus.badRequest;
        await _closeQuietly(req);
        return;
      }
      final event = <String, Object?>{
        'kind': kind,
        'route': route,
        'at': at,
      };
      for (final key in const <String>['origin', 'status', 'paused', 'muted']) {
        final value = decoded[key];
        if (value is num || value is bool) event[key] = value;
      }
      if ('${event['origin'] ?? ''}'.isNotEmpty && event['origin'] is! num) {
        event.remove('origin');
      }
      if ('${event['status'] ?? ''}'.isNotEmpty && event['status'] is! num) {
        event.remove('status');
      }
      recordedEvents.add(event);
      if (recordedEvents.length > 500) recordedEvents.removeAt(0);
      final extras = <String>[];
      if (event['status'] is num) extras.add('status=${event['status']}');
      if (event['paused'] is bool) extras.add('paused=${event['paused']}');
      if (event['muted'] is bool) extras.add('muted=${event['muted']}');
      _onLog(
        '[${_stamp()}] $kind route=$route at=${_stampValue(at.toDouble())}ms'
        '${extras.isEmpty ? '' : ' ${extras.join(' ')}'}',
      );
      req.response.statusCode = HttpStatus.noContent;
    } catch (_) {
      req.response.statusCode = HttpStatus.badRequest;
    }
    await _closeQuietly(req);
  }

  String _indexPage() {
    final items = <List<String>>[
      <String>['/preload.html', '预载 / 自动播放', '静置 30 秒不自动弹，空点击不能归因旧预载'],
      <String>['/normal.html', '普通 MP4 / 渐进式', '点击后播放 MP4 与页面原声，验证先停声'],
      <String>['/secure.html', '无后缀 HLS + X-Token', '带令牌可播；移除令牌稳定返回 403'],
      <String>['/body.html', '正文发现同源 / 跨域', '同源保留令牌，跨域剥离令牌'],
      <String>['/redirect.html', '跨源 302', '跨域目标剥离令牌，分片带令牌即 403'],
      <String>['/delayed.html', '先 TS、300ms 后 m3u8', '分片不抢跑，只接管后到的主播放列表'],
      <String>['/delayed.html?delay=10000', '延迟 10 秒强候选', '16 秒内仍可打开'],
      <String>['/delayed.html?delay=17000', '延迟 17 秒候选', '超过 16 秒不再自动接管'],
      <String>['/compete.html', '广告 HLS + 主视频 MP4', '优先本次点击起播的主视频'],
      <String>['/ambiguous.html', '两个无关 HLS 并列', '同级冲突不猜，不自动弹'],
      <String>[
        '/spa.html',
        'SPA pushState / 后退',
        'pushState 仍接管；popstate 取消待决任务'
      ],
      <String>['/pagehide.html', 'pagehide 离开', '离开页面后迟到候选不能回弹'],
      <String>['/pause-fail.html', '停声失败', '返回失败，不打开内置播放器'],
      <String>['/pause-delay.html', '停声延迟 650ms', '超 300ms 取消；迟到成功不回弹'],
    ];
    final cards = StringBuffer();
    for (final item in items) {
      cards
        ..writeln('<a class="card" href="${item[0]}">')
        ..writeln('<strong>${item[1]}</strong>')
        ..writeln('<span>${item[2]}</span>')
        ..writeln('<code>${item[0]}</code>')
        ..writeln('</a>');
    }
    return _page(
      'Nerelict 0.9.9 点击接管夹具',
      '<h1>点击接管夹具</h1>'
          '<p class="lead">先确认“自动接管”和“点击捕获”均开启。'
          '若用 adb reverse，请同时转发主站与跨域副站两个端口。</p>'
          '<section class="grid">$cards</section>',
    );
  }

  String _preloadPage() => _page(
        '预载不自动接管',
        '''
<h1>预载不自动接管</h1>
<p class="lead">页面一打开就预载并静音自动播放。静置 30 秒只更新嗅探列表，不应弹浮层。
随后点击空按钮也不应把点击前的预载算进来。</p>
<video class="preview" data-route="preload-mp4"
  src="/media/normal.mp4" autoplay muted loop playsinline></video>
<video data-route="preload-hidden" src="/media/normal.mp4"
  preload="auto" playsinline hidden></video>
<div class="actions">
  <button id="noop">空点击（不应打开预载视频）</button>
</div>
<p id="status" class="status">准备中…</p>
<script>
(function () {
  var status = document.getElementById('status');
  fetch('/stream/preload.m3u8').then(function (r) {
    status.textContent = '预载响应 ' + r.status + '，等待静置与空点击';
  }, function () {
    status.textContent = '预载请求失败';
  });
  document.getElementById('noop').onclick = function () {
    Fixture.report('action', 'preload-noop');
    status.textContent = '已空点击；本次没有新起播请求，不应打开旧预载';
  };
})();
</script>
''',
      );

  String _normalPage() => _page(
        '普通 MP4',
        '''
<h1>普通 MP4 / 渐进式</h1>
<p class="lead">点击后同时播放 MP4 与页面原声。接管前应把对应页面媒体暂停并静音。</p>
<div class="media-card">
  <video id="mainVideo" data-route="normal-mp4"
    src="/media/normal.mp4" controls loop playsinline preload="auto"></video>
  <audio id="pageTone" data-route="normal-audio"
    src="/media/tone.mp3" loop preload="auto"></audio>
</div>
<div class="actions">
  <button id="start">播放普通 MP4</button>
</div>
<p id="status" class="status">尚未点击</p>
<script>
(function () {
  var video = document.getElementById('mainVideo');
  var tone = document.getElementById('pageTone');
  var status = document.getElementById('status');
  document.getElementById('start').onclick = function () {
    Fixture.report('action', 'normal-click');
    try { video.currentTime = 0; } catch (e) {}
    try { tone.currentTime = 0; } catch (e) {}
    video.play().then(function () {
      status.textContent = 'MP4 正在播放';
    }, function (e) {
      status.textContent = '视频播放失败：' + e;
    });
    tone.play().catch(function () {});
  };
})();
</script>
''',
      );

  String _securePage() => _page(
        '无后缀 HLS 与令牌',
        '''
<h1>无后缀 HLS + X-Token</h1>
<p class="lead">同一按钮先启动页面原声，再请求无后缀清单。
带令牌回源成功；不带头稳定 403，恢复令牌后再次成功。</p>
<div class="media-card compact">
  <audio id="pageTone" data-route="secure-audio"
    src="/media/tone.mp3" loop preload="auto"></audio>
  <button id="withToken">带 X-Token 请求并接管</button>
  <button id="withoutToken" class="secondary">去掉 X-Token（预期 403）</button>
</div>
<p id="status" class="status">尚未点击</p>
<script>
(function () {
  var tone = document.getElementById('pageTone');
  var status = document.getElementById('status');
  document.getElementById('withToken').onclick = function () {
    Fixture.report('action', 'secure-with-token');
    try { tone.currentTime = 0; } catch (e) {}
    tone.play().catch(function () {});
    status.textContent = '请求中（带令牌）…';
    fetch('/stream/secure', {
      headers: { 'X-Token': Fixture.token }
    }).then(function (r) {
      status.textContent = '带令牌响应：' + r.status + '（200 才可能接管）';
    }, function () {
      status.textContent = '带令牌请求失败';
    });
  };
  document.getElementById('withoutToken').onclick = function () {
    Fixture.report('action', 'secure-missing-token');
    status.textContent = '请求中（无令牌）…';
    fetch('/stream/secure', { headers: {} }).then(function (r) {
      status.textContent = '无令牌响应：' + r.status + '（应为 403）';
    }, function () {
      status.textContent = '无令牌请求失败';
    });
  };
})();
</script>
''',
      );

  String _bodyPage() => _page(
        '正文媒体来源边界',
        '''
<h1>正文发现的同源与跨域地址</h1>
<p class="lead">接口都把令牌放在原请求里。正文里的同源清单保留令牌；
跨域清单必须剥离令牌，否则跨域站返回 403。</p>
<div class="actions">
  <button id="same">正文同源地址（应带令牌成功）</button>
  <button id="cross">正文跨域地址（应剥离令牌成功）</button>
</div>
<p id="status" class="status">尚未点击</p>
<script>
(function () {
  var status = document.getElementById('status');
  function load(api, label) {
    Fixture.report('action', label);
    status.textContent = label + '：请求中…';
    fetch(api, { headers: { 'X-Token': Fixture.token } }).then(function (r) {
      status.textContent = label + '：接口 ' + r.status;
    }, function () {
      status.textContent = label + '：接口请求失败';
    });
  }
  document.getElementById('same').onclick = function () {
    load('/api/body-same', 'body-same');
  };
  document.getElementById('cross').onclick = function () {
    load('/api/body-cross', 'body-cross');
  };
})();
</script>
''',
      );

  String _redirectPage() => _page(
        '跨源 302',
        '''
<h1>跨源 302</h1>
<p class="lead">主站带令牌请求后 302 到副站端口。正文与重定向目标分离记录；
播放代理回源时不得把令牌带到跨域目标或跨域分片。</p>
<div class="actions">
  <button id="go">请求跨源 302</button>
</div>
<p id="status" class="status">尚未点击</p>
<script>
(function () {
  var status = document.getElementById('status');
  document.getElementById('go').onclick = function () {
    Fixture.report('action', 'redirect-cross');
    status.textContent = '请求中…';
    fetch('/redirect/cross', {
      headers: { 'X-Token': Fixture.token }
    }).then(function (r) {
      status.textContent = '重定向响应：' + r.status + '，等待接管与回源';
    }, function () {
      status.textContent = '重定向请求失败';
    });
  };
})();
</script>
''',
      );

  String _delayedPage() => _page(
        '同次点击延迟候选',
        '''
<h1>先到 TS，后到 m3u8</h1>
<p class="lead">同一次点击先请求分片，再按 URL 的 <code>delay</code> 参数
（默认 300ms）请求主清单。分片不触发，只接管后到清单一次。</p>
<div class="media-card compact">
  <audio id="pageTone" data-route="delayed-audio"
    src="/media/tone.mp3" loop preload="auto"></audio>
  <button id="go">点击后先 TS 再 m3u8</button>
</div>
<p id="status" class="status">尚未点击</p>
<script>
(function () {
  var params = new URLSearchParams(location.search);
  var parsed = parseInt(params.get('delay') || '300', 10);
  var delay = isNaN(parsed) ? 300 : Math.max(0, Math.min(30000, parsed));
  var tone = document.getElementById('pageTone');
  var status = document.getElementById('status');
  document.getElementById('status').textContent = '本次延迟：' + delay + 'ms';
  document.getElementById('go').onclick = function () {
    Fixture.report('delay-click', 'delayed-click');
    try { tone.currentTime = 0; } catch (e) {}
    tone.play().catch(function () {});
    status.textContent = '先请求 TS…';
    fetch('/media/first.ts').then(function (r) {
      status.textContent = 'TS 响应 ' + r.status + '，等待 ' + delay + 'ms';
    }, function () {});
    setTimeout(function () {
      status.textContent = '请求主清单…';
      fetch('/media/second.m3u8').then(function (r) {
        status.textContent = '清单响应 ' + r.status + '（延迟 ' + delay + 'ms）';
      }, function () {
        status.textContent = '清单请求失败';
      });
    }, delay);
  };
})();
</script>
''',
      );

  String _competePage() => _page(
        '主视频优先于广告 HLS',
        '''
<h1>广告 HLS + 主视频 MP4</h1>
<p class="lead">同一次点击让可见主视频转播，同时请求广告 HLS。
仲裁应按“本次点击起播的主视频”优先，只打开 MP4。</p>
<div class="media-card">
  <video id="mainVideo" data-route="compete-main-mp4"
    src="/media/normal.mp4" controls loop playsinline preload="auto"></video>
</div>
<div class="actions">
  <button id="go">点击起播主视频并取广告 HLS</button>
</div>
<p id="status" class="status">尚未点击</p>
<script>
(function () {
  var video = document.getElementById('mainVideo');
  var status = document.getElementById('status');
  document.getElementById('go').onclick = function () {
    Fixture.report('action', 'compete-click');
    try { video.currentTime = 0; } catch (e) {}
    video.play().catch(function () {});
    status.textContent = '主视频起播，同时请求广告 HLS…';
    fetch('/stream/ad.m3u8').then(function (r) {
      status.textContent = '广告 HLS 响应 ' + r.status;
    }, function () {});
  };
})();
</script>
''',
      );

  String _ambiguousPage() => _page(
        '两个无关 HLS 并列',
        '''
<h1>两个无关 HLS 并列</h1>
<p class="lead">同一次点击同时请求两份无关清单，且没有活动主视频证据。
仲裁不应猜测，只把两项留在列表。</p>
<div class="media-card compact">
  <audio id="pageTone" data-route="ambiguous-audio"
    src="/media/tone.mp3" preload="auto"></audio>
  <button id="go">同时请求 A / B 两份 HLS</button>
</div>
<p id="status" class="status">尚未点击</p>
<script>
(function () {
  var tone = document.getElementById('pageTone');
  var status = document.getElementById('status');
  document.getElementById('go').onclick = function () {
    Fixture.report('action', 'ambiguous-click');
    try { tone.currentTime = 0; } catch (e) {}
    tone.play().catch(function () {});
    status.textContent = '同时请求 A / B…';
    Promise.all([
      fetch('/stream/a.m3u8'),
      fetch('/stream/b.m3u8')
    ]).then(function (rs) {
      status.textContent = 'A=' + rs[0].status + '，B=' + rs[1].status;
    }, function () {
      status.textContent = '请求失败';
    });
  };
})();
</script>
''',
      );

  String _spaPage() => _page(
        'SPA 导航取消',
        '''
<h1>pushState 不取消，后退取消</h1>
<p class="lead">第一项在同次点击 pushState 后取流，应仍能接管且 Referer 保留点击前页面。
第二项先 pushState 再后退，popstate 后迟到的请求不应再自动接管。</p>
<div class="actions column">
  <button id="push">pushState 后取流（应接管）</button>
  <button id="back" class="secondary">pushState 后立刻后退（应取消）</button>
</div>
<p id="status" class="status"></p>
<script>
(function () {
  var status = document.getElementById('status');
  function showPath() {
    status.textContent = '当前路径：' + location.pathname;
  }
  showPath();
  window.addEventListener('popstate', showPath);
  document.getElementById('push').onclick = function () {
    history.pushState({ step: 1 }, '', '/spa-step');
    Fixture.report('action', 'spa-push');
    showPath();
    fetch('/stream/after-push.m3u8').then(function (r) {
      status.textContent = 'pushState 后清单响应 ' + r.status;
    }, function () {});
  };
  document.getElementById('back').onclick = function () {
    history.pushState({ step: 2 }, '', '/spa-step');
    Fixture.report('action', 'spa-back');
    history.back();
    setTimeout(function () {
      fetch('/stream/after-pop.m3u8').then(function () {}, function () {});
    }, 260);
  };
})();
</script>
''',
      );

  String _pageHidePage() => _page(
        'pagehide 取消待决任务',
        '''
<h1>pagehide 离开</h1>
<p class="lead">点击后先安排一个迟到请求，再马上离开页面。
pagehide 之后不应再打开内置播放器，也不应出现迟到回弹。</p>
<div class="actions column">
  <button id="leave">延时取流后马上离开（应取消）</button>
  <a class="button secondary" href="/pagehide-target.html">普通链接离开</a>
</div>
<p id="status" class="status">尚未点击</p>
<script>
(function () {
  document.getElementById('leave').onclick = function () {
    document.getElementById('status').textContent = '即将离开…';
    setTimeout(function () {
      fetch('/stream/after-pagehide.m3u8').catch(function () {});
    }, 260);
    setTimeout(function () {
      location.href = '/pagehide-target.html';
    }, 40);
  };
})();
</script>
''',
      );

  String _pageHideTargetPage() => _page(
        '已离开原页面',
        '''
<h1>已通过 pagehide 离开</h1>
<p class="lead">若没有迟到回弹，说明旧会话随 pagehide 正常取消。</p>
<p id="status" class="status"></p>
<script>
(function () {
  var nav = performance.getEntriesByType('navigation')[0];
  document.getElementById('status').textContent =
    '跳转类型：' + (nav && nav.type ? nav.type : '已到达');
})();
</script>
''',
      );

  String _pauseFailPage() => _page(
        '停声失败夹具',
        '''
<h1>停声失败夹具</h1>
<p class="lead">点击会启动循环原声并请求清单；夹具让停声函数直接返回失败。
宿主应在 300ms 内取消打开，内置播放器不得出现。</p>
<div class="media-card compact">
  <audio id="pageTone" data-route="pause-fail-audio"
    src="/media/tone.mp3" loop preload="auto"></audio>
  <button id="go">启动原声并触发接管（停声失败）</button>
  <button id="stop" class="secondary">手动停止声音</button>
</div>
<p id="status" class="status">尚未点击</p>
<script>
(function () {
  var tone = document.getElementById('pageTone');
  var status = document.getElementById('status');
  window.__ssPauseForTakeover = function (targetKey) {
    Fixture.report('pauseFail', 'pause-fail-audio');
    return JSON.stringify({
      ok: false,
      count: 1,
      target: true,
      fallback: false,
      error: 'fixture-pause-fail'
    });
  };
  document.getElementById('go').onclick = function () {
    Fixture.report('action', 'pause-fail-click');
    try { tone.currentTime = 0; } catch (e) {}
    tone.play().catch(function () {});
    status.textContent = '请求清单并等待停声失败…';
    fetch('/stream/pause-fail.m3u8').catch(function () {});
  };
  document.getElementById('stop').onclick = function () {
    try { tone.pause(); } catch (e) {}
    tone.muted = true;
    status.textContent = '已手动停声';
  };
})();
</script>
''',
      );

  String _pauseDelayPage() => _page(
        '停声延迟夹具',
        '''
<h1>停声延迟夹具</h1>
<p class="lead">停声函数阻塞 650ms 后才真正暂停并静音，晚于宿主 300ms 截止。
宿主应取消打开；迟到的成功也不能回弹。</p>
<div class="media-card compact">
  <audio id="pageTone" data-route="pause-delay-audio"
    src="/media/tone.mp3" loop preload="auto"></audio>
  <button id="go">启动原声并触发接管（停声延迟）</button>
  <button id="stop" class="secondary">手动停止声音</button>
</div>
<p id="status" class="status">尚未点击</p>
<script>
(function () {
  var tone = document.getElementById('pageTone');
  var status = document.getElementById('status');
  var params = new URLSearchParams(location.search);
  var parsed = parseInt(params.get('ms') || '650', 10);
  var delay = isNaN(parsed) ? 650 : Math.max(350, Math.min(2000, parsed));
  window.__ssPauseForTakeover = function (targetKey) {
    Fixture.report('pauseDelayStart', 'pause-delay-audio');
    var until = performance.now() + delay;
    while (performance.now() < until) {}
    var nodes = document.querySelectorAll('video,audio');
    for (var i = 0; i < nodes.length; i++) {
      try { nodes[i].pause(); } catch (e) {}
      try { nodes[i].muted = true; } catch (e) {}
    }
    Fixture.report('pauseObservedAt', 'pause-delay-audio', {
      paused: true,
      muted: true
    });
    return JSON.stringify({
      ok: true,
      count: nodes.length,
      target: true,
      fallback: false
    });
  };
  document.getElementById('go').onclick = function () {
    Fixture.report('action', 'pause-delay-click');
    try { tone.currentTime = 0; } catch (e) {}
    tone.play().catch(function () {});
    status.textContent = '请求清单并等待延迟停声…';
    fetch('/stream/pause-delay.m3u8').catch(function () {});
  };
  document.getElementById('stop').onclick = function () {
    try { tone.pause(); } catch (e) {}
    tone.muted = true;
    status.textContent = '已手动停声';
  };
})();
</script>
''',
      );

  String _page(String title, String body) => '''
<!doctype html>
<html lang="zh-CN">
<head>
  <meta charset="utf-8">
  <meta name="viewport" content="width=device-width,initial-scale=1">
  <title>$title</title>
  <link rel="stylesheet" href="/fixture.css">
  <script src="/fixture.js"></script>
</head>
<body>
<main>
$body
<p class="back"><a href="/">← 返回夹具首页</a></p>
</main>
</body>
</html>
''';

  String _fixtureJs() {
    final tokenJson = jsonEncode(token);
    return r'''
(function () {
  if (window.__fixtureLoaded) return;
  window.__fixtureLoaded = true;
  var TOKEN = __TOKEN__;

  function routeOf(raw) {
    try {
      var u = new URL(String(raw || ''), location.href);
      if (u.origin !== location.origin) return '';
      var p = u.pathname;
      if (p === '/stream/secure') return 'secure-hls';
      if (p === '/stream/preload.m3u8') return 'preload-hls';
      if (p === '/stream/ad.m3u8') return 'ad-hls';
      if (p === '/stream/a.m3u8') return 'hls-a';
      if (p === '/stream/b.m3u8') return 'hls-b';
      if (p === '/stream/after-push.m3u8') return 'after-push-hls';
      if (p === '/stream/after-pop.m3u8') return 'after-pop-hls';
      if (p === '/stream/after-pagehide.m3u8') return 'after-pagehide-hls';
      if (p === '/stream/pause-fail.m3u8') return 'pause-fail-hls';
      if (p === '/stream/pause-delay.m3u8') return 'pause-delay-hls';
      if (p === '/api/body-same') return 'body-same-api';
      if (p === '/api/body-cross') return 'body-cross-api';
      if (p === '/redirect/cross') return 'redirect-cross';
      if (p === '/media/first.ts') return 'delayed-first-ts';
      if (p === '/media/second.m3u8') return 'delayed-hls';
      if (p === '/media/normal.mp4') return 'normal-mp4';
      if (p === '/media/tone.mp3') return 'tone-mp3';
      return '';
    } catch (e) {
      return '';
    }
  }

  function mediaRoute(el) {
    try {
      var marked = el && el.getAttribute ? el.getAttribute('data-route') : '';
      if (marked) return marked;
      return routeOf((el && (el.currentSrc || el.src)) || '') || 'media';
    } catch (e) {
      return 'media';
    }
  }

  function report(kind, route, extra) {
    var payload = {
      kind: kind,
      route: route || 'media',
      at: Math.round(performance.now() * 10) / 10,
      origin: Math.round(performance.timeOrigin)
    };
    if (extra) {
      for (var k in extra) {
        if (Object.prototype.hasOwnProperty.call(extra, k)) payload[k] = extra[k];
      }
    }
    var text;
    try { text = JSON.stringify(payload); } catch (e) { return; }
    try {
      if (navigator.sendBeacon &&
          navigator.sendBeacon('/__fixture/event', text)) {
        return;
      }
    } catch (e) {}
    try {
      var img = new Image();
      img.src = '/__fixture/event?d=' + encodeURIComponent(text);
    } catch (e) {}
  }

  var nativeFetch = window.fetch;
  if (nativeFetch) {
    window.fetch = function (input, init) {
      var raw = typeof input === 'string' ? input : (input && input.url) || '';
      var route = routeOf(raw);
      if (route) report('requestAt', route);
      var ret;
      try {
        ret = nativeFetch.apply(this, arguments);
      } catch (e) {
        if (route) report('requestFailed', route);
        throw e;
      }
      if (route && ret && typeof ret.then === 'function') {
        ret.then(function (res) {
          report('requestDone', route, { status: res && res.status || 0 });
        }, function () {
          report('requestFailed', route);
        });
      }
      return ret;
    };
  }

  document.addEventListener('loadstart', function (e) {
    var el = e.target;
    if (!el || (el.tagName !== 'VIDEO' && el.tagName !== 'AUDIO')) return;
    report('requestAt', mediaRoute(el));
  }, true);
  document.addEventListener('playing', function (e) {
    var el = e.target;
    if (!el || (el.tagName !== 'VIDEO' && el.tagName !== 'AUDIO')) return;
    report('playObservedAt', mediaRoute(el), {
      paused: !!el.paused,
      muted: !!el.muted
    });
  }, true);
  document.addEventListener('pause', function (e) {
    var el = e.target;
    if (!el || (el.tagName !== 'VIDEO' && el.tagName !== 'AUDIO')) return;
    report('pauseObservedAt', mediaRoute(el), {
      paused: !!el.paused,
      muted: !!el.muted
    });
  }, true);

  window.Fixture = {
    token: TOKEN,
    report: report,
    routeOf: routeOf
  };
})();
'''
        .replaceFirst('__TOKEN__', tokenJson);
  }

  String _fixtureCss() => r'''
:root {
  color-scheme: light dark;
  --bg: #f5f6f8;
  --fg: #1e2430;
  --card: #ffffff;
  --line: #d7dce5;
  --accent: #315efb;
  --muted: #5e6878;
}
@media (prefers-color-scheme: dark) {
  :root {
    --bg: #151922;
    --fg: #edf1f7;
    --card: #202633;
    --line: #343d4e;
    --accent: #7d9bff;
    --muted: #aeb8c8;
  }
}
* { box-sizing: border-box; }
body {
  margin: 0;
  background: var(--bg);
  color: var(--fg);
  font-family: system-ui, -apple-system, "Segoe UI", sans-serif;
  line-height: 1.55;
}
main {
  max-width: 860px;
  margin: 0 auto;
  padding: 20px 16px 40px;
}
h1 { font-size: 1.45rem; line-height: 1.25; margin: 8px 0 12px; }
p { margin: 10px 0; }
.lead { color: var(--muted); }
.grid {
  display: grid;
  grid-template-columns: repeat(auto-fit, minmax(240px, 1fr));
  gap: 12px;
  margin-top: 18px;
}
.card {
  display: flex;
  flex-direction: column;
  gap: 6px;
  padding: 14px;
  border: 1px solid var(--line);
  border-radius: 14px;
  background: var(--card);
  color: inherit;
  text-decoration: none;
}
.card strong { color: var(--accent); }
.card span { color: var(--muted); font-size: 0.92rem; }
code {
  font-size: 0.82rem;
  overflow-wrap: anywhere;
  color: var(--muted);
}
.media-card {
  margin: 16px 0;
  padding: 14px;
  border: 1px solid var(--line);
  border-radius: 14px;
  background: var(--card);
}
.media-card.compact { display: flex; flex-direction: column; gap: 10px; }
video { width: 100%; max-height: 360px; border-radius: 10px; background: #000; }
audio { width: 100%; }
.preview { width: 160px; height: 160px; object-fit: contain; }
.actions { display: flex; flex-wrap: wrap; gap: 10px; margin: 14px 0; }
.actions.column { flex-direction: column; align-items: stretch; }
button, .button {
  display: inline-flex;
  align-items: center;
  justify-content: center;
  min-height: 46px;
  padding: 10px 16px;
  border: 0;
  border-radius: 12px;
  background: var(--accent);
  color: #fff;
  font: inherit;
  font-weight: 650;
  text-decoration: none;
  cursor: pointer;
}
button.secondary, .button.secondary {
  background: transparent;
  color: var(--fg);
  border: 1px solid var(--line);
}
.status {
  padding: 10px 12px;
  border: 1px dashed var(--line);
  border-radius: 10px;
  color: var(--muted);
  white-space: pre-wrap;
}
.back { margin-top: 28px; }
.back a { color: var(--accent); }
''';

  String _makePlaylist(String first, String second) => '''
#EXTM3U
#EXT-X-VERSION:3
#EXT-X-TARGETDURATION:3
#EXT-X-MEDIA-SEQUENCE:0
#EXTINF:2.592,
$first
#EXTINF:2.592,
$second
#EXT-X-ENDLIST
''';
}

class _ByteRange {
  const _ByteRange(this.start, this.end);
  final int start;
  final int end;
}

_ByteRange? _parseByteRange(String? raw, int length) {
  if (raw == null || raw.trim().isEmpty) return null;
  final match = RegExp(r'^bytes=(\d*)-(\d*)$').firstMatch(raw.trim());
  if (match == null) return null;
  final left = match.group(1) ?? '';
  final right = match.group(2) ?? '';
  if (left.isEmpty && right.isEmpty) return null;
  int start;
  int end;
  if (left.isEmpty) {
    final suffix = int.tryParse(right);
    if (suffix == null || suffix <= 0) return null;
    start = suffix >= length ? 0 : length - suffix;
    end = length - 1;
  } else {
    final parsedStart = int.tryParse(left);
    if (parsedStart == null || parsedStart < 0 || parsedStart >= length) {
      return null;
    }
    start = parsedStart;
    if (right.isEmpty) {
      end = length - 1;
    } else {
      final parsedEnd = int.tryParse(right);
      if (parsedEnd == null || parsedEnd < start) return null;
      end = parsedEnd >= length ? length - 1 : parsedEnd;
    }
  }
  if (start > end) return null;
  return _ByteRange(start, end);
}

List<int> _extractMp3Frames(List<int> bytes) {
  var offset = 0;
  if (bytes.length >= 10 &&
      bytes[0] == 0x49 &&
      bytes[1] == 0x44 &&
      bytes[2] == 0x33) {
    final size = ((bytes[6] & 0x7f) << 21) |
        ((bytes[7] & 0x7f) << 14) |
        ((bytes[8] & 0x7f) << 7) |
        (bytes[9] & 0x7f);
    offset = 10 + size;
  }
  const bitrates = <int>[
    0,
    8,
    16,
    24,
    32,
    40,
    48,
    56,
    64,
    80,
    96,
    112,
    128,
    144,
    160,
    0,
  ];
  final frames = <int>[];
  while (offset + 4 <= bytes.length) {
    if (bytes[offset] != 0xff || (bytes[offset + 1] & 0xe0) != 0xe0) {
      break;
    }
    final version = (bytes[offset + 1] >> 3) & 3;
    final layer = (bytes[offset + 1] >> 1) & 3;
    final bitrateIndex = (bytes[offset + 2] >> 4) & 15;
    final rateIndex = (bytes[offset + 2] >> 2) & 3;
    final padding = (bytes[offset + 2] >> 1) & 1;
    final sampleRates = version == 3
        ? const <int>[44100, 48000, 32000, 0]
        : version == 2
            ? const <int>[22050, 24000, 16000, 0]
            : const <int>[11025, 12000, 8000, 0];
    final sampleRate = sampleRates[rateIndex];
    final bitrate = bitrates[bitrateIndex] * 1000;
    if (layer == 0 || sampleRate == 0 || bitrate == 0) break;
    final coefficient = layer == 3
        ? 48
        : layer == 2
            ? 144
            : version == 3
                ? 144
                : 72;
    final frameLength = (coefficient * bitrate ~/ sampleRate) + padding;
    if (frameLength < 24 || offset + frameLength > bytes.length) break;
    frames.addAll(bytes.sublist(offset, offset + frameLength));
    offset += frameLength;
  }
  if (frames.isEmpty) throw StateError('内置 MP3 帧解析失败');
  return frames;
}

List<int> _buildMpegTs({
  required int ptsTicks,
  required List<int> frames,
  required int repeats,
}) {
  final audio = <int>[];
  for (var i = 0; i < repeats; i++) {
    audio.addAll(frames);
  }
  final pesLength = audio.length + 8;
  final pes = <int>[
    0x00,
    0x00,
    0x01,
    0xc0,
    (pesLength >> 8) & 0xff,
    pesLength & 0xff,
    0x80,
    0x80,
    0x05,
    ..._encodePts(ptsTicks),
    ...audio,
  ];
  final pat = _mpegCrc(
    <int>[
      0x00,
      0xb0,
      0x0d,
      0x00,
      0x01,
      0xc1,
      0x00,
      0x00,
      0x00,
      0x01,
      0xe1,
      0x00,
    ],
  );
  final pmt = _mpegCrc(
    <int>[
      0x02,
      0xb0,
      0x12,
      0x00,
      0x01,
      0xc1,
      0x00,
      0x00,
      0xe1,
      0x01,
      0xf0,
      0x00,
      0x03,
      0xe1,
      0x01,
      0xf0,
      0x00,
    ],
  );
  final out = <int>[
    ..._tsPacket(
      pid: 0,
      payload: <int>[0x00, ...pat],
      payloadStart: true,
      continuity: 0,
    ),
    ..._tsPacket(
      pid: 0x1000,
      payload: <int>[0x00, ...pmt],
      payloadStart: true,
      continuity: 0,
    ),
  ];
  var offset = 0;
  var continuity = 0;
  var first = true;
  while (offset < pes.length) {
    final maxPayload = first ? 176 : 184;
    final end =
        offset + maxPayload > pes.length ? pes.length : offset + maxPayload;
    final chunk = pes.sublist(offset, end);
    out.addAll(
      _tsPacket(
        pid: 0x0101,
        payload: chunk,
        payloadStart: first,
        continuity: continuity++ & 0x0f,
        pcrTicks: first ? ptsTicks : null,
      ),
    );
    offset = end;
    first = false;
  }
  return out;
}

List<int> _encodePts(int ticks) {
  final value = ticks & 0x1ffffffff;
  return <int>[
    0x21 | ((value >> 29) & 0x0e),
    (value >> 22) & 0xff,
    0x01 | ((value >> 14) & 0xfe),
    (value >> 7) & 0xff,
    0x01 | ((value << 1) & 0xfe),
  ];
}

List<int> _encodePcr(int ticks) {
  final base = ticks & 0x1ffffffff;
  return <int>[
    (base >> 25) & 0xff,
    (base >> 17) & 0xff,
    (base >> 9) & 0xff,
    (base >> 1) & 0xff,
    ((base & 1) << 7) | 0x7e,
    0x00,
  ];
}

List<int> _tsPacket({
  required int pid,
  required List<int> payload,
  required bool payloadStart,
  required int continuity,
  int? pcrTicks,
}) {
  if (payload.length > 184) {
    throw ArgumentError('TS 单包负载超过 184 字节');
  }
  final adaptationTotal = 188 - 4 - payload.length;
  if (pcrTicks != null && adaptationTotal < 8) {
    throw ArgumentError('PCR 包负载空间不足');
  }
  if (pcrTicks == null && adaptationTotal == 1) {
    final packet = <int>[
      0x47,
      ((payloadStart ? 0x40 : 0) | ((pid >> 8) & 0x1f)),
      pid & 0xff,
      0x30 | (continuity & 0x0f),
      0x00,
      ...payload,
    ];
    if (packet.length != 188) throw StateError('TS 包长度错误');
    return packet;
  }
  final hasAdaptation = adaptationTotal > 0;
  final control = hasAdaptation ? 0x30 : 0x10;
  final packet = <int>[
    0x47,
    ((payloadStart ? 0x40 : 0) | ((pid >> 8) & 0x1f)),
    pid & 0xff,
    control | (continuity & 0x0f),
  ];
  if (hasAdaptation) {
    packet.add(adaptationTotal - 1);
    if (adaptationTotal > 1) {
      final hasPcr = pcrTicks != null;
      packet.add(hasPcr ? 0x10 : 0x00);
      if (hasPcr) packet.addAll(_encodePcr(pcrTicks));
      while (packet.length < 4 + adaptationTotal) {
        packet.add(0xff);
      }
    }
  }
  packet.addAll(payload);
  if (packet.length != 188) throw StateError('TS 包长度错误');
  return packet;
}

List<int> _mpegCrc(List<int> section) {
  var crc = 0xffffffff;
  for (final byte in section) {
    crc ^= byte << 24;
    for (var bit = 0; bit < 8; bit++) {
      if ((crc & 0x80000000) != 0) {
        crc = ((crc << 1) ^ 0x04c11db7) & 0xffffffff;
      } else {
        crc = (crc << 1) & 0xffffffff;
      }
    }
  }
  return <int>[
    ...section,
    (crc >> 24) & 0xff,
    (crc >> 16) & 0xff,
    (crc >> 8) & 0xff,
    crc & 0xff,
  ];
}

bool _tsLooksValid(List<int> bytes) {
  if (bytes.length < 188 * 3 || bytes.length % 188 != 0) return false;
  for (var i = 0; i < bytes.length; i += 188) {
    if (bytes[i] != 0x47) return false;
  }
  int pid(int packet) =>
      ((bytes[packet * 188 + 1] & 0x1f) << 8) | bytes[packet * 188 + 2];
  if (pid(0) != 0 || pid(1) != 0x1000 || pid(2) != 0x0101) return false;
  final audioHeader = 2 * 188 + 4;
  final adaptationControl = (bytes[audioHeader - 1] >> 4) & 3;
  final payloadOffset = adaptationControl == 3
      ? audioHeader + 1 + bytes[audioHeader]
      : audioHeader;
  return payloadOffset + 4 <= bytes.length &&
      bytes[payloadOffset] == 0x00 &&
      bytes[payloadOffset + 1] == 0x00 &&
      bytes[payloadOffset + 2] == 0x01 &&
      bytes[payloadOffset + 3] == 0xc0;
}

Future<_TestResponse> _testRequest(
  HttpClient client,
  String url, {
  Map<String, String> headers = const <String, String>{},
  bool followRedirects = true,
}) async {
  final req = await client.getUrl(Uri.parse(url));
  req.followRedirects = followRedirects;
  headers.forEach(req.headers.set);
  final res = await req.close();
  final bytes = await res.fold<List<int>>(
    <int>[],
    (out, chunk) => out..addAll(chunk),
  );
  return _TestResponse(
    status: res.statusCode,
    headers: res.headers,
    bytes: bytes,
  );
}

Future<int> runFixtureSelfTest() async {
  var passed = 0;
  final failures = <String>[];
  void check(bool ok, String label, [Object? detail]) {
    if (ok) {
      passed++;
      stdout.writeln('  ✓ $label');
    } else {
      failures.add(label);
      stdout.writeln('  ✗ $label${detail == null ? '' : ' → $detail'}');
    }
  }

  final logs = <String>[];
  const token = 'self-test-token';
  final server = FixtureServer(
    host: '127.0.0.1',
    primaryPort: 0,
    crossPort: 0,
    token: token,
    onLog: logs.add,
  );
  await server.start();
  final client = HttpClient()..connectionTimeout = const Duration(seconds: 3);
  try {
    final primary = 'http://127.0.0.1:${server.livePrimaryPort}';
    final cross = 'http://127.0.0.1:${server.liveCrossPort}';

    final index = await _testRequest(client, '$primary/');
    check(index.status == 200 && index.text.contains('点击接管夹具'), '首页可访问');
    check(
      index.text.contains('/secure.html') &&
          index.text.contains('/pause-delay.html') &&
          index.text.contains('/delayed.html?delay=10000'),
      '首页覆盖全部真机场景入口',
    );
    final js = await _testRequest(client, '$primary/fixture.js');
    check(
      js.status == 200 &&
          js.text.contains('pauseObservedAt') &&
          js.text.contains('requestAt'),
      '页面事件脚本记录 requestAt / pauseObservedAt',
    );
    final css = await _testRequest(client, '$primary/fixture.css');
    check(css.status == 200 && css.text.contains('.media-card'), '样式表可访问');

    final mp4 = await _testRequest(client, '$primary/media/normal.mp4');
    check(
      mp4.status == 200 &&
          mp4.bytes.length == 1775 &&
          utf8.decode(mp4.bytes.sublist(4, 8)) == 'ftyp' &&
          (mp4.headers.contentType?.mimeType ?? '') == 'video/mp4',
      '内置普通 MP4 可访问且长度正确',
    );
    final range = await _testRequest(
      client,
      '$primary/media/normal.mp4',
      headers: <String, String>{'Range': 'bytes=0-15'},
    );
    check(
      range.status == 206 &&
          range.bytes.length == 16 &&
          range.headers.value('content-range') == 'bytes 0-15/1775',
      'MP4 支持字节区间',
    );
    final mp3 = await _testRequest(client, '$primary/media/tone.mp3');
    check(
      mp3.status == 200 &&
          mp3.bytes.length == 692 &&
          mp3.text.substring(0, 3) == 'ID3',
      '内置 MP3 可访问且长度正确',
    );

    final ts = await _testRequest(client, '$primary/media/first.ts');
    check(
      ts.status == 200 && _tsLooksValid(ts.bytes),
      'MPEG-TS 分段含 PAT / PMT / MPEG 音频 PES',
      ts.bytes.length,
    );
    final ts2 = await _testRequest(client, '$primary/media/second.ts');
    check(
      ts2.status == 200 && _tsLooksValid(ts2.bytes),
      '第二段 MPEG-TS 有效',
    );

    final secureNo = await _testRequest(client, '$primary/stream/secure');
    check(secureNo.status == 403, '无后缀 HLS 缺 X-Token 返回 403');
    final secureWrong = await _testRequest(
      client,
      '$primary/stream/secure',
      headers: const <String, String>{'X-Token': 'wrong'},
    );
    check(secureWrong.status == 403, '无后缀 HLS 错 X-Token 返回 403');
    final secure = await _testRequest(
      client,
      '$primary/stream/secure',
      headers: const <String, String>{'X-Token': token},
    );
    check(
      secure.status == 200 &&
          secure.text.contains('#EXTM3U') &&
          secure.text.contains('secure-0.ts'),
      '无后缀 HLS 带 X-Token 可读取清单',
    );
    final secureSegNo =
        await _testRequest(client, '$primary/stream/secure-0.ts');
    check(secureSegNo.status == 403, '受保护 HLS 分片缺令牌返回 403');
    final secureSeg = await _testRequest(
      client,
      '$primary/stream/secure-0.ts',
      headers: const <String, String>{'X-Token': token},
    );
    check(
      secureSeg.status == 200 && _tsLooksValid(secureSeg.bytes),
      '受保护 HLS 分片带令牌可播放',
    );

    final bodySameApiNo = await _testRequest(client, '$primary/api/body-same');
    check(bodySameApiNo.status == 403, '正文同源接口缺令牌 403');
    final bodySameApi = await _testRequest(
      client,
      '$primary/api/body-same',
      headers: const <String, String>{'X-Token': token},
    );
    check(
      bodySameApi.status == 200 &&
          bodySameApi.text.contains('$primary/same-body.m3u8'),
      '正文同源接口返回同源清单地址',
    );
    final bodySameNo = await _testRequest(client, '$primary/same-body.m3u8');
    check(bodySameNo.status == 403, '正文同源清单缺令牌 403');
    final bodySame = await _testRequest(
      client,
      '$primary/same-body.m3u8',
      headers: const <String, String>{'X-Token': token},
    );
    check(bodySame.status == 200, '正文同源清单带令牌成功');

    final bodyCrossApi = await _testRequest(
      client,
      '$primary/api/body-cross',
      headers: const <String, String>{'X-Token': token},
    );
    check(
      bodyCrossApi.status == 200 &&
          bodyCrossApi.text.contains('$cross/cross.m3u8'),
      '正文跨域接口返回副站地址',
    );
    final crossNo = await _testRequest(client, '$cross/cross.m3u8');
    check(crossNo.status == 200, '正文跨域清单去掉令牌后成功');
    final crossWith = await _testRequest(
      client,
      '$cross/cross.m3u8',
      headers: const <String, String>{'X-Token': token},
    );
    check(crossWith.status == 403, '正文跨域清单夹带令牌会被拒绝');
    final crossSegWith = await _testRequest(
      client,
      '$cross/cross-0.ts',
      headers: const <String, String>{'X-Token': token},
    );
    check(crossSegWith.status == 403, '跨域分片夹带令牌会被拒绝');
    final crossSeg = await _testRequest(client, '$cross/cross-0.ts');
    check(
      crossSeg.status == 200 && _tsLooksValid(crossSeg.bytes),
      '跨域分片剥离令牌后可播放',
    );

    final redirect = await _testRequest(
      client,
      '$primary/redirect/cross',
      headers: const <String, String>{'X-Token': token},
      followRedirects: false,
    );
    check(
      redirect.status == 302 &&
          redirect.headers.value(HttpHeaders.locationHeader) ==
              '$cross/redirect-target.m3u8',
      '跨源 302 指向副站目标',
    );
    final redirectTarget =
        await _testRequest(client, '$cross/redirect-target.m3u8');
    check(
      redirectTarget.status == 200 &&
          redirectTarget.headers.value('x-fixture-token-seen') == 'false',
      '302 目标未带令牌时记录无令牌并返回清单',
    );
    final redirectWithToken = await _testRequest(
      client,
      '$cross/redirect-target.m3u8',
      headers: const <String, String>{'X-Token': token},
    );
    check(
      redirectWithToken.status == 200 &&
          redirectWithToken.headers.value('x-fixture-token-seen') == 'true',
      '302 目标可观测请求是否夹带令牌',
    );

    final pages = <String, List<String>>{
      '/preload.html': <String>[
        '/media/normal.mp4',
        '/stream/preload.m3u8',
      ],
      '/normal.html': <String>['/media/normal.mp4', '/media/tone.mp3'],
      '/secure.html': <String>['/stream/secure', '/media/tone.mp3'],
      '/body.html': <String>['/api/body-same', '/api/body-cross'],
      '/redirect.html': <String>['/redirect/cross'],
      '/delayed.html': <String>[
        '/media/first.ts',
        '/media/second.m3u8',
        'setTimeout',
      ],
      '/compete.html': <String>['/media/normal.mp4', '/stream/ad.m3u8'],
      '/ambiguous.html': <String>['/stream/a.m3u8', '/stream/b.m3u8'],
      '/spa.html': <String>[
        'pushState',
        'history.back',
        '/stream/after-push.m3u8',
        '/stream/after-pop.m3u8',
      ],
      '/pagehide.html': <String>[
        'location.href',
        '/stream/after-pagehide.m3u8',
      ],
      '/pause-fail.html': <String>[
        '__ssPauseForTakeover',
        'ok: false',
        '/stream/pause-fail.m3u8',
      ],
      '/pause-delay.html': <String>[
        '__ssPauseForTakeover',
        'performance.now()',
        '/stream/pause-delay.m3u8',
      ],
    };
    for (final entry in pages.entries) {
      final page = await _testRequest(client, '$primary${entry.key}');
      check(
        page.status == 200 &&
            entry.value.every((needle) => page.text.contains(needle)),
        '${entry.key} 包含预期场景',
      );
    }

    final eventBody = jsonEncode(<String, Object?>{
      'kind': 'pauseObservedAt',
      'route': 'secure-hls',
      'at': 123.4,
      'paused': true,
      'muted': true,
    });
    final eventReq =
        await client.postUrl(Uri.parse('$primary/__fixture/event'));
    eventReq.headers.contentType = ContentType.text;
    eventReq.write(eventBody);
    final eventRes = await eventReq.close();
    await eventRes.drain<void>();
    check(eventRes.statusCode == 204, '页面事件接口接受脱敏观察事件');
    final lastEvent = server.recordedEvents.last;
    check(
      lastEvent['kind'] == 'pauseObservedAt' &&
          lastEvent['route'] == 'secure-hls' &&
          lastEvent['at'] == 123.4 &&
          lastEvent['paused'] == true &&
          lastEvent['muted'] == true,
      'pauseObservedAt 事件完整保存',
    );
    check(
      logs.any((line) => line.contains('pauseObservedAt route=secure-hls')),
      '终端事件日志包含 pauseObservedAt',
    );
    check(
      logs.every((line) => !line.contains(token) && !line.contains('/stream/')),
      '日志不输出令牌值或原始 URL',
    );

    final badReq = await client.postUrl(Uri.parse('$primary/__fixture/event'));
    badReq.write(
      jsonEncode(<String, Object?>{
        'kind': 'pauseObservedAt',
        'route': 'https://evil.test/leak?token=$token',
        'at': 1,
      }),
    );
    final badRes = await badReq.close();
    await badRes.drain<void>();
    check(badRes.statusCode == 400, '异常事件字段被拒绝');
    check(
      logs.every(
          (line) => !line.contains('evil.test') && !line.contains(token)),
      '异常事件也不会把 URL 或令牌写入日志',
    );
  } finally {
    client.close(force: true);
    await server.close();
  }

  stdout.writeln('');
  if (failures.isEmpty) {
    stdout.writeln('夹具自检全部通过：$passed 项断言');
    return 0;
  }
  stdout.writeln('夹具自检通过 $passed 项，失败 ${failures.length} 项：');
  for (final failure in failures) {
    stdout.writeln('  - $failure');
  }
  return 1;
}

void _printUsage() {
  stdout.writeln(
    '用法：\n'
    '  dart run tool/serve_takeover_fixture.dart\n'
    '  dart run tool/serve_takeover_fixture.dart --self-test\n'
    '\n'
    '环境变量：\n'
    '  NERELICT_TAKEOVER_HOST       默认 $defaultHost\n'
    '  NERELICT_TAKEOVER_PORT       默认 $defaultPort\n'
    '  NERELICT_TAKEOVER_CROSS_PORT 默认 $defaultCrossPort\n'
    '  NERELICT_TAKEOVER_TOKEN      默认内置测试令牌（只用于本夹具）',
  );
}

Future<void> main(List<String> args) async {
  if (args.contains('--help') || args.contains('-h')) {
    _printUsage();
    return;
  }
  if (args.contains('--self-test') || args.contains('--check')) {
    final code = await runFixtureSelfTest();
    if (code != 0) exitCode = code;
    return;
  }
  if (args.isNotEmpty) {
    stderr.writeln('未知参数：${args.join(' ')}');
    _printUsage();
    exitCode = 64;
    return;
  }
  final host = Platform.environment['NERELICT_TAKEOVER_HOST']?.trim();
  final token = Platform.environment['NERELICT_TAKEOVER_TOKEN']?.trim();
  final primaryPort = _configuredPort('NERELICT_TAKEOVER_PORT', defaultPort);
  final crossPort =
      _configuredPort('NERELICT_TAKEOVER_CROSS_PORT', defaultCrossPort);
  if (primaryPort == crossPort) {
    stderr.writeln('主站端口与跨域副站端口不能相同');
    exitCode = 64;
    return;
  }
  final server = FixtureServer(
    host: host == null || host.isEmpty ? defaultHost : host,
    primaryPort: primaryPort,
    crossPort: crossPort,
    token: token == null || token.isEmpty ? defaultToken : token,
  );
  await server.start();
  stdout.writeln(
    '[+0.0ms] 打开主站首页；真机可执行：'
    'adb reverse tcp:$primaryPort tcp:$primaryPort '
    '&& adb reverse tcp:$crossPort tcp:$crossPort',
  );
}
