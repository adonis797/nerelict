import 'dart:async';

import 'package:flutter/foundation.dart';

import '../models/browser_window.dart';
import '../models/closed_tab.dart';
import '../services/closed_tabs.dart';
import '../services/tab_archive.dart';
import '../services/tab_freeze.dart';
import '../services/tab_groups.dart';
import '../services/tab_store.dart';
import 'window_registry.dart';

/// 多窗口的 provider 状态：只负责「状态变了通知 UI」，转换逻辑全在 [WindowRegistry]。
///
/// 窗口元数据刻意做得比 WebView 轻：退出多窗口页时 `WebViewController` 会被释放，
/// 但窗口快照保留下来，下次进入页面按 `BrowserWindow.url` 恢复加载，
/// 既不会留下后台常驻的 WebView，也不会出现「窗口还在、页面是空的」僵尸状态。
class WindowsState extends ChangeNotifier {
  WindowsState({TabStore? store, ClosedTabStore? closedStore})
      : _store = store ?? TabStore(),
        _closed = closedStore ?? ClosedTabStore();

  final WindowRegistry _registry = WindowRegistry();
  final TabStore _store;

  /// 最近关闭（0.7.9）：与标签落盘分开的两份数据，各自一个 prefs 键。
  final ClosedTabStore _closed;
  bool _disposed = false;

  /// 最近关闭的标签快照，最新的在前。
  List<ClosedTab> get closedTabs => _closed.items;

  /// 启动时把最近关闭读进来。失败当空表，不影响启动。
  Future<void> loadClosedTabs() async {
    await _closed.load();
    if (!_disposed) notifyListeners();
  }

  /// 把一个标签推进「最近关闭」。空白首页（没有地址）不入栈。
  Future<void> rememberClosed(BrowserWindow w) async {
    if (w.isHome || w.url == null || w.url!.isEmpty) return;
    await _closed.push(ClosedTab(
      url: w.url!,
      title: w.title ?? '',
      closedAt: DateTime.now().millisecondsSinceEpoch,
      iconUrl: w.iconUrl,
      frozen: w.isFrozen,
    ));
    if (!_disposed) notifyListeners();
  }

  /// 取走一条最近关闭（恢复后从栈里移除）。没有则返回 null。
  Future<ClosedTab?> takeClosed(String url) async {
    final taken = await _closed.take(url);
    if (taken != null && !_disposed) notifyListeners();
    return taken;
  }

  /// 清空最近关闭。
  Future<void> clearClosedTabs() async {
    await _closed.clear();
    if (!_disposed) notifyListeners();
  }

  /// 上一次的活动标签：用来判断「切走了」。
  ///
  /// 放在状态层而不是页面层：标签页可以反复进出，页面 State 会被重建，
  /// 挂在页面上的 `_lastActiveId` 每次都重置成当前值，切走事件就被吞掉了。
  String? _previousActiveId;
  String? get previousActiveId => _previousActiveId;

  /// 冷启动恢复的状态：UI 用它在必要时给一句提示。
  TabRestoreStatus _restoreStatus = TabRestoreStatus.empty;
  TabRestoreStatus get restoreStatus => _restoreStatus;

  /// 恢复是否已经跑完（成功 / 没有记录 / 失败都算跑完）。
  ///
  /// UI 必须等这个为 true 再决定「要不要新建一个首页标签」，
  /// 否则会在读盘完成前看到空列表，抢先生成一个，变成「恢复 + 新建」多一个。
  bool _restoreDone = false;
  bool get restoreDone => _restoreDone;

  /// 等恢复完成（已经在跑就直接等它）。
  Future<void>? _restoreFuture;
  Future<void> ensureRestored() => _restoreFuture ??= restore();

  /// 落盘的合并窗口：标题 / 图标 / 滚动位置会连续变，逐个写没必要。
  static const Duration _persistGap = Duration(milliseconds: 600);
  Timer? _persistTimer;

