/// 浏览器标签页（0.7.0 起「多窗口」就是「多标签页」）：一次会话里可以开多个独立 WebView。
///
/// 设计取舍（与单窗口主界面刻意分开）：
/// - 每个窗口一个 `WebViewController` + 一份 `BrowserWindow` 快照，用 `IndexedStack`
///   保活，切换窗口只换 index，不重建别人的 State；
/// - 标签与主界面**能力对等**（0.6.0）：每个标签一个 `BrowserSession`，
///   自带嗅探列表、点击捕获、浮层播放与下载；状态按窗口隔离，切窗口不丢、不清别人。
///   `target=_blank` 与附件直链也在这里接管（开新标签 / 进下载队列）；
/// - 窗口元数据留在 `WindowsState`，`WebViewController` 由 `BrowserWindowView` 持有，
///   关闭窗口或退出页面时统一走 `_releaseController()`：先换掉导航回调，
///   再卸载到 `about:blank`，让页面里的媒体、定时器和请求停下来。
///
/// 交互按主流手机浏览器的习惯摆：顶部一条地址栏、底部一条工具条
/// （后退 / 前进 / 首页 / 标签 / 关闭），标签总览是整页网格（0.7.0），
/// 不再常驻一条标签条——常驻标签条在窄屏上会挤掉地址栏，切窗口也不直观。
/// 新建标签直接落在首页（与主界面同一张完整首页），而不是先弹一个要网址的对话框。
///
/// 0.6.1 收口三件事：
/// - 切走窗口时暂停被离开窗口里的网页媒体（`_onActiveWindowChanged` → `kPauseWebVideosJs`），
///   不自动续播；进入标签页之前主界面同样先停声；
/// - 系统返回 / 左上角箭头在 ≥2 个窗口时二次确认，单个窗口直接退出（`PopScope`）；
/// - ⋮ 菜单多了「下载任务」，有任务在跑时底部「窗口」按钮带一个小圆点。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter/rendering.dart';
import 'package:provider/provider.dart';
import 'package:webview_flutter/webview_flutter.dart';
import 'package:webview_flutter_android/webview_flutter_android.dart';

import '../models/browser_window.dart';
import '../models/closed_tab.dart';
import '../models/sniffed_media.dart';
import '../services/ad_filter.dart';
import '../services/app_log.dart';
import '../services/browser_session.dart';
import '../services/click_sniff.dart';
import '../services/player_probe_js.dart';
import '../services/session_policy.dart';
import '../services/home_actions.dart';
import '../services/long_press.dart';
import '../models/player_request.dart' show PlayerMode;
import '../services/sniff_store.dart';
import '../services/tab_freeze.dart';
import '../state/app_state.dart';
import '../state/history_state.dart';
import '../state/settings_state.dart';
import '../state/web_favorites_state.dart';
import '../state/windows_state.dart';
import 'app_theme.dart';
import 'browser_home_view.dart';
import 'download_tasks_page.dart';
import 'files_tab.dart';
import 'neon_progress_bar.dart';
import 'site_icon.dart';
import 'tab_grid.dart';
import 'web_favorites_page.dart';
import 'settings_tab.dart';

/// 标签页的入口（0.7.0 起就是「多标签页」）。
///
/// [initialUrl] 由主界面传入当前地址，进入后作为第一个标签打开；为空则直接开一个
/// 落在首页的空白标签。**标签状态由应用级 `WindowsState` 持有**（`main.dart`），
/// 这里不再自建 Provider——退出标签页不销毁标签，主界面随时能读到标签数与列表。
class BrowserWindowsPage extends StatelessWidget {
  const BrowserWindowsPage({super.key, this.initialUrl});

  final String? initialUrl;

  @override
  Widget build(BuildContext context) =>
      _BrowserWindowsView(initialUrl: initialUrl);
}

class _BrowserWindowsView extends StatefulWidget {
  const _BrowserWindowsView({required this.initialUrl});

  final String? initialUrl;

  @override
  State<_BrowserWindowsView> createState() => _BrowserWindowsViewState();
}

class _BrowserWindowsViewState extends State<_BrowserWindowsView> {
  late final WindowsState _windows;

  /// 标签 id → controller。控制条的前进 / 后退 / 刷新按活动标签从这里取。
  final Map<String, WebViewController> _controllers =
      <String, WebViewController>{};

  /// 每个标签的能力包（嗅探列表 + 四个通道）。标签 view 建好之后登记进来，
  /// 顶部「⚡」角标与抽屉都从这里读。
  final Map<String, BrowserSession> _sessions =
      <String, BrowserSession>{};

  /// 已释放的 controller，按对象身份去重：同一个窗口可能被 view 与页面兜底路径
  /// 同时要求释放，重复卸载 `about:blank` 是无意义甚至会抛异常的。
  final Set<WebViewController> _released = <WebViewController>{};

  final TextEditingController _urlCtrl = TextEditingController();
  final FocusNode _urlFocus = FocusNode();
  String? _syncedUrl;
  bool _disposed = false;
  bool _initialOpened = false;

  /// 上一次看到的活动标签 id：活动标签一变，就给离开的那个标签注入暂停脚本（0.6.1）。
  String? _lastActiveId;

  /// 标签 id → 切走时截下的缩略图（0.7.0）。标签关掉时一并释放。
  final Map<String, ui.Image> _thumbnails = <String, ui.Image>{};

  /// 是否正在看「标签页总览」：整页网格，不是底部弹窗（Chrome 的形态）。
  ///
  /// 0.7.8：进来就先看总览。之前默认 false 是直接落在当前标签的网页上，
  /// 用户点「标签页」按钮期待的是「看整体」，结果只看到刚才那一页，以为点错了。
  /// 现在与 Chrome 一致：点按钮 → 总览（含新建），再点某张卡片才进那一页。
  bool _showGrid = true;

  /// 标签 id → 标签 view 登记的「截一张缩略图」方法。
  final Map<String, Future<ui.Image?> Function()> _capturers =
      <String, Future<ui.Image?> Function()>{};

  /// 标签 id → 读取页面滚动位置的方法（冻结 / 切走时记一次）。
  final Map<String, Future<double?> Function()> _scrollReaders =
      <String, Future<double?> Function()>{};

  /// 标签 id → 「重新加载快照里的地址」的方法。
  ///
  /// 唤醒时不能指望 view 重跑 `initState`：`IndexedStack` 会复用旧 State，
  /// 所以由父级显式让它加载一次。
  final Map<String, Future<void> Function()> _loaders =
      <String, Future<void> Function()>{};

  /// 标签 id → 唤醒后要滚回的位置。view 重建时取走，只消费一次。
  final Map<String, double> _restoreScroll = <String, double>{};


