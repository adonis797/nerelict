import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';

import '../models/media_format_hint.dart';
import 'hls_parser.dart';
import 'header_policy.dart';
import 'playback_identity.dart';
import 'user_agent.dart';

/// 播放器支持的媒体封装类型。
enum MediaKind { hls, dash, progressive, unknown }

extension MediaKindX on MediaKind {
  String get label => switch (this) {
        MediaKind.hls => 'HLS',
        MediaKind.dash => 'DASH',
        MediaKind.progressive => 'MP4',
        MediaKind.unknown => '视频',
      };
}

/// media_source 层：URL 归一化、Referer/UA 注入、类型与能力探测。
///
/// 这一层只描述“要播什么、带什么请求头”，不持有任何播放器对象，
/// 因此嗅探 / 下载 / 播放三条链路可以共用同一份归一化结果。
@immutable
class MediaSource {
  const MediaSource({
    required this.raw,
    required this.uri,
    required this.title,
    required this.referer,
    required this.local,
    required this.kind,
    required this.unsupportedReason,
    this.formatHint,
    this.customHeaders = const <String, String>{},
    this.ephemeralHeaders = false,
  });

  /// 原始地址。本地文件可能是纯路径而非合法 URI，播放与截图都用它。
  final String raw;

  final Uri uri;
  final String title;
  final String? referer;
  final bool local;
  final MediaKind kind;
  final String? unsupportedReason;

  /// 自动嗅探 / 请求里保留的显式格式；旧数据没有提示时才回退后缀。
  final MediaFormatHint? formatHint;

  /// 页面侧带来的鉴权头（已过 HeaderPolicy 白名单）。
  /// 直连时交给 ExoPlayer，走代理时由代理回源注入。
  final Map<String, String> customHeaders;

  /// 自动采集的头只用于本次内存请求，保存续播进度时必须丢弃。
  final bool ephemeralHeaders;

  String get url => uri.toString();
  bool get supported => unsupportedReason == null;

  /// 传给 ExoPlayer 的请求头。带签名参数的站点常校验 Referer / UA。
  Map<String, String> get headers => <String, String>{
        'User-Agent': userAgent,
        if (referer != null && referer!.startsWith('http')) 'Referer': referer!,
        ...customHeaders,
      };

  /// 播放进度记忆与探测缓存的身份键：保留 scheme、host、port、path
  /// 与有语义的 query，只忽略易变的签名参数。
  String get memoryKey {
    if (local) return 'file:$raw';
    return playbackMemoryKeyForUri(uri);
  }

  /// 兼容 0.9.6 及更早版本只按 `host + path` 落盘的旧记录。
  String get legacyMemoryKey {
    if (local) return 'file:$raw';
    return legacyPlaybackMemoryKeyForUri(uri);
  }

  String get displayTitle {
    final t = title.trim();
    if (t.isNotEmpty && !t.startsWith('http')) return t;
    if (local) {
      final parts = raw.split(RegExp(r'[/\\]'));
      final name = parts.isEmpty ? '' : parts.last;
      return name.isEmpty ? '本地视频' : name;
    }
    return uri.host.isEmpty ? 'Nerelict' : uri.host;
  }

  String get badge => local ? '本地' : kind.label;

  /// 出站请求（播放代理 / 下载器 / ExoPlayer 直连）统一使用的 User-Agent。
  ///
  /// 实际值在 [UserAgent.current]：WebView 建好后会换成它的真实 UA，
  /// 源站是按那个 UA 发的地址，换一个去取容易被判成盗链。
  static String get userAgent => UserAgent.current;

