/// 多窗口注册表：所有窗口状态转换的纯逻辑层。
///
/// 这里不持有 `WebViewController`，也不认识 Flutter；`WindowsState` 只是把它
/// 包成 `ChangeNotifier` 通知 UI。这样窗口的去重、上限、隔离与关闭顺序都能被
/// `tool/verify_windows.dart` 用 `dart run` 直接验证。
///
/// 三条硬约束：
/// 1. 每个窗口是不可变快照，更新时整体替换，绝不会「顺手改到」别的窗口；
/// 2. 同一地址不重复开窗，命中已有窗口时只激活并回报 `reused`；
/// 3. 关闭是幂等的，已关闭的 id 会被记进 `releasedIds`，后续写操作全部静默忽略，
///    避免 WebView 回调晚到时把状态写回已销毁的窗口。
library;

import '../models/browser_window.dart';
import '../services/tab_archive.dart';
import '../services/tab_freeze.dart';
import '../services/tab_groups.dart';

/// 一次窗口操作的结果。`ok` 为假时 [message] 是给用户看的中文提示。
class WindowOp {
  const WindowOp(this.ok, {this.id, this.message, this.reused = false});

  final bool ok;
  final String? id;
  final String? message;

  /// 是否命中了「同地址已有窗口」而没有新建。
  final bool reused;
}

class WindowRegistry {
  /// 标签总数上限（0.7.1）。超过就拒绝新建，不静默失败。
  ///
  /// 与「活的 WebView 数」是两件事：真正占内存的是 [maxLive]，
  /// 多出来的标签只占一份快照。
  static const int maxWindows = maxTabs;

  /// 同时持有 WebView 的上限。每个都是真实实例，无节制常驻会推高内存，
  /// 低端机还会被系统回收后台实例。
  static const int maxLiveTabs = maxLive;

  final List<BrowserWindow> _windows = <BrowserWindow>[];
  final Set<String> _released = <String>{};
  String? _activeId;
  int _seq = 0;

  /// 每个标签最近一次被用到的序号（0.7.0 预留，0.7.1 的 LRU 冻结按它挑）。
  /// 打开与激活都会自动记一次，所以这个表不需要 UI 层手动维护。
  final Map<String, int> _lastUsed = <String, int>{};
  int _useSeq = 0;

  /// 用户建的标签组（0.7.3）。组只影响「标签页里怎么摆」，不碰 WebView。
  final List<TabGroup> _groups = <TabGroup>[];
  List<TabGroup> get groups => List.unmodifiable(_groups);

  /// 归档顺序：最近的在前。归档的标签**不占 [maxWindows]** 名额。
  final List<String> _archiveOrder = <String>[];

  List<BrowserWindow> get windows => List.unmodifiable(_windows);
  Set<String> get releasedIds => Set.unmodifiable(_released);

  /// 主网格里的标签（不含归档）。标签数上限只约束它们。
  List<BrowserWindow> get activeWindows =>
      _windows.where((w) => !w.isArchived).toList(growable: false);

  /// 归档区的标签，最近的在前。
  List<BrowserWindow> get archivedWindows {
    final list = _windows.where((w) => w.isArchived).toList();
    list.sort((a, b) => (b.archivedAt ?? 0).compareTo(a.archivedAt ?? 0));
    return list;
  }

  /// 标签总数（含归档）。
  int get totalCount => _windows.length;

  /// 活动标签数：`[N]` 显示的就是它。
  int get count => activeWindows.length;

  int get archivedCount => _windows.where((w) => w.isArchived).length;

  /// 活动标签是否已到上限。归档的不算名额——那正是归档的用处。
  bool get isFull => count >= maxWindows;

  /// 当前持有 WebView 的标签数。
  int get liveCount => _windows.where((w) => !w.isFrozen).length;

  /// 活的标签 id，按最久未用在前；冻结策略直接吃这个顺序。
  List<String> get liveIdsLeastRecentlyUsed =>
      leastRecentlyUsed.where((id) => byId(id)?.isFrozen == false).toList();

  bool get isLiveFull => liveCount >= maxLiveTabs;
  String? get activeId => _activeId;

  BrowserWindow? get active => byId(_activeId);

