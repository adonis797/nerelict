/// 按站点跳过自动接管的规则（0.10.3）
///
/// 规则支持：
/// - `example.com`：匹配该域名及其子域名
/// - `*.example.com`：同上（前导 `*.` 会被归一化掉）
/// - `example.com/videos`：域名匹配且页面路径是 `/videos` 或位于其下
///
/// 去 scheme、大小写不敏感、忽略 query / fragment 与尾部 `/`；只影响自动接管
class TakeoverExceptions {
  const TakeoverExceptions._();

  /// 规范化一条规则；为空或含空白 / 非法 host 时返回 null
  static String? normalizeRule(String raw) {
    var s = raw.trim().toLowerCase();
    if (s.isEmpty) return null;
    s = s.replaceFirst(RegExp(r'^[a-z][a-z0-9+.\-]*://'), '');
    final hash = s.indexOf('#');
    if (hash >= 0) s = s.substring(0, hash);
    final q = s.indexOf('?');
    if (q >= 0) s = s.substring(0, q);
    if (s.startsWith('*.')) s = s.substring(2);
    if (s.isEmpty) return null;

    final slash = s.indexOf('/');
    var host = slash < 0 ? s : s.substring(0, slash);
    var path = slash < 0 ? '' : s.substring(slash);
    host = host.trim();
    while (host.startsWith('.')) {
      host = host.substring(1);
    }
    while (host.endsWith('.')) {
      host = host.substring(0, host.length - 1);
    }
    if (host.isEmpty || RegExp(r'\s').hasMatch(host)) return null;
    if (!RegExp(r'^[a-z0-9._\-]+(?::\d{1,5})?$').hasMatch(host)) return null;

    // 去掉路径尾部多余 '/', 根路径视为整站规则
    while (path.endsWith('/')) {
      path = path.substring(0, path.length - 1);
    }
    if (path.isEmpty) return host;
    return '$host$path';
  }

  /// 页面 URL 是否命中任意一条例外规则
  static bool matchesPage(String pageUrl, Iterable<String> rules) {
    final uri = Uri.tryParse(pageUrl.trim());
    if (uri == null ||
        (uri.scheme != 'http' && uri.scheme != 'https') ||
        uri.host.isEmpty) {
      return false;
    }
    final host = uri.host.toLowerCase();
    final pagePath = uri.path.isEmpty ? '/' : uri.path.toLowerCase();
    for (final raw in rules) {
      final rule = normalizeRule(raw);
      if (rule == null) continue;
      final slash = rule.indexOf('/');
      var ruleHost = slash < 0 ? rule : rule.substring(0, slash);
      final rulePath = slash < 0 ? '' : rule.substring(slash);
      String? rulePort;
      final colon = ruleHost.lastIndexOf(':');
      if (colon > 0) {
        final port = ruleHost.substring(colon + 1);
        if (RegExp(r'^\d{1,5}$').hasMatch(port)) {
          rulePort = port;
          ruleHost = ruleHost.substring(0, colon);
        }
      }
      if (rulePort != null && '${uri.port}' != rulePort) continue;
      final hostOk = host == ruleHost || host.endsWith('.$ruleHost');
      if (!hostOk) continue;
      if (rulePath.isEmpty) return true;
      if (pagePath == rulePath || pagePath.startsWith('$rulePath/')) {
        return true;
      }
    }
    return false;
  }
}
