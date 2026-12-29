import 'media_format_hint.dart';
import '../services/header_policy.dart';
import '../services/log_fingerprint.dart';

/// 自定义鉴权头：`X-*` 或 `Authorization`（`Origin` / `Referer` 等浏览器头不算）。
bool isCustomAuthHeaderName(String name) {
  final lower = name.trim().toLowerCase();
  return lower.startsWith('x-') || lower == 'authorization';
}

bool headersHaveCustomAuth(Map<String, String> headers) =>
    headers.keys.any(isCustomAuthHeaderName);

/// 日志用的 URL 尾段：只取 path 最后一段的末尾若干字符，不带 query / 完整 hash。
String playbackUrlTail(String url, {int chars = 12}) {
  final uri = Uri.tryParse(url.trim());
  final segments = uri?.pathSegments ?? const <String>[];
  final segment = segments.isEmpty ? '' : segments.last;
  final raw = segment.isNotEmpty ? segment : (uri?.host ?? url.trim());
  if (raw.length <= chars) return raw;
  return '…${raw.substring(raw.length - chars)}';
}

/// 一个可用于播放的 URL 候选（主地址或同组清单变体），带头和最近观测序。
class SniffPlaybackCandidate {
  const SniffPlaybackCandidate({
    required this.url,
    required this.headers,
    required this.source,
    required this.updatedSeq,
    required this.isPrimary,
  });

  final String url;
  final Map<String, String> headers;
  final String source;
  final int updatedSeq;
  final bool isPrimary;

  bool get hasCustomAuth => headersHaveCustomAuth(headers);
  int get score => hasCustomAuth ? 3 : (headers.isNotEmpty ? 2 : 0);
  String get tail => playbackUrlTail(url);
}

/// 聚合后的一类媒体资源。
enum MediaKind {
  /// HLS 播放列表（master / media playlist），可直接交给 Nerelict 播放
  playlist,

  /// 渐进式媒体直链（有活动播放证据的无后缀地址 / MP4 等）
  progressive,

  /// 一组同视频的分片（没有配套播放列表时），只能作为整体下载
  segmentGroup,
}

/// 浮层判定阈值：页面脚本 `OVERLAY_MIN` 与这里的值必须一致。
///
/// 50 分对应“固定定位 + 铺满屏幕 + 类名像弹窗”或“点击后新插入的视频容器”，
/// 普通内联播放器一般停在 30~45，不会被误标成浮层。
const int kOverlayThreshold = 50;

/// 一次点击捕获带来的归因信息。
///
/// 只描述“这次命中和哪次点击有关、当时浮层置信多少”，
/// 不参与聚合去重，聚合仍然按地址与目录分组。
class ClickAttribution {
  const ClickAttribution({
    required this.sessionId,
    required this.overlayScore,
    this.label = '',
    this.activePlayback = false,
    this.playbackEvidence = false,
  });

  final int sessionId;
  final int overlayScore;

  /// 点击目标描述，例如 `div.thumb “第 3 集”`
  final String label;

  /// 命中时页面已经有活动播放器 / 起播证据（0.9.14，用于列表标注主要视频）
  final bool activePlayback;
  final bool playbackEvidence;
}

/// 一条聚合后的媒体资源项。
///
/// 同一视频的多个地址（master / 码率变体 / 带不同签名的重复地址）
/// 与多个分片都会被收敛到同一个对象里，资源列表只展示这一项。
class SniffedMedia {
  SniffedMedia({
    required this.url,
    required this.pageUrl,
    required this.source,
    this.pageTitle = '',
    this.kind = MediaKind.playlist,
    MediaFormatHint? formatHint,
    this.adReason = '',
    String? canonicalKey,
    String? groupKey,
    Iterable<String>? segments,
  })  : suspectAd = adReason.isNotEmpty,
        _formatHint = formatHint,
        canonicalKey = canonicalKey ?? canonicalMediaKey(url),
        groupKey = groupKey ?? mediaGroupKey(url),
        _segments = <String>{...?segments},
        foundAt = DateTime.now();

  /// 该资源的主地址：playlist 用于播放与统一下载；segmentGroup 仅作展示
  final String url;

  /// 发现它的页面地址
  final String pageUrl;

  /// 来源：fetch / xhr / perf / dom / page
  final String source;

  final String pageTitle;
  final DateTime foundAt;

  /// 去掉 query/fragment 后的去重键
  final String canonicalKey;

  /// 目录级分组键，用于把同一视频的变体与分片聚到一起
  final String groupKey;

  final MediaKind kind;

  MediaFormatHint? _formatHint;
  MediaFormatHint? get formatHint => _formatHint;

  bool noteFormatHint(MediaFormatHint? incoming) {
    if (incoming == null || incoming == MediaFormatHint.unknown) return false;
    if (_formatHint == incoming) return false;
    if (_formatHint != null && _formatHint != MediaFormatHint.unknown) {
      return false;
    }
    _formatHint = incoming;
    return true;
  }