  int get activeIndex {
    if (_activeId == null) return -1;
    return _windows.indexWhere((w) => w.id == _activeId);
  }

  BrowserWindow? byId(String? id) {
    if (id == null) return null;
    for (final w in _windows) {
      if (w.id == id) return w;
    }
    return null;
  }

  /// 记一次「这个标签刚被用过」。返回 false 表示标签不存在。
  ///
  /// 同时把时刻写进快照（0.7.3 的闲置归档要跨进程判，序号关掉应用就没了）。
  bool markUsed(String id) {
    if (byId(id) == null) return false;
    _lastUsed[id] = ++_useSeq;
    update(
      id,
      (w) => w.copyWith(
        lastUsedAt: DateTime.now().millisecondsSinceEpoch,
      ),
    );
    return true;
  }

  /// 某个标签最近一次被用到的序号；没记录过为 0。
  int useOrderOf(String id) => _lastUsed[id] ?? 0;

  /// 按「最久未用」排好的标签 id（最久未用的在前）。0.7.1 的冻结策略直接用它。
  List<String> get leastRecentlyUsed {
    final ids = _windows.map((w) => w.id).toList();
    ids.sort((a, b) => useOrderOf(a).compareTo(useOrderOf(b)));
    return ids;
  }

  /// 打开一个指定地址的窗口。同地址已经有窗口时只激活它，不产生第二个实例。
  WindowOp open(String url, {String? title, String? openerId}) {
    final key = windowUrlKey(url);
    for (final w in _windows) {
      final existing = w.url;
      if (existing != null && windowUrlKey(existing) == key) {
        _activeId = w.id;
        // 0.9.1：复用一个早就开着的标签时也补上来源——否则它按返回同样掉首页。
        // 只在它本来没有来源时补，别把老关系覆盖掉。
        if (w.openerId == null && openerId != null) {
          update(w.id, (cur) => cur.copyWith(openerId: openerId));
        }
        return WindowOp(true, id: w.id, message: '已切换到已有窗口', reused: true);
      }
    }
    if (isFull) {
      return const WindowOp(
        false,
        message: '最多同时打开 $maxWindows 个标签，请先关闭一个',
      );
    }
    final id = 'w${++_seq}';
    _windows.add(BrowserWindow(
      id: id,
      createdAt: DateTime.now(),
      url: url,
      title: title,
      phase: WindowPhase.loading,
      loading: true,
      // 0.9.1：记住是谁打开的——返回时回得去，而不是掉到首页
      openerId: openerId,
    ));
    _activeId = id;
    markUsed(id);
    return WindowOp(true, id: id, message: '已打开新标签');
  }

  /// 打开一个空白窗口，由用户随后在地址栏输入网址。空白窗口不参与去重。
  WindowOp openBlank() {
    if (isFull) {
      return const WindowOp(
        false,
        message: '最多同时打开 $maxWindows 个标签，请先关闭一个',
      );
    }
    final id = 'w${++_seq}';
    _windows.add(BrowserWindow(id: id, createdAt: DateTime.now()));
    _activeId = id;
    markUsed(id);
    return WindowOp(true, id: id, message: '已打开空白窗口');
  }

  /// 关闭除 [keepId] 之外的**活动**标签（0.7.10），返回被关掉的 id。
  ///
  /// 归档区不动：归档是「留着」，不该被批量清掉。
  /// [keepId] 不存在或不是活动标签时什么都不做，返回空列表——调用方据此
  /// 判断「要不要二次确认」，避免给用户一个「什么都没发生」的确认框。
  List<String> closeOthers(String keepId) {
    final keep = byId(keepId);
    if (keep == null || keep.isArchived) return const <String>[];
    final victims = _windows
        .where((w) => w.id != keepId && !w.isArchived)
        .map((w) => w.id)
        .toList(growable: false);
    for (final id in victims) {
      close(id);
    }
    // 关完自动激活保留下来的那个
    _activeId = keepId;
    _ensureOne();
    return victims;
  }

