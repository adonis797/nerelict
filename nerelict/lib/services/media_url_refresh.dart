import 'dart:convert';

import 'media_source.dart';
import 'player_probe_js.dart'
    show
        FlashvarsInfo,
        parseFlashvarsHtml,
        refreshedFlashvarsUrl,
        iwaraVideoIdFromUrl,
        iwaraFileUrlFromVideoJson,
        iwaraViewsFromSourcesJson,
        pickIwaraViewFor;

/// 为什么要重新取址：只用于日志 / 站点适配器区分，不再影响“能不能刷”。
enum MediaRefreshReason {
  /// 用户刚按下播放 / 下载，手里的地址可能已经放凉。
  beforePlayback,

  /// 回源已经收到 401 / 403。
  forbidden,

  /// URL 自带的有效期快到了，提前换新。
  expiring,

  /// 用户手动触发。
  manual,
}

/// 页面 / API 文本响应。刷新器只需要状态码与正文。
class MediaTextResponse {
  const MediaTextResponse({required this.status, required this.body});

  final int status;
  final String body;

  bool get ok => status >= 200 && status < 300;
}

/// 文本 GET 的抽象：主机端回归脚本注入假实现，真机由 NativeHttp 实现。
typedef MediaTextFetcher = Future<MediaTextResponse?> Function(
  String url,
  Map<String, String> headers,
);

/// 一个站点的取址配方：知道旧地址长什么样，也知道去哪里换一个新的。
///
/// 纯 Dart：不触网、不依赖 Flutter，方便用假 fetcher 做行为回归。
abstract class MediaUrlResolver {
  const MediaUrlResolver();

  bool canHandle(MediaSource source);

  Future<MediaSource?> refresh(
    MediaSource source, {
    required MediaRefreshReason reason,
    required MediaTextFetcher fetcher,
  });
}

/// rule34video 一类 `v-acctoken` 渐进式直链：重取来源页的 flashvars。
class FlashvarsUrlResolver extends MediaUrlResolver {
  const FlashvarsUrlResolver();

  @override
  bool canHandle(MediaSource source) =>
      !source.local &&
      source.kind == MediaKind.progressive &&
      (source.referer?.startsWith('http') ?? false) &&
      source.raw.contains('v-acctoken');

  @override
  Future<MediaSource?> refresh(
    MediaSource source, {
    required MediaRefreshReason reason,
    required MediaTextFetcher fetcher,
  }) async {
    final referer = source.referer;
    if (referer == null) return null;
    final response = await fetcher(referer, <String, String>{
      'User-Agent': MediaSource.userAgent,
      'Accept': 'text/html,application/xhtml+xml',
    });
    if (response == null || !response.ok) return null;
    final FlashvarsInfo? info = parseFlashvarsHtml(
      response.body,
      pageUrl: referer,
    );
    if (info == null) return null;
    final freshUrl = refreshedFlashvarsUrl(staleUrl: source.raw, fresh: info);
    if (freshUrl == null || freshUrl == source.url) return null;
    return source.withUrl(freshUrl);
  }
}

/// iwara 的 `/view?…&expires=…`：api → fileUrl → sources → 同分辨率新 view。
class IwaraUrlResolver extends MediaUrlResolver {
  const IwaraUrlResolver();

  @override
  bool canHandle(MediaSource source) {
    if (source.local || source.kind != MediaKind.progressive) return false;
    if (!_isIwaraViewUri(source.uri)) return false;
    return iwaraVideoIdFromUrl(source.referer).isNotEmpty;
  }

  @override
  Future<MediaSource?> refresh(
    MediaSource source, {
    required MediaRefreshReason reason,
    required MediaTextFetcher fetcher,
  }) async {
    final id = iwaraVideoIdFromUrl(source.referer);
    if (id.isEmpty) return null;
    final headers = <String, String>{
      'User-Agent': MediaSource.userAgent,
      'Accept': 'application/json',
    };
    final api = await fetcher('https://api.iwara.tv/video/$id', headers);
    if (api == null || !api.ok) return null;
    final fileUrl = iwaraFileUrlFromVideoJson(api.body);
    if (fileUrl == null) return null;
    final sources = await fetcher(fileUrl, headers);
    if (sources == null || !sources.ok) return null;
    final views = iwaraViewsFromSourcesJson(sources.body);
    final freshUrl = pickIwaraViewFor(staleUrl: source.raw, freshViews: views);
    if (freshUrl == null || freshUrl == source.url) return null;
    return source.withUrl(freshUrl);
  }
}

bool _isIwaraViewUri(Uri uri) {
  final host = uri.host.toLowerCase();
  final isIwara = host == 'iwara.tv' || host.endsWith('.iwara.tv');
  return isIwara && uri.path == '/view';
}

