import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:path_provider/path_provider.dart';

import 'media_source.dart';
import 'app_log.dart';
import 'app_paths.dart';
import 'cookie_store.dart';
import 'header_policy.dart';
import 'native_http.dart';
import 'playlist_rewriter.dart';
import 'proxy_diagnostics.dart';

class ProxyPlayback {
  const ProxyPlayback({required this.url, required this.sessionId});

  final String url;
  final String sessionId;
}

class _UpstreamResponse {
  const _UpstreamResponse({
    required this.response,
    required this.finalUri,
    required this.cookieSent,
  });

  final _NativeResponse response;
  final Uri finalUri;
  final String? cookieSent;
}

/// 回源响应的统一读接口：dart:io 的 HttpClientResponse 与原生栈响应都实现它。
///
/// 代理只需要状态码、Content-Type、Content-Range、Accept-Ranges、压缩状态与
/// 字节流，不需要暴露各自客户端的全部 API。
abstract class _NativeResponse {
  int get statusCode;
  String? get contentType;
  String? get contentRange;
  String? get acceptRanges;
  int get contentLength;
  bool get contentLengthTrusted;
  Stream<List<int>> get body;
  Future<void> drain();
  Future<void> discard();
}

/// 原生栈（HttpURLConnection）回源响应。
class _NativeUpstreamResponse implements _NativeResponse {
  _NativeUpstreamResponse({
    required this.statusCode,
    required this.finalUri,
    required this.contentType,
    required this.contentRange,
    required this.acceptRanges,
    required this.contentLength,
    required this.contentLengthTrusted,
    required this.body,
  });

  @override
  final int statusCode;
  final Uri finalUri;
  @override
  final String? contentType;
  @override
  final String? contentRange;
  @override
  final String? acceptRanges;
  @override
  final int contentLength;
  @override
  final bool contentLengthTrusted;
  @override
  final Stream<List<int>> body;

  @override
  Future<void> drain() async {
    await body.drain<void>();
  }

  @override
  Future<void> discard() async {
    final subscription = body.listen((_) {}, onError: (_) {});
    await subscription.cancel();
  }
}

/// dart:io 回源响应的统一读接口适配。
class _DartIoUpstreamResponse implements _NativeResponse {
  _DartIoUpstreamResponse(this._response);

  final HttpClientResponse _response;

  @override
  int get statusCode => _response.statusCode;

  @override
  String? get contentType => _response.headers.contentType?.value;

  @override
  String? get contentRange =>
      _response.headers.value(HttpHeaders.contentRangeHeader);

  @override
  String? get acceptRanges => _response.headers.value('accept-ranges');

  @override
  int get contentLength => _response.contentLength;

  @override
  bool get contentLengthTrusted =>
      _response.compressionState !=
      HttpClientResponseCompressionState.decompressed;

  @override
  Stream<List<int>> get body => _response;

  @override
  Future<void> drain() => _response.drain<void>();

  @override
  Future<void> discard() async {
    await _response.listen((_) {}, onError: (_) {}).cancel();
  }
}

/// 原生回源函数：给地址与请求头，返回流式响应或 null（响应头前不可用 / 失败）。
/// 正文开始后的错误由返回的流向上抛出。
typedef NativeFetcher = Future<
        ({
          int status,
          String url,
          Map<String, String> headers,
          Stream<List<int>> body
        })?>
    Function(
  String url,
  Map<String, String> headers, {
  String method,
  String? range,
  Duration timeout,
});

class _PrefixProbe {
  const _PrefixProbe({required this.chunks, required this.looksHtml});

  final List<List<int>> chunks;
  final bool looksHtml;
}

class _CookieRefresh {
  const _CookieRefresh(this.host, this.value);

  final String host;
  final String? value;
}

/// download_cache 层：本地 HTTP 代理实现的边下边播缓存。
///
/// HLS 与渐进式 MP4 播放经 127.0.0.1 代理回源；缓存开关只决定分片是否落到应用私有目录。
/// 缓存上限默认 256MB，可在设置里调整；启动时按上限裁剪旧分片，
/// 避免和「下载完成导出」双份占空间。占用与清理对设置页公开。
class StreamingProxy {
  StreamingProxy._();

  static final StreamingProxy instance = StreamingProxy._();

  static const int kMaxCacheBytes = 256 * 1024 * 1024;
  static const String kCacheDirName = 'nerelict_play_cache';
  static const String kLegacyCacheDirName = 'ma8_play_cache';
  static const int _kMaxRedirects = 8;

  HttpServer? _server;
  int _port = 0;
  String _accessToken = createProxyAccessToken();
  Directory? _cacheDir;
  int _writes = 0;
  int _cacheSeq = 0;
  int _maxCacheBytes = kMaxCacheBytes;
  bool _legacyPurged = false;

  /// 内存里合成的播放列表（分片组直接播放用）：id -> m3u8 文本。
  /// 只放最近几份，播放器取完就不需要了，不落盘。
  final Map<String, String> _localPlaylists = <String, String>{};

  /// 是否把分片落盘做边下边播缓存（0.9.4）。
  ///
  /// 这只是**磁盘缓存**开关，不再是「走不走代理」的开关：HLS 的播放列表、分片、
  /// 密钥一律经本代理回源，才能保证每一跳都带 UA / Referer / Cookie。
  /// 以前缓存关着就直连，ExoPlayer 的 HLS 子请求不保证携带 `httpHeaders`，
  /// 于是 Iwara 这类「分片也验防盗链」的站点在默认设置下就报 Source error。
  bool cacheSegments = true;

  /// 每次播放一份独立诊断，旧播放的在途请求不会污染新播放。
  final Map<String, String?> _sessionErrors = <String, String?>{};
  final Map<String, String> _sessionErrorTargets = <String, String>{};
  static const int _kMaxSessions = 32;

  /// 回源用的复用客户端。
  ///
  /// 以前每个分片请求都 `HttpClient()` 建一个再 `close(force: true)`：HLS 每 4~10 秒
  /// 就来一个分片，等于每次都重做 TCP + TLS 握手甚至重新解析 DNS。边下载边播放时
  /// 下载器本来就在抢连接与 CPU，这一串握手会直接反映成掉帧与首帧变慢。
  /// 连接池交给 dart:io 自己管，空闲 20 秒自动回收。
  HttpClient? _upstream;