  /// 疑似广告（地址形态命中广告域名 / 广告路径段），列表里默认折叠
  bool suspectAd;

  /// 判为广告的依据，空串表示未命中
  String adReason;

  /// 页面发起这个请求时带的鉴权头（Authorization / X-*），播放与下载时回放。
  ///
  /// 只存白名单内的头、只在内存里；Cookie 仍然由 CookieStore 按站点实时取，
  /// 不在这里冗余一份。值为空表示这个地址是匿名可访问的。
  final Map<String, Map<String, String>> _headersByRequest =
      <String, Map<String, String>>{};
  final Map<String, String> _latestHeaderRequest = <String, String>{};
  final Map<String, String> _sourceByUrl = <String, String>{};
  final Map<String, int> _observeSeqByUrl = <String, int>{};
  int _observeSeq = 0;

  /// 目标 origin → 页面原请求的凭据模式（`include` / `omit` / `same-origin`）。
  ///
  /// 中继在页面里重放 fetch 时必须沿用原模式：页面 hls.js 默认匿名跨域取流，
  /// 若 `Access-Control-Allow-Origin: *`，强行 `include` 会被浏览器 CORS 拒绝。
  final Map<String, String> _credentialsByOrigin = <String, String>{};

  /// 主地址对应的鉴权头。聚合键只负责展示去重，不承担鉴权归属。
  Map<String, String> get requestHeaders => headersFor(url);

  /// 某个完整地址最近一次请求的头；不把签名变体 A 的头串给变体 B。
  Map<String, String> headersFor(String targetUrl, {int? requestId}) {
    final exact = _latestHeaderKey(targetUrl, requestId: requestId);
    if (exact == null) return const <String, String>{};
    return _headersByRequest[exact] ?? const <String, String>{};
  }

  /// 记下一次请求的凭据模式；返回是否有变化。
  bool noteCredentialMode(String targetUrl, String? mode) {
    final clean = (mode ?? '').trim().toLowerCase();
    if (clean != 'include' && clean != 'omit' && clean != 'same-origin') {
      return false;
    }
    final origin = canonicalOriginKey(targetUrl);
    if (origin.isEmpty) return false;
    if (_credentialsByOrigin[origin] == clean) return false;
    // 放到表尾：同 origin 多次观测时最近一次生效。
    _credentialsByOrigin.remove(origin);
    _credentialsByOrigin[origin] = clean;
    return true;
  }

  /// 这条资源观测到的「目标 origin → 原请求凭据模式」表。
  Map<String, String> credentialsByOriginFor(String targetUrl) =>
      Map<String, String>.unmodifiable(_credentialsByOrigin);

  /// 这条资源观测到的全部「目标 origin → 请求头」。
  ///
  /// 主清单在源站、分片在 CDN 子域时，播放器 / 代理每一跳按目标 origin
  /// 取表：源站的 `Authorization` 不会发给 CDN，CDN 自己带过的 `X-*` /
  /// `Origin` 也不会因为跨域而被整批丢掉。只返回条目里真实观测过的 origin。
  Map<String, Map<String, String>> headersByOriginFor(String targetUrl) {
    final out = <String, Map<String, String>>{};
    for (final entry in _headersByRequest.entries) {
      final key = entry.key;
      final bar = key.indexOf('|');
      if (bar < 0) continue;
      final url = key.substring(bar + 1);
      final origin = canonicalOriginKey(url);
      if (origin.isEmpty) continue;
      out[origin] = HeaderPolicy.merge(out[origin], entry.value);
    }
    return out.map(
      (origin, headers) => MapEntry(
        origin,
        Map<String, String>.unmodifiable(headers),
      ),
    );
  }

  /// 合并新到的头：同名覆盖（token 刷新后要取新值）。
  /// 返回是否发生了变化，供聚合器决定要不要刷新界面。
  bool mergeHeaders(
    Map<String, String>? incoming, {
    String? url,
    int? requestId,
  }) {
    if (incoming == null || incoming.isEmpty) return false;
    final target = (url == null || url.isEmpty) ? this.url : url;
    final key = _headerKey(target, requestId);
    final current = _headersByRequest[key] ?? const <String, String>{};
    final next = HeaderPolicy.merge(current, incoming);
    if (next.isEmpty) return false;
    if (_sameHeaders(next, current)) return false;
    // 重新插入到表尾：按 origin 汇总时后写覆盖先写，必须让“最近更新的”
    // 排在同一个 origin 的其它地址之后，否则旧 token 会盖掉新 token。
    _headersByRequest.remove(key);
    _headersByRequest[key] = next;
    _latestHeaderRequest[target] = key;
    _observeSeqByUrl[target] = ++_observeSeq;
    return true;
  }