  /// 从盘上恢复标签（0.7.2）。
  ///
  /// 恢复出来一律先按「前 5 个活、其余冻结」排一遍——冷启动不能一次建 20 个 WebView，
  /// 也不预加载：活标签只是「有资格持有 WebView」，真正建是在用户点进去时。
  Future<void> restore() async {
    try {
      final result = await _store.load();
      _restoreStatus = result.status;
      if (result.tabs.isNotEmpty) {
        final tabs =
            // 0.8.8：预算下沉到这里。以前按 maxLive（5）标活、再由页面裁到 3，
            // 中间建一次树就会多建两个 WebView 并开始加载——行为依赖调度顺序。
            TabCodec.applyLiveBudget(
              result.tabs,
              activeId: result.activeId,
              budget: kColdStartLive,
            );
        _registry.adopt(
          tabs,
          activeId: result.activeId,
          groups: result.groups,
        );
      }
    } catch (_) {
      _restoreStatus = TabRestoreStatus.failed;
    } finally {
      _restoreDone = true;
      if (!_disposed) notifyListeners();
    }
  }

  /// 安排一次落盘（合并 [_persistGap] 内的多次变化）。
  void _schedulePersist() {
    if (_persistTimer != null) return;
    _persistTimer = Timer(_persistGap, () {
      _persistTimer = null;
      unawaited(persistNow());
    });
  }

  /// 立刻落盘。切后台时调用，避免用户划掉进程丢掉最后一次改动。
  Future<void> persistNow() async {
    _persistTimer?.cancel();
    _persistTimer = null;
    await _store.save(
      _registry.windows,
      activeId: _registry.activeId,
      groups: _registry.groups,
    );
  }

  /// 清掉盘上的记录（关光标签 / 用户主动清空）。
  Future<void> clearPersisted() async {
    _persistTimer?.cancel();
    _persistTimer = null;
    await _store.clear();
  }

  /// 主网格里的标签（不含归档）。`[N]` 与网格都读它。
  List<BrowserWindow> get windows => _registry.activeWindows;

  /// 全部标签（含归档）。
  List<BrowserWindow> get allWindows => _registry.windows;

  /// 归档区，最近的在前。
  List<BrowserWindow> get archivedWindows => _registry.archivedWindows;

  int get archivedCount => _registry.archivedCount;
  int get totalCount => _registry.totalCount;

  /// 用户建的组。
  List<TabGroup> get groups => _registry.groups;
  Set<String> get releasedIds => _registry.releasedIds;
  int get count => _registry.count;
  bool get isFull => _registry.isFull;
  String? get activeId => _registry.activeId;
  BrowserWindow? get active => _registry.active;
  int get activeIndex => _registry.activeIndex;

  BrowserWindow? byId(String? id) => _registry.byId(id);

  void _changed({bool persist = true}) {
    if (!_disposed) notifyListeners();
    if (persist) _schedulePersist();
  }

  WindowOp open(String url, {String? title, String? openerId}) {
    final op = _registry.open(url, title: title, openerId: openerId);
    _changed();
    return op;
  }

  WindowOp openBlank() {
    final op = _registry.openBlank();
    _changed();
    return op;
  }

  bool activate(String id) {
    final before = _registry.activeId;
    final changed = _registry.activate(id);
    if (changed) {
      _previousActiveId = before;
      _changed();
    }
    return changed;
  }

  bool close(String id) {
    final changed = _registry.close(id);
    if (changed) _changed();
    return changed;
  }

  /// 关闭全部窗口。返回被关闭的 id，供 UI 层兜底释放残留的 controller。
  List<String> closeAll() {
    final ids = _registry.closeAll();
    if (ids.isNotEmpty) _changed();
    return ids;
  }

  bool markStarted(String id, String url) {
    final changed = _registry.markStarted(id, url);
    if (changed) _changed();
    return changed;
  }

  bool setTitle(String id, String? title) {
    final changed = _registry.setTitle(id, title);
    if (changed) _changed();
    return changed;
  }

  bool setUrl(String id, String url) {
    final changed = _registry.setUrl(id, url);
    if (changed) _changed();
    return changed;
  }

  /// 记下页面声明的站点图标（标签卡片用）。
  bool setIconUrl(String id, String? iconUrl) {
    final changed = _registry.setIconUrl(id, iconUrl);
    if (changed) _changed();
    return changed;
  }

  /// 标记冻结 / 唤醒（0.7.1）。标签本身还在，只是 WebView 被卸载 / 重建了。
  ///
  /// 冻结态**不落盘**（那是运行时预算），所以这两条只通知 UI，不排写盘。
  bool markFrozen(String id) {
    final changed = _registry.markFrozen(id);
    if (changed) _changedNoPersist();
    return changed;
  }

  bool markLive(String id) {
    final changed = _registry.markLive(id);
    if (changed) _changedNoPersist();
    return changed;
  }