  /// 直接把一批「恢复出来的」标签装进注册表（0.7.2 冷启动用）。
  ///
  /// [tabs] 的 id / createdAt / tabState 都按原样收下，只把内部序号接上，
  /// 避免之后 `open()` 生成的新 id 与恢复出来的撞车。
  /// 只在启动阶段调用一次；已有标签时先清空。
  void adopt(
    List<BrowserWindow> tabs, {
    String? activeId,
    List<TabGroup>? groups,
  }) {
    if (groups != null && groups.isNotEmpty) {
      _groups
        ..clear()
        ..addAll(groups);
    }
    _windows
      ..clear()
      ..addAll(tabs);
    _lastUsed.clear();
    _useSeq = 0;
    // 从恢复顺序里挑一个够大的起点，保证新标签不会复用已有 id
    var maxSeq = 0;
    for (final t in tabs) {
      final m = RegExp(r'w(\d+)$').firstMatch(t.id);
      final n = m == null ? 0 : (int.tryParse(m.group(1)!) ?? 0);
      if (n > maxSeq) maxSeq = n;
      // 恢复出来的标签也算「刚用过一次」，按数组顺序排先后
      _lastUsed[t.id] = ++_useSeq;
    }
    _seq = maxSeq;
    _activeId = activeId != null && byId(activeId) != null
        ? activeId
        : (tabs.where((t) => !t.isArchived).isEmpty
            ? null
            : tabs.firstWhere((t) => !t.isArchived).id);
    // 0.8.0：冷启动一个标签都没恢复出来时也要有一个首页标签可画
    _ensureOne();
  }

  bool activate(String id) {
    if (byId(id) == null || _activeId == id) return false;
    _activeId = id;
    markUsed(id);
    return true;
  }

  /// 关闭窗口并重新挑选活动窗口：优先继承被关闭位置的下一个，否则退回前一个。
  /// 重复关闭同一个 id 只会返回 false，不会再动列表或活动窗口。
  bool close(String id) {
    final index = _windows.indexWhere((w) => w.id == id);
    if (index < 0) return false;
    final wasActive = _activeId == id;
    _windows.removeAt(index);
    _released.add(id);
    _lastUsed.remove(id);
    _archiveOrder.remove(id);
    if (wasActive) {
      // 关掉的若是最后一个，下标会越界：`_ensureOne` 会在下面补一个首页标签
      _activeId = _windows.isEmpty
          ? null
          : _windows[index < _windows.length ? index : _windows.length - 1].id;
    } else if (_activeId != null && byId(_activeId) == null) {
      _activeId = _windows.isEmpty ? null : _windows.last.id;
    }
    // 0.8.0：关到 0 个活动标签时补一个首页标签
    _ensureOne();
    return true;
  }

  /// 关闭全部窗口，返回被关闭的 id，供 UI 层逐个释放 WebView 资源。
  List<String> closeAll() {
    final ids = _windows.map((w) => w.id).toList();
    _released.addAll(ids);
    _lastUsed.clear();
    _archiveOrder.clear();
    _groups.clear();
    _windows.clear();
    _activeId = null;
    // 0.8.0：「标签数恒 ≥1」——主界面就是标签，全关掉等于没有页面可画。
    // 留一个空白首页标签，调用方不需要处理空态。
    _ensureOne();
    return ids;
  }

  /// 保证至少有一个活动标签（0.8.0 的不变量）。
  ///
  /// 没有就补一个空白首页标签并激活它。调用方在「可能把活动标签清空」的
  /// 动作之后统一调一次：`close` / `closeAll` / `closeGroup` / `closeOthers`。
  void _ensureOne() {
    if (activeWindows.isNotEmpty) {
      // 活动标签不在了（比如刚被关掉）就挑一个最近的接上
      if (_activeId == null || byId(_activeId)?.isArchived == true) {
        _activeId = activeWindows.first.id;
      }
      return;
    }
    // 归档区里还有标签：把它们里的第一个取回来当活动标签。
    // 全是归档也不该让「一个活动标签都没有」——那会导致界面无从画起。
    if (archivedWindows.isNotEmpty) {
      final back = archivedWindows.first;
      final i = _windows.indexWhere((w) => w.id == back.id);
      _windows[i] = _windows[i].copyWith(archivedAt: null);
      _archiveOrder.remove(back.id);
      _activeId = back.id;
      return;
    }
    final id = 'w${++_seq}';
    _windows.add(BrowserWindow(id: id, createdAt: DateTime.now()));
    _activeId = id;
    markUsed(id);
  }

