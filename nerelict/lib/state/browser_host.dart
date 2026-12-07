import '../services/browser_session.dart';

/// 所有 `BrowserSession` 的登记处：谁是活动标签。
///
/// 0.8.0：主界面也是标签，所以这里不再有「主界面」这个特殊 id——
/// 每个 `BrowserWindowView` 的 session 登记进来，活动标签是谁就是谁。
class BrowserHost {
  final Map<String, BrowserSession> _sessions = <String, BrowserSession>{};
  String? _activeId;

  Iterable<BrowserSession> get sessions => _sessions.values;
  String? get activeId => _activeId;

  /// 活动会话。没有标签挂上（例如启动头一帧）时是 null。
  BrowserSession? get active {
    final id = _activeId;
    if (id != null) {
      final s = _sessions[id];
      if (s != null && !s.disposed) return s;
    }
    return null;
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
      // 活动标签被关掉：交给调用方（`WindowsState`）挑下一个并 `activate`。
      // 这里只做兜底，避免「一个 session 都没有」时 `active` 永远指着一个已释放的对象。
      _activeId = _sessions.isEmpty ? null : _sessions.keys.first;
    }
  }

  /// 某个 id 的嗅探结果数量（总览页角标用）。
  int sniffCountOf(String id) => _sessions[id]?.store.count ?? 0;

  void dispose() {
    for (final session in _sessions.values.toList()) {
      session.dispose();
    }
    _sessions.clear();
    _activeId = null;
  }
}