  @override
  void initState() {
    super.initState();
    _windows = context.read<WindowsState>();
    // 切窗口的路径不止一条：点卡片、长按「窗口」、点「+」新建、`target=_blank`
    // 开新标签、在某个标签里导航……逐个入口加暂停都会漏（0.6.1 真机验证时
    // 「点 + 新建」就没停声）。统一收口在这里：活动窗口换了就停掉离开的那个。
    _windows.addListener(_onActiveWindowChanged);
    // 放在首帧之后：`open()` / `openBlank()` 会 notifyListeners，
    // 不能在 build 阶段改状态
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      if (!mounted || _initialOpened) return;
      _initialOpened = true;
      // 0.7.2：先等盘上的标签读完，再决定要不要新建。
      // 读取是异步的（shared_preferences），不等就会在空列表上抢先生成一个，
      // 结果是「恢复出来的 N 个 + 多出来一个首页标签」。
      await _windows.ensureRestored();
      if (!mounted) return;
      // 0.7.0：标签状态在应用级，上次留下的标签还在。只有一个标签都没有时才新建——
      // 否则每次进来都多一个，旧标签的 WebView 反而被挤掉。
      if (_windows.count == 0) {
        final url = widget.initialUrl;
        if (url != null && url.startsWith('http')) {
          final op = _windows.open(url);
          if (!op.ok) _toast(op.message ?? '无法打开标签');
        } else {
          // 没有可接管的地址就开一个首页标签，用户进来就有地方输入
          _newWindow();
        }
      } else {
        // 0.7.2 冷启动恢复：标签都还在，但只有当前那个有资格立刻建 WebView。
        // 其余的保持冻结——一进来就并发建 5 个 WebView 既慢又费内存，
        // 用户点哪个再建哪个。
        _keepOnlyActiveLive();
        final active = _windows.active;
        if (active != null && !active.isHome && active.isFrozen) {
          _wakeTab(active.id);
        }
      }
      _lastActiveId = _windows.activeId;
      // 0.7.3：进来时按闲置规则收一次（默认 7 天；设置里可以关）
      _runAutoArchive();
      // 0.7.9：把盘上的「最近关闭」读进来（失败当空表，不阻塞）
      unawaited(_windows.loadClosedTabs());
    });
  }

  /// 按闲置规则归档（0.7.3）。只收「很久没动」的、不属于任何组的、非当前标签。
  void _runAutoArchive() {
    if (!mounted) return;
    final settings = context.read<SettingsState>();
    if (!settings.autoArchiveTabs) return;
    final ids = _windows.archiveIdleTabs(autoEnabled: true);
    if (ids.isEmpty) return;
    for (final id in ids) {
      _forgetTab(id);
    }
    logD('Tabs', 'auto archived ${ids.length} tab(s)');
    _toast('已归档 ${ids.length} 个闲置标签');
  }

  /// 恢复出来的一批标签里，只让当前标签保持活的，其余先冻回去。
  ///
  /// 冷启动时 `TabCodec.applyLiveBudget` 会按预算标出 5 个活的，但那只是
  /// 「有资格」——真建 5 个 WebView 要几秒，用户多半只会看当前这一个。
  void _keepOnlyActiveLive() {
    final activeId = _windows.activeId;
    if (activeId == null) return;
    for (final w in _windows.windows) {
      if (w.id == activeId || w.isFrozen) continue;
      _windows.markFrozen(w.id);
    }
  }

  /// 活动窗口变了：暂停被离开的那个窗口里的网页媒体。
  ///
  /// `IndexedStack` 只换可见性——被切走的窗口仍在树上，WebView 里的 `<video>`
  /// 会继续出声，用户会以为是当前窗口自己在响。
  /// 只暂停、不恢复：自动续播会在公共场合突然出声，要不要播由用户点一下决定。
  void _onActiveWindowChanged() {
    if (_disposed) return;
    final current = _windows.activeId;
    // 优先用状态层记下的「上一个」：页面反复进出时它才是准的；
    // 页面自己的 `_lastActiveId` 只在同一次进入里兜底（比如首次建标签）。
    final previous = _windows.previousActiveId ?? _lastActiveId;
    final switched = _lastActiveId != null && _lastActiveId != current;
    _lastActiveId = current;

    // 0.7.6：活动标签变了就**自己**重建一次，不等 `context.watch`。
    // 只靠 watch 会漏：点「+」新建标签时，`openBlank()` 的通知与随后的
    // `_freezeOverflow()` / 地址栏同步挤在同一帧，重建被合并掉，
    // 界面停在旧标签上——表现就是「点了 + 没反应」，
    // 而总览里的标签数已经涨了（用户截图里「地址栏 + 空白 + 标签 3」就是这个）。
    if (mounted) setState(() {});

    if (!switched || previous == null || previous == current) return;
    _pauseWindowMedia(previous);
    // 离开的标签留一张快照给总览卡片（异步，不阻塞切换）
    unawaited(_captureThumbnail(previous));
    // 记下滚动位置：冻结后唤醒要滚回去，切换回来也用得上
    unawaited(_rememberScrollY(previous));
    // 新增的活标签（唤醒）之后，可能已经超过 5 个活的：把最久未用的冻掉
    unawaited(_freezeOverflow());
  }

  /// 向标签 view 读一次滚动位置，写进快照。
  Future<void> _rememberScrollY(String id) async {
    final read = _scrollReaders[id];
    if (read == null) return;
    final y = await read();
    if (!mounted || y == null || _windows.byId(id) == null) return;
    _windows.setScrollY(id, y);
  }

  /// 让「活的」回到不超过 [maxLive] 个：最久未用的先冻。
  ///
  /// 正在播放 / 正在加载 / 当前活动的标签不冻——冻掉一个正在出声的标签，
  /// 就是用户听着听着突然断掉。
  /// 同一时刻只跑一轮：新建标签会同时触发「活动标签变化」与「建完检查」两条路径，
  /// 不加这把锁就会对同一个标签冻两次（日志重复、卸载重入）。
  Future<void> _freezeOverflow() async {
    if (_disposed || _freezing) return;
    _freezing = true;
    try {
      await _freezeOverflowOnce();
    } finally {
      _freezing = false;
    }
  }

  Future<void> _freezeOverflowOnce() async {
    if (_disposed) return;
    final live = _windows.liveIdsLeastRecentlyUsed;
    if (live.length <= maxLive) return;
    final protected = <String>{
      if (_windows.activeId != null) _windows.activeId!,
      for (final w in _windows.windows)
        if (w.loading || _isPlaying(w.id)) w.id,
    };
    final plan = planFreeze(
      liveIds: live,
      protectedIds: protected,
      incoming: 0,
    );
    for (final id in plan.toFreeze) {
      await _freezeTab(id);
    }
  }

  /// 这个标签是不是正在播东西（网页媒体或 Nerelict 浮层）。
  bool _isPlaying(String id) {
    final app = context.read<AppState>();
    final player = app.player;
    if (player == null) return false;
    // 浮层播放器只有一个：它的 referer 指向哪个标签，就是哪个标签在放
    final w = _windows.byId(id);
    return w?.url != null && player.referer == w!.url;
  }

  /// 冻结一个标签：卸掉 WebView，快照留下。
  ///
  /// 与关闭标签走同一条卸载路径（[`_releaseController`]），区别只在
  /// 「标签还在不在」——所以不能复用 `_closeWindow`。
  Future<void> _freezeTab(String id) async {
    if (_disposed || _windows.byId(id)?.isFrozen != false) return;
    // 先记滚动位置，再卸页面；卸完就读不到了
    await _rememberScrollY(id);
    _windows.markFrozen(id);
    final controller = _controllers.remove(id);
    if (controller != null) await _releaseController(controller);
    final session = _sessions.remove(id);
    session?.dispose();
    _capturers.remove(id);
    logD('Tabs', 'frozen $id (live=${_windows.liveCount})');
    if (mounted) setState(() {});
  }

  /// 唤醒一个冻结的标签：重建 controller 与 session，reload 后滚回原位。
  ///
  /// 顺序是「先标活、再让 view 重建」：`_alive` 守卫与 `_windows.byId` 都读快照，
  /// 先标活才不会把重建过程中的回调当成「标签已关闭」丢掉。
  void _wakeTab(String id) {
    final w = _windows.byId(id);
    if (w == null || !w.isFrozen) return;
    if (w.scrollY > 0) _restoreScroll[id] = w.scrollY;
    _windows.markLive(id);
    logD('Tabs', 'wake $id url=${w.url}');
    if (mounted) setState(() {});
    // view 复用旧 State，不会重跑 initState：这里显式让它按快照的地址加载
    unawaited(_loaders[id]?.call() ?? Future<void>.value());
  }

  /// 恢复出来的标签：用户点进去时才真正加载（0.7.2）。
  ///
  /// 冷启动恢复的标签都是「冻结快照」，`BrowserWindowView` 在 `initState` 里会
  /// 按 `initialUrl` 自己加载一次；这里只需要把它标活、把滚动位置递过去。
  /// 刻意**不预加载**：一上来并发 5 个请求既慢又费流量，用户看哪一个再加载哪一个。
  void _openRestoredTab(String id) {
    final w = _windows.byId(id);
    if (w == null) return;
    if (w.isFrozen) _wakeTab(id);
  }

  /// 向标签 view 要一张缩略图；取不到就把旧的那张清掉，让卡片走降级。
  Future<void> _captureThumbnail(String id) async {
    final capture = _capturers[id];
    if (capture == null) return;
    _onThumbnail(id, await capture());
  }

  /// 收下一张缩略图（null 表示截不到）。标签已经关掉就丢弃。
  void _onThumbnail(String id, ui.Image? image) {
    if (!mounted || _windows.byId(id) == null) {
      image?.dispose();
      return;
    }
    _thumbnails[id]?.dispose();
    if (image == null) {
      _thumbnails.remove(id);
      return;
    }
    setState(() => _thumbnails[id] = image);
  }

  /// 关掉一个标签：缩略图与截取方法一起清掉，内存不留残影。
  void _forgetTab(String id) {
    _thumbnails.remove(id)?.dispose();
    _capturers.remove(id);
  }

  /// 向指定窗口注入 `kPauseWebVideosJs`。窗口已关闭 / controller 不在时静默跳过。
  void _pauseWindowMedia(String? id) {
    if (id == null) return;
    final controller = _controllers[id];
    if (controller == null) return;
    unawaited(controller.runJavaScript(kPauseWebVideosJs).catchError((_) {}));
  }

  @override
  void dispose() {
    _disposed = true;
    _windows.removeListener(_onActiveWindowChanged);
    // 兜底：正常路径下每个标签的 view 会先 dispose 并注销自己的 controller；
    // 万一某次卸载没走到，这里再释放一次，避免留下还在跑的 WebView。
    for (final controller in _controllers.values.toList()) {
      unawaited(_releaseController(controller));
    }
    _controllers.clear();
    _urlCtrl.dispose();
    _urlFocus.dispose();
    super.dispose();
  }

  void _toast(String message) {
    if (!mounted) return;
    context.read<AppState>().showToast(message);
  }

  void _onControllerReady(String id, WebViewController controller) {
    if (_disposed) return;
    final old = _controllers[id];
    if (old != null && !identical(old, controller)) {
      // 同一个 id 冒出第二个实例属于异常，先释放旧的，不让 WebView 泄漏
      AppLog.instance.w('Windows', '重复实例 $id，释放旧 controller');
      unawaited(_releaseController(old));
    }
    _controllers[id] = controller;
  }

  void _onControllerReleased(String id, WebViewController controller) {
    if (identical(_controllers[id], controller)) _controllers.remove(id);
    _sessions.remove(id);
    unawaited(_releaseController(controller));
  }

  int _sniffCountOf(BrowserWindow? active) {
    final id = active?.id;
    if (id == null) return 0;
    return _sessions[id]?.store.count ?? 0;
  }

  void _onSessionReady(String id, BrowserSession session) {
    if (_disposed) return;
    _sessions[id] = session;
    // 这个回调来自子组件的 initState，而子组件正是在父级 build 过程中创建的：
    // 直接 setState 会在 debug 下抛「setState() called during build」。
    // 本帧结束后再刷新角标，用户看不出差别。
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!_disposed && mounted) setState(() {});
    });
  }

  /// 切窗口：`delta` 为 +1 下一个、-1 上一个，走到头会绕回另一端。
  ///
  /// 停声不在这条路径上做：活动窗口一变，[_onActiveWindowChanged] 会统一处理，
  /// 这样点卡片、点「+」、`target=_blank` 开窗都不会漏。
  void _switchWindow(int delta) {
    if (!mounted) return;
    final windows = context.read<WindowsState>();
    if (windows.count < 2) return;
    final index = windows.activeIndex;
    if (index < 0) return;
    final next = index + delta;
    final target = windows.windows[next < 0 ? windows.count - 1 : next % windows.count];
    if (_windows.activate(target.id)) {
      _toast('标签 ${(next < 0 ? windows.count - 1 : next % windows.count) + 1}'
          '/${windows.count}');
    }
  }

  /// 系统返回的优先级（0.7.4）：**先关播放器 → 再回退网页 → 最后离开标签页**。
  ///
  /// 与主界面 [HomeScreen._handleBack] 同一条规矩：
  /// - 播放器压在最上层，返回第一个关掉的是它（浮层 / 全屏 / 小窗都一样）；
  /// - 然后才退网页：还能后退就退一页，而不是把整个标签页关掉
  ///   （以前这里无条件 `_leaveTabs()`，翻了两页按一下返回就跳回浏览器）；
  /// - 都退完了才离开标签页，且标签保留（0.7.0 起的语义）。
  Future<void> _handleTabsBack() async {
    if (!mounted) return;
    // 0) 总览态（0.7.8）：返回直接离开标签页。总览盖着网页，先退网页用户也看不见，
    //    只会「按了没反应」。
    if (_showGrid) {
      await _leaveTabs();
      return;
    }
    // 1) 播放器：小窗（mini）不抢返回，与 main.dart 的顺序保持一致
    final app = context.read<AppState>();
    if (app.player != null && app.playerMode != PlayerMode.mini) {
      app.closePlayer();
      return;
    }
    // 2) 网页历史：只在当前标签已经加载过网址时才算
    final active = _windows.active;
    if (active != null && !active.isHome) {
      final controller = _controllers[active.id];
      if (controller != null) {
        try {
          if (await controller.canGoBack()) {
            await controller.goBack();
            await _refreshNav(active.id, controller);
            return;
          }
        } catch (_) {}
      }
    }
    // 3) 退完了：离开标签页（标签保留）
    await _leaveTabs();
  }

  /// 离开标签页回到浏览器。
  ///
  /// 0.7.0 起标签状态在应用级，退出标签页**不关标签**——它们还在，回到浏览器后
  /// 首页的窗口按钮会显示真实标签数，再进来接着用。
  /// 离开前先给当前标签截一张快照，回到浏览器后总览卡片才有图可看。
  Future<void> _leaveTabs() async {
    if (!mounted) return;
    final id = _windows.activeId;
    if (id != null) await _captureThumbnail(id);
    if (!mounted) return;
    Navigator.of(context).pop();
  }

  /// 「关闭全部标签」：这是真的关，二次确认。
  Future<void> _confirmCloseAll() async {
    if (!mounted) return;
    final count = _windows.count;
    if (count == 0) return;
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('关闭全部标签'),
        content: Text('将关闭 $count 个标签，页面与进度不会保留。'),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text('关闭全部'),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    _closeAllTabs();
    // 标签页留着也没内容了：回到浏览器首页
    Navigator.of(context).pop();
  }

  /// 关掉全部标签：逐个释放 WebView 与缩略图。
  /// 「关闭其他标签」：只留当前活动标签（0.7.10）。
  ///
  /// 要关的数量超过「最近关闭」的上限（5 条）时必须二次确认，并在文案里
  /// 写明「只保留 5 条」——否则用户以为关掉的那十几个都还能找回来。
  /// 归档区不动：归档是「留着」，不该被批量清掉。
  Future<void> _confirmCloseOthers() async {
    final active = _windows.active;
    if (active == null || active.isArchived) return;
    final others = _windows.windows
        .where((w) => w.id != active.id)
        .toList(growable: false);
    if (others.isEmpty) {
      _toast('只有这一个标签');
      return;
    }
    final overflow = others.length > kClosedTabsMax;
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('关闭其他标签'),
        content: Text(
          overflow
              ? '将关闭其余 ${others.length} 个标签，只保留当前这个。\n'
                  '「最近关闭」最多保留 $kClosedTabsMax 条，'
                  '多出来的关掉就找不回了。'
              : '将关闭其余 ${others.length} 个标签，只保留当前这个。',
        ),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text('关闭其他'),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    // 逐条入「最近关闭」（0.7.9 的 5 条上限在这里天然截断）
    for (final w in others) {
      unawaited(_windows.rememberClosed(w));
    }
    for (final id in others.map((w) => w.id)) {
      _forgetTab(id);
    }
    _windows.closeOthers(active.id);
    if (mounted) setState(() {});
  }

  void _closeAllTabs() {
    // 0.7.9：逐条入「最近关闭」再关。不这么做的话「关闭全部」是一次性删除，
    // 误点之后连一条都找不回来——而这正是最需要恢复的场景。
    // 栈只留 5 条，天然截断，不需要额外分支。
    for (final w in _windows.windows) {
      unawaited(_windows.rememberClosed(w));
    }
    for (final id in _windows.windows.map((w) => w.id).toList()) {
      _forgetTab(id);
    }
    _windows.closeAll();
  }

  Future<void> _openDownloadTasks() async {
    if (!mounted) return;
    await Navigator.of(context).push<void>(
      MaterialPageRoute<void>(builder: (_) => const DownloadTasksPage()),
    );
  }

  /// 每个标签的首页都有文件入口（0.7.0）：开一个新标签等于多开一张完整首页。
  /// 首页「常用功能」的一格：按动作 id 派发（0.7.4）。
  ///
  /// 只有三格：文件 / 下载 / 设置——历史与收藏在首页第三段本来就有入口。
  /// 其中文件 / 设置 / 下载与顶部 ⋮ 菜单共用同一条路。
  Future<void> _runHomeAction(HomeActionId id) async {
    if (!mounted) return;
    switch (id) {
      case HomeActionId.files:
        await _openFiles();
        break;
      case HomeActionId.downloads:
        await _openDownloadTasks();
        break;
      case HomeActionId.settings:
        await Navigator.of(context).push<void>(
          MaterialPageRoute<void>(builder: (_) => const SettingsTab()),
        );
        break;
    }
  }

  /// 常用站点的「从收藏添加」。
  Future<void> _openFavoritesForQuickAccess() async {
    if (!mounted) return;
    await Navigator.of(context).push<void>(
      MaterialPageRoute<void>(builder: (_) => const WebFavoritesPage()),
    );
    if (mounted) setState(() {});
  }

  Future<void> _openFiles() async {
    if (!mounted) return;
    context.read<AppState>().enterSubPage();
    await Navigator.of(context).push<void>(
      MaterialPageRoute<void>(builder: (_) => const FilesTab()),
    );
  }

  /// 当前窗口的嗅探抽屉：与主界面 ⚡ 面板同一份数据来源，只是按窗口分开。
  Future<void> _showSniffSheet(BrowserSession session) async {
    final p = paletteOf(context);
    final items = session.store.items.take(30).toList();
    if (items.isEmpty) {
      _toast('本窗口还没有捕获到资源');
      return;
    }
    await showModalBottomSheet<void>(
      context: context,
      backgroundColor: p.surface,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(16)),
      ),
      builder: (ctx) => SafeArea(
        top: false,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            Padding(
              padding: const EdgeInsets.fromLTRB(18, 14, 12, 8),
              child: Row(
                children: <Widget>[
                  Icon(Icons.bolt, size: 18, color: p.accent),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text('本窗口资源 ${session.store.count}',
                        style: TextStyle(fontSize: 14, color: p.text)),
                  ),
                  IconButton(
                    icon: Icon(Icons.close, size: 18, color: p.textFaint),
                    onPressed: () => Navigator.of(ctx).pop(),
                  ),
                ],
              ),
            ),
            Flexible(
              child: ListView.separated(
                shrinkWrap: true,
                itemCount: items.length,
                separatorBuilder: (_, __) =>
                    Divider(height: 1, color: p.border),
                itemBuilder: (_, i) {
                  final item = items[i];
                  final title = item.pageTitle.isNotEmpty
                      ? item.pageTitle
                      : Uri.tryParse(item.url)?.pathSegments.last ?? item.url;
                  return ListTile(
                    dense: true,
                    title: Text(title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(fontSize: 13, color: p.text)),
                    subtitle: Text(
                      '${item.kindLabel} · ${item.segmentCount > 0 ? '${item.segmentCount} 段' : item.source}',
                      style: TextStyle(fontSize: 11, color: p.textFaint),
                    ),
                    trailing: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: <Widget>[
                        IconButton(
                          tooltip: '播放',
                          icon: Icon(Icons.play_arrow, size: 20, color: p.textSub),
                          onPressed: () {
                            Navigator.of(ctx).pop();
                            _openPlayer(item.url, item.pageTitle);
                          },
                        ),
                        IconButton(
                          tooltip: '下载',
                          icon: Icon(Icons.download, size: 20, color: p.textSub),
                          onPressed: () {
                            Navigator.of(ctx).pop();
                            _download(item);
                          },
                        ),
                      ],
                    ),
                  );
                },
              ),
            ),
            const SizedBox(height: 8),
          ],
        ),
      ),
    );
  }

  void _openPlayer(String url, String title) {
    final w = context.read<WindowsState>().active;
    context.read<AppState>().openPlayer(
      url: url,
      title: title.isEmpty ? (w?.title ?? '') : title,
      referer: w?.url,
    );
  }

  void _download(SniffedMedia item) {
    context.read<AppState>().startDownload(
      url: item.url,
      title: item.pageTitle,
      referer: item.pageUrl,
      segments: item.segmentUrls.isEmpty ? null : item.segmentUrls,
      headers: item.requestHeaders,
    );
    _toast('已加入下载');
  }

  /// 卸载窗口页面。
  ///
  /// 刻意**不**调用 `clearCache()`：Android WebView 的缓存目录是应用级共享的，
  /// 关掉一个窗口会把其它窗口和主界面浏览器的缓存一起清掉。
  Future<void> _releaseController(WebViewController controller) async {
    if (!_released.add(controller)) return;
    // 换掉导航回调：既断开对已销毁 State 的引用，也让 about:blank 不被拦下
    try {
      await controller.setNavigationDelegate(NavigationDelegate());
    } catch (_) {
      // platform view 已经回收时这些方法会抛，忽略即可
    }
    try {
      await controller.loadRequest(Uri.parse('about:blank'));
    } catch (_) {}
  }

  @override
  Widget build(BuildContext context) {
    final p = paletteOf(context);
    final state = context.watch<WindowsState>();
    final windows = state.windows;
    final active = state.active;
    _syncUrlBar(active);

    // 0.7.1：IndexedStack 只装**活着的**标签。冻结的标签没有 WebView，
    // 也就不该出现在这棵树上——这正是把「标签数」与「活的 WebView 数」解耦的地方。
    final liveTabs = windows.where((w) => !w.isFrozen).toList();
    final children = <Widget>[
      for (final w in liveTabs)
        BrowserWindowView(
          // key 必须按标签 id：IndexedStack 按位置复用 child，移除中间一个标签时
          // 没有 key 会把旧标签的 State / controller 错配到新标签上
          key: ValueKey<String>('browser-window-${w.id}'),
          windowId: w.id,
          initialUrl: w.url,
          // 唤醒后要滚回切走时的位置：view 加载完成时自己来取（取走即清）
          takeRestoreScroll: () => _restoreScroll.remove(w.id),
          onControllerReady: _onControllerReady,
          onControllerReleased: _onControllerReleased,
          onSessionReady: _onSessionReady,
          onSessionChanged: () {
            if (mounted) setState(() {});
          },
          onCaptureReady: (id, capture) => _capturers[id] = capture,
          onCaptureGone: _capturers.remove,
          onScrollReaderReady: (id, read) => _scrollReaders[id] = read,
          onScrollReaderGone: _scrollReaders.remove,
          onLoaderReady: (id, load) => _loaders[id] = load,
          onLoaderGone: _loaders.remove,
          onLongPressOpen: (url) => _newWindow(url: url),
          onLongPressToast: _toast,
        ),
    ];
    // 活动标签在「活列表」里的下标；活动标签本身被冻结时回到 0，
    // 由下面的唤醒流程把它救回来。
    final stackIndex = active == null
        ? 0
        : liveTabs
            .indexWhere((w) => w.id == active.id)
            .clamp(0, children.isEmpty ? 0 : children.length - 1);
    final showHome = active != null && active.isHome;

    return PopScope(
      // 系统返回先问网页能不能后退（0.7.4 修）：能退就退一页，
      // 退无可退才离开标签页。以前这里无条件 `_leaveTabs()`，
      // 在标签里翻了两页按一下返回就直接跳回浏览器，用户以为「回退坏了」。
      // 命令式 `pop()` 仍会触发回调（`didPop == true`），那里直接放行。
      canPop: false,
      onPopInvokedWithResult: (didPop, _) {
        if (didPop) return;
        unawaited(_handleTabsBack());
      },
      child: Scaffold(
        backgroundColor: p.bg,
        // 标签页总览是整页（Chrome 的形态），不是底部弹窗：WebView 留在 IndexedStack
        // 里不被销毁，切回某个标签时页面与滚动位置都还在。
        body: _showGrid
            ? TabGridView(
                tabs: windows,
                activeId: state.activeId,
                thumbnails: _thumbnails,
                sniffCounts: <String, int>{
                  for (final entry in _sessions.entries)
                    entry.key: entry.value.store.count,
                },
                onOpen: _openTab,
                onClose: _closeWindow,
                onNew: () {
                  setState(() => _showGrid = false);
                  _newWindow();
                },
                onCloseAll: _confirmCloseAll,
                onOpenDownloads: _openDownloadTasks,
                onExit: _leaveTabs,
                // 0.7.3：分组与归档
                groups: state.groups,
                archived: state.archivedWindows,
                autoArchive: context.read<SettingsState>().autoArchiveTabs,
                onToggleAutoArchive: (enabled) =>
                    context.read<SettingsState>().setAutoArchiveTabs(enabled),
                onAddGroup: (name) => state.addGroup(name).id,
                onRenameGroup: state.renameGroup,
                onDeleteGroup: state.deleteGroup,
                onCloseGroup: _closeGroup,
                onSetGroup: state.moveToGroup,
                onArchive: (id) => _archiveTab(id),
                onUnarchive: (id) {
                  state.unarchiveTab(id);
                  _openTab(id);
                },
                onRestoreArchived: _restoreAllArchived,
                onDeleteArchived: _deleteAllArchived,
                // 0.7.9：总览是「进标签页」看到的默认视图，最近关闭入口必须在这里
                onShowClosedTabs: _showClosedTabs,
                closedTabCount: state.closedTabs.length,
                onCloseOthers: _confirmCloseOthers,
              )
            : SafeArea(
          bottom: false,
          child: Column(
            children: <Widget>[
              // 0.7.4：标签停在首页时**不显示地址栏**——新标签就是一张主页，
              // 与 Chrome / 夸克一致；只有真正打开了网址才切成「地址栏在顶部」的形态。
              if (showHome)
                _buildHomeTopBar(p, active)
              else ...<Widget>[
                _buildAddressBar(p, active),
                SizedBox(
                  height: 1.6,
                  child: NeonProgressBar(
                    value: active?.loading == true
                        ? (active!.progress <= 0 ? null : active.progress)
                        : 1.0,
                    visible: active?.loading == true,
                  ),
                ),
              ],
              Expanded(
                child: Stack(
                  children: <Widget>[
                    if (children.isEmpty)
                      _EmptyWindowsView(onNew: _newWindow)
                    else
                      IndexedStack(index: stackIndex, children: children),
                    // 首页盖在 WebView 上而不是替换它：切换窗口时不必重建页面，
                    // 空白窗口的 WebView 也就停在 about:blank 上等着被导航
                    if (showHome)
                      Positioned.fill(
                        child: BrowserHomeView(
                          key: ValueKey<String>('window-home-${active.id}'),
                          onOpen: (text) => _loadInWindow(active.id, text),
                          onAction: _runHomeAction,
                          onAddSite: _openFavoritesForQuickAccess,
                        ),
                      ),
                    if (active?.error != null && !showHome)
                      Positioned.fill(
                        child: _WindowErrorView(
                          message: active!.error!,
                          onRetry: _retryActive,
                          onNewUrl: _goHomeActive,
                        ),
                      ),
                  ],
                ),
              ),
              // 主页形态下没有「后退 / 前进 / 关闭」可用，底部工具条一并收起
              if (windows.isNotEmpty && !showHome)
                _buildBottomBar(p, state, active),
            ],
          ),
        ),
      ),
    );
  }

  /// 主页形态的顶栏（0.7.4）：没有地址栏，只留「标签 N / 新建 / ⋮」。
  ///
  /// 与主界面首页的标题栏同一个思路：新标签就是一张主页，
  /// 地址栏留到真正打开网址之后再出现。
  Widget _buildHomeTopBar(AppPalette p, BrowserWindow? active) {
    final state = context.read<WindowsState>();
    return Container(
      color: p.bg,
      padding: const EdgeInsets.fromLTRB(10, 6, 4, 4),
      child: Row(
        children: <Widget>[
          // 标签数：点它开总览（与底部工具条同一个入口）
          InkWell(
            onTap: _openGrid,
            borderRadius: BorderRadius.circular(10),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: <Widget>[
                  Icon(Icons.filter_none, size: 19, color: p.textSub),
                  const SizedBox(width: 5),
                  Text(
                    '${state.count}',
                    style: TextStyle(
                      fontSize: 13,
                      fontWeight: FontWeight.w700,
                      color: p.textSub,
                    ),
                  ),
                ],
              ),
            ),
          ),
          const Spacer(),
          IconButton(
            tooltip: '新建标签',
            visualDensity: VisualDensity.compact,
            constraints: const BoxConstraints.tightFor(width: 38, height: 38),
            padding: EdgeInsets.zero,
            icon: Icon(Icons.add, size: 22, color: p.textSub),
            onPressed: _newWindow,
          ),
          PopupMenuButton<String>(
            tooltip: '更多',
            icon: Icon(Icons.more_vert, size: 20, color: p.textSub),
            onSelected: (value) {
              switch (value) {
                case 'downloads':
                  _openDownloadTasks();
                  break;
                case 'close_all':
                  _confirmCloseAll();
                  break;
                case 'exit':
                  _leaveTabs();
                  break;
                case 'favorite':
                  _toggleFavorite();
                  break;
                case 'closed':
                  _showClosedTabs();
                  break;
                case 'close_others':
                  _confirmCloseOthers();
                  break;
              }
            },
            itemBuilder: (_) => <PopupMenuEntry<String>>[
              const PopupMenuItem<String>(
                  value: 'downloads', child: Text('下载任务')),
              // 0.7.9：停在首页时没有网址可收藏，置灰而不是隐藏——
              // 隐藏会让同一份菜单在不同形态下长度不同，用户会以为是 bug
              PopupMenuItem<String>(
                value: 'favorite',
                enabled: active != null && !active.isHome,
                child: Text(_favoriteLabel),
              ),
              const PopupMenuItem<String>(
                  value: 'closed', child: Text('最近关闭')),
              // 0.7.10：只留当前标签；归档区不动
              PopupMenuItem<String>(
                value: 'close_others',
                enabled: active != null &&
                    context.read<WindowsState>().windows.length > 1,
                child: const Text('关闭其他标签'),
              ),
              const PopupMenuItem<String>(
                  value: 'close_all', child: Text('关闭全部标签')),
              const PopupMenuItem<String>(value: 'exit', child: Text('回到浏览器')),
            ],
          ),
        ],
      ),
    );
  }

  /// 顶部地址栏：返回主界面 + 地址输入 + 新建 + 更多。
  Widget _buildAddressBar(AppPalette p, BrowserWindow? active) {
    return Container(
      color: p.navBg,
      padding: const EdgeInsets.fromLTRB(2, 6, 2, 6),
      child: Row(
        children: <Widget>[
          IconButton(
            tooltip: '回到浏览器（标签保留）',
            constraints: const BoxConstraints.tightFor(width: 38, height: 38),
            padding: EdgeInsets.zero,
            icon: Icon(Icons.arrow_back, size: 20, color: p.textSub),
            onPressed: _leaveTabs,
          ),
          Expanded(
            child: Container(
              height: 38,
              decoration: BoxDecoration(
                color: p.surfaceAlt,
                borderRadius: BorderRadius.circular(19),
                border: Border.all(color: p.border),
              ),
              padding: const EdgeInsets.only(left: 12, right: 2),
              child: Row(
                children: <Widget>[
                  Icon(
                    active?.isHome == true ? Icons.search : Icons.lock_outline,
                    size: 15,
                    color: p.textFaint,
                  ),
                  const SizedBox(width: 7),
                  Expanded(
                    child: TextField(
                      controller: _urlCtrl,
                      focusNode: _urlFocus,
                      enabled: active != null,
                      textInputAction: TextInputAction.go,
                      keyboardType: TextInputType.url,
                      autocorrect: false,
                      style: TextStyle(fontSize: 13, color: p.text),
                      decoration: InputDecoration(
                        isDense: true,
                        isCollapsed: true,
                        border: InputBorder.none,
                        hintText: '搜索或输入网址',
                        hintStyle:
                            TextStyle(color: p.textFaint, fontSize: 13),
                      ),
                      onSubmitted: _loadInActive,
                    ),
                  ),
                  ValueListenableBuilder<TextEditingValue>(
                    valueListenable: _urlCtrl,
                    builder: (context, value, _) {
                      if (value.text.isEmpty) return const SizedBox.shrink();
                      return InkWell(
                        customBorder: const CircleBorder(),
                        onTap: () => setState(_urlCtrl.clear),
                        child: Padding(
                          padding: const EdgeInsets.all(6),
                          child: Icon(Icons.cancel,
                              size: 15, color: p.textDisabled),
                        ),
                      );
                    },
                  ),
                ],
              ),
            ),
          ),
          if (_sniffCountOf(active) > 0)
            InkWell(
              borderRadius: BorderRadius.circular(14),
              onTap: () {
                final id = active?.id;
                final session = id == null ? null : _sessions[id];
                if (session != null) _showSniffSheet(session);
              },
              child: Container(
                margin: const EdgeInsets.symmetric(horizontal: 2),
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                decoration: BoxDecoration(
                  color: p.surfaceAlt,
                  borderRadius: BorderRadius.circular(14),
                  border: Border.all(color: p.border),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: <Widget>[
                    Icon(Icons.bolt, size: 14, color: p.accent),
                    const SizedBox(width: 2),
                    Text('${_sniffCountOf(active)}',
                        style: TextStyle(fontSize: 11.5, color: p.textSub)),
                  ],
                ),
              ),
            ),
          IconButton(
            tooltip: '新建标签',
            constraints: const BoxConstraints.tightFor(width: 38, height: 38),
            padding: EdgeInsets.zero,
            icon: Icon(Icons.add, size: 22, color: p.textSub),
            onPressed: _newWindow,
          ),
          PopupMenuButton<String>(
            tooltip: '更多',
            icon: Icon(Icons.more_vert, size: 20, color: p.textSub),
            onSelected: (value) {
              switch (value) {
                case 'refresh':
                  final id = active?.id;
                  if (id != null) _act(id, (c) => c.reload());
                  break;
                case 'home':
                  _goHomeActive();
                  break;
                case 'downloads':
                  _openDownloadTasks();
                  break;
                case 'close':
                  if (active != null) _closeWindow(active.id);
                  break;
                case 'close_all':
                  _confirmCloseAll();
                  break;
                case 'favorite':
                  _toggleFavorite();
                  break;
                case 'closed':
                  _showClosedTabs();
                  break;
                case 'close_others':
                  _confirmCloseOthers();
                  break;
              }
            },
            itemBuilder: (_) => <PopupMenuEntry<String>>[
              const PopupMenuItem<String>(value: 'refresh', child: Text('刷新')),
              const PopupMenuItem<String>(value: 'home', child: Text('回到首页')),
              // 0.7.9：好页面留得下来；已在收藏里时文案变成「取消收藏」
              PopupMenuItem<String>(
                value: 'favorite',
                enabled: active != null && !active.isHome,
                child: Text(_favoriteLabel),
              ),
              const PopupMenuItem<String>(
                  value: 'closed', child: Text('最近关闭')),
              // 0.7.10：只留当前标签；归档区不动
              PopupMenuItem<String>(
                value: 'close_others',
                enabled: active != null &&
                    context.read<WindowsState>().windows.length > 1,
                child: const Text('关闭其他标签'),
              ),
              // 0.6.1：加入下载后要能直接看到进度，不必退出标签页回文件页
              const PopupMenuItem<String>(
                  value: 'downloads', child: Text('下载任务')),
              const PopupMenuItem<String>(
                  value: 'close', child: Text('关闭当前窗口')),
              const PopupMenuItem<String>(
                  value: 'close_all', child: Text('关闭全部窗口')),
            ],
          ),
        ],
      ),
    );
  }

  Widget _bottomButton(
    AppPalette p, {
    required IconData icon,
    required String label,
    required bool enabled,
    required VoidCallback onTap,
  }) {
    final color = enabled ? p.textSub : p.textDisabled;
    return Expanded(
      child: InkWell(
        onTap: enabled ? onTap : null,
        child: SizedBox(
          height: 48,
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: <Widget>[
              Icon(icon, size: 20, color: color),
              const SizedBox(height: 2),
              Text(label,
                  style: TextStyle(fontSize: 9.5, color: color),
                  maxLines: 1),
            ],
          ),
        ),
      ),
    );
  }

  /// 底部工具条：后退 / 前进 / 首页 / 标签 / 关闭。
  Widget _buildBottomBar(
    AppPalette p,
    WindowsState state,
    BrowserWindow? active,
  ) {
    final id = active?.id;
    final hasController = id != null && _controllers.containsKey(id);
    // 0.6.1：有任务在跑时给个小圆点，提醒「下载任务」里能看进度。
    // 只订阅这个标量，不 watch 整份任务表（进度每秒通知 8 次）。
    final downloading =
        context.select<AppState, bool>((s) => s.activeCount > 0);
    return Container(
      decoration: BoxDecoration(
        color: p.navBg,
        border: Border(top: BorderSide(color: p.border)),
      ),
      child: SafeArea(
        top: false,
        child: Row(
          children: <Widget>[
            _bottomButton(
              p,
              icon: Icons.arrow_back,
              label: '后退',
              enabled: active?.canGoBack == true && hasController,
              onTap: () => _act(id, (c) => c.goBack()),
            ),
            _bottomButton(
              p,
              icon: Icons.arrow_forward,
              label: '前进',
              enabled: active?.canGoForward == true && hasController,
              onTap: () => _act(id, (c) => c.goForward()),
            ),
            _bottomButton(
              p,
              icon: Icons.home_outlined,
              label: '首页',
              enabled: active != null && !active.isHome,
              onTap: _goHomeActive,
            ),
            Expanded(
              // 长按 = 切到上一个标签（0.6.0），点击打开标签页总览（0.7.0 是整页网格）
              child: InkWell(
                onTap: _openGrid,
                onLongPress: () => _switchWindow(-1),
                child: SizedBox(
                  height: 48,
                  child: Column(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: <Widget>[
                      _WindowCountIcon(
                        count: state.count,
                        color: p.textSub,
                        busy: downloading,
                      ),
                      const SizedBox(height: 2),
                      Text(
                        '标签 ${state.count}',
                        style: TextStyle(fontSize: 9.5, color: p.textSub),
                      ),
                    ],
                  ),
                ),
              ),
            ),
            _bottomButton(
              p,
              icon: Icons.close,
              label: '关闭',
              enabled: active != null,
              onTap: () {
                if (active != null) _closeWindow(active.id);
              },
            ),
          ],
        ),
      ),
    );
  }

  void _syncUrlBar(BrowserWindow? active) {
    final expected = active?.url ?? '';
    if (_syncedUrl == expected) return;
    _syncedUrl = expected;
    // 不能在 build 里直接给 TextEditingController.text 赋值：它会 notifyListeners，
    // 触发正在 build 的 TextField 重建。推到帧末再同步。
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || _syncedUrl != expected) return;
      if (_urlCtrl.text != expected) _urlCtrl.text = expected;
    });
  }

  Future<void> _act(
    String? id,
    Future<void> Function(WebViewController controller) action,
  ) async {
    if (id == null) return;
    final controller = _controllers[id];
    if (controller == null) return;
    try {
      await action(controller);
      await _refreshNav(id, controller);
    } catch (_) {
      _toast('操作失败，请重试');
    }
  }

  Future<void> _refreshNav(String id, WebViewController controller) async {
    try {
      final back = await controller.canGoBack();
      final forward = await controller.canGoForward();
      if (!mounted) return;
      _windows.setNavigation(id, canGoBack: back, canGoForward: forward);
    } catch (_) {}
  }

  Future<void> _performLoad(
    String id,
    WebViewController controller,
    Uri uri,
  ) async {
    try {
      await controller.loadRequest(uri);
      await _refreshNav(id, controller);
    } catch (_) {
      if (!mounted) return;
      _windows.setError(id, '页面加载失败，请检查网址后重试');
    }
  }

  /// 把一段输入交给指定窗口：搜索词按当前搜索引擎转地址，网址直接加载。
  void _loadInWindow(String id, String raw) {
    final parsed = normalizeWindowInput(raw);
    if (parsed.isEmpty || parsed.isInvalid) {
      _toast(parsed.message ?? '地址无效');
      return;
    }
    final url = _resolveInput(parsed);
    final controller = _controllers[id];
    if (controller == null) {
      _toast('标签尚未就绪，请稍后再试');
      return;
    }
    final uri = Uri.tryParse(url);
    if (uri == null || (uri.scheme != 'http' && uri.scheme != 'https')) {
      _toast('地址无效');
      return;
    }
    // 在某个标签里导航：它本来就是「进入的标签」，离开的标签由
    // `_onActiveWindowChanged` 统一停声。
    _wakeTab(id);
    _windows.activate(id);
    _windows.markStarted(id, url);
    // 切到目标标签 + 进入网页形态：自己重建一次
    if (mounted) setState(() {});
    unawaited(_performLoad(id, controller, uri));
  }

  void _loadInActive(String raw) {
    final id = _windows.activeId;
    if (id == null) {
      // 没有标签时，地址栏输入等价于「开一个标签并加载它」
      _newWindow(url: raw);
      return;
    }
    _loadInWindow(id, raw);
  }

  String _resolveInput(WindowInput parsed) {
    if (parsed.isSearch) {
      return context
          .read<SettingsState>()
          .searchEngine
          .searchUrl(parsed.searchTerm ?? '');
    }
    return parsed.url ?? '';
  }

  /// 新建标签：默认落在首页；[url] 非空时直接加载该地址。
  void _newWindow({String? url}) {
    final raw = url?.trim() ?? '';
    if (raw.isEmpty) {
      final op = _windows.openBlank();
      if (!op.ok) {
        _toast(op.message ?? '无法新建标签');
        return;
      }
      _urlCtrl.clear();
      _afterOpenTab();
      if (mounted) setState(() {});
      return;
    }
    final parsed = normalizeWindowInput(raw);
    if (parsed.isInvalid) {
      _toast(parsed.message ?? '地址无效');
      return;
    }
    final op = _windows.open(_resolveInput(parsed));
    if (!op.ok) {
      _toast(op.message ?? '无法新建标签');
    } else if (op.reused && op.message != null) {
      _toast(op.message!);
    } else {
      _afterOpenTab();
    }
    if (mounted) setState(() {});
  }

  /// 当前窗口回到首页：清掉地址与标题，WebView 停到 about:blank 等着下一次导航。
  /// 当前标签是否已在收藏里（决定菜单文案）。
  ///
  /// `context.watch` 在 build 里已经订阅了收藏状态；这里用 read 取快照，
  /// 只在 build 时读一次，不影响重建。
  String get _favoriteLabel {
    final w = _windows.active;
    if (w == null || w.isHome || w.url == null) return '收藏本页';
    final fav = context.read<WebFavoritesState>();
    return fav.contains(w.url!) ? '取消收藏' : '收藏本页';
  }

  /// 收藏 / 取消收藏当前标签页（0.7.9）。
  ///
  /// 一个入口覆盖两个方向：`toggle` 自己判断该加还是该删，省掉一处状态判断。
  Future<void> _toggleFavorite() async {
    final w = _windows.active;
    if (w == null || w.isHome || w.url == null || w.url!.isEmpty) {
      _toast('首页没有可收藏的地址');
      return;
    }
    final fav = context.read<WebFavoritesState>();
    final nowFav = await fav.toggle(
      url: w.url!,
      title: w.title ?? '',
      iconUrl: w.iconUrl,
    );
    if (!mounted) return;
    _toast(nowFav ? '已收藏本页' : '已取消收藏');
    setState(() {}); // 菜单文案跟着换（收藏本页 / 取消收藏）
  }

  /// 打开「最近关闭」弹层（0.7.9）。
  Future<void> _showClosedTabs() async {
    final p = paletteOf(context);
    final picked = await showModalBottomSheet<String>(
      context: context,
      backgroundColor: p.surface,
      showDragHandle: true,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx2, setSheet) {
          final items = _windows.closedTabs;
          return SafeArea(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                Padding(
                  padding: const EdgeInsets.fromLTRB(18, 0, 10, 6),
                  child: Row(
                    children: <Widget>[
                      Text('最近关闭',
                          style: TextStyle(
                              fontSize: 15,
                              fontWeight: FontWeight.w700,
                              color: p.text)),
                      const SizedBox(width: 8),
                      Text('${items.length}',
                          style: TextStyle(fontSize: 12, color: p.textFaint)),
                      const Spacer(),
                      if (items.isNotEmpty)
                        TextButton(
                          onPressed: () async {
                            await _windows.clearClosedTabs();
                            if (ctx2.mounted) setSheet(() {});
                          },
                          child: Text('清空',
                              style: TextStyle(fontSize: 12, color: p.textFaint)),
                        ),
                    ],
                  ),
                ),
                if (items.isEmpty)
                  Padding(
                    padding: const EdgeInsets.fromLTRB(18, 6, 18, 26),
                    child: Text('还没有关闭过标签',
                        style: TextStyle(fontSize: 12.5, color: p.textFaint)),
                  )
                else
                  Flexible(
                    child: ListView.builder(
                      shrinkWrap: true,
                      itemCount: items.length,
                      itemBuilder: (_, i) {
                        final t = items[i];
                        return ListTile(
                          dense: true,
                          leading: SiteIcon(
                            url: t.url,
                            iconUrl: t.iconUrl,
                            size: 22,
                            radius: 6,
                          ),
                          title: Text(t.displayTitle,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(fontSize: 13, color: p.text)),
                          subtitle: Text(t.host,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(fontSize: 10.5, color: p.textFaint)),
                          trailing: Icon(Icons.restore, size: 16, color: p.accent),
                          onTap: () => Navigator.of(ctx).pop(t.url),
                        );
                      },
                    ),
                  ),
                const SizedBox(height: 10),
              ],
            ),
          );
        },
      ),
    );
    if (picked == null || !mounted) return;
    // 从栈里取走这条，再按常规路径新建标签
    await _windows.takeClosed(picked);
    if (!mounted) return;
    _newWindow(url: picked);
  }

  void _goHomeActive() {
    final id = _windows.activeId;
    if (id == null) return;
    // 0.7.4：退出网页时把播放器一起收掉（小窗除外——它本来就是「离开页面继续播」）。
    _pauseWindowMedia(id);
    context.read<AppState>().resetPageResources();
    _windows.goHome(id);
    final controller = _controllers[id];
    if (controller != null) {
      unawaited(_reloadOnly(controller, Uri.parse('about:blank')));
    }
    _urlCtrl.clear();
    // 0.7.6：回首页必须**自己**重建一次。
    // 只靠 `context.watch` 会漏（同 `_onActiveWindowChanged` 那处）：
    // `goHome()` 的通知与 `_reloadOnly` 的导航回调挤在同一帧时，
    // 重建被合并掉，界面停在「地址栏 + 空白」——就是用户报的「点首页回不去」。
    if (mounted) setState(() {});
  }

  /// 关闭一个标签。关到 0 个就回到浏览器首页（标签页留着也是空的）。
  ///
  /// 关掉当前标签时由注册表挑相邻的接上（优先右侧，没有则左侧）；
  /// 停声与缩略图由 `_onActiveWindowChanged` 统一处理，这里只管清本标签的快照。
  void _closeWindow(String id) {
    // 0.7.9：关之前留一份快照进「最近关闭」，误关才找得回来。
    // 必须在 close 之前取——关了就拿不到 url / title / iconUrl 了。
    final snapshot = _windows.byId(id);
    if (snapshot != null) unawaited(_windows.rememberClosed(snapshot));
    _forgetTab(id);
    _windows.close(id);
    // 关掉当前标签会换一个活动标签：自己重建一次（见 _onActiveWindowChanged 的说明）
    if (mounted) setState(() {});
    if (_windows.count == 0) {
      // `pop()` 是命令式的：PopScope 的 `canPop: false` 只拦系统返回，不会重复弹确认
      Navigator.of(context).pop();
    }
  }


  void _retryActive() {
    final id = _windows.activeId;
    final controller = id == null ? null : _controllers[id];
    if (id == null || controller == null) return;
    final url = _windows.byId(id)?.url;
    _windows.clearError(id);
    final uri = url == null ? null : Uri.tryParse(url);
    if (uri != null && (uri.scheme == 'http' || uri.scheme == 'https')) {
      _windows.markStarted(id, uri.toString());
      unawaited(_performLoad(id, controller, uri));
    } else {
      unawaited(_reloadOnly(controller));
    }
  }

  Future<void> _reloadOnly(
    WebViewController controller, [
    Uri? target,
  ]) async {
    try {
      if (target != null) {
        await controller.loadRequest(target);
      } else {
        await controller.reload();
      }
    } catch (_) {}
  }

  /// 整组关闭：把组里的标签逐个释放（缩略图与截取方法一并清），再关标签。
  void _closeGroup(String groupId) {
    final groupTabs = _windows.windows
        .where((w) => w.groupId == groupId)
        .toList(growable: false);
    // 0.7.9：整组关闭也逐条入「最近关闭」，与单个关闭、关闭全部一致
    for (final w in groupTabs) {
      unawaited(_windows.rememberClosed(w));
    }
    final ids = groupTabs.map((w) => w.id).toList(growable: false);
    for (final id in ids) {
      _forgetTab(id);
    }
    _windows.closeGroup(groupId);
    // 整组关掉可能把活动标签换走：自己重建一次
    if (mounted) setState(() {});
    if (_windows.count == 0 && mounted) Navigator.of(context).pop();
  }

  /// 收进归档：先记一张缩略图（归档区的卡片要用），再归档。
  Future<void> _archiveTab(String id) async {
    await _captureThumbnail(id);
    if (!mounted) return;
    _windows.archiveTab(id);
    _forgetTab(id);
    logD('Tabs', 'archived $id');
    if (mounted) setState(() {});
  }

  /// 归档区「全部恢复」：逐个取回，只唤醒第一个（其余保持冻结，由预算决定）。
  void _restoreAllArchived() {
    final ids = _windows.archivedWindows.map((w) => w.id).toList();
    for (final id in ids) {
      _windows.unarchiveTab(id);
    }
    if (ids.isNotEmpty) _openTab(ids.first);
    if (mounted) setState(() {});
  }

  /// 归档区「删除全部」：这些标签的页面已经卸了，直接关掉即可。
  void _deleteAllArchived() {
    final ids = _windows.archivedWindows.map((w) => w.id).toList();
    for (final id in ids) {
      _windows.close(id);
      _forgetTab(id);
    }
    if (mounted) setState(() {});
  }

  /// 切到某个标签：冻结的先唤醒，再激活，最后把超出 5 个的活标签冻掉。
  ///
  /// 冻结标签的唤醒是异步的（要重建 WebView 并 reload），但 `activate` 是同步的——
  /// 先把快照标活、再激活，界面立刻切过去，页面在底下重新加载。
  void _openTab(String id) {
    if (_disposed || !mounted) return;
    if (_showGrid) setState(() => _showGrid = false);
    _openRestoredTab(id);
    _windows.activate(id);
    unawaited(_freezeOverflow());
  }

  /// 新建标签后立刻按 LRU 冻掉超额的：新建本身会把活标签数推到 6。
  void _afterOpenTab() {
    unawaited(_freezeOverflow());
  }

  /// 正在跑冻结：防止同一轮被两条路径同时触发。
  bool _freezing = false;

  /// 打开标签页总览。先给当前标签截一张快照，卡片才有图可看。
  Future<void> _openGrid() async {
    final id = _windows.activeId;
    if (id != null) await _captureThumbnail(id);
    if (!mounted) return;
    setState(() => _showGrid = true);
  }

}