  static MediaSource parse({
    required String url,
    String title = '',
    String? referer,
    bool local = false,
    Map<String, String> headers = const <String, String>{},
    MediaFormatHint? formatHint,
    bool ephemeralHeaders = false,
  }) {
    final raw = url.trim();
    final uri = Uri.tryParse(raw);
    if (uri == null) {
      return MediaSource(
        raw: raw,
        uri: Uri(),
        title: title,
        referer: referer,
        local: local,
        kind: MediaKind.unknown,
        unsupportedReason: '地址格式不正确',
        formatHint: formatHint,
        customHeaders: HeaderPolicy.sanitize(headers),
        ephemeralHeaders: ephemeralHeaders,
      );
    }

    final scheme = uri.scheme.toLowerCase();
    String? reason;
    if (scheme == 'blob' || scheme == 'data') {
      reason = 'blob:/data: 页面内地址无法交给系统播放器';
    } else if (!local && scheme != 'http' && scheme != 'https') {
      reason = '仅支持 http/https 或本地文件';
    }

    final inferred = formatHint ?? MediaFormatHint.inferFromUrl(raw);
    final MediaKind kind;
    final MediaFormatHint? effectiveHint;
    if (inferred != null) {
      effectiveHint = inferred;
      kind = switch (inferred) {
        MediaFormatHint.hls => MediaKind.hls,
        MediaFormatHint.dash => MediaKind.dash,
        MediaFormatHint.progressive => MediaKind.progressive,
        MediaFormatHint.unknown => MediaKind.unknown,
      };
    } else if (local) {
      effectiveHint = MediaFormatHint.progressive;
      kind = MediaKind.progressive;
    } else if (referer != null && referer.contains('.m3u8')) {
      effectiveHint = MediaFormatHint.hls;
      kind = MediaKind.hls;
    } else {
      effectiveHint = null;
      kind = MediaKind.unknown;
    }

    return MediaSource(
      raw: raw,
      uri: uri,
      title: title,
      referer:
          (referer == null || referer.trim().isEmpty) ? null : referer.trim(),
      local: local,
      kind: kind,
      unsupportedReason: reason,
      formatHint: effectiveHint,
      customHeaders: HeaderPolicy.sanitize(headers),
      ephemeralHeaders: ephemeralHeaders,
    );
  }
}

/// playlist / DRM 探测结果（只做轻量 GET，不改变播放链路）。
class MediaProbe {
  const MediaProbe({
    required this.isMaster,
    required this.hasDrm,
    this.variants = const <HlsVariant>[],
    this.detail = '',
  });

  final bool isMaster;
  final bool hasDrm;
  final List<HlsVariant> variants;
  final String detail;

  bool get hasVariants => variants.length > 1;
}

/// 读取 m3u8 文本，识别 master 变体与 DRM 标记。
/// 失败时返回空探测结果，播放器继续按原地址交给系统解码器。
/// 结果短暂缓存，重复打开同一视频不再重复请求。
Future<MediaProbe> probePlaylist(MediaSource source,
    {bool refresh = false}) async {
  if (source.local || source.kind != MediaKind.hls || !source.supported) {
    return const MediaProbe(isMaster: false, hasDrm: false);
  }
  if (!refresh) {
    final cached = cachedProbe(source);
    if (cached != null) return cached;
  }
  HttpClient? client;
  try {
    client = HttpClient()..connectionTimeout = const Duration(seconds: 8);
    final request = await client.getUrl(source.uri);
    source.headers.forEach((k, v) => request.headers.set(k, v));
    final response = await request.close().timeout(const Duration(seconds: 10));
    if (response.statusCode != 200) {
      return _remember(
        source,
        MediaProbe(
          isMaster: false,
          hasDrm: false,
          detail: 'HTTP ${response.statusCode}',
        ),
      );
    }
    final text = await response.transform(utf8.decoder).join();
    final upper = text.toUpperCase();
    final hasDrm = upper.contains('SAMPLE-AES') ||
        upper.contains('#EXT-X-KEY:METHOD=AES-CTR') ||
        upper.contains('#EXT-X-SESSION-KEY') ||
        text.contains('urn:uuid:') ||
        text.contains('com.widevine');
    final master = isMasterPlaylist(text);
    return _remember(
      source,
      MediaProbe(
        isMaster: master,
        hasDrm: hasDrm,
        variants: master ? parseMasterPlaylist(text, source.uri) : const [],
        detail: master ? 'master playlist' : 'media playlist',
      ),
    );
  } catch (e) {
    return MediaProbe(
      isMaster: false,
      hasDrm: false,
      detail: e.toString().length > 60
          ? e.toString().substring(0, 60)
          : e.toString(),
    );
  } finally {
    client?.close(force: true);
  }
}

/// 同一个视频反复打开时不必重新拉一遍 m3u8：结果短暂缓存（3 分钟），
/// 既减少一次网络往返，也避免直播地址频繁解析。
final Map<String, _ProbeCacheEntry> _probeCache = <String, _ProbeCacheEntry>{};

class _ProbeCacheEntry {
  const _ProbeCacheEntry(this.probe, this.at);

  final MediaProbe probe;
  final DateTime at;
}

MediaProbe _remember(MediaSource source, MediaProbe probe) {
  if (_probeCache.length > 24) _probeCache.clear();
  _probeCache[source.memoryKey] = _ProbeCacheEntry(probe, DateTime.now());
  return probe;
}

/// 读取缓存（供播放器在探测与起播并行时复用）
MediaProbe? cachedProbe(MediaSource source) {
  final entry = _probeCache[source.memoryKey];
  if (entry == null) return null;
  if (DateTime.now().difference(entry.at) > const Duration(minutes: 3)) {
    return null;
  }
  return entry.probe;
}