  /// 记下一次媒体请求观测（来源 body / xhr / fetch / perf…），用于候选排序与日志。
  void noteObservedUrl(String targetUrl, String source) {
    final clean = targetUrl.trim();
    if (clean.isEmpty) return;
    final trimmed = source.trim();
    _sourceByUrl[clean] = trimmed.isEmpty ? 'unknown' : trimmed;
    _observeSeqByUrl[clean] = ++_observeSeq;
  }

  /// 所有可能直接播放的候选：主 URL +（playlist 的）同组清单变体。
  ///
  /// 每个候选都只带**它自己那一次请求**的精确头 `headersFor(url)`，绝不使用
  /// 按 origin 聚合的头；带 `X-*` / Authorization 的候选优先，其次按最近观测序。
  List<SniffPlaybackCandidate> playbackCandidates() {
    final urls = <String>[];
    void add(String value) {
      final clean = value.trim();
      if (clean.isNotEmpty && !urls.contains(clean)) urls.add(clean);
    }

    add(url);
    if (kind == MediaKind.playlist) {
      for (final variant in _variants) {
        add(variant);
      }
    }
    return <SniffPlaybackCandidate>[
      for (final candidate in urls)
        SniffPlaybackCandidate(
          url: candidate,
          headers: headersFor(candidate),
          source: _sourceByUrl[candidate] ?? (candidate == url ? source : ''),
          updatedSeq: _observeSeqByUrl[candidate] ?? 0,
          isPrimary: candidate == url,
        ),
    ];
  }

  /// 选出最适合播放的候选：有自定义鉴权精确头 > 有任意精确头 > 主地址；同级取最近观测。
  SniffPlaybackCandidate pickPlaybackSource() {
    final candidates = playbackCandidates();
    if (candidates.isEmpty) {
      return SniffPlaybackCandidate(
        url: url,
        headers: headersFor(url),
        source: source,
        updatedSeq: _observeSeqByUrl[url] ?? 0,
        isPrimary: true,
      );
    }
    var best = candidates.first;
    for (final candidate in candidates.skip(1)) {
      if (candidate.score > best.score ||
          (candidate.score == best.score &&
              candidate.updatedSeq > best.updatedSeq)) {
        best = candidate;
      }
    }
    return best;
  }

  /// 日志摘要：每个候选的 URL 尾段 / 来源 / 观测序 / 精确头指纹。
  String debugCandidateSummary() => playbackCandidates()
      .map(
        (c) => '${c.isPrimary ? "primary" : "variant"}:${c.tail}/'
            '${c.source.isEmpty ? "?" : c.source}/rev${c.updatedSeq}/'
            '${describeHeadersForLog(c.headers)}',
      )
      .join(' | ');

  String? _latestHeaderKey(String targetUrl, {int? requestId}) {
    if (requestId != null) return _headerKey(targetUrl, requestId);
    return _latestHeaderRequest[targetUrl];
  }

  String _headerKey(String targetUrl, int? requestId) =>
      '${requestId ?? 0}|$targetUrl';

  static bool _sameHeaders(Map<String, String> a, Map<String, String> b) {
    if (a.length != b.length) return false;
    for (final e in a.entries) {
      if (b[e.key] != e.value) return false;
    }
    return true;
  }

  final Set<String> _variants = <String>{};
  final Set<String> _segments;

  /// 点击归因：被“点开才加载”的播放器捕获过几次
  int _clickHits = 0;
  int _overlayScore = 0;
  String _clickLabel = '';
  DateTime? _lastClickAt;
  bool _activePlayback = false;
  bool _playbackEvidence = false;

  /// 最近一次归因来自哪个点击会话，用于同会话补报去重
  int _lastSession = -1;

  /// 同一地址只保留一条，用规范化键作为去重键
  String get id => canonicalKey;

  int get variantCount => _variants.length;
  int get segmentCount => _segments.length;
  List<String> get segmentUrls => List.unmodifiable(_segments.toList());

  /// 被点击捕获的次数（同一次点击对同一地址只算一次）
  int get clickHits => _clickHits;
  int get overlayScore => _overlayScore;
  DateTime? get lastClickAt => _lastClickAt;
  String get clickLabel => _clickLabel;
  bool get activePlayback => _activePlayback;
  bool get playbackEvidence => _playbackEvidence;

  /// 列表里的一条捕获说明，没有点击归因时为空
  String get captureNote {
    if (!clickCaptured) return '';
    final parts = <String>[
      if (overlayPlay) '浮层播放',
      clickHits > 1 ? '捕获 $clickHits 次' : '点击捕获',
      if (_clickLabel.isNotEmpty) _clickLabel,
    ];
    return parts.join(' · ');
  }

  /// 点击捕获过
  bool get clickCaptured => _clickHits > 0;