/// 底部「窗口」按钮上的角标：数字直接告诉用户现在开了几个。
class _WindowCountIcon extends StatelessWidget {
  const _WindowCountIcon({
    required this.count,
    required this.color,
    this.busy = false,
  });

  final int count;
  final Color color;

  /// 有下载任务在跑：左下角加一个小圆点（0.6.1）。
  final bool busy;

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      width: 26,
      height: 20,
      child: Stack(
        clipBehavior: Clip.none,
        alignment: Alignment.center,
        children: <Widget>[
          Icon(Icons.crop_square, size: 19, color: color),
          Positioned(
            right: -4,
            top: -4,
            child: Container(
              constraints: const BoxConstraints(minWidth: 13, minHeight: 13),
              padding: const EdgeInsets.symmetric(horizontal: 3),
              alignment: Alignment.center,
              decoration: const BoxDecoration(
                color: kAccent,
                borderRadius: BorderRadius.all(Radius.circular(7)),
              ),
              child: Text(
                '$count',
                style: const TextStyle(
                  fontSize: 8.5,
                  height: 1.1,
                  color: Colors.black,
                  fontWeight: FontWeight.w700,
                ),
              ),
            ),
          ),
          if (busy)
            Positioned(
              left: -3,
              bottom: -3,
              child: Container(
                width: 7,
                height: 7,
                decoration: BoxDecoration(
                  color: kAccent,
                  shape: BoxShape.circle,
                  border: Border.all(color: Theme.of(context).canvasColor, width: 1),
                ),
              ),
            ),
        ],
      ),
    );
  }
}