  /// 公开入口：让状态层在一次批量操作后统一保证不变量。
  void ensureOne() => _ensureOne();

  /// 通用状态更新。窗口不存在时返回 false，不抛异常。
  bool update(String id, BrowserWindow Function(BrowserWindow current) transform) {
    final index = _windows.indexWhere((w) => w.id == id);
    if (index < 0) return false;
    _windows[index] = transform(_windows[index]);
    return true;
  }

  /// 页面开始加载：清掉上一条错误、把标题先回落成域名，进度归零。
  bool markStarted(String id, String url) {
    final host = Uri.tryParse(url)?.host;
    return update(
      id,
      (w) => w.copyWith(
        url: url,
        title: (host != null && host.isNotEmpty) ? host : w.title,
        phase: WindowPhase.loading,
        progress: 0,
        loading: true,
        error: null,
      ),
    );
  }

  bool setTitle(String id, String? title) {
    final t = title?.trim();
    if (t == null || t.isEmpty) return false;
    return update(id, (w) => w.copyWith(title: t));
  }

  bool setUrl(String id, String url) {
    return update(id, (w) => w.copyWith(url: url));
  }

  /// 记下页面声明的站点图标（标签卡片用）。
  bool setIconUrl(String id, String? iconUrl) {
    return update(id, (w) => w.copyWith(iconUrl: iconUrl));
  }

  /// 标记冻结（WebView 已被卸载）。标签本身还在，地址与标题都保留。
  bool markFrozen(String id) {
    return update(id, (w) => w.copyWith(tabState: TabState.frozen));
  }

  /// 标记唤醒（WebView 已重建）。
  bool markLive(String id) {
    return update(id, (w) => w.copyWith(tabState: TabState.live));
  }

  /// 记下滚动位置，冻结 / 唤醒时用来滚回去。
  ///
  /// 负数与 NaN 直接忽略：那不是「滚到顶部」，是取错了值——
  /// 记成 0 会把用户原来的位置抹掉。
  bool setScrollY(String id, double y) {
    if (y.isNaN || y.isInfinite || y < 0) return false;
    if (byId(id)?.scrollY == y) return false;
    return update(id, (w) => w.copyWith(scrollY: y));
  }

  // ---- 标签组（0.7.3）----

  /// 建一个组。同名允许（靠 id 识别），id 自动避开已用的。
  TabGroup addGroup(String name, {int? color}) {
    final group = TabGroup(
      id: nextGroupId(_groups.map((g) => g.id).toSet()),
      name: name.trim().isEmpty ? '未命名分组' : name.trim(),
      color: color ?? kTabGroupColors[_groups.length % kTabGroupColors.length],
    );
    _groups.add(group);
    return group;
  }

  bool renameGroup(String groupId, String name) {
    final index = _groups.indexWhere((g) => g.id == groupId);
    if (index < 0) return false;
    final trimmed = name.trim();
    if (trimmed.isEmpty) return false;
    _groups[index] = _groups[index].copyWith(name: trimmed);
    return true;
  }

  bool recolorGroup(String groupId, int color) {
    final index = _groups.indexWhere((g) => g.id == groupId);
    if (index < 0) return false;
    _groups[index] = _groups[index].copyWith(color: color);
    return true;
  }

  /// 删组：组里的标签回到未分组，标签本身不删。
  bool removeGroup(String groupId) {
    final index = _groups.indexWhere((g) => g.id == groupId);
    if (index < 0) return false;
    _groups.removeAt(index);
    for (var i = 0; i < _windows.length; i++) {
      if (_windows[i].groupId == groupId) {
        _windows[i] = _windows[i].copyWith(groupId: null);
      }
    }
    return true;
  }

  /// 把标签移进组；[groupId] 为空表示移出分组。
  bool moveToGroup(String tabId, String? groupId) {
    final gid = (groupId == null || groupId.trim().isEmpty)
        ? null
        : groupId.trim();
    if (gid != null && !_groups.any((g) => g.id == gid)) return false;
    return update(tabId, (w) => w.copyWith(groupId: gid));
  }

