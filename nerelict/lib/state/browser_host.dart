import '../services/browser_session.dart';
import 'active_session_rule.dart';

/// 所有 `BrowserSession` 的登记处：谁是活动标签。
///
/// 0.8.0：主界面也是标签，所以这里不再有“主界面”这个特殊 id——
/// 每个 `BrowserWindowView` 的 session 登记进来，活动标签是谁就是谁。
///
/// 0.8.3：`_activeId` 以前只有 `register` 里的 `??=` 会写，`activate` 写好了却
/// **没有任何调用点**，于是它永远停在第一个建 WebView 的标签上——切标签之后
/// `AppState.sniffed` 读的还是上一个标签的列表，⚡ 面板随之串台。
/// 现在 `activate` 是真正生效的入口，判定抽到 `active_session_rule.dart` 以便 `dart run` 测。
class BrowserHost {
  final Map<String, BrowserSession> _sessions = <String, BrowserSession>{};
  String? _activeId;

  Iterable<BrowserSession> get sessions => _sessions.values;
  String? get activeId => _activeId;

  /// 按标签 id 取还活着的会话；已关闭或不存在返回 null。
  BrowserSession? byId(String id) {
    final session = _sessions[id];
    if (session == null || session.disposed) return null;
    return session;
  }

  /// 活动会话。没有标签挂上（例如启动头一帧）时是 null。
  BrowserSession? get active {
    final id = _activeId;
    if (id != null) {
      final s = _sessions[id];
      if (s != null && !s.disposed) return s;
    }
    return null;
  }

  /// 活动会话该是谁（纯函数，可单独测）。
  ///
  /// 优先级：`preferred`（刚被激活 / 刚就绪的那个）→ 保持 `current`
  /// → 列表里的第一个 → null。`preferred` 与 `current` 都必须**已经登记**，
  /// 否则视为无效——不能把活动指针指向一个不存在的会话。
  static String? resolveActiveId({
    required String? current,
    required String? preferred,
    required Iterable<String> registered,
  }) =>
      resolveActiveSessionId(
        current: current,
        preferred: preferred,
        registered: registered,
      );

  void register(BrowserSession session) {
    _sessions[session.id] = session;
    _activeId = resolveActiveId(
      current: _activeId,
      preferred: null,
      registered: _sessions.keys,
    );
  }

  /// 把活动指针挪到 `id`；返回是否真的变了。
  ///
  /// 会话还没就绪（view 尚未 `initState`）时返回 false——调用方不必重试，
  /// `onSessionReady` 会在它登记进来之后补一次。
  bool activate(String id) {
    if (_activeId == id) return false;
    if (!_sessions.containsKey(id)) return false;
    _activeId = resolveActiveId(
      current: _activeId,
      preferred: id,
      registered: _sessions.keys,
    );
    return _activeId == id;
  }

  void unregister(String id) {
    final session = _sessions.remove(id);
    session?.dispose();
    if (_activeId == id) {
      // 活动标签被关掉：`WindowsState` 随后会挑下一个并 `activate`。
      // 这里只做兜底，避免“一个 session 都没有”时 `active` 永远指着一个已释放的对象。
      _activeId = resolveActiveId(
        current: _activeId,
        preferred: null,
        registered: _sessions.keys,
      );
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