/// 单个窗口的 WebView。控制器由自己创建和持有，关闭时交给页面层统一释放。
class BrowserWindowView extends StatefulWidget {
  const BrowserWindowView({
    super.key,
    required this.windowId,
    required this.initialUrl,
    required this.onControllerReady,
    required this.onControllerReleased,
    required this.onSessionReady,
    required this.onSessionChanged,
    required this.onCaptureReady,
    required this.onCaptureGone,
    required this.onScrollReaderReady,
    required this.onScrollReaderGone,
    required this.onLoaderReady,
    required this.onLoaderGone,
    required this.takeRestoreScroll,
    required this.onLongPressOpen,
    required this.onLongPressToast,
  });

  final String windowId;

  /// 首次创建时加载的地址；后续导航由 controller 驱动，不再因该值变化重载。
  final String? initialUrl;
  final void Function(String id, WebViewController controller) onControllerReady;
  final void Function(String id, WebViewController controller)
      onControllerReleased;

  /// 窗口的能力包建好后登记给父级（顶部角标与抽屉要读它）。
  final void Function(String id, BrowserSession session) onSessionReady;

  /// 本窗口的嗅探结果变了：父级的「⚡」角标与总览卡片要跟着重算。
  final VoidCallback onSessionChanged;

  /// 标签 view 建好时把「截一张缩略图」的方法登记给父级：切走标签、进标签页总览时
  /// 父级靠它要快照。取不到（WebView 不在树上 / 尺寸为 0）时返回 null，
  /// 卡片退化成主色首字。
  final void Function(String id, Future<ui.Image?> Function() capture)
      onCaptureReady;