/// 通用取址入口：按注册顺序问 resolver，第一个给出“不同的新地址”就用它。
///
/// 站点适配器（内置 flashvars / iwara，或外部 `register` 的）排在前面；
/// 全部失败返回 null，调用方保留旧地址继续原来的错误流程，绝不无限重试。
class MediaUrlRefresher {
  MediaUrlRefresher._();

  static final MediaUrlRefresher instance = MediaUrlRefresher._();

  /// 文本 GET 实现。真机启动时注入 NativeHttp；为空时所有 resolver 直接放弃。
  MediaTextFetcher? textFetcher;

  final List<MediaUrlResolver> _resolvers = <MediaUrlResolver>[
    FlashvarsUrlResolver(),
    IwaraUrlResolver(),
  ];

  List<MediaUrlResolver> get resolvers => List.unmodifiable(_resolvers);

  /// 站点适配器注册在最前；同一地址只保留最后一次注册的同类实现。
  void register(MediaUrlResolver resolver) {
    _resolvers.removeWhere((r) => r.runtimeType == resolver.runtimeType);
    _resolvers.insert(0, resolver);
  }

  /// 恢复内置注册表（主机端测试 / 热重置用）。
  void resetResolvers() {
    _resolvers
      ..clear()
      ..addAll(<MediaUrlResolver>[
        const FlashvarsUrlResolver(),
        const IwaraUrlResolver(),
      ]);
  }

  bool canRefresh(MediaSource source) =>
      source.supported &&
      !source.local &&
      _resolvers.any((r) => r.canHandle(source));

  Future<MediaSource?> refresh(
    MediaSource source, {
    MediaRefreshReason reason = MediaRefreshReason.manual,
    MediaTextFetcher? fetcher,
  }) async {
    final fetch = fetcher ?? textFetcher;
    if (fetch == null || source.local) return null;
    for (final resolver in List<MediaUrlResolver>.of(_resolvers)) {
      if (!resolver.canHandle(source)) continue;
      try {
        final fresh = await resolver.refresh(
          source,
          reason: reason,
          fetcher: fetch,
        );
        if (fresh != null && fresh.url != source.url) return fresh;
      } catch (_) {
        // 单个站点适配器失败不影响后面的 resolver
      }
    }
    return null;
  }
}

const Set<String> _kExpiryParams = <String>{
  'expires',
  'expire',
  'exp',
  'deadline',
  'valid_to',
  'validto',
  'valid_until',
  'validuntil',
  'token_expiry',
  'tokenexpiry',
};

const Set<String> _kJwtParams = <String>{
  'token',
  'access_token',
  'accesstoken',
  'auth',
  'signature',
};

/// 从签名 URL 里能读到的最早失效时刻（UTC）；读不到返回 null。
///
/// 支持常见 query 参数（秒 / 毫秒时间戳）与 JWT 形态的 `exp`。纯提示：
/// 服务端可能不按这个时间，读不到就不做提前刷新，仍由 401 / 403 兜底。
DateTime? signedUrlExpiry(Uri uri) {
  int? earliestMs;
  void consider(num seconds) {
    if (seconds <= 0) return;
    final ms =
        seconds >= 1000000000000 ? seconds.round() : (seconds * 1000).round();
    if (earliestMs == null || ms < earliestMs!) earliestMs = ms;
  }

  final params = uri.queryParameters;
  params.forEach((rawKey, rawValue) {
    final key = rawKey.toLowerCase();
    final value = rawValue.trim();
    if (_kExpiryParams.contains(key)) {
      final n = num.tryParse(value);
      if (n != null) consider(n);
      return;
    }
    if (_kJwtParams.contains(key) && value.split('.').length == 3) {
      final seconds = _jwtExpSeconds(value);
      if (seconds != null) consider(seconds);
    }
  });
  if (earliestMs == null) return null;
  return DateTime.fromMillisecondsSinceEpoch(earliestMs!, isUtc: true);
}

int? _jwtExpSeconds(String token) {
  try {
    final parts = token.split('.');
    if (parts.length != 3) return null;
    final normalized = base64Url.normalize(parts[1]);
    final payload = jsonDecode(utf8.decode(base64Url.decode(normalized)));
    if (payload is! Map) return null;
    final exp = payload['exp'];
    if (exp is num) return exp.toInt();
    if (exp is String) return int.tryParse(exp);
    return null;
  } catch (_) {
    return null;
  }
}

/// 距离 URL 自己声明的失效还有多久；读不到或已过返回 null / 负值由调用方判。
Duration? signedUrlRemaining(Uri uri, {DateTime? now}) {
  final expiry = signedUrlExpiry(uri);
  if (expiry == null) return null;
  return expiry.difference(now ?? DateTime.now().toUtc());
}