  HttpClient _upstreamClient() => _upstream ??= HttpClient()
    ..connectionTimeout = const Duration(seconds: 8)
    ..idleTimeout = const Duration(seconds: 20)
    ..autoUncompress = true;

  /// 原生回源注入点（0.9.8）。
  ///
  /// 上游有些 nginx 按「客户端栈指纹」拒绝 `dart:io`（TLS / HTTP 栈不同），
  /// 而 ExoPlayer / `HttpURLConnection` 同栈能过——这就是「网页里 JW 能播、
  /// 代理回源 403」的根因。真机播放页把 [NativeHttp.fetchStream] 接进来，
  /// 代理回源改走原生栈；主机端测试保持 null（走 dart:io）。
  NativeFetcher? nativeFetcher;

  String? errorForSession(String sessionId) => _sessionErrors[sessionId];

  void closeSession(String sessionId) {
    _sessionErrors.remove(sessionId);
    _sessionErrorTargets.remove(sessionId);
  }

  String _newSession() {
    String id;
    do {
      id = createProxyAccessToken();
    } while (_sessionErrors.containsKey(id));
    _sessionErrors[id] = null;
    while (_sessionErrors.length > _kMaxSessions) {
      final oldest = _sessionErrors.keys.first;
      _sessionErrors.remove(oldest);
      _sessionErrorTargets.remove(oldest);
    }
    return id;
  }

  void _noteFailure(String sessionId, String target, String reason) {
    if (!_sessionErrors.containsKey(sessionId)) return;
    final detail = cleanProxyReason(reason);
    if (detail == null) return;
    _sessionErrors[sessionId] = detail;
    _sessionErrorTargets[sessionId] = target;
    logD('Proxy', 'upstream $detail');
  }

  void _noteSuccess(String sessionId, String target) {
    if (_sessionErrorTargets[sessionId] == target) {
      _sessionErrors[sessionId] = null;
      _sessionErrorTargets.remove(sessionId);
    }
  }

  bool get running => _server != null;

  /// 取 Cookie 的方式。默认复用 WebView 的登录态；主机端测试可替换成假实现。
  ///
  /// 播放代理同样需要登录态：缓存关闭时 ExoPlayer 直连、缓存开启时走本代理，
  /// 如果代理不带 Cookie，会出现「关缓存能播、开缓存报错」的割裂。
  Future<String?> Function(String url) cookieResolver =
      (url) => CookieStore.instance.cookiesFor(url);

  /// 上游明确拒绝凭证或返回登录页时清掉对应站点的 Cookie 缓存。
  void Function(String? host) cookieInvalidator =
      (host) => CookieStore.instance.invalidate(host);

  /// 临时目录解析；默认走 `path_provider`，主机端行为测试可注入根目录。
  Future<Directory> Function()? cacheRootResolver;

  int get maxCacheBytes => _maxCacheBytes;

  set maxCacheBytes(int value) =>
      _maxCacheBytes = value > 0 ? value : kMaxCacheBytes;

  /// 换名前的缓存目录：首次访问缓存时一次性删掉，避免旧分片白占空间。
  Future<void> _purgeLegacyDir() async {
    if (_legacyPurged) return;
    _legacyPurged = true;
    try {
      final base = await _cacheRoot();
      final legacy = Directory(joinPath(base.path, kLegacyCacheDirName));
      if (await legacy.exists()) await legacy.delete(recursive: true);
    } catch (_) {}
  }

  Future<Directory> _cacheRoot() async {
    final resolver = cacheRootResolver;
    if (resolver != null) return resolver();
    return getTemporaryDirectory();
  }

  Future<Directory> _cacheDirectory() async {
    final base = await _cacheRoot();
    return Directory(joinPath(base.path, kCacheDirName));
  }

  Future<Directory> _dir() async {
    final dir = _cacheDir;
    if (dir != null) return dir;
    await _purgeLegacyDir();
    final created = await _cacheDirectory();
    if (!await created.exists()) await created.create(recursive: true);
    _cacheDir = created;
    await trimCache();
    return created;
  }

  Future<HttpServer> _ensureServer() async {
    final existing = _server;
    if (existing != null) return existing;
    await _dir();
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    _port = server.port;
    _server = server;
    server.listen(_handle, onError: (_) {});
    return server;
  }

  /// 返回交给播放器的本地地址；失败时抛错，由调用方回退到直连。
  Future<ProxyPlayback> playbackUrl(MediaSource source) async {
    final server = await _ensureServer();
    _port = server.port;
    final sessionId = _newSession();
    final path = source.kind == MediaKind.hls ? '/hls' : '/raw';
    final token = _registerHeaders(source.url, source.customHeaders);
    if (token.isNotEmpty) {
      logD('Proxy', 'pass ${source.customHeaders.length} auth headers');
    }
    return ProxyPlayback(
      url: _proxyUrl(
        path,
        source.url,
        source.referer,
        sessionId: sessionId,
        h: token,
      ),
      sessionId: sessionId,
    );
  }

  /// 把「只嗅探到分片」的一组地址合成一份播放列表，交给播放器边下边播。
  ///
  /// 播放列表本身在内存里（不落盘、不写公共目录），分片仍走本代理，
  /// 因此 Cookie / Referer / 鉴权头与在线播放一致，不会因为「代理只认识 m3u8」而丢鉴权。
  ///
  /// 返回 null 表示这组分片不适合播放（太少，或含 fMP4 分片但没有 init）。
  Future<ProxyPlayback?> playbackUrlForSegments(
    List<String> segments, {
    String? referer,
    Map<String, String> headers = const <String, String>{},
  }) async {
    final usable = segments
        .where((u) => u.startsWith('http'))
        .where((u) => !u.contains('.m4s') && !u.contains('.mp4'))
        .toList();
    // 少于 2 段时不值得起播放器；fMP4 分片缺 init，拼出来播不了
    if (usable.length < 2) return null;
    final server = await _ensureServer();
    _port = server.port;
    final sessionId = _newSession();
    final id = '${stableCacheKey(usable.join('|')).substring(0, 12)}'
        '_${sessionId.substring(0, 8)}';
    final token = _registerHeaders(usable.first, headers);
    final sourceUri = Uri.tryParse(usable.first);
    _localPlaylists[id] = _buildSegmentPlaylist(
      usable,
      referer,
      token,
      sessionId,
      sourceUri,
    );
    while (_localPlaylists.length > 8) {
      _localPlaylists.remove(_localPlaylists.keys.first);
    }
    // 文件名后缀必须能被 ExoPlayer 认成 HLS
    return ProxyPlayback(
      url: 'http://127.0.0.1:$_port/local/$id.m3u8'
          '?t=$_accessToken&s=$sessionId',
      sessionId: sessionId,
    );
  }