  /// 标签 view 销毁时注销，避免父级向一个已卸载的 WebView 要图。
  final void Function(String id) onCaptureGone;

  /// 登记「读页面滚动位置」的方法：冻结 / 切走时父级记一次。
  final void Function(String id, Future<double?> Function() read)
      onScrollReaderReady;

  /// 同上，view 销毁时注销。
  final void Function(String id) onScrollReaderGone;

  /// 登记「按快照里的地址重新加载」的方法（唤醒时父级调它）。
  final void Function(String id, Future<void> Function() load) onLoaderReady;

  /// 同上，view 销毁时注销。
  final void Function(String id) onLoaderGone;

  /// 长按菜单「新标签打开」（0.7.10）：交给父级开标签，
  /// 满额 / 复用已有标签这些规则都在父级的 `_newWindow` 里。
  final void Function(String url) onLongPressOpen;

  /// 长按菜单的轻提示（复制成功等）。
  final void Function(String message) onLongPressToast;

  /// 取走「唤醒后要滚回的位置」。父级持有这份数据，**由 view 主动来取**：
  /// `IndexedStack` 会复用旧 State，`widget.restoreScrollY` 这种一次性参数
  /// 在重建时不会刷新到已经存在的实例里（只会停在 null）。
  final double? Function() takeRestoreScroll;

