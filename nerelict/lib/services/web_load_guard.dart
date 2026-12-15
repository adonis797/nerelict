/// WebView 主框架加载回调的时效判定（0.9.7）。
///
/// WebView 的完成 / 失败 / 标题回调都是异步的，而且 `onPageFinished`、
/// `onUrlChange`、`onWebResourceError` 不携带同一套代次编号。只靠一个自增
/// 令牌挡不住“旧回调晚到，入口再读取新令牌”的情况；只比较地址又会误伤
/// 重定向与 SPA 换路由。
///
/// 这里把两者合起来：令牌标识主框架导航代次，地址记录当前页与已退场的旧页。
/// 同一代次内的 SPA 路由 / 重定向地址互为别名，完成回调仍可落回这一代；
/// 换代后上一代的地址一律退场，晚到的完成 / 失败回调不再生效。
/// 纯 Dart，不依赖 Flutter，可用 `dart run tool/verify_web_load_guard.dart` 验证。
library;

/// 回首页 / 卸载页面时使用的空白地址。
const String kBlankWebLoadUrl = 'about:blank';

/// 把回调地址归一成可比较的页面键。
///
/// 忽略 scheme / host 大小写、默认端口、根路径斜杠与 fragment；保留路径和 query，
/// 让 `?a=1` 与 `?a=2`、不同路径仍是不同页面。
String normalizeWebLoadUrl(String? raw) {
  final text = raw?.trim() ?? '';
  if (text.isEmpty) return '';
  final uri = Uri.tryParse(text);
  if (uri == null) return text;
  if (uri.host.isEmpty) return text.toLowerCase();

  final scheme = uri.scheme.toLowerCase();
  final defaultPort = (scheme == 'http' && uri.port == 80) ||
      (scheme == 'https' && uri.port == 443);
  final port = uri.hasPort && !defaultPort ? ':${uri.port}' : '';
  final userInfo = uri.userInfo.isEmpty ? '' : '${uri.userInfo}@';
  final host = uri.host.contains(':') ? '[${uri.host}]' : uri.host;
  final path = uri.path == '/' ? '' : uri.path;
  final query = uri.query.isEmpty ? '' : '?${uri.query}';
  return '$scheme://$userInfo${host.toLowerCase()}$port$path$query';
}

/// 两个地址是否指向同一页面（按 [normalizeWebLoadUrl] 归一后比较）。
bool sameWebLoadUrl(String? left, String? right) =>
    normalizeWebLoadUrl(left) == normalizeWebLoadUrl(right);

/// 判断本次失败是否允许自动回退 HTTP，并占用该 host 的一次名额。
///
/// 只有用户没写 scheme、由地址栏自动补成 HTTPS 的加载才有资格；显式 scheme、
/// 本机 / 内网自动补的 HTTP、搜索词或无效地址一律拒绝。同一 host 只放行一次，
/// 避免后续失败把协议来回切换。
bool canAutoRetryHttp({
  required bool autoScheme,
  required String? failedUrl,
  required Set<String> retriedHosts,
}) {
  if (!autoScheme) return false;
  final uri = Uri.tryParse(failedUrl?.trim() ?? '');
  if (uri == null || uri.scheme.toLowerCase() != 'https' || uri.host.isEmpty) {
    return false;
  }
  return retriedHosts.add(uri.host.toLowerCase());
}

/// 单个标签页的主框架加载身份。
class WebLoadGuard {
  static const int _maxTrackedUrls = 64;

  int _token = 0;
  String? _currentUrl;
  final Set<String> _activeUrls = <String>{};
  final Set<String> _retiredUrls = <String>{};

  /// 当前加载代次。
  int get token => _token;

  /// 当前页面地址（归一后的键）；停在首页时为空。
  String? get currentUrl => _currentUrl;

  /// 应用发起一次主框架加载。
  int request(String url) => _advance(url);

  /// WebView 报告主框架开始加载（含重定向）。
  int started(String url) => _advance(url);

  int _advance(String url) {
    final next = normalizeWebLoadUrl(url);
    _retireActiveUrls();
    _activeUrls.clear();
    if (!_isPageUrl(next)) {
      _currentUrl = null;
      return ++_token;
    }
    _currentUrl = next;
    _rememberActive(next);
    return ++_token;
  }

  /// `onUrlChange`：同一代次内地址变化（重定向或 SPA 路由）。
  void urlChanged(String url) {
    final next = normalizeWebLoadUrl(url);
    if (!_isPageUrl(next)) return;
    _rememberActive(next);
    _currentUrl = next;
  }

  /// 判断 `onPageFinished` / `_reportErrorPage` 是否属于当前加载。
  ///
  /// 接受未知的重定向目标时会更新当前地址；同一代次的旧别名回调不会把地址倒回去。
  bool acceptsPageCallback({
    required int token,
    required String url,
    required String? windowUrl,
  }) {
    if (token != _token) return false;
    return _accept(url, windowUrl);
  }

  /// 判断主框架错误是否仍属于当前加载。
  bool acceptsFailure({
    required int token,
    required String url,
    required String? windowUrl,
  }) {
    if (token != _token) return false;
    return _accept(url, windowUrl);
  }

  /// 异步步骤结束后，原页面是否仍是当前页面。
  bool isStillCurrent({
    required int token,
    required String url,
    required String? windowUrl,
  }) {
    if (token != _token) return false;
    return isCurrentPage(url: url, windowUrl: windowUrl);
  }

  /// 当前窗口是否仍停在指定页面；不检查令牌，供发起加载后的回调复核。
  bool isCurrentPage({required String url, required String? windowUrl}) {
    final page = normalizeWebLoadUrl(url);
    final window = normalizeWebLoadUrl(windowUrl);
    return _isPageUrl(page) && page == window && page == _currentUrl;
  }

  /// 当前窗口是否仍停在本代次正在加载 / 已完成的页面。
  bool isActiveWindow({required String? windowUrl}) {
    final window = normalizeWebLoadUrl(windowUrl);
    return _isPageUrl(window) && window == _currentUrl;
  }

  bool _accept(String url, String? windowUrl) {
    final callback = normalizeWebLoadUrl(url);
    final window = normalizeWebLoadUrl(windowUrl);
    if (!_isPageUrl(callback) || !_isPageUrl(window)) return false;
    if (callback == window) {
      if (_currentUrl != callback) {
        _retireActiveUrls();
        _activeUrls.clear();
      }
      _rememberActive(callback);
      _currentUrl = callback;
      return true;
    }
    if (_currentUrl == null || _currentUrl != window) return false;
    if (_activeUrls.contains(callback)) return true;
    if (_retiredUrls.contains(callback)) return false;
    _rememberActive(callback);
    _currentUrl = callback;
    return true;
  }

  void _rememberActive(String url) {
    _retiredUrls.remove(url);
    _activeUrls.remove(url);
    _activeUrls.add(url);
    while (_activeUrls.length > _maxTrackedUrls) {
      final oldest = _activeUrls.first;
      if (oldest == _currentUrl) break;
      _activeUrls.remove(oldest);
      _rememberRetired(oldest);
    }
  }

  void _retireActiveUrls() {
    for (final url in _activeUrls) {
      _rememberRetired(url);
    }
  }

  void _rememberRetired(String url) {
    _retiredUrls.remove(url);
    _retiredUrls.add(url);
    while (_retiredUrls.length > _maxTrackedUrls) {
      _retiredUrls.remove(_retiredUrls.first);
    }
  }

  bool _isPageUrl(String url) => url.isNotEmpty && url != kBlankWebLoadUrl;
}