  /// 合成 VOD 播放列表：分片地址全部改写成本代理地址。
  ///
  /// 时长未知，统一给 6 秒：只影响进度条估算与拖动精度，不影响播放。
  String _buildSegmentPlaylist(
    List<String> segments,
    String? referer,
    String headerToken,
    String sessionId,
    Uri? sourceUri,
  ) {
    final b = StringBuffer()
      ..writeln('#EXTM3U')
      ..writeln('#EXT-X-VERSION:3')
      ..writeln('#EXT-X-PLAYLIST-TYPE:VOD')
      ..writeln('#EXT-X-TARGETDURATION:6')
      ..writeln('#EXT-X-MEDIA-SEQUENCE:0');
    for (final seg in segments) {
      final segmentUri = Uri.tryParse(seg);
      final canForward = sourceUri != null &&
          segmentUri != null &&
          _sameOrigin(segmentUri, sourceUri);
      b.writeln('#EXTINF:6.000,');
      b.writeln(_proxyUrl(
        '/seg',
        seg,
        referer,
        sessionId: sessionId,
        h: canForward ? headerToken : '',
      ));
    }
    b.writeln('#EXT-X-ENDLIST');
    return b.toString();
  }

  /// 鉴权头的内存登记表：token -> 头集合。
  ///
  /// 为什么不把头塞进 URL：`Authorization` 常是几百字节的 JWT，放 query 会
  /// 让地址膨胀、还会被截图和日志带出去。这里只把由地址派生的短 token 写进
  /// URL，代理回源时按 token 取出完整的头。LRU 上限 120 组，够覆盖当前
  /// 会话里同时存在的播放任务。
  final Map<String, Map<String, String>> _headersByToken =
      <String, Map<String, String>>{};
  final List<String> _headerOrder = <String>[];

  static const int _kMaxHeaderTokens = 120;

  /// 登记一批鉴权头，返回可写进代理 URL 的 token；没有可透传的头时返回空串。
  String _registerHeaders(String url, Map<String, String> headers) {
    final clean = HeaderPolicy.sanitize(headers);
    if (clean.isEmpty) return '';
    final token = HeaderPolicy.tokenFor(url);
    _headersByToken[token] = clean;
    _headerOrder
      ..remove(token)
      ..add(token);
    while (_headerOrder.length > _kMaxHeaderTokens) {
      _headersByToken.remove(_headerOrder.removeAt(0));
    }
    return token;
  }

  String _proxyUrl(
    String path,
    String target,
    String? referer, {
    required String sessionId,
    String h = '',
  }) {
    final u = Uri.encodeComponent(target);
    final r = Uri.encodeComponent(referer ?? '');
    final extra = h.isEmpty ? '' : '&h=$h';
    // 路径末尾带可推断的文件名，否则 ExoPlayer 会把 /hls 当成渐进式流
    return 'http://127.0.0.1:$_port$path${proxyPathSuffix(path, target)}'
        '?t=$_accessToken&s=$sessionId&u=$u&r=$r$extra';
  }

  Future<void> _handle(HttpRequest request) async {
    String? sessionId;
    String? target;
    try {
      final q = request.uri.queryParameters;
      if (!proxyAccessTokenMatches(q['t'], _accessToken)) {
        request.response.statusCode = HttpStatus.forbidden;
        await request.response.close();
        return;
      }
      sessionId = q['s'];
      if (sessionId == null || !_sessionErrors.containsKey(sessionId)) {
        request.response.statusCode = HttpStatus.forbidden;
        await request.response.close();
        return;
      }
      if (request.uri.path.startsWith('/local')) {
        await _localPlaylist(request);
        return;
      }
      target = q['u'];
      if (target == null || target.isEmpty) {
        request.response.statusCode = HttpStatus.badRequest;
        await request.response.close();
        return;
      }
      final referer = (q['r'] ?? '').isEmpty ? null : q['r'];
      // 鉴权头只以 token 形式出现在 URL 里，真实值留在内存表中
      final headerToken = q['h'] ?? '';
      // 代理只回源 http(s)，不让设备内其它页面借 127.0.0.1 探测本地文件
      final scheme = Uri.tryParse(target)?.scheme.toLowerCase() ?? '';
      if (scheme != 'http' && scheme != 'https') {
        request.response.statusCode = HttpStatus.badRequest;
        await request.response.close();
        return;
      }
      final route = request.uri.path;
      if (route.startsWith('/hls')) {
        await _playlist(request, target, referer, headerToken, sessionId);
      } else if (route.startsWith('/seg')) {
        // 0.9.4：仍然经代理回源（带鉴权头），只是缓存关的时候不落盘
        await _binary(request, target, referer,
            cache: cacheSegments, h: headerToken, sessionId: sessionId);
      } else if (route.startsWith('/key') || route.startsWith('/raw')) {
        await _binary(request, target, referer,
            cache: false, h: headerToken, sessionId: sessionId);
      } else {
        request.response.statusCode = HttpStatus.notFound;
        await request.response.close();
      }
    } catch (_) {
      // 回源故障已在各自边界记录；走到这里通常是客户端 seek / 退出导致本地响应写入失败。
      try {
        request.response.statusCode = HttpStatus.badGateway;
        await request.response.close();
      } catch (_) {}
    }
  }