  @override
  State<BrowserWindowView> createState() => _BrowserWindowViewState();
}

class _BrowserWindowViewState extends State<BrowserWindowView> {
  late final WebViewController _controller;
  late final WindowsState _windows;
  late final AppState _app;

  /// 本窗口自己的嗅探状态与能力包：与主界面、其它窗口互不可见。
  late final SniffStore _store;
  late final BrowserSession _session;
  Color? _appliedWebBg;
  bool _disposed = false;

  /// 缩略图用的重绘边界。可行性见 `docs/SPECS/v0.7.0-tab-thumbnails.md`：
  /// `toImage()` 能截到 WebView 的纹理层，离屏时也一样。
  final GlobalKey _previewKey = GlobalKey();
  bool _capturing = false;

  /// 这份滚动位置是否已经用过一次：同一个 view 只恢复一次，
  /// 之后用户自己翻页不该被拽回去。
  bool _restoredOnce = false;

  /// 长按 `<video>` 浮标（0.7.10）：标签页与主界面能力对等。
  /// 只存地址与来源页，播不播由用户点一下决定。
  String? _floatUrl;
  String _floatPage = '';
  String _floatTitle = '';

  /// 所有平台回调统一先过这个门：窗口已关闭或页面已销毁时，晚到的回调
  /// 不许再把状态写回一个已经不存在的窗口。
  bool get _alive =>
      !_disposed && mounted && _windows.byId(widget.windowId) != null;

