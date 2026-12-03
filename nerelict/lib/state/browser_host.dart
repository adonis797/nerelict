import '../models/browser_window.dart';
import '../services/browser_session.dart';
import '../services/session_policy.dart';
import 'window_registry.dart';

/// 所有 `BrowserSession` 的登记处：谁是活动窗口、开新窗口还是复用。
///
/// 主界面也是一个 session（`id = 'main'`），这样「读当前窗口的嗅探结果」只有
/// 一条路径；多窗口页把每个 `BrowserWindowView` 的 session 也登记进来。
class BrowserHost {
  final Map<String, BrowserSession> _sessions = <String, BrowserSession>{};
  String? _activeId;

  /// 主界面的固定 id：多窗口都关了以后要退回它。
  static const String mainId = 'main';

  Iterable<BrowserSession> get sessions => _sessions.values;
  String? get activeId => _activeId;

  /// 活动会话。主界面没挂上（例如还在 initState）时是 null。
  BrowserSession? get active {
    final id = _activeId;
    if (id != null) {
      final s = _sessions[id];
      if (s != null && !s.disposed) return s;
    }
    final main = _sessions[mainId];
    return (main != null && !main.disposed) ? main : null;
  }

  void register(BrowserSession session) {
    _sessions[session.id] = session;
    _activeId ??= session.id;
  }

  bool activate(String id) {
    if (_activeId == id) return false;
    if (!_sessions.containsKey(id)) return false;
    _activeId = id;
    return true;
  }

  void unregister(String id) {
    final session = _sessions.remove(id);
    session?.dispose();
    if (_activeId == id) {
      // 退回主界面：多窗口页关掉之后，主界面仍是那个「看得见的浏览器」
      _activeId = _sessions.containsKey(mainId)
          ? mainId
          : (_sessions.isEmpty ? null : _sessions.keys.first);
    }
  }

  /// 某个 id 的嗅探结果数量（总览页角标用）。
  int sniffCountOf(String id) => _sessions[id]?.store.count ?? 0;

  /// `_blank` 的目标怎么处理。纯决策在 `session_policy`，这里只读窗口现状。
  WindowOpenAction decideOpen(String url, List<BrowserWindow> windows) {
    final key = windowUrlKey(url);
    final sameUrl = windows.any(
      (BrowserWindow w) => w.url != null && windowUrlKey(w.url!) == key,
    );
    return decideWindowOpen(
      windowCount: windows.length,
      maxWindows: WindowRegistry.maxWindows,
      sameUrlOpen: sameUrl,
    );
  }

  void dispose() {
    for (final session in _sessions.values.toList()) {
      session.dispose();
    }
    _sessions.clear();
    _activeId = null;
  }
}
