/// 单条嗅探请求的日志摘要（纯 Dart，可主机端断言）。
///
/// 目的：确认某条 m3u8 请求到底有没有被页面 fetch / XHR 包装看到、来自哪个
/// from（fetch / xhr / perf / media / …）、发生在哪个 frame（origin / top /
/// early），以及它自己带没带 `x-cdn-app` / `x-cdn-auth` 这类自定义头。
/// 头值仍然只输出长度 + FNV 指纹，不泄露签名。
library;

import 'log_fingerprint.dart';

String _hostOf(String url) {
  final uri = Uri.tryParse(url.trim());
  return uri == null ? '' : uri.host.toLowerCase();
}

String _kindOf(
    String url, String contentType, bool manifest, String manifestKind) {
  final u = url.toLowerCase();
  final path = Uri.tryParse(url)?.path.toLowerCase() ?? '';
  final ct = contentType.toLowerCase();
  final mk = manifestKind.toLowerCase();
  if (manifest ||
      mk == 'master' ||
      mk == 'media' ||
      mk == 'hls' ||
      mk == 'dash' ||
      path.endsWith('.m3u8') ||
      path.endsWith('.m3u') ||
      path.endsWith('.mpd') ||
      ct.contains('mpegurl') ||
      ct.contains('dash+xml')) {
    return 'playlist';
  }
  if (path.endsWith('.ts') ||
      path.endsWith('.m4s') ||
      path.endsWith('.m4v') ||
      path.endsWith('.mp4') ||
      path.endsWith('.webm') ||
      u.contains('.ts?') ||
      u.contains('.m4s?')) {
    return 'segment';
  }
  return 'other';
}

/// 生成形如：
/// `from=xhr kind=playlist effHost=cdn.example reqHost=api.example pageHost=site.example
///  originHost=site.example top=1 early=1 headers=origin,x-cdn-auth(len=32,fp=01234567)`
String describeSniffRequestForLog({
  required String requestUrl,
  required String effectiveUrl,
  required Map<String, String> headers,
  required String from,
  required String pageUrl,
  required String frameOrigin,
  required bool top,
  required bool early,
  String contentType = '',
  bool manifest = false,
  String manifestKind = '',
  bool crossOriginRedirect = false,
}) {
  final effective = effectiveUrl.isNotEmpty ? effectiveUrl : requestUrl;
  final kind = _kindOf(effective, contentType, manifest, manifestKind);
  return 'from=${from.isEmpty ? "unknown" : from} kind=$kind '
      'effHost=${_hostOf(effective)} reqHost=${_hostOf(requestUrl)} '
      'pageHost=${_hostOf(pageUrl)} originHost=${_hostOf(frameOrigin)} '
      'top=${top ? 1 : 0} early=${early ? 1 : 0} '
      'crossOriginRedirect=${crossOriginRedirect ? 1 : 0} '
      'headers=${describeHeadersForLog(headers)}';
}