  /// 返回内存里合成的播放列表（分片组直接播放）。
  Future<void> _localPlaylist(HttpRequest request) async {
    final name =
        request.uri.pathSegments.isEmpty ? '' : request.uri.pathSegments.last;
    final id = name.split('.').first;
    final body = _localPlaylists[id];
    if (body == null) {
      request.response.statusCode = HttpStatus.notFound;
      await request.response.close();
      return;
    }
    final bytes = utf8.encode(body);
    request.response.statusCode = 200;
    request.response.headers
        .set(HttpHeaders.contentTypeHeader, 'application/vnd.apple.mpegurl');
    request.response.headers.set(HttpHeaders.contentLengthHeader, bytes.length);
    request.response.add(bytes);
    await request.response.close();
  }

  /// 回源 m3u8 并把其中所有 URI 改写成本代理地址。
  Future<void> _playlist(
    HttpRequest request,
    String target,
    String? referer,
    String headerToken,
    String sessionId,
  ) async {
    final requested = Uri.parse(target);
    var retriedCookie = false;
    final cookieOverrides = <String, String?>{};
    while (true) {
      _UpstreamResponse upstream;
      try {
        upstream = await _openUpstream(
          requested,
          'GET',
          referer: referer,
          headerToken: headerToken,
          timeout: const Duration(seconds: 12),
          cookieOverrides: cookieOverrides,
        );
      } catch (error) {
        _noteFailure(
          sessionId,
          target,
          describeProxyTransportFailure(error, target),
        );
        await _replyBadGateway(request, '上游播放列表请求失败');
        return;
      }

      final response = upstream.response;
      final status = response.statusCode;
      final type = response.contentType;
      if (status == HttpStatus.unauthorized || status == HttpStatus.forbidden) {
        await _dropResponse(response);
        final refresh = await _refreshCookieForRetry(
          upstream,
          alreadyRetried: retriedCookie,
        );
        if (refresh != null) {
          cookieOverrides[refresh.host] = refresh.value;
          retriedCookie = true;
          continue;
        }
        _noteFailure(
          sessionId,
          target,
          describeProxyHttpFailure(status, type, target),
        );
        await _replyUpstreamStatus(request, response);
        return;
      }
      if (response.statusCode != 200) {
        _noteFailure(
          sessionId,
          target,
          describeProxyHttpFailure(status, type, target),
        );
        await _dropResponse(response);
        await _replyUpstreamStatus(request, response);
        return;
      }
      if (proxyResponseLooksLikeHtml(type, const <int>[])) {
        await _dropResponse(response);
        final refresh = await _refreshCookieForRetry(
          upstream,
          alreadyRetried: retriedCookie,
        );
        if (refresh != null) {
          cookieOverrides[refresh.host] = refresh.value;
          retriedCookie = true;
          continue;
        }
        _noteFailure(sessionId, target, describeProxyHtmlFailure(target));
        await _replyBadGateway(request, '上游返回了 HTML 页面，可能是登录或防盗链拦截');
        return;
      }

      Uint8List body;
      try {
        body = await _readBoundedBytes(response);
      } catch (error) {
        _noteFailure(
          sessionId,
          target,
          describeProxyTransportFailure(error, target),
        );
        await _replyBadGateway(request, '上游播放列表读取失败');
        return;
      }
      if (body.isEmpty) {
        _noteFailure(sessionId, target, describeProxyEmptyFailure(target));
        await _replyBadGateway(request, '上游返回了空的播放列表');
        return;
      }
      if (proxyResponseLooksLikeHtml(null, body)) {
        final refresh = await _refreshCookieForRetry(
          upstream,
          alreadyRetried: retriedCookie,
        );
        if (refresh != null) {
          cookieOverrides[refresh.host] = refresh.value;
          retriedCookie = true;
          continue;
        }
        _noteFailure(sessionId, target, describeProxyHtmlFailure(target));
        await _replyBadGateway(request, '上游返回了 HTML 页面，可能是登录或防盗链拦截');
        return;
      }

      final text = decodePlaylistText(body);
      // 服务端 302 到另一路径/域名后，相对分片必须基于手动跟随后的最终 URI 解析
      final base = upstream.finalUri;
      final rewritten = rewritePlaylistUris(
        text,
        base,
        referer,
        // 鉴权头只对原始源站同源的目标透传；分片换到 CDN 时去掉 token，
        // 避免把页面带来的 Authorization / X-* 顺带扩散过去。
        (path, abs, ref) {
          final uri = Uri.tryParse(abs);
          final canForward = uri != null && _sameOrigin(uri, requested);
          return _proxyUrl(
            path,
            abs,
            ref,
            sessionId: sessionId,
            h: canForward ? headerToken : '',
          );
        },
      );
      final bytes = utf8.encode(rewritten);
      _noteSuccess(sessionId, target);
      request.response.statusCode = 200;
      request.response.headers
          .set(HttpHeaders.contentTypeHeader, 'application/vnd.apple.mpegurl');
      request.response.headers
          .set(HttpHeaders.contentLengthHeader, bytes.length);
      request.response.add(bytes);
      await request.response.close();
      return;
    }
  }