  /// 记下滚动位置，唤醒后滚回去。
  bool setScrollY(String id, double y) {
    final changed = _registry.setScrollY(id, y);
    if (changed) _changed();
    return changed;
  }

  /// 当前持有 WebView 的标签数。
  int get liveCount => _registry.liveCount;

  /// 活的标签 id，按最久未用在前（冻结策略的输入）。
  List<String> get liveIdsLeastRecentlyUsed =>
      _registry.liveIdsLeastRecentlyUsed;

  /// 记一次「这个标签刚被用过」。0.7.1 的 LRU 冻结按它挑最久未用的标签。
  /// 打开与激活已经自动记过，UI 层一般不需要手动调。
  bool markUsed(String id) => _registry.markUsed(id);

  /// 按「最久未用」排好的标签 id（最久未用的在前）。
  List<String> get leastRecentlyUsed => _registry.leastRecentlyUsed;

  /// 进度是纯运行时状态，不落盘（0.7.2）。
  // ---- 分组与归档（0.7.3）----

  TabGroup addGroup(String name, {int? color}) {
    final group = _registry.addGroup(name, color: color);
    _changed();
    return group;
  }

  bool renameGroup(String groupId, String name) {
    final changed = _registry.renameGroup(groupId, name);
    if (changed) _changed();
    return changed;
  }

  bool recolorGroup(String groupId, int color) {
    final changed = _registry.recolorGroup(groupId, color);
    if (changed) _changed();
    return changed;
  }

  /// 删组但留下标签（标签回到未分组）。
  bool deleteGroup(String groupId) {
    final changed = _registry.removeGroup(groupId);
    if (changed) _changed();
    return changed;
  }

  bool moveToGroup(String tabId, String? groupId) {
    final changed = _registry.moveToGroup(tabId, groupId);
    if (changed) _changed();
    return changed;
  }

  List<String> closeGroup(String groupId) {
    final ids = _registry.closeGroup(groupId);
    if (ids.isNotEmpty) _changed();
    return ids;
  }

  /// 关闭除 [keepId] 之外的活动标签（0.7.10），返回被关掉的 id。
  List<String> closeOthers(String keepId) {
    final ids = _registry.closeOthers(keepId);
    if (ids.isNotEmpty) _changed();
    return ids;
  }

  bool archiveTab(String id) {
    final changed = _registry.archive(id);
    if (changed) _changed();
    return changed;
  }

  bool unarchiveTab(String id) {
    final changed = _registry.unarchive(id);
    if (changed) _changed();
    return changed;
  }

  /// 按闲置规则批量归档，返回被归档的 id。
  List<String> archiveIdleTabs({
    Duration idleFor = kArchiveIdleFor,
    bool autoEnabled = true,
  }) {
    final ids = _registry.archiveIdle(
      now: DateTime.now(),
      idleFor: idleFor,
      autoEnabled: autoEnabled,
    );
    if (ids.isNotEmpty) _changed();
    return ids;
  }

  bool setProgress(String id, double progress) {
    final changed = _registry.setProgress(id, progress);
    if (changed) _changedNoPersist();
    return changed;
  }

  bool markFinished(String id, String? title) {
    final changed = _registry.markFinished(id, title);
    if (changed) _changed();
    return changed;
  }

  /// 错误态不落盘：下次打开重新加载时会再遇到（或已经好了）。
  bool setError(String id, String message) {
    final changed = _registry.setError(id, message);
    if (changed) _changedNoPersist();
    return changed;
  }

  bool clearError(String id) {
    final changed = _registry.clearError(id);
    if (changed) _changedNoPersist();
    return changed;
  }

  /// 回到首页：地址、标题、前进后退都清空，窗口保留。
  bool goHome(String id) {
    final changed = _registry.goHome(id);
    if (changed) _changed();
    return changed;
  }

  bool setNavigation(
    String id, {
    required bool canGoBack,
    required bool canGoForward,
  }) {
    final changed = _registry.setNavigation(
      id,
      canGoBack: canGoBack,
      canGoForward: canGoForward,
    );
    if (changed) _changed();
    return changed;
  }

  /// 哪些变化不需要落盘：纯运行时状态（进度、加载态、冻结、使用顺序）不写。
  /// 标题 / 图标 / 地址 / 滚动位置 / 增删才写。
  void _changedNoPersist() {
    if (!_disposed) notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    _persistTimer?.cancel();
    // 应用退出 / Provider 销毁：静默清空，销毁阶段不再通知监听者
    _registry.closeAll();
    super.dispose();
  }
}
