/// WebView 控制台消息的降噪与脱敏（纯 Dart，可主机端断言）。
///
/// 页面里的 hls.js 取流失败时，`fetch` 只会给调用方一个笼统的
/// `TypeError: Failed to fetch`；真正的原因（CORS 策略、CSP connect-src、
/// 混合内容、证书 / 网络错误）只有 Chromium 打在控制台里的错误行才说得清。
/// 这里只保留与取流失败有关的错误 / 警告，并把 URL 与长 token 脱敏后再写日志。
library;

const List<String> _interestingKeywords = <String>[
  'cors',
  'access-control',
  'cross-origin',
  'content security policy',
  'connect-src',
  'refused to',
  'mixed content',
  'failed to fetch',
  'net::err_',
  'blocked by',
  'not allowed',
  'unsafe-eval',
  'err_failed',
  'err_blocked',
];

final RegExp _urlPattern = RegExp(
  r'''https?://[^\s'"<>）)]+''',
  caseSensitive: false,
);
final RegExp _longTokenPattern = RegExp(r'[A-Za-z0-9_\-]{32,}');
final RegExp _whitespace = RegExp(r'\s+');

/// 把一条控制台消息处理成可写日志的单行；不值得记录时返回 null。
///
/// - 非 error 级别只保留命中 CORS / CSP / 取流失败等关键词的行；
/// - URL 只留 `scheme://host/…`，路径里的签名 hash 与 query 全部丢弃；
/// - 32 位以上的连续 token 样字符串替换为 `<token>`；
/// - 空行、纯样式噪声与超长行截断到 320 字符。
String? consoleMessageForLog(String raw, {bool isError = false}) {
  final text = raw.replaceAll('\r', ' ').replaceAll('\n', ' ').trim();
  if (text.isEmpty) return null;
  final lower = text.toLowerCase();
  final interesting = _interestingKeywords.any(lower.contains);
  if (!interesting && !isError) return null;
  var clean = text.replaceAllMapped(_urlPattern, (match) {
    final uri = Uri.tryParse(match.group(0)!);
    if (uri == null || uri.host.isEmpty) return '<url>';
    return '${uri.scheme}://${uri.host}/…';
  });
  clean = clean.replaceAll(_longTokenPattern, '<token>');
  clean = clean.replaceAll(_whitespace, ' ').trim();
  if (clean.length > 320) clean = '${clean.substring(0, 319)}…';
  return clean;
}