  @override
  void initState() {
    super.initState();
    _windows = context.read<WindowsState>();
    _app = context.read<AppState>();
    _store = SniffStore(label: widget.windowId);
    _controller = _buildController();
    widget.onControllerReady(widget.windowId, _controller);

    // 四个通道 + 注入 + 嗅探状态：与主界面同一套实现，只是 store 各一份
    _session = BrowserSession.attach(
      id: widget.windowId,
      controller: _controller,
      store: _store,
      handlers: SessionHandlers(
        onChanged: () {
          if (mounted) setState(() {});
          widget.onSessionChanged();
        },
        onPlayerMessage: _onPlayerMessage,
        // 0.7.10：补上 0.6.0「能力对等」漏掉的一条——标签页里长按视频
        // 以前不出浮标（主界面有、标签页没有），现在两处一致。
        onFloatMessage: _onFloatMessage,
        onClickEvent: _onClickEvent,
        onBlank: _onBlank,
        onAttach: _onAttach,
        onLongPress: _showLongPressMenu,
      ),
    );
    _app.browserHost.register(_session);
    widget.onSessionReady(widget.windowId, _session);
    widget.onCaptureReady(widget.windowId, captureThumbnail);
    widget.onScrollReaderReady(widget.windowId, readScrollY);
    widget.onLoaderReady(widget.windowId, reloadFromSnapshot);
    final url = widget.initialUrl;
    if (url != null && url.isNotEmpty) unawaited(_load(Uri.tryParse(url)));
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final p = paletteOf(context);
    if (_appliedWebBg != p.webBg) {
      _appliedWebBg = p.webBg;
      _controller.setBackgroundColor(p.webBg);
    }
  }

  @override
  void dispose() {
    _disposed = true;
    widget.onCaptureGone(widget.windowId);
    widget.onScrollReaderGone(widget.windowId);
    widget.onLoaderGone(widget.windowId);
    _app.browserHost.unregister(widget.windowId);
    widget.onControllerReleased(widget.windowId, _controller);
    super.dispose();
  }

  WebViewController _buildController() {
    final controller = WebViewController()
      ..setJavaScriptMode(JavaScriptMode.unrestricted)
      ..setBackgroundColor(AppPalette.dark.webBg)
      ..setNavigationDelegate(
        NavigationDelegate(
          onNavigationRequest: (request) {
            if (_disposed) return NavigationDecision.prevent;
            final url = request.url;
            // about:blank 是关闭标签 / 回首页时卸载页面用的，必须放行
            if (url == _kBlank ||
                url.startsWith('http://') ||
                url.startsWith('https://')) {
              return NavigationDecision.navigate;
            }
            // 标签页里不把深链交给系统应用：切出去再回来容易造成状态错乱
            return NavigationDecision.prevent;
          },
          onPageStarted: (url) {
            if (_isBlank(url)) return;
            // 只清本窗口：其它窗口的列表属于各自的 session
            _store.resetPage();
            if (_alive) _windows.markStarted(widget.windowId, url);
            unawaited(_inject());
          },
          onProgress: (progress) {
            if (!_alive) return;
            final next = (progress / 100).clamp(0.0, 1.0).toDouble();
            final current = _windows.byId(widget.windowId)?.progress ?? 0;
            // 与主界面一致：进度每变化 2% 才刷新，避免整页高频重建
            if ((next - current).abs() < 0.02 && next < 1.0) return;
            _windows.setProgress(widget.windowId, next);
          },
          onPageFinished: (url) async {
            // 回首页时会把窗口载到 about:blank：不能拿它覆盖「首页」状态
            if (_isBlank(url) || !_alive) return;
            String? title;
            try {
              title = await _controller.getTitle();
            } catch (_) {}
            if (!_alive) return;
            _windows.markFinished(widget.windowId, title);
            await _refreshNav();
            await _recordHistory(url, title);
            unawaited(_inject());
            unawaited(_syncIconFromJs());
            // 唤醒重建的标签：页面加载完再滚回原位
            unawaited(_restoreScrollIfAny());
          },
          onUrlChange: (change) {
            final url = change.url;
            if (url == null || _isBlank(url) || !_alive) return;
            _windows.setUrl(widget.windowId, url);
            // SPA 用 pushState 换地址时不触发 onPageFinished，补读一次标题
            unawaited(_syncTitleFromJs());
          },
          onWebResourceError: (error) {
            if (!_alive || error.isForMainFrame != true) return;
            final raw = error.description.trim();
            final brief = raw.length > 80 ? '${raw.substring(0, 80)}…' : raw;
            _windows.setError(
              widget.windowId,
              brief.isEmpty ? '页面加载失败' : '页面加载失败：$brief',
            );
          },
        ),
      );

    final platform = controller.platform;
    if (platform is AndroidWebViewController) {
      platform.setMediaPlaybackRequiresUserGesture(false);
      platform.setAllowFileAccess(false);
    }
    return controller;
  }

  /// 轻提示统一走 AppState（与本页父级同一个出口）。
  void _toast(String message) {
    if (!mounted) return;
    context.read<AppState>().showToast(message);
  }

  static const String _kBlank = 'about:blank';


  bool _isBlank(String? url) => url == null || url.isEmpty || url == _kBlank;

  Future<void> _load(Uri? uri) async {
    if (uri == null || (uri.scheme != 'http' && uri.scheme != 'https')) {
      if (_alive) {
        _windows.setError(widget.windowId, '地址无效，请重新输入');
      }
      return;
    }
    if (_alive) _windows.markStarted(widget.windowId, uri.toString());
    try {
      await _controller.loadRequest(uri);
      await _refreshNav();
    } catch (_) {
      if (_alive) {
        _windows.setError(widget.windowId, '页面加载失败，请检查网址后重试');
      }
    }
  }

  Future<void> _refreshNav() async {
    try {
      final back = await _controller.canGoBack();
      final forward = await _controller.canGoForward();
      if (!_alive) return;
      _windows.setNavigation(
        widget.windowId,
        canGoBack: back,
        canGoForward: forward,
      );
    } catch (_) {}
  }

  /// 标题同步的第二条路：`getTitle()` 只在 onPageFinished 触发，
  /// 单页应用换路由时标题变了却不会回调，这里用 `document.title` 补一次。
  Future<void> _syncTitleFromJs() async {
    try {
      final result =
          await _controller.runJavaScriptReturningResult('document.title');
      if (!_alive) return;
      var title = result.toString().trim();
      // Android 的 evaluateJavascript 会返回带引号的 JSON 字符串
      if (title.length >= 2 && title.startsWith('"') && title.endsWith('"')) {
        title = title.substring(1, title.length - 1);
      }
      if (title.isNotEmpty && title != 'null' && title != 'undefined') {
        _windows.setTitle(widget.windowId, title);
      }
    } catch (_) {}
  }

  Future<void> _recordHistory(String url, String? title) async {
    if (!url.startsWith('http') || !mounted) return;
    try {
      await context.read<HistoryState>().add(url, title ?? '');
    } catch (_) {}
  }