  /// 属于“点击后浮层弹窗播放”的那一类
  bool get overlayPlay => _overlayScore >= kOverlayThreshold;

  /// HLS 播放列表与有证据的渐进地址都能直接交给 Nerelict。
  bool get isPlayable =>
      formatHint != MediaFormatHint.unknown &&
      (kind == MediaKind.playlist ||
          (kind == MediaKind.progressive &&
              formatHint != MediaFormatHint.dash));

  /// 分片组没有播放列表，需要把已收集的分片作为一个整体下载
  bool get needsSegmentDownload => kind == MediaKind.segmentGroup;

  bool addVariant(String u) => _variants.add(u);
  bool addSegment(String u) => _segments.add(u);

  /// 标记为疑似广告，返回是否改变了状态（用于决定是否刷新界面）
  bool markSuspectAd(String reason) {
    if (suspectAd) return false;
    suspectAd = true;
    adReason = reason;
    return true;
  }

  /// 记一次点击归因，返回是否带来了新信息（用于决定是否刷新界面）。
  ///
  /// 同一会话可能补报多次（浮层分数在容器动画结束后才越线），
  /// 所以捕获次数按“会话”去重，不按消息条数累加。
  bool noteAttribution(ClickAttribution attribution) {
    final hadScore = _overlayScore;
    final hadHits = _clickHits;
    if (attribution.sessionId != _lastSession) {
      _clickHits++;
      _lastSession = attribution.sessionId;
    }
    _lastClickAt = DateTime.now();
    if (attribution.label.isNotEmpty) _clickLabel = attribution.label;
    if (attribution.overlayScore > _overlayScore) {
      _overlayScore = attribution.overlayScore;
    }
    final hadPlayback = _activePlayback;
    final hadPlaybackEvidence = _playbackEvidence;
    if (attribution.activePlayback) _activePlayback = true;
    if (attribution.playbackEvidence) _playbackEvidence = true;
    return _clickHits != hadHits ||
        _overlayScore != hadScore ||
        _activePlayback != hadPlayback ||
        _playbackEvidence != hadPlaybackEvidence;
  }

  /// 给用户看的短名：域名 + 文件名 + 聚合信息
  String get label {
    final uri = Uri.tryParse(url);
    var base = url;
    if (uri != null) {
      final name = uri.pathSegments.isEmpty ? '' : uri.pathSegments.last;
      base = '${uri.host}${name.isEmpty ? '' : ' / $name'}';
    }
    final extra = <String>[
      if (variantCount > 0) '${variantCount + 1} 个地址',
      if (segmentCount > 0) '$segmentCount 个分片',
    ];
    if (extra.isEmpty) return base;
    return '$base · ${extra.join(' · ')}';
  }

  /// 资源类型标签
  String get kindLabel => switch (formatHint) {
        MediaFormatHint.hls => 'M3U8',
        MediaFormatHint.dash => 'DASH',
        MediaFormatHint.progressive => 'MP4',
        MediaFormatHint.unknown => '未知',
        _ => kind == MediaKind.playlist
            ? 'M3U8'
            : (kind == MediaKind.progressive ? 'MP4' : '分片视频'),
      };

  /// 从地址推导一个可用的文件名
  String get suggestedName {
    final uri = Uri.tryParse(url);
    var base = (uri != null && uri.pathSegments.isNotEmpty)
        ? uri.pathSegments.last
        : 'video';
    base = base.split('?').first;
    if (base.toLowerCase().endsWith('.m3u8')) {
      base = base.substring(0, base.length - 5);
    }
    base = base.replaceAll(
        RegExp(r'\.(ts|m4s|mp4|m4v|webm)$', caseSensitive: false), '');
    final cleaned = base.replaceAll(RegExp(r'[^\w\u4e00-\u9fa5\-]+'), '_');
    return cleaned.isEmpty ? 'video' : cleaned;
  }
}

/// 去掉 query / fragment，统一大小写，避免带签名参数的同一地址被当成多个资源。
String canonicalMediaKey(String raw) {
  final uri = Uri.tryParse(raw);
  if (uri == null) return raw;
  final path = uri.path.isEmpty ? '/' : uri.path;
  final port = uri.hasPort ? ':${uri.port}' : '';
  return '${uri.scheme.toLowerCase()}://${uri.host.toLowerCase()}$port$path';
}

/// 目录级分组键：同目录下的变体 / 分片归到同一个视频。
String mediaGroupKey(String raw) {
  final uri = Uri.tryParse(raw);
  if (uri == null) return raw;
  final parts = uri.path.split('/')..removeLast();
  final dir = parts.join('/');
  final port = uri.hasPort ? ':${uri.port}' : '';
  return '${uri.scheme.toLowerCase()}://${uri.host.toLowerCase()}$port$dir';
}