  Future<void> _binary(
    HttpRequest request,
    String target,
    String? referer, {
    required bool cache,
    String h = '',
    required String sessionId,
  }) async {
    final range = request.headers.value(HttpHeaders.rangeHeader);
    // Range / HEAD 请求必须保留字节范围语义，只有普通 GET 才能命中整文件缓存；
    // 否则播放器对已缓存分片发 Range 会收到 200 + 全量数据。
    final canCache = cache && request.method == 'GET' && range == null;
    final cacheFile = canCache
        ? File(joinPath((await _dir()).path, stableCacheKey(target)))
        : null;

    if (cacheFile != null && await cacheFile.exists()) {
      final bytes = await cacheFile.readAsBytes();
      // 0 字节缓存是上一次「200 + 空 body」的防盗响应留下的。继续命中它，
      // 等于把一个偶发的错误永久化（表现为「这个视频再也打不开了」），
      // 所以直接删掉重新回源。
      if (bytes.isNotEmpty) {
        request.response.statusCode = HttpStatus.ok;
        request.response.headers
            .set(HttpHeaders.contentTypeHeader, cachedContentType(target));
        request.response.headers
            .set(HttpHeaders.contentLengthHeader, bytes.length);
        request.response.headers.set('X-Nerelict-Cache', 'HIT');
        request.response.add(bytes);
        await request.response.close();
        return;
      }
      try {
        await cacheFile.delete();
      } catch (_) {}
    }

    final requested = Uri.parse(target);
    final method = request.method.toUpperCase() == 'HEAD' ? 'HEAD' : 'GET';
    var retriedCookie = false;
    final cookieOverrides = <String, String?>{};
    while (true) {
      _UpstreamResponse upstream;
      try {
        upstream = await _openUpstream(
          requested,
          method,
          referer: referer,
          headerToken: h,
          range: range,
          timeout: const Duration(seconds: 20),
          cookieOverrides: cookieOverrides,
        );
      } catch (error) {
        _noteFailure(
          sessionId,
          target,
          describeProxyTransportFailure(error, target),
        );
        await _replyBadGateway(request, '上游媒体请求失败');
        return;
      }

      final response = upstream.response;
      final status = response.statusCode;
      final type = response.contentType;
      if (status == HttpStatus.unauthorized || status == HttpStatus.forbidden) {
        await _dropResponse(response);
        final refresh = await _refreshCookieForRetry(
          upstream,
          alreadyRetried: retriedCookie,
        );
        if (refresh != null) {
          cookieOverrides[refresh.host] = refresh.value;
          retriedCookie = true;
          continue;
        }
        _noteFailure(
          sessionId,
          target,
          describeProxyHttpFailure(status, type, target),
        );
        await _replyUpstreamStatus(request, response);
        return;
      }
      if (status >= 400) {
        _noteFailure(
          sessionId,
          target,
          describeProxyHttpFailure(status, type, target),
        );
        await _dropResponse(response);
        await _replyUpstreamStatus(request, response);
        return;
      }
      if (status >= 200 &&
          status < 300 &&
          proxyResponseLooksLikeHtml(type, const <int>[])) {
        await _dropResponse(response);
        final refresh = await _refreshCookieForRetry(
          upstream,
          alreadyRetried: retriedCookie,
        );
        if (refresh != null) {
          cookieOverrides[refresh.host] = refresh.value;
          retriedCookie = true;
          continue;
        }
        _noteFailure(
          sessionId,
          target,
          describeProxyHtmlFailure(target, statusCode: status),
        );
        await _replyBadGateway(request, '上游返回了 HTML 页面，可能是登录或防盗链拦截');
        return;
      }
      if (method == 'HEAD') {
        try {
          await response.drain().timeout(const Duration(seconds: 20));
        } catch (error) {
          _noteFailure(
            sessionId,
            target,
            describeProxyTransportFailure(error, target),
          );
          await _dropResponse(response);
          await _replyBadGateway(request, '上游媒体响应读取失败');
          return;
        }
        if (status >= 200 && status < 300) _noteSuccess(sessionId, target);
        request.response.statusCode = status;
        _copyUpstreamHeaders(request.response.headers, response);
        await request.response.close();
        return;
      }

      StreamIterator<List<int>>? iterator;
      _PrefixProbe probe;
      try {
        iterator = StreamIterator<List<int>>(
          response.body.timeout(const Duration(seconds: 20)),
        );
        probe = await _probeResponsePrefix(iterator);
      } catch (error) {
        if (iterator != null) await _cancelIterator(iterator);
        _noteFailure(
          sessionId,
          target,
          describeProxyTransportFailure(error, target),
        );
        await _replyBadGateway(request, '上游媒体读取失败');
        return;
      }
      if (probe.looksHtml) {
        await _cancelIterator(iterator);
        final refresh = await _refreshCookieForRetry(
          upstream,
          alreadyRetried: retriedCookie,
        );
        if (refresh != null) {
          cookieOverrides[refresh.host] = refresh.value;
          retriedCookie = true;
          continue;
        }
        _noteFailure(
          sessionId,
          target,
          describeProxyHtmlFailure(target, statusCode: status),
        );
        await _replyBadGateway(request, '上游返回了 HTML 页面，可能是登录或防盗链拦截');
        return;
      }
      if (probe.chunks.isEmpty && status >= 200 && status < 300) {
        await _cancelIterator(iterator);
        _noteFailure(sessionId, target, describeProxyEmptyFailure(target));
        await _replyBadGateway(request, '上游返回了空的分片');
        return;
      }

      if (cacheFile != null && status == HttpStatus.ok) {
        Uint8List bytes;
        try {
          bytes = await _collectBody(
            probe.chunks,
            iterator,
            maxBytes: 256 * 1024 * 1024,
          );
        } catch (error) {
          await _cancelIterator(iterator);
          _noteFailure(
            sessionId,
            target,
            describeProxyTransportFailure(error, target),
          );
          await _replyBadGateway(request, '上游分片读取失败');
          return;
        }
        if (bytes.isEmpty) {
          _noteFailure(sessionId, target, describeProxyEmptyFailure(target));
          await _replyBadGateway(request, '上游返回了空的分片');
          return;
        }
        if (proxyResponseLooksLikeHtml(null, bytes)) {
          _noteFailure(sessionId, target, describeProxyHtmlFailure(target));
          await _replyBadGateway(request, '上游返回了 HTML 页面，可能是登录或防盗链拦截');
          return;
        }
        _noteSuccess(sessionId, target);
        request.response.statusCode = status;
        _copyUpstreamHeaders(request.response.headers, response);
        request.response.headers
            .set(HttpHeaders.contentLengthHeader, bytes.length);
        request.response.headers.set('X-Nerelict-Cache', 'MISS');
        request.response.add(bytes);
        await request.response.close();
        await _writeCacheFile(cacheFile, bytes);
        return;
      }

      Object? upstreamError;
      final body = _remainingBody(
        iterator,
        probe.chunks,
        onUpstreamError: (error) => upstreamError = error,
      );
      try {
        request.response.statusCode = status;
        _copyUpstreamHeaders(request.response.headers, response);
        await request.response.addStream(body);
        if (upstreamError == null && status >= 200 && status < 300) {
          _noteSuccess(sessionId, target);
        }
        await request.response.close();
      } catch (_) {
        await _cancelIterator(iterator);
      }
      final failure = upstreamError;
      if (failure != null) {
        _noteFailure(
          sessionId,
          target,
          describeProxyTransportFailure(failure, target),
        );
        return;
      }
      return;
    }
  }