  @override
  Widget build(BuildContext context) {
    final p = paletteOf(context);
    return RepaintBoundary(
      key: _previewKey,
      child: Stack(
        children: <Widget>[
          WebViewWidget(controller: _controller),
          // 0.7.10：长按 <video> 的「用 Nerelict 打开」浮标（与主界面对等）
          if (_floatUrl != null)
            Positioned(
              right: 14,
              bottom: 18,
              child: Material(
                color: Colors.transparent,
                elevation: 6,
                borderRadius: BorderRadius.circular(24),
                child: InkWell(
                  borderRadius: BorderRadius.circular(24),
                  onTap: _openFloatPlayer,
                  child: Container(
                    padding: const EdgeInsets.symmetric(
                        horizontal: 14, vertical: 10),
                    decoration: BoxDecoration(
                      color: p.isCyber ? p.surfaceAlt : const Color(0xFF172033),
                      borderRadius: BorderRadius.circular(24),
                      border: Border.all(color: p.accent.withValues(alpha: 0.5)),
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: <Widget>[
                        Icon(Icons.play_circle_fill, size: 18, color: p.accent),
                        const SizedBox(width: 6),
                        Text('用 Nerelict 打开',
                            style: TextStyle(
                              fontSize: 12.5,
                              fontWeight: FontWeight.w600,
                              color: p.isCyber ? p.accent : Colors.white,
                            )),
                        const SizedBox(width: 6),
                        InkWell(
                          borderRadius: BorderRadius.circular(12),
                          onTap: () => setState(() => _floatUrl = null),
                          child: Padding(
                            padding: const EdgeInsets.all(2),
                            child: Icon(Icons.close,
                                size: 14,
                                color: Colors.white.withValues(alpha: 0.6)),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }

  /// 截一张本窗口的缩略图交给父级。
  ///
  /// 只在父级主动要（切走标签 / 进总览）时截，不做后台轮询；截图失败一律回 null，
  /// 卡片走降级路径——一张图不该让标签页崩掉。
  Future<ui.Image?> captureThumbnail() async {
    if (_capturing || _disposed) return null;
    _capturing = true;
    try {
      final boundary = _previewKey.currentContext?.findRenderObject()
          as RenderRepaintBoundary?;
      if (boundary == null || boundary.size.isEmpty) return null;
      // 卡片宽约 160dp，0.5 倍足够清晰，单张 PNG 在 100KB 以内
      return await boundary.toImage(pixelRatio: 0.5);
    } catch (_) {
      return null;
    } finally {
      _capturing = false;
    }
  }

  /// 按窗口快照里的地址重新加载一次（唤醒冻结标签时用）。
  ///
  /// 没地址（首页标签）就什么都不做——首页是 UI 画的，没有可加载的东西。
  Future<void> reloadFromSnapshot() async {
    if (_disposed) return;
    final url = _windows.byId(widget.windowId)?.url;
    if (url == null || !url.startsWith('http')) return;
    await _load(Uri.parse(url));
  }

  /// 读当前页面的滚动位置（`window.scrollY`）。
  ///
  /// 读不到就返回 null，让父级保留旧值——记成 0 会把用户原来的位置抹掉。
  Future<double?> readScrollY() async {
    try {
      final raw = await _controller.runJavaScriptReturningResult(kReadScrollJs);
      final text = raw.toString().replaceAll('"', '').trim();
      final value = double.tryParse(text);
      logD('Tabs', 'read scroll ${widget.windowId} -> $value (raw=$text)');
      return value;
    } catch (e) {
      logD('Tabs', 'read scroll ${widget.windowId} failed: $e');
      return null;
    }
  }

  /// 唤醒后滚回切走时的位置。
  ///
  /// 页面刚 reload 时可能还没长到目标高度，滚不动；所以等一帧后再试一次。
  Future<void> _restoreScrollIfAny() async {
    if (_restoredOnce) return;
    final target = widget.takeRestoreScroll();
    logD('Tabs', 'restore scroll ${widget.windowId} target=$target');
    if (target == null || target <= 0) return;
    // 同一个 view 只恢复一次：之后用户自己翻页不该被拽回来
    _restoredOnce = true;
    final js = kRestoreScrollJs(target);
    for (final delay in const <int>[0, 320]) {
      if (delay > 0) {
        await Future<void>.delayed(Duration(milliseconds: delay));
      }
      if (_disposed || !_alive) return;
      try {
        await _controller.runJavaScript(js);
      } catch (_) {
        return;
      }
    }
    logD('Tabs', 'restored scroll ${widget.windowId} -> ${target.toStringAsFixed(0)}');
  }

  /// 读页面声明的站点图标，记进窗口快照（标签卡片用）。
  Future<void> _syncIconFromJs() async {
    try {
      final raw =
          await _controller.runJavaScriptReturningResult(kPageIconJs);
      final text = raw.toString().replaceAll('"', '').trim();
      if (!_alive) return;
      if (text.startsWith('http') || text.startsWith('//')) {
        _windows.setIconUrl(widget.windowId, text);
      }
    } catch (_) {}
  }

  // ---- 注入与消息 ----

  Future<void> _inject() async {
    if (!_alive) return;
    final capture = context.read<SettingsState>().clickCapture;
    await _session.inject(
      clickCapture: capture,
      longPress: context.read<SettingsState>().longPressMenu,
    );
  }

  /// `PlayerChannel`：页面里的 <video> 可播放 → 与主界面同一套自动接管开关。
  Future<void> _onPlayerMessage(String raw) async {
    if (!_alive) return;
    final settings = context.read<SettingsState>();
    if (!settings.autoTakeover) return;
    if (_app.player != null) return;
    final closedAt = _app.playerClosedAt;
    if (closedAt != null &&
        DateTime.now().difference(closedAt) < const Duration(seconds: 10)) {
      return;
    }
    try {
      final data = jsonDecode(raw) as Map<String, dynamic>;
      final url = (data['url'] as String?)?.trim() ?? '';
      if (url.isEmpty || !url.startsWith('http')) return;
      _openPlayer(url, (data['title'] as String?) ?? '');
    } catch (_) {}
  }

  /// 点击捕获：m3u8 / 分片进本窗口列表（store 已收），浮层命中直接起播。
  void _onClickEvent(ClickSniffEvent event) {
    if (!_alive) return;
    final settings = context.read<SettingsState>();
    // 与主界面同一条规则：开关关掉后，已注入的脚本仍在当前页里跑，这里要挡掉
    if (!settings.clickCapture) return;
    switch (event.type) {
      case ClickEventType.hit:
        if (AdFilter.isAdUrl(event.url)) return;
        if (event.isOverlay && !settings.autoTakeover) {
          // 自动接管关着：不打断浏览，浮层播放这类明确命中给一次轻提示
          _toast('已捕获浮层视频，点顶部「⚡」可播放');
          return;
        }
        if (settings.autoTakeover) _openPlayer(event.url, event.title);
        break;
      case ClickEventType.mse:
        _toast('页面用 MSE 播放，直链不可见');
        break;
      default:
        break;
    }
  }

  void _openPlayer(String url, String title) {
    final w = _windows.byId(widget.windowId);
    _app.openPlayer(
      url: url,
      title: title.isEmpty ? (w?.title ?? '') : title,
      referer: w?.url,
    );
  }

  /// `target=_blank`：开新窗口；满了就在本窗口打开并提示。
  Future<void> _onBlank(String url) async {
    if (!_alive) return;
    final op = _windows.open(url);
    if (!op.ok) {
      _toast(op.message ?? '无法打开新标签');
      unawaited(_controller.loadRequest(Uri.parse(url)));
      return;
    }
    _toast(op.reused ? '该地址已在标签里打开' : '已在新标签打开');
  }

  /// 附件直链：进下载任务，不在窗口里渲染。
  /// `FloatChannel`：长按网页里的 `<video>`（0.7.10 补的 0.6.0 能力对等）。
  void _onFloatMessage(String raw) {
    if (_disposed || !_alive) return;
    try {
      final data = jsonDecode(raw) as Map<String, dynamic>;
      final url = (data['url'] as String?)?.trim() ?? '';
      if (url.isEmpty || !url.startsWith('http')) return;
      if (mounted) {
        setState(() {
          _floatUrl = url;
          _floatPage = (data['page'] as String?) ?? '';
          _floatTitle = (data['title'] as String?) ?? '';
        });
      }
    } catch (_) {}
  }

  /// 点浮标：把这个视频交给 Nerelict 播放器（与主界面同一条路）。
  Future<void> _openFloatPlayer() async {
    final url = _floatUrl;
    if (url == null || !mounted) return;
    final page = _floatPage;
    final title = _floatTitle;
    setState(() => _floatUrl = null);
    _app.selectResource(url);
    try {
      await _controller.runJavaScript(kPauseWebVideosJs);
    } catch (_) {}
    if (_disposed || !_alive || !mounted) return;
    _app.openPlayer(
      url: url,
      title: title,
      referer: page.startsWith('http') ? page : null,
    );
  }

  /// 长按链接 / 图片的菜单（0.7.10）。
  ///
  /// 与主界面同一套三档：新标签打开 / 复制 / 下载。
  /// 只在命中 `a[href]` / `img` 时才弹——长按文字由 JS 侧放行，走原生选择。
  Future<void> _showLongPressMenu(LongPressEvent event) async {
    if (_disposed || !_alive || !mounted) return;
    final p = paletteOf(context);
    final isLink = event.isLink;
    final action = await showModalBottomSheet<String>(
      context: context,
      backgroundColor: p.surface,
      showDragHandle: true,
      builder: (ctx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            Padding(
              padding: const EdgeInsets.fromLTRB(18, 0, 18, 8),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Text(
                    event.displayLabel,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 13.5,
                      fontWeight: FontWeight.w600,
                      color: p.text,
                    ),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    event.url,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: 11, color: p.textFaint),
                  ),
                ],
              ),
            ),
            Divider(height: 1, color: p.border),
            ListTile(
              leading: Icon(Icons.open_in_new, size: 20, color: p.accent),
              title: Text(isLink ? '新标签打开' : '新标签打开图片',
                  style: TextStyle(fontSize: 14, color: p.text)),
              onTap: () => Navigator.of(ctx).pop('open'),
            ),
            ListTile(
              leading: Icon(Icons.copy_outlined, size: 20, color: p.accent),
              title: Text(isLink ? '复制链接' : '复制图片地址',
                  style: TextStyle(fontSize: 14, color: p.text)),
              onTap: () => Navigator.of(ctx).pop('copy'),
            ),
            ListTile(
              leading: Icon(Icons.download_outlined, size: 20, color: p.accent),
              title: Text('下载',
                  style: TextStyle(fontSize: 14, color: p.text)),
              onTap: () => Navigator.of(ctx).pop('download'),
            ),
            const SizedBox(height: 8),
          ],
        ),
      ),
    );
    if (_disposed || !_alive || !mounted || action == null) return;
    switch (action) {
      case 'open':
        // 交给父级开新标签：满额、复用已有标签等规则都在 `_newWindow` 里
        widget.onLongPressOpen(event.url);
        break;
      case 'copy':
        await Clipboard.setData(ClipboardData(text: event.url));
        if (mounted) widget.onLongPressToast('已复制到剪贴板');
        break;
      case 'download':
        await _onAttach(event.url, event.text);
        break;
    }
  }

  Future<void> _onAttach(String url, String title) async {
    if (!_alive) return;
    final name = attachmentFileName(url, title: title);
    final w = _windows.byId(widget.windowId);
    _app.startDownload(url: url, title: name, referer: w?.url);
    _toast('已加入下载：$name');
  }
}

class _EmptyWindowsView extends StatelessWidget {
  const _EmptyWindowsView({required this.onNew});

  final VoidCallback onNew;

  @override
  Widget build(BuildContext context) {
    final p = paletteOf(context);
    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          Icon(Icons.tab, size: 48, color: p.textFaint),
          const SizedBox(height: 16),
          Text('没有打开的标签',
              style: TextStyle(color: p.textSub, fontSize: 14)),
          const SizedBox(height: 8),
          Text('每个标签独立加载网址，互不干扰',
              style: TextStyle(color: p.textFaint, fontSize: 12)),
          const SizedBox(height: 20),
          FilledButton.icon(
            onPressed: onNew,
            icon: const Icon(Icons.add),
            label: const Text('新建标签'),
          ),
        ],
      ),
    );
  }
}

class _WindowErrorView extends StatelessWidget {
  const _WindowErrorView({
    required this.message,
    required this.onRetry,
    required this.onNewUrl,
  });

  final String message;
  final VoidCallback onRetry;
  final VoidCallback onNewUrl;

  @override
  Widget build(BuildContext context) {
    final p = paletteOf(context);
    return Container(
      color: p.bg,
      alignment: Alignment.center,
      padding: const EdgeInsets.all(24),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          Icon(Icons.error_outline, size: 42, color: p.textFaint),
          const SizedBox(height: 14),
          Text(
            message,
            textAlign: TextAlign.center,
            style: TextStyle(color: p.textSub, fontSize: 13),
          ),
          const SizedBox(height: 18),
          Row(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              FilledButton(onPressed: onRetry, child: const Text('重试')),
              const SizedBox(width: 10),
              OutlinedButton(
                  onPressed: onNewUrl, child: const Text('回到首页')),
            ],
          ),
        ],
      ),
    );
  }
}

/// 读页面滚动位置。
///
/// 只读 `window.scrollY` 不够：相当一部分站点（含 bing 移动版）把内容放在
/// `documentElement` 或独立的滚动容器里，`window.scrollY` 一直是 0。
/// 这里取「三处里最大的那个」，读不到就是 0。
const String kReadScrollJs = r'''
(function () {
  try {
    var d = document.documentElement;
    var b = document.body;
    var best = Math.max(
      window.scrollY || 0,
      (d && d.scrollTop) || 0,
      (b && b.scrollTop) || 0
    );
    // 内层滚动容器：取屏内可见、可滚动元素里滚得最远的那个
    try {
      var all = document.querySelectorAll('div,main,section,article');
      for (var i = 0; i < all.length; i++) {
        var e = all[i];
        if (e.scrollTop > best && e.clientHeight > 200 &&
            e.scrollHeight > e.clientHeight + 40) {
          best = e.scrollTop;
        }
      }
    } catch (e2) {}
    return Math.round(best);
  } catch (e) {
    return 0;
  }
})();
''';

/// 滚回 [y]。与 [kReadScrollJs] 对应：window 滚不动时找内层容器一起设。
String kRestoreScrollJs(double y) {
  final v = y.toStringAsFixed(0);
  return '''
(function () {
  var y = $v;
  try { window.scrollTo(0, y); } catch (e) {}
  try { document.documentElement.scrollTop = y; } catch (e) {}
  try { document.body.scrollTop = y; } catch (e) {}
  try {
    var all = document.querySelectorAll('div,main,section,article');
    for (var i = 0; i < all.length; i++) {
      var el = all[i];
      if (el.clientHeight > 200 && el.scrollHeight > y + 40) {
        el.scrollTop = y;
      }
    }
  } catch (e) {}
})();
''';
}