  /// 整组关闭：返回被关闭的标签 id。
  List<String> closeGroup(String groupId) {
    final ids = _windows
        .where((w) => w.groupId == groupId)
        .map((w) => w.id)
        .toList(growable: false);
    for (final id in ids) {
      close(id);
    }
    // 组一定要删掉：哪怕这组原本是空的，用户点「关闭分组」就是在删它
    _groups.removeWhere((g) => g.id == groupId);
    _ensureOne();
    return ids;
  }

  /// 只删组、留下标签（标签回到未分组）。界面上「删除分组」走这条，
  /// 「关闭分组」走 [closeGroup]——两者不能混，否则删个组会连页面一起关掉。
  bool deleteGroupKeepTabs(String groupId) => removeGroup(groupId);

  // ---- 归档（0.7.3）----

  /// 把标签收进归档区。归档的标签同时被冻结（不占活的预算）。
  bool archive(String id, {int? at}) {
    final w = byId(id);
    if (w == null || w.isArchived) return false;
    final changed = update(
      id,
      (cur) => cur.copyWith(
        archivedAt: at ?? DateTime.now().millisecondsSinceEpoch,
        tabState: TabState.frozen,
      ),
    );
    if (changed) {
      _archiveOrder.remove(id);
      _archiveOrder.insert(0, id);
    }
    return changed;
  }

  /// 从归档区取回（只是取消归档，真正加载由唤醒流程做）。
  bool unarchive(String id) {
    final w = byId(id);
    if (w == null || !w.isArchived) return false;
    _archiveOrder.remove(id);
    return update(id, (cur) => cur.copyWith(archivedAt: null));
  }

  /// 按闲置规则自动归档，返回被归档的 id。
  List<String> archiveIdle({
    required DateTime now,
    Duration idleFor = kArchiveIdleFor,
    bool autoEnabled = true,
    int limit = kArchiveMax,
  }) {
    final candidates = <ArchiveCandidate>[
      for (final w in _windows)
        ArchiveCandidate(
          id: w.id,
          lastUsedAt: w.lastUsedAt,
          isActive: w.id == _activeId,
          archived: w.isArchived,
          isHome: w.isHome,
          hasGroup: w.hasGroup,
        ),
    ];
    final ids = pickArchivable(
      candidates,
      now: now,
      idleFor: idleFor,
      autoEnabled: autoEnabled,
    );
    for (final id in ids) {
      archive(id, at: now.millisecondsSinceEpoch);
    }
    // 超上限时丢掉最久没用的那些（直接关掉，不是只从归档列表里藏起来）
    final trimmed = trimArchive(
      _archiveOrder,
      lastUsedAt: <String, int>{
        for (final w in _windows) w.id: w.lastUsedAt,
      },
      limit: limit,
    );
    for (final id in trimmed) {
      close(id);
    }
    return ids;
  }

  bool setProgress(String id, double progress) {
    final value = progress.clamp(0.0, 1.0).toDouble();
    return update(id, (w) => w.copyWith(progress: value));
  }

  bool markFinished(String id, String? title) {
    final t = title?.trim();
    return update(id, (w) {
      // 只在拿到有效标题时覆盖；`getTitle()` 偶尔返回空，此时保留域名占位标题
      final base = w.copyWith(
        phase: WindowPhase.ready,
        progress: 1,
        loading: false,
        error: null,
      );
      return (t != null && t.isNotEmpty) ? base.copyWith(title: t) : base;
    });
  }

  bool setError(String id, String message) {
    return update(
      id,
      (w) => w.copyWith(
        phase: WindowPhase.error,
        loading: false,
        error: message,
      ),
    );
  }

  bool clearError(String id) {
    return update(
      id,
      (w) => w.copyWith(phase: WindowPhase.blank, error: null),
    );
  }

  /// 回到首页：清掉地址、标题与导航状态，滚动位置归零，
  /// 但保留窗口本身与它的冻结状态。
  bool goHome(String id) {
    return update(
      id,
      (w) => BrowserWindow(
        id: w.id,
        createdAt: w.createdAt,
        tabState: w.tabState,
      ),
    );
  }

  bool setNavigation(
    String id, {
    required bool canGoBack,
    required bool canGoForward,
  }) {
    return update(
      id,
      (w) => w.copyWith(canGoBack: canGoBack, canGoForward: canGoForward),
    );
  }
}