  Future<void> _writeCacheFile(File cacheFile, Uint8List bytes) async {
    try {
      // 并发 MISS 同一分片时各自写独立暂存文件，再原子改名，避免交错写坏缓存
      final staging = File('${cacheFile.path}.${_cacheSeq++}.tmp');
      await staging.writeAsBytes(bytes, flush: false);
      try {
        await staging.rename(cacheFile.path);
      } catch (_) {
        await staging.copy(cacheFile.path);
        await staging.delete();
      }
      _writes++;
      if (_writes % 40 == 0) await trimCache();
    } catch (_) {}
  }

  Future<Uint8List> _readBoundedBytes(
    _NativeResponse response, {
    int maxBytes = 4 * 1024 * 1024,
  }) async {
    final builder = BytesBuilder(copy: false);
    await for (final chunk
        in response.body.timeout(const Duration(seconds: 20))) {
      if (builder.length + chunk.length > maxBytes) {
        throw FormatException(
          '响应超过 ${maxBytes ~/ (1024 * 1024)}MB',
        );
      }
      builder.add(chunk);
    }
    return builder.takeBytes();
  }

  Future<Uint8List> _collectBody(
    List<List<int>> prefix,
    StreamIterator<List<int>> iterator, {
    required int maxBytes,
  }) async {
    final builder = BytesBuilder(copy: false);
    void addChunk(List<int> chunk) {
      if (builder.length + chunk.length > maxBytes) {
        throw FormatException(
          '响应超过 ${maxBytes ~/ (1024 * 1024)}MB',
        );
      }
      builder.add(chunk);
    }

    for (final chunk in prefix) {
      addChunk(chunk);
    }
    while (await iterator.moveNext()) {
      addChunk(iterator.current);
    }
    return builder.takeBytes();
  }

  Future<_PrefixProbe> _probeResponsePrefix(
    StreamIterator<List<int>> iterator,
  ) async {
    final chunks = <List<int>>[];
    final probe = BytesBuilder(copy: false);
    var looksHtml = false;
    while (true) {
      if (!await iterator.moveNext()) break;
      final chunk = iterator.current;
      if (chunk.isEmpty) continue;
      chunks.add(Uint8List.fromList(chunk));
      final remaining = kProxyHtmlProbeMaxBytes - probe.length;
      if (remaining > 0) {
        probe.add(
          remaining >= chunk.length ? chunk : chunk.sublist(0, remaining),
        );
        final verdict = probeProxyHtmlBytes(probe.toBytes());
        if (verdict == ProxyHtmlProbe.html) {
          looksHtml = true;
          break;
        }
        if (verdict == ProxyHtmlProbe.notHtml ||
            probe.length >= kProxyHtmlProbeMaxBytes) {
          break;
        }
      } else {
        break;
      }
    }
    return _PrefixProbe(chunks: chunks, looksHtml: looksHtml);
  }

  Future<void> _cancelIterator(
    StreamIterator<List<int>> iterator,
  ) async {
    try {
      await iterator.cancel();
    } catch (_) {}
  }

  Future<_UpstreamResponse> _openUpstream(
    Uri initial,
    String method, {
    required String? referer,
    required String headerToken,
    String? range,
    required Duration timeout,
    Map<String, String?> cookieOverrides = const <String, String?>{},
  }) async {
    // 0.9.8：有原生回源注入点时优先走原生栈（HttpURLConnection，与 ExoPlayer
    // 同层 TLS）。上游按客户端栈指纹拒绝 dart:io 时，这条才能过。
    final native = await _nativeOpen(
      initial,
      method,
      referer: referer,
      headerToken: headerToken,
      range: range,
      timeout: timeout,
      cookieOverrides: cookieOverrides,
    );
    if (native != null) return native;
    return _openUpstreamDartIo(
      initial,
      method,
      referer: referer,
      headerToken: headerToken,
      range: range,
      timeout: timeout,
      cookieOverrides: cookieOverrides,
    );
  }

  Future<_UpstreamResponse> _openUpstreamDartIo(
    Uri initial,
    String method, {
    required String? referer,
    required String headerToken,
    String? range,
    required Duration timeout,
    Map<String, String?> cookieOverrides = const <String, String?>{},
  }) async {
    var current = initial;
    var hops = 0;
    while (true) {
      if (!_isHttpUri(current)) {
        throw const FormatException('回源地址仅支持 http(s)');
      }
      final client = _upstreamClient();
      final request = await client.openUrl(method, current);
      request.followRedirects = false;
      final cookie = await _applyHeaders(
        request,
        referer,
        current,
        initial,
        headerToken,
        cookieOverrides,
      );
      if (range != null) {
        request.headers.set(HttpHeaders.rangeHeader, range);
      }
      final response = await request.close().timeout(timeout);
      if (!_isRedirectStatus(response.statusCode)) {
        return _UpstreamResponse(
          response: _DartIoUpstreamResponse(response),
          finalUri: current,
          cookieSent: cookie,
        );
      }
      if (hops >= _kMaxRedirects) {
        await _dropResponse(_DartIoUpstreamResponse(response));
        throw const HttpException('重定向次数超过上限');
      }
      final rawLocation =
          response.headers.value(HttpHeaders.locationHeader)?.trim();
      if (rawLocation == null || rawLocation.isEmpty) {
        await _dropResponse(_DartIoUpstreamResponse(response));
        throw const FormatException('重定向缺少 Location');
      }
      Uri next;
      try {
        next = current.resolve(rawLocation);
      } catch (_) {
        await _dropResponse(_DartIoUpstreamResponse(response));
        rethrow;
      }
      await _dropResponse(_DartIoUpstreamResponse(response));
      if (!_isHttpUri(next)) {
        throw const FormatException('重定向地址仅支持 http(s)');
      }
      current = next;
      hops++;
    }
  }

