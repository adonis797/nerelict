/// “页面可见 Cookie”探针。
///
/// 只回答一个问题：同一个域，`CookieManager.getCookie(url)` 读不到东西时，
/// 页面上到底有没有 Cookie。用来区分两种完全不同的故障：
///
/// - 该域确实没有 Cookie（用户没在 App 里过挑战 / 分片在另一个域）；
/// - Cookie 存在但都是 `HttpOnly`，读取通道看不到。
///
/// 判读表见 `docs/SPECS/v0.4.12-download-auth-recap.md` §4。
///
/// 刻意保持极简且无副作用：不参与鉴权判断、不缓存 Cookie 值、不落盘。
/// 纯 Dart（无 Flutter 依赖），下载器可以在同步的错误文案里直接读 [lastLength]。
///
/// 0.8.3：以前这里是“一个静态 `_reader` + 一槽读数”，每个标签 view 都来 `attach`
/// 自己的读法（最后一个赢），而**任意**一个标签销毁就 `attach(null)`、
/// **任意**页面开始加载就 `clear()`——多标签下探针基本等于废掉。
/// 现在读法由调用方每次自己带进来，读数按 host 存，换页只作废当前页面那个 host。
class PageCookieProbe {
  const PageCookieProbe._();

  /// 每个 host 最近一次的读数（host 一律小写）。
  ///
  /// 0.8.6：加 32 条上限，按写入顺序淘汰最早的。这张表只服务 403 诊断文案，
  /// 32 个 host 足够覆盖一次会话里能同时开的站点数；再留着“只增不减”的容器，
  /// 和旁边“刻意保持极简”的说法自相矛盾。
  static final Map<String, int> _byHost = <String, int>{};
  static const int _maxHosts = 32;

  /// 最近一次读到的字符数；`null` 表示从未读到（没有 WebView、注入失败或页面还没加载完）。
  static int? lastLength;

  /// 最近一次读取对应的 host，换站时用来判断要不要丢弃旧值。
  static String lastHost = '';

  /// 刷新一次读数。`reader` 由调用方（某个标签的 view）提供自己的读法——
  /// 不再有一个全局的单例读法可以被别人踩掉。
  ///
  /// 失败时保留旧值，不把“读不到”当成“没有 Cookie”。
  static Future<void> refresh(
    String host,
    Future<int?> Function() reader,
  ) async {
    if (host.isEmpty) return;
    int? value;
    try {
      value = await reader();
    } catch (_) {
      return;
    }
    if (value == null) return;
    final h = host.toLowerCase();
    // 先删再插：同一个 host 重复读时要挪到最新，不要被当成新条目
    _byHost.remove(h);
    _byHost[h] = value;
    while (_byHost.length > _maxHosts) {
      _byHost.remove(_byHost.keys.first);
    }
    lastLength = value;
    lastHost = h;
  }

  /// 取某个 host 的读数；host 不一致说明是上一个站点的旧值，宁可返回 null。
  static int? lengthFor(String host) {
    final h = host.toLowerCase();
    final hit = _byHost[h];
    if (hit != null) return hit;
    // 兼容：从未走过 refresh 时（测试 / 旧路径直接写字段）仍按最近一次读数判断
    if (lastLength == null) return null;
    if (lastHost.isEmpty) return lastLength;
    return lastHost == h ? lastLength : null;
  }

  /// 换页时作废读数。只影响传入的这个 host；不传则全部清空（测试 / 复位用）。
  static void clear([String? host]) {
    if (host == null) {
      _byHost.clear();
      lastLength = null;
      lastHost = '';
      return;
    }
    final h = host.toLowerCase();
    _byHost.remove(h);
    if (lastHost == h) {
      lastLength = null;
      lastHost = '';
    }
  }
}