  /// 走原生栈逐跳回源（0.9.8）。返回 null 表示不可用或响应头前失败，调用方回退
  /// `dart:io`。
  ///
  /// 原生侧一次只发一跳，不自行跟随重定向；这里按与 `_openUpstreamDartIo`
  /// 相同的规则逐跳解析 Location、重新构造身份头，确保跨源时不携带页面鉴权头、
  /// Cookie 按目标域重取，且每一跳都受超时约束。
  Future<_UpstreamResponse?> _nativeOpen(
    Uri initial,
    String method, {
    required String? referer,
    required String headerToken,
    String? range,
    required Duration timeout,
    Map<String, String?> cookieOverrides = const <String, String?>{},
  }) async {
    final fetcher = nativeFetcher;
    if (fetcher == null) return null;
    var current = initial;
    var hops = 0;
    while (true) {
      if (!_isHttpUri(current)) {
        throw const FormatException('回源地址仅支持 http(s)');
      }
      final headers = await _nativeHeaders(
        referer,
        current,
        initial,
        headerToken,
        cookieOverrides,
      );
      final result = await fetcher(
        current.toString(),
        headers,
        method: method,
        range: range,
        timeout: timeout,
      );
      if (result == null) return null;

      final reportedUrl = result.url.trim();
      final parsedFinal =
          reportedUrl.isEmpty ? null : Uri.tryParse(reportedUrl);
      final finalUri = parsedFinal ?? current;
      final response = _NativeUpstreamResponse(
        statusCode: result.status,
        finalUri: finalUri,
        contentType:
            _nativeHeaderValue(result.headers, HttpHeaders.contentTypeHeader),
        contentRange:
            _nativeHeaderValue(result.headers, HttpHeaders.contentRangeHeader),
        acceptRanges: _nativeHeaderValue(result.headers, 'accept-ranges'),
        contentLength: int.tryParse(
              _nativeHeaderValue(
                      result.headers, HttpHeaders.contentLengthHeader) ??
                  '',
            ) ??
            -1,
        contentLengthTrusted: true,
        body: result.body,
      );
      if (!_isRedirectStatus(result.status)) {
        return _UpstreamResponse(
          response: response,
          finalUri: finalUri,
          cookieSent: headers[HttpHeaders.cookieHeader],
        );
      }
      if (hops >= _kMaxRedirects) {
        await _dropResponse(response);
        throw const HttpException('重定向次数超过上限');
      }
      final rawLocation = _nativeHeaderValue(
        result.headers,
        HttpHeaders.locationHeader,
      )?.trim();
      if (rawLocation == null || rawLocation.isEmpty) {
        await _dropResponse(response);
        throw const FormatException('重定向缺少 Location');
      }
      Uri next;
      try {
        next = current.resolve(rawLocation);
      } catch (_) {
        await _dropResponse(response);
        rethrow;
      }
      await _dropResponse(response);
      if (!_isHttpUri(next)) {
        throw const FormatException('重定向地址仅支持 http(s)');
      }
      current = next;
      hops++;
    }
  }

  String? _nativeHeaderValue(Map<String, String> headers, String name) {
    final wanted = name.toLowerCase();
    for (final entry in headers.entries) {
      if (entry.key.toLowerCase() == wanted) return entry.value;
    }
    return null;
  }

  Future<_CookieRefresh?> _refreshCookieForRetry(
    _UpstreamResponse upstream, {
    required bool alreadyRetried,
  }) async {
    final host = upstream.finalUri.host.toLowerCase();
    try {
      cookieInvalidator(host);
    } catch (_) {}
    if (alreadyRetried) return null;
    String? fresh;
    try {
      fresh = _normalizeCookie(
        await cookieResolver(upstream.finalUri.toString()),
      );
    } catch (_) {
      return null;
    }
    if (fresh == _normalizeCookie(upstream.cookieSent)) return null;
    return _CookieRefresh(host, fresh);
  }

  void _copyUpstreamHeaders(
    HttpHeaders target,
    _NativeResponse source,
  ) {
    final type = source.contentType;
    if (type != null) {
      target.set(HttpHeaders.contentTypeHeader, type);
    }
    final contentRange = source.contentRange;
    if (contentRange != null) {
      target.set(HttpHeaders.contentRangeHeader, contentRange);
    }
    final acceptRanges = source.acceptRanges;
    if (acceptRanges != null) {
      target.set('accept-ranges', acceptRanges);
    }
    if (source.contentLengthTrusted) {
      final length = source.contentLength;
      if (length >= 0) {
        target.set(HttpHeaders.contentLengthHeader, length);
      }
    }
  }

  Stream<List<int>> _remainingBody(
    StreamIterator<List<int>> iterator,
    List<List<int>> prefix, {
    void Function(Object error)? onUpstreamError,
  }) async* {
    try {
      for (final chunk in prefix) {
        yield chunk;
      }
      while (true) {
        final bool hasNext;
        try {
          hasNext = await iterator.moveNext();
        } catch (error) {
          onUpstreamError?.call(error);
          rethrow;
        }
        if (!hasNext) break;
        yield iterator.current;
      }
    } finally {
      await _cancelIterator(iterator);
    }
  }

  Future<void> _dropResponse(_NativeResponse response) async {
    try {
      await response.discard();
    } catch (_) {}
  }

  Future<void> _replyBadGateway(HttpRequest request, String message) async {
    final bytes = utf8.encode(message);
    request.response.statusCode = HttpStatus.badGateway;
    request.response.headers
        .set(HttpHeaders.contentTypeHeader, 'text/plain; charset=utf-8');
    request.response.headers.set(HttpHeaders.contentLengthHeader, bytes.length);
    request.response.add(bytes);
    await request.response.close();
  }

  Future<void> _replyUpstreamStatus(
    HttpRequest request,
    _NativeResponse upstream,
  ) async {
    request.response.statusCode = upstream.statusCode;
    final type = upstream.contentType;
    if (type != null) {
      request.response.headers.set(HttpHeaders.contentTypeHeader, type);
    }
    final contentRange = upstream.contentRange;
    if (contentRange != null) {
      request.response.headers
          .set(HttpHeaders.contentRangeHeader, contentRange);
    }
    final acceptRanges = upstream.acceptRanges;
    if (acceptRanges != null) {
      request.response.headers.set('accept-ranges', acceptRanges);
    }
    request.response.headers.set(HttpHeaders.contentLengthHeader, 0);
    await request.response.close();
  }

  Future<String?> _applyHeaders(
    HttpClientRequest req,
    String? referer,
    Uri current,
    Uri trustedOrigin, [
    String headerToken = '',
    Map<String, String?> cookieOverrides = const <String, String?>{},
  ]) async {
    req.headers.set('User-Agent', MediaSource.userAgent);
    if (referer != null && referer.startsWith('http')) {
      req.headers.set('Referer', referer);
    }
    // 这里**刻意不加**浏览器特征头（`Accept` / `Accept-Language` / `Sec-Fetch-*`）。
    //
    // 播放是已经跑通的路径：站点接受「UA + Referer + Cookie」这套最小身份。
    // 0.4.6 为了「让下载看起来像浏览器」曾在这里也加了一份，结果把本来能播的
    // HLS 站点打回 403——拿可用功能做实验，方向错了。浏览器特征头只留给下载器。
    // 页面侧带来的鉴权头仍然照转（Authorization / X-* 等白名单项）。
    final extra = headerToken.isEmpty ? null : _headersByToken[headerToken];
    if (extra != null && _sameOrigin(current, trustedOrigin)) {
      extra.forEach((name, value) => req.headers.set(name, value));
    }
    final host = current.host.toLowerCase();
    if (cookieOverrides.containsKey(host)) {
      final cookie = cookieOverrides[host];
      if (cookie != null) {
        req.headers.set(HttpHeaders.cookieHeader, cookie);
      }
      return cookie;
    }
    try {
      final cookie = _normalizeCookie(await cookieResolver(current.toString()));
      if (cookie != null) {
        req.headers.set(HttpHeaders.cookieHeader, cookie);
        return cookie;
      }
    } catch (_) {
      // 平台通道不可用时按匿名请求继续，不让播放整条链路因此失败
    }
    return null;
  }

  /// 为原生回源构造与 [_applyHeaders] 相同的最小身份头。
  Future<Map<String, String>> _nativeHeaders(
    String? referer,
    Uri current,
    Uri trustedOrigin, [
    String headerToken = '',
    Map<String, String?> cookieOverrides = const <String, String?>{},
  ]) async {
    final headers = <String, String>{'User-Agent': MediaSource.userAgent};
    if (referer != null && referer.startsWith('http')) {
      headers['Referer'] = referer;
    }
    final extra = headerToken.isEmpty ? null : _headersByToken[headerToken];
    if (extra != null && _sameOrigin(current, trustedOrigin)) {
      headers.addAll(extra);
    }
    final host = current.host.toLowerCase();
    if (cookieOverrides.containsKey(host)) {
      final cookie = cookieOverrides[host];
      if (cookie != null) headers[HttpHeaders.cookieHeader] = cookie;
      return headers;
    }
    try {
      final cookie = _normalizeCookie(await cookieResolver(current.toString()));
      if (cookie != null) headers[HttpHeaders.cookieHeader] = cookie;
    } catch (_) {
      // 平台通道不可用时按匿名请求继续
    }
    return headers;
  }

  /// 当前缓存占用字节数（供设置页展示）；顺带清理换名前的旧目录。
  Future<int> cacheSizeBytes() async {
    try {
      await _purgeLegacyDir();
      final dir = await _cacheDirectory();
      if (!await dir.exists()) return 0;
      var total = 0;
      await for (final entity in dir.list(followLinks: false)) {
        if (entity is! File) continue;
        try {
          total += (await entity.stat()).size;
        } catch (_) {}
      }
      return total;
    } catch (_) {
      return 0;
    }
  }

  /// 清空播放缓存并返回释放的字节数；已打开的响应流不受影响。
  Future<int> clearCache() async {
    final before = await cacheSizeBytes();
    try {
      final dir = await _cacheDirectory();
      if (!await dir.exists()) return 0;
      await for (final entity in dir.list(followLinks: false)) {
        try {
          await entity.delete(recursive: true);
        } catch (_) {}
      }
    } catch (_) {}
    _cacheDir = null;
    return before;
  }

  /// 按修改时间从新到旧保留，超过上限的旧分片删除。
  Future<void> trimCache() async {
    try {
      final dir = await _cacheDirectory();
      if (!await dir.exists()) return;
      final files =
          await dir.list().where((e) => e is File).cast<File>().toList();
      final stats = <MapEntry<File, FileStat>>[];
      for (final f in files) {
        stats.add(MapEntry(f, await f.stat()));
      }
      stats.sort((a, b) => b.value.modified.compareTo(a.value.modified));
      var total = 0;
      for (final e in stats) {
        total += e.value.size;
        if (total > _maxCacheBytes) {
          try {
            await e.key.delete();
          } catch (_) {}
        }
      }
    } catch (_) {}
  }

  Future<void> stop() async {
    await _server?.close(force: true);
    _server = null;
    _upstream?.close(force: true);
    _upstream = null;
    _sessionErrors.clear();
    _sessionErrorTargets.clear();
    _accessToken = createProxyAccessToken();
  }
}

const Set<int> _redirectStatuses = <int>{
  HttpStatus.movedPermanently,
  HttpStatus.found,
  HttpStatus.seeOther,
  HttpStatus.temporaryRedirect,
  HttpStatus.permanentRedirect,
};

bool _isRedirectStatus(int statusCode) =>
    _redirectStatuses.contains(statusCode);

bool _isHttpUri(Uri uri) {
  final scheme = uri.scheme.toLowerCase();
  return uri.hasAuthority &&
      uri.host.isNotEmpty &&
      (scheme == 'http' || scheme == 'https');
}

int _effectivePort(Uri uri) {
  if (uri.hasPort) return uri.port;
  return uri.scheme.toLowerCase() == 'https'
      ? HttpClient.defaultHttpsPort
      : HttpClient.defaultHttpPort;
}

bool _sameOrigin(Uri first, Uri second) {
  final firstScheme = first.scheme.toLowerCase();
  final secondScheme = second.scheme.toLowerCase();
  if (firstScheme != secondScheme) return false;
  if (firstScheme != 'http' && firstScheme != 'https') return false;
  return first.host.isNotEmpty &&
      first.host.toLowerCase() == second.host.toLowerCase() &&
      _effectivePort(first) == _effectivePort(second);
}

String? _normalizeCookie(String? value) {
  final trimmed = value?.trim();
  return trimmed == null || trimmed.isEmpty ? null : trimmed;
}
