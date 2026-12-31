/// 浏览器标签页（0.7.0 起“多窗口”就是“多标签页”）：一次会话里可以开多个独立 WebView。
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
/// 顶部一条地址栏 + 右上角“方框数字 + ⋮”（0.8.0 删掉底部工具条），
/// 标签总览是盖在页面之上的整页网格，页面本身留在 `IndexedStack` 里不卸载（0.8.1）。
/// 新建标签直接落在首页（同一张完整首页），而不是先弹一个要网址的对话框。
///
/// 0.8.1 收口：
/// - 不再自己挂 `PopScope`：注册成 `AppState` 的返回拦截器，由根路由统一调度
///   （同一路由里两个 `PopScope` 会把一次返回各处理一遍）；
/// - 总览用 `Stack` 盖在页面上而不是替换整棵 `body`，进出总览不 reload、
///   不丢滚动与表单；进总览时暂停活动标签的网页媒体；
/// - 删掉“回到浏览器”菜单项：根路由下没有浏览器可回，那一项点了没反应。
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
import '../models/media_format_hint.dart';
import '../models/sniffed_media.dart';

import '../services/ad_filter.dart';
import '../services/app_log.dart';
import '../services/back_router.dart';
import '../services/browser_session.dart';
import '../services/webview_early_hooks.dart';
import '../services/click_sniff.dart';
import '../services/click_sniff_js.dart';
import '../services/player_probe_js.dart';
import '../services/playback_guard_js.dart';
import '../services/session_policy.dart';
import '../services/home_actions.dart';
import '../services/log_fingerprint.dart';
import '../services/long_press.dart';
import '../services/page_cookie_probe.dart';
import '../services/playlist.dart';
import '../services/open_external.dart';
import '../services/sniff_store.dart';
import '../services/sniffer_js.dart';
import '../services/tab_freeze.dart';
import '../services/takeover_arbiter.dart';
import '../services/user_agent.dart';
import '../services/web_load_guard.dart';
import '../state/app_state.dart';
import '../state/history_state.dart';
import '../state/settings_state.dart';
import '../state/web_favorites_state.dart';
import '../state/windows_state.dart';
import 'app_theme.dart';
import 'browser_home_view.dart';
import 'download_tasks_page.dart';
import 'motion/motion.dart';
import 'files_tab.dart';
import 'neon_progress_bar.dart';
import 'site_icon.dart';
import 'sniff_sheet.dart';
import 'history_page.dart';
import 'tab_grid.dart';
import 'widgets/tab_count_button.dart';
import 'tab_page_view.dart';
import 'web_favorites_page.dart';
import 'settings_tab.dart';
import 'widgets/app_menu.dart';

typedef _WindowPageLoad = Future<void> Function(
  Uri uri, {
  bool autoScheme,
});

/// 标签浏览器的宿主（0.8.0 起全应用只有这一份）。
///
/// 0.7.x 时主界面（`browser_tab.dart`）与标签页各有各的 WebView 与页面逻辑；
/// 0.8.0 把主界面也变成标签后，两边共用这一个组件——**标签状态由应用级
/// `WindowsState` 持有**，这里不建 Provider，也不再有“进入 / 离开标签页”的语义。
///
/// 0.8.1：返回键不再由这里挂 `PopScope`，改为向 `AppState` 登记拦截器。
/// 0.8.4：切换器是独立路由（`_openGrid` push），不再有“进来先看总览”这种初值。
class TabBrowserHost extends StatelessWidget {
  const TabBrowserHost({super.key});

  @override
  Widget build(BuildContext context) => const _BrowserWindowsView();
}

/// 从同组清单里选真正带精确鉴权头的候选（见 [SniffStore.preferredPlaybackFor]），
/// 并打印每个候选的 URL 尾段 / 来源 / 观测序 / 精确头指纹，便于核对选择结果。
({SniffedMedia item, SniffPlaybackCandidate candidate}) _pickPlaybackCandidate(
  SniffStore store,
  SniffedMedia media,
  String where,
) {
  final picked = store.preferredPlaybackFor(media);
  final item = picked?.item ?? media;
  final candidate = picked?.candidate ?? item.pickPlaybackSource();
  logD(
    'Sniff',
    'pick[$where] host=${Uri.tryParse(candidate.url)?.host ?? ""} '
        'tail=${candidate.tail} from=${candidate.source} '
        'headers=${describeHeadersForLog(candidate.headers)} '
        'candidates=${item.debugCandidateSummary()}'
        '${identical(item, media) ? "" : " crossItem=1"}',
  );
  return (item: item, candidate: candidate);
}

class _BrowserWindowsView extends StatefulWidget {
  const _BrowserWindowsView();

  @override
  State<_BrowserWindowsView> createState() => _BrowserWindowsViewState();
}

class _BrowserWindowsViewState extends State<_BrowserWindowsView>
    with WidgetsBindingObserver {
  late final WindowsState _windows;

  /// 应用级状态：返回拦截器的登记与注销都走它（0.8.1）。
  late final AppState _app;

  /// 标签 id → controller。控制条的前进 / 后退 / 刷新按活动标签从这里取。
  final Map<String, WebViewController> _controllers =
      <String, WebViewController>{};

  /// 每个标签的能力包（嗅探列表 + 四个通道）。标签 view 建好之后登记进来，
  /// 顶部“⚡”角标与抽屉都从这里读。
  final Map<String, BrowserSession> _sessions = <String, BrowserSession>{};

  /// 已释放的 controller，按对象身份去重：同一个窗口可能被 view 与页面兜底路径
  /// 同时要求释放，重复卸载 `about:blank` 是无意义甚至会抛异常的。
  final Set<WebViewController> _released = <WebViewController>{};

  final TextEditingController _urlCtrl = TextEditingController();
  final FocusNode _urlFocus = FocusNode();
  String? _syncedUrl;
  bool _editingAddress = false;
  bool _disposed = false;
  bool _initialOpened = false;

  /// 上一次看到的活动标签 id：活动标签一变，就给离开的那个标签注入暂停脚本（0.6.1）。
  String? _lastActiveId;

  /// 标签 id → 切走时截下的缩略图（0.7.0）。标签关掉时一并释放。
  final Map<String, ui.Image> _thumbnails = <String, ui.Image>{};

  /// 切换器是不是已经 push 上去了（0.8.4）。
  ///
  /// 它是**路由**，不是页面内状态：`_gridOpen` 只用来防止重复打开，
  /// 以及让 [_closeGrid] 在没有路由时不去 pop 根路由（那会把整屏弹掉）。
  bool _gridOpen = false;

  /// 缩略图、会话就绪、嗅探结果这类变化只有宿主自己知道，`WindowsState` 与
  /// `AppState` 都不会通知：切换器是路由（`builder` 只跑一次）、嗅探面板只监听
  /// `AppState`——不额外 tick，一个会停在打开那一刻的图，一个列表压根不动。
  final _HostTicker _hostTicker = _HostTicker();

  late final SettingsState _settings;

  /// 页面被切换器 / 设置 / 文件等路由盖住，或应用进入后台时，不属于可见页。
  int _routeCoverDepth = 0;
  bool _appVisible = true;

  /// 切换器路由内容的重建源：标签增删 / 分组归档 / 缩略图 / 嗅探角标 / 自动归档开关。
  ///
  /// **刻意不挂 `AppState`**：它每秒会被下载进度通知好几次，挂上去等于让切换器
  /// 跟着 8Hz 重建（`files_tab.dart` 踩过同一个坑）。嗅探条数变化走
  /// `onSessionChanged` 里的 `_hostTicker.tick()`，粒度刚好。
  late final Listenable _gridListenable =
      Listenable.merge(<Listenable>[_windows, _settings, _hostTicker]);

  /// 标签 id → 标签 view 登记的“截一张缩略图”方法。
  final Map<String, Future<ui.Image?> Function()> _capturers =
      <String, Future<ui.Image?> Function()>{};

  /// 标签 id → 读取页面滚动位置的方法（冻结 / 切走时记一次）。
  final Map<String, Future<double?> Function()> _scrollReaders =
      <String, Future<double?> Function()>{};

  /// 标签 id → 错误卡片上的“重试”（0.8.0：卡片在父级画，重试在 view 里做）。
  final Map<String, void Function()> _retriers = <String, void Function()>{};
  final Map<String, void Function()?> _httpRetriers =
      <String, void Function()?>{};

  /// 标签 id → “重新加载快照里的地址”的方法。
  ///
  /// 唤醒时不能指望 view 重跑 `initState`：`IndexedStack` 会复用旧 State，
  /// 所以由父级显式让它加载一次。
  final Map<String, Future<void> Function()> _loaders =
      <String, Future<void> Function()>{};

  /// 标签 id → 由宿主把指定地址交给该标签加载的方法（地址栏 / 跨域候选）。
  final Map<String, _WindowPageLoad> _pageLoaders = <String, _WindowPageLoad>{};

  /// 标签 id → 唤醒后要滚回的位置。view 重建时取走，只消费一次。
  final Map<String, double> _restoreScroll = <String, double>{};

  @override
  void initState() {
    super.initState();
    _windows = context.read<WindowsState>();
    _app = context.read<AppState>();
    _settings = context.read<SettingsState>();
    WidgetsBinding.instance.addObserver(this);
    _settings.addListener(_onSettingsChanged);
    // 切窗口的路径不止一条：点卡片、长按“窗口”、点“+”新建、`target=_blank`
    // 开新标签、在某个标签里导航……逐个入口加暂停都会漏（0.6.1 真机验证时
    // “点 + 新建”就没停声）。统一收口在这里：活动窗口换了就停掉离开的那个。
    _windows.addListener(_onActiveWindowChanged);
    // 0.8.1：返回交给根路由统一调度。这里只登记“页面层”的能力
    // （收总览 / 退网页 / 回首页），不再自挂 `PopScope`。
    _app.addBackInterceptor(_handlePageBack);
    // 0.8.2：输入框失焦后要补一次地址同步——有焦点时 `_syncUrlBar` 会让路
    // 给用户正在输入的内容，那期间页面跳过来的地址得在失焦这一帧补上。
    _urlFocus.addListener(_onUrlFocusChanged);
    // 放在首帧之后：`open()` / `openBlank()` 会 notifyListeners，
    // 不能在 build 阶段改状态
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      if (!mounted || _initialOpened) return;
      _initialOpened = true;
      // 0.7.2：先等盘上的标签读完，再决定要不要新建。
      // 读取是异步的（shared_preferences），不等就会在空列表上抢先生成一个，
      // 结果是“恢复出来的 N 个 + 多出来一个首页标签”。
      await _windows.ensureRestored();
      if (!mounted) return;
      // 0.7.0：标签状态在应用级，上次留下的标签还在。只有一个标签都没有时才新建——
      // 否则每次进来都多一个，旧标签的 WebView 反而被挤掉。
      if (_windows.count == 0) {
        // 没有可接管的地址就开一个首页标签，用户进来就有地方输入
        _newWindow();
      } else {
        // 0.7.2 冷启动恢复：标签都还在，但只有当前那个有资格立刻建 WebView。
        // 其余的保持冻结——一进来就并发建 5 个 WebView 既慢又费内存，
        // 用户点哪个再建哪个。
        _keepRecentLive();
        final active = _windows.active;
        if (active != null && !active.isHome && active.isFrozen) {
          _wakeTab(active.id);
        }
      }
      _lastActiveId = _windows.activeId;
      // 0.7.3：进来时按闲置规则收一次（默认 7 天；设置里可以关）
      _runAutoArchive();
      // 0.7.9：把盘上的“最近关闭”读进来（失败当空表，不阻塞）
      unawaited(_windows.loadClosedTabs());
    });
  }

  /// 按闲置规则归档（0.7.3）。只收“很久没动”的、不属于任何组的、非当前标签。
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
  /// “有资格”——真建 5 个 WebView 要几秒，用户多半只会看当前这一个。
  /// 冷启动只保活 [kColdStartLive] 个：活动标签 + 最近用过的两个。
  ///
  /// 真正的预算在恢复那一刻就生效了（`TabCodec.applyLiveBudget(budget: kColdStartLive)`，
  /// 见 `windows_state.dart`）；这里只做兜底，防止恢复路径之外的调用把它撑大。
  void _keepRecentLive() {
    final activeId = _windows.activeId;
    if (activeId == null) return;
    final keep = <String>{activeId};
    for (final id in _windows.leastRecentlyUsed.reversed) {
      if (keep.length >= kColdStartLive) break;
      keep.add(id);
    }
    for (final w in _windows.windows) {
      if (keep.contains(w.id) || w.isFrozen) continue;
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
    // 0.8.3：活动会话必须跟着可见标签走。以前 `BrowserHost.activate` 全仓没有调用点，
    // `_activeId` 永远停在第一个建 WebView 的标签上，`AppState.sniffed`
    // 因此一直读那个标签的列表——⚡ 面板切标签后串台。
    // 放在下面那个 `return` 之前：首次进入（`switched == false`）也要归位。
    if (current != null) _app.browserHost.activate(current);
    _syncSessionVisibility();
    // 优先用状态层记下的“上一个”：页面反复进出时它才是准的；
    // 页面自己的 `_lastActiveId` 只在同一次进入里兜底（比如首次建标签）。
    final previous = _windows.previousActiveId ?? _lastActiveId;
    final switched = _lastActiveId != null && _lastActiveId != current;
    _lastActiveId = current;

    // 0.7.6：活动标签变了就**自己**重建一次，不等 `context.watch`。
    // 只靠 watch 会漏：点“+”新建标签时，`openBlank()` 的通知与随后的
    // `_freezeOverflow()` / 地址栏同步挤在同一帧，重建被合并掉，
    // 界面停在旧标签上——表现就是“点了 + 没反应”，
    // 而总览里的标签数已经涨了（用户截图里“地址栏 + 空白 + 标签 3”就是这个）。
    if (mounted) setState(() {});

    if (!switched || previous == null || previous == current) return;
    logD('Tabs', 'switch $previous -> $current (live=${_windows.liveCount})');
    _pauseWindowMedia(previous);
    // 0.8.7：**切走时不再截图**。
    // 截图走的是 `RenderRepaintBoundary.toImage`，而那个 boundary 里包着 WebView
    // （Android platform view）。把 platform view 快照进图片在 hybrid composition 下
    // 不被支持——轻则抛异常被 catch 吞掉（于是缩略图其实一直是空的），
    // 重则扰动平台视图的合成，表现为“每次切标签页面都重载”。
    // 缩略图改成只在打开切换器时截当前标签（那时页面马上被盖住，扰动看不见）。
    // 记下滚动位置：冻结后唤醒要滚回去，切换回来也用得上
    unawaited(_rememberScrollY(previous));
    // 新增的活标签（唤醒）之后，可能已经超过 5 个活的：把最久未用的冻掉
    unawaited(_freezeOverflow());
  }

  void _onSettingsChanged() {
    if (_disposed) return;
    for (final session in _sessions.values.toList(growable: false)) {
      session
        ..setAutoTakeover(_settings.autoTakeover)
        ..setClickCapture(_settings.clickCapture)
        ..setTakeoverExceptions(_settings.takeoverExceptions);
    }
  }

  void _syncSessionVisibility() {
    if (_disposed) return;
    final activeId = _windows.activeId;
    final visible = _appVisible && _routeCoverDepth == 0;
    for (final entry in _sessions.entries) {
      entry.value.setVisible(visible && entry.key == activeId);
    }
  }

  Future<T?> _pushCovered<T>(Route<T> route) async {
    return _whileCovered<T>(() => Navigator.of(context).push<T>(route));
  }

  Future<T?> _whileCovered<T>(Future<T?> Function() action) async {
    _enterCovered();
    try {
      return await action();
    } finally {
      _leaveCovered();
    }
  }

  void _enterCovered() {
    _routeCoverDepth++;
    _syncSessionVisibility();
  }

  void _leaveCovered() {
    if (_routeCoverDepth > 0) _routeCoverDepth--;
    _syncSessionVisibility();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _appVisible = state == AppLifecycleState.resumed;
    _syncSessionVisibility();
  }

  /// 向标签 view 读一次滚动位置，写进快照。
  Future<void> _rememberScrollY(String id) async {
    final read = _scrollReaders[id];
    if (read == null) return;
    final y = await read();
    if (!mounted || y == null || _windows.byId(id) == null) return;
    _windows.setScrollY(id, y);
  }

  /// 让“活的”回到不超过 [maxLive] 个：最久未用的先冻。
  ///
  /// 正在播放 / 正在加载 / 当前活动的标签不冻——冻掉一个正在出声的标签，
  /// 就是用户听着听着突然断掉。
  /// 同一时刻只跑一轮：新建标签会同时触发“活动标签变化”与“建完检查”两条路径，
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
  /// “标签还在不在”——所以不能复用 `_closeWindow`。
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
  /// 顺序是“先标活、再让 view 重建”：`_alive` 守卫与 `_windows.byId` 都读快照，
  /// 先标活才不会把重建过程中的回调当成“标签已关闭”丢掉。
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
  /// 冷启动恢复的标签都是“冻结快照”，`BrowserWindowView` 在 `initState` 里会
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

  /// 收下一张缩略图（null 表示这次没截到）。标签已经关掉就丢弃。
  void _onThumbnail(String id, ui.Image? image) {
    if (!mounted || _windows.byId(id) == null) {
      image?.dispose();
      return;
    }
    // 0.8.2：null 有三种来源——没有 controller、另一次截图正在跑（单飞锁）、
    // 真的截不到。前两种不该动已有的图；真截不到时留着上一张也比空白有用。
    // 以前这里一律 `remove`，于是“切标签后立刻开总览”会把好图删成占位。
    if (image == null) return;
    _thumbnails[id]?.dispose();
    setState(() => _thumbnails[id] = image);
    _hostTicker.tick();
  }

  /// 关掉一个标签：缩略图与截取方法一起清掉，内存不留残影。
  void _forgetTab(String id) {
    _sessions.remove(id)?.dispose();
    _thumbnails.remove(id)?.dispose();
    _capturers.remove(id);
    _hostTicker.tick();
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
    WidgetsBinding.instance.removeObserver(this);
    _settings.removeListener(_onSettingsChanged);
    _windows.removeListener(_onActiveWindowChanged);
    _app.removeBackInterceptor(_handlePageBack);
    // 兜底：正常路径下每个标签的 view 会先 dispose 并注销自己的 controller；
    // 万一某次卸载没走到，这里再释放一次，避免留下还在跑的 WebView。
    for (final controller in _controllers.values.toList()) {
      unawaited(_releaseController(controller));
    }
    _controllers.clear();
    for (final session in _sessions.values.toList()) {
      session.dispose();
    }
    _sessions.clear();
    _urlFocus.removeListener(_onUrlFocusChanged);
    _hostTicker.dispose();
    _urlCtrl.dispose();
    _urlFocus.dispose();
    super.dispose();
  }

  /// 地址栏失焦：补一次地址同步（有焦点时 `_syncUrlBar` 会让路给输入内容）。
  void _onUrlFocusChanged() {
    if (_disposed) return;
    // 0.9.0：聚焦即全选。以前光标落在原地址末尾，直接输入会把新地址拼在后面
    // （`https://example.cohttps//test-streams…`），还顺手写进了历史。
    if (_urlFocus.hasFocus) {
      final text = _urlCtrl.text;
      if (text.isNotEmpty) {
        _urlCtrl.selection =
            TextSelection(baseOffset: 0, extentOffset: text.length);
      }
    }
    if (!mounted) return;
    // 0.9.15：失焦就回到紧凑域名态；聚焦（含点域名后下一帧的回调）才显示完整 URL。
    setState(() => _editingAddress = _urlFocus.hasFocus);
  }

  /// 点紧凑地址栏后先切到输入态，等下一帧 TextField 挂上 FocusNode 再请求焦点。
  ///
  /// 直接对尚未挂载的 FocusNode 调 requestFocus 不可靠（0.9.15 踩坑）。
  void _beginAddressEdit() {
    if (_editingAddress) return;
    setState(() => _editingAddress = true);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _urlFocus.requestFocus();
    });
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
    logD('Tabs', 'controller ready $id (live=${_windows.liveCount})');
  }

  void _onControllerReleased(String id, WebViewController controller) {
    if (identical(_controllers[id], controller)) _controllers.remove(id);
    _sessions.remove(id)?.dispose();
    logD('Tabs', 'controller released $id (live=${_windows.liveCount})');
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
    session
      ..setAutoTakeover(_settings.autoTakeover)
      ..setClickCapture(_settings.clickCapture)
      ..setTakeoverExceptions(_settings.takeoverExceptions);
    _syncSessionVisibility();
    _hostTicker.tick();
    // 0.8.3：冷启动恢复时活动标签的 view 可能晚于别的标签就绪，
    // 到这一刻才登记进 BrowserHost——补一次 activate，不留空窗
    if (id == _windows.activeId) _app.browserHost.activate(id);
    // 这个回调来自子组件的 initState，而子组件正是在父级 build 过程中创建的：
    // 直接 setState 会在 debug 下抛“setState() called during build”。
    // 本帧结束后再刷新角标，用户看不出差别。
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!_disposed && mounted) setState(() {});
    });
  }

  /// 切窗口：`delta` 为 +1 下一个、-1 上一个，走到头会绕回另一端。
  ///
  /// 停声不在这条路径上做：活动窗口一变，[_onActiveWindowChanged] 会统一处理，
  /// 这样点卡片、点“+”、`target=_blank` 开窗都不会漏。

  /// 页面层的返回（0.8.1）：总览盖着页面 → 收总览；网页还能后退 → 退一页；
  /// 退无可退 → 回首页（标签保留）；停在首页则交回根路由走退出流程。
  ///
  /// 登记在 `AppState` 上而不是自挂 `PopScope`：同一路由里两个 `PopScope`
  /// 会让框架把一次返回广播给两边，播放器与退出提示会被重复触发。
  /// 判定本身在 `services/back_router.dart`（纯函数，可单独测）。
  Future<bool> _handlePageBack() async {
    if (!mounted) return false;
    final active = _windows.active;
    final activeId = active?.id;
    final hasPage = activeId != null && active!.isHome == false;
    bool canGoBack = false;
    if (hasPage) {
      final controller = _controllers[activeId];
      if (controller != null) {
        var timedOut = false;
        try {
          // 0.8.2：给个短超时兜底，避免页面忙时返回键像“失灵”。
          // 0.9.1：超时**不再当成“不能后退”**——那会直接把用户送到首页
          //（搜索结果点进详情后按返回，掉回首页就是这个表现之一）。
          // 超时改用上一次刷新的缓存值，缓存也没有才按不能后退处理。
          canGoBack = await controller.canGoBack().timeout(
            const Duration(milliseconds: 400),
            onTimeout: () {
              timedOut = true;
              return false;
            },
          );
        } catch (_) {}
        if (timedOut) {
          canGoBack = _windows.byId(activeId)?.canGoBack ?? false;
          logD('Tabs', 'canGoBack timeout, using cached=$canGoBack');
        }
      }
    }
    // 来源标签只在本会话内有效：标签被关掉之后 hasOpener 就是 false
    final openerId = active?.openerId;
    final hasOpener = openerId != null && _windows.byId(openerId) != null;
    final action = resolvePageBack(
      hasPage: hasPage,
      canGoBack: canGoBack,
      hasOpener: hasOpener,
    );
    switch (action) {
      case PageBack.backInPage:
        final id = activeId;
        if (id == null) return false;
        final controller = _controllers[id];
        if (controller == null) return false;
        try {
          await controller.goBack();
          // 0.8.2：导航状态只决定两个按钮的图标，不该挡在返回的返回路径上
          unawaited(_refreshNav(id, controller));
        } catch (_) {
          return false;
        }
        return true;
      case PageBack.returnToOpener:
        // 0.9.1：关掉这个“从链接打开的新标签”，回到来源页。
        // 来源页的 WebView 一直活着（或只是被冻结），关键词 / 筛选 / 分页 /
        // 滚动位置都在它自己那边，不需要我们重建。
        final id = activeId;
        final opener = openerId;
        if (id == null || opener == null) return false;
        if (_windows.byId(opener) == null) return false;
        _closeWindow(id);
        if (!mounted) return true;
        if (_windows.byId(opener)?.isFrozen == true) _wakeTab(opener);
        _windows.activate(opener);
        return true;
      case PageBack.goHome:
        final id = activeId;
        if (id == null) return false;
        await _captureThumbnail(id);
        if (!mounted) return true;
        _goHomeActive();
        return true;
      case PageBack.notHandled:
        return false;
    }
  }

  /// 收起切换器：pop 掉那条路由，回到下层的页面（不 reload）。
  ///
  /// `_gridOpen` 与 `canPop` 两道守卫都要有：这个方法被“点卡片 / 新建 /
  /// 关闭其他 / 关闭全部 / 关到只剩一个”多处调用，任何一处判断失误都会把
  /// 根路由弹掉——那是整屏变黑，不是“切回页面”。
  void _closeGrid() {
    if (!_gridOpen) return;
    _gridOpen = false;
    final nav = Navigator.of(context);
    if (nav.canPop()) nav.pop();
  }

  /// “关闭全部标签”：这是真的关，二次确认。
  Future<void> _confirmCloseAll() async {
    if (!mounted) return;
    final count = _windows.count;
    if (count == 0) return;
    final ok = await _whileCovered<bool>(
      () => showDialog<bool>(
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
      ),
    );
    if (ok != true || !mounted) return;
    _closeAllTabs();
    // 0.8.0：根路由下不能 pop（会把整个页面弹掉，界面变黑）；
    // “标签数恒 ≥1”保证还剩一个首页标签可画，这里只负责收起总览。
    _closeGrid();
  }

  /// 关掉全部标签：逐个释放 WebView 与缩略图。
  /// “关闭其他标签”：只留当前活动标签（0.7.10）。
  ///
  /// 要关的数量超过“最近关闭”的上限（5 条）时必须二次确认，并在文案里
  /// 写明“只保留 5 条”——否则用户以为关掉的那十几个都还能找回来。
  /// 归档区不动：归档是“留着”，不该被批量清掉。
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
    final ok = await _whileCovered<bool>(
      () => showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('关闭其他标签'),
          content: Text(
            overflow
                ? '将关闭其余 ${others.length} 个标签，只保留当前这个。\n'
                    '“最近关闭”最多保留 $kClosedTabsMax 条，'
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
      ),
    );
    if (ok != true || !mounted) return;
    // 逐条入“最近关闭”（0.7.9 的 5 条上限在这里天然截断）
    for (final w in others) {
      unawaited(_windows.rememberClosed(w));
    }
    for (final id in others.map((w) => w.id)) {
      _forgetTab(id);
    }
    _windows.closeOthers(active.id);
    if (mounted) setState(() {});
    // 0.8.2：只剩一个标签就没有“切换”可言，顺手收起切换器
    if (_windows.count <= 1) _closeGrid();
  }

  void _closeAllTabs() {
    // 0.7.9：逐条入“最近关闭”再关。不这么做的话“关闭全部”是一次性删除，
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
    await _pushCovered<void>(
      motionPageRoute<void>(context, (_) => const DownloadTasksPage()),
    );
  }

  /// 每个标签的首页都有文件入口（0.7.0）：开一个新标签等于多开一张完整首页。
  /// 首页“常用功能”的一格：按动作 id 派发（0.7.4）。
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
        await _openSettings();
        break;
    }
  }

  /// 进设置页（0.8.7：首页三格与页面 ⋮ 共用这一条）。
  Future<void> _openSettings() async {
    if (!mounted) return;
    await _pushCovered<void>(
      motionPageRoute<void>(context, (_) => const SettingsTab()),
    );
  }

  /// 下拉刷新（0.8.7）：JS 在页面顶部检测到“下拉松手”后回调到这里。
  ///
  /// 只重载、不重置嗅探列表——刷新后页面会重新回包，`onPageStarted` 里本来就会
  /// 清掉本页的旧资源。
  Future<void> _onPullRefresh(String id) async {
    if (_disposed) return;
    final controller = _controllers[id];
    if (controller == null) return;
    // 0.8.8：正在加载就别再叠一次——连着拉两下会把第一次的加载打断
    if (_windows.byId(id)?.loading == true) return;
    logD('Tabs', 'pull refresh $id');
    try {
      await controller.reload();
    } catch (_) {}
  }

  /// 打开“全部网页收藏”。
  ///
  /// 三个入口共用这一条（0.9.12 起）：首页常用站点的“从收藏添加”、
  /// “收藏本页”提示里的“查看收藏”、⋮ 菜单的“书签”。
  /// 原名 `_openFavoritesForQuickAccess` 只说了第一条，改名后语义与调用方对齐。
  Future<void> _openBookmarks() async {
    if (!mounted) return;
    await _pushCovered<void>(
      motionPageRoute<void>(context, (_) => const WebFavoritesPage()),
    );
    if (mounted) setState(() {});
  }

  Future<void> _openFiles() async {
    if (!mounted) return;
    context.read<AppState>().enterSubPage();
    await _pushCovered<void>(
      motionPageRoute<void>(context, (_) => const FilesTab()),
    );
  }

  /// 当前窗口的嗅探抽屉：与主界面 ⚡ 面板同一份数据来源，只是按窗口分开。
  /// 打开嗅探面板（0.8.0：改用 `sniff_sheet.dart` 那份完整实现）。
  ///
  /// 0.7.x 时标签页用的是一份简化版（只有列表），搜索 / 分类 / 浮层筛选 /
  /// 疑似广告折叠 / 批量下载 / 跨域候选都只在主界面有；主界面变成标签后
  /// 两处共用同一份，标签页不再能力残缺。
  Future<void> _showSniffSheet(BrowserSession session) async {
    if (!mounted) return;
    final app = context.read<AppState>();
    await _whileCovered<void>(
      () => showSniffedSheet(
        context,
        app,
        session.store,
        (media) async {
          final pick = _pickPlaybackCandidate(session.store, media, 'sheet');
          final item = pick.item;
          final candidate = pick.candidate;
          app.selectResource(media.id);
          app.openPlayer(
            url: candidate.url,
            title: media.pageTitle,
            referer: media.pageUrl.isEmpty ? null : media.pageUrl,
            headers: candidate.headers,
            headersByOrigin: item.headersByOriginFor(candidate.url),
            credentialsByOrigin: item.credentialsByOriginFor(candidate.url),
            formatHint: item.formatHint ?? media.formatHint,
            ephemeralHeaders: true,
            relaySessionId: session.id,
          );
        },
        onOpenPage: (url) {
          // 跨域播放器候选：在当前标签里打开它继续嗅探
          final id = _windows.activeId;
          if (id != null) _loadInWindow(id, url);
        },
        onResniff: () => _resniff(session),
        ticker: _hostTicker,
        // 0.9.3：面板按顺序建队，身份（referer / headers）原样带走
        onPlayAll: (items) {
          final playlistItems = <PlaylistItem>[];
          for (final m in items) {
            final pick = _pickPlaybackCandidate(session.store, m, 'playAll');
            final item = pick.item;
            final candidate = pick.candidate;
            playlistItems.add(
              PlaylistItem(
                url: candidate.url,
                title:
                    m.pageTitle.trim().isEmpty ? m.suggestedName : m.pageTitle,
                referer: m.pageUrl.isEmpty ? null : m.pageUrl,
                headers: candidate.headers,
                headersByOrigin: item.headersByOriginFor(candidate.url),
                credentialsByOrigin: item.credentialsByOriginFor(candidate.url),
                formatHint: item.formatHint ?? m.formatHint,
                ephemeralHeaders: true,
                relaySessionId: session.id,
              ),
            );
          }
          final count = _app.playPlaylist(
            playlistItems,
            relaySessionId: session.id,
          );
          if (count == 0) {
            _toast('没有可播放的条目');
            return;
          }
          // 截断必须说出来，不能静默少播
          if (_app.playlist.truncated) _toast('仅播放前 ${Playlist.maxItems} 条');
        },
      ),
    );
  }

  /// 重新嗅探（0.8.5）：重置点击捕获 + 全量重扫。
  ///
  /// 0.8.0 删 `browser_tab.dart` 时把“手动嗅探”入口一起带走了，`kManualSniffJs`
  /// 从此只在 MSE 兜底分支里被跑；`kClickSniffResetJs` 更是零引用。
  /// 这里把两者合起来：先让点击会话从 #1 重新计数，再补齐嗅探器重扫一轮。
  Future<void> _resniff(BrowserSession session) async {
    if (_disposed) return;
    await session.run(kClickSniffResetJs);
    await session.run(kClickSniffJs);
    await session.run(kSniffJs);
    await session.run(kManualSniffJs);
    session.store.clearHints();
    if (mounted) _toast('已重置点击捕获并重新嗅探');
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
    // 也就不该出现在这棵树上——这正是把“标签数”与“活的 WebView 数”解耦的地方。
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
            _hostTicker.tick();
          },
          onCaptureReady: (id, capture) => _capturers[id] = capture,
          onCaptureGone: _capturers.remove,
          onScrollReaderReady: (id, read) => _scrollReaders[id] = read,
          onScrollReaderGone: _scrollReaders.remove,
          onLoaderReady: (id, reload, load) {
            _loaders[id] = reload;
            _pageLoaders[id] = load;
          },
          onLoaderGone: (id) {
            _loaders.remove(id);
            _pageLoaders.remove(id);
          },
          onRetryReady: (id, retry, retryHttp) {
            _retriers[id] = retry;
            _httpRetriers[id] = retryHttp;
          },
          onRetryGone: (id) {
            _retriers.remove(id);
            _httpRetriers.remove(id);
          },
          onPullRefresh: _onPullRefresh,
          onLongPressOpen: (url) => _newWindow(url: url),
          onLongPressToast: _toast,
          onCoverStart: _enterCovered,
          onCoverEnd: _leaveCovered,
        ),
    ];
    // 活动标签在“活列表”里的下标；活动标签本身被冻结时回到 0，
    // 由下面的唤醒流程把它救回来。
    final stackIndex = active == null
        ? 0
        : liveTabs
            .indexWhere((w) => w.id == active.id)
            .clamp(0, children.isEmpty ? 0 : children.length - 1);
    final showHome = active != null && active.isHome;

    return Scaffold(
      backgroundColor: p.bg,
      // 0.8.4：切换器是独立路由（`_openGrid` 推一条 `opaque: false` 的路由），
      // 页面就是这里的 body——不再和它挤在同一棵树里。下层路由在切换器打开时
      // 仍然存活，所以进出总览不 reload（0.7.8 / 0.8.1 的前提继续成立）。
      body: SafeArea(
        bottom: false,
        child: Column(
          children: <Widget>[
            // 0.7.4：标签停在首页时**不显示地址栏**——新标签就是一张主页，
            // 与 Chrome / 夸克一致；只有真正打开了网址才切成“地址栏在顶部”的形态。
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
                    // 0.11.2：只在外层做淡入 + 方向位移，WebView 仍由 IndexedStack
                    // 保活，切标签不重建、不卸载。
                    MotionTabSwitcher(
                      index: stackIndex,
                      child: IndexedStack(index: stackIndex, children: children),
                    ),
                  // 首页盖在 WebView 上而不是替换它：切换窗口时不必重建页面，
                  // 空白窗口的 WebView 也就停在 about:blank 上等着被导航
                  if (showHome)
                    Positioned.fill(
                      child: BrowserHomeView(
                        key: ValueKey<String>('window-home-${active.id}'),
                        onOpen: (text) => _loadInWindow(active.id, text),
                        onAction: _runHomeAction,
                        onAddSite: _openBookmarks,
                      ),
                    ),
                  if (active != null && active.error != null && !showHome)
                    Positioned.fill(
                      // 0.9.0：先用页面底色把 WebView 自带的错误页整块盖住。
                      // 以前只盖卡片本身，上半屏还是原生那句“网页无法打开”，两套文案并存。
                      child: ColoredBox(
                        color: p.bg,
                        child: TabLoadErrorCard(
                          palette: p,
                          url: active.url ?? '',
                          message: active.error!,
                          onRetry: _retriers[active.id],
                          onRetryHttp: (active.url ?? '').startsWith('https://')
                              ? _httpRetriers[active.id]
                              : null,
                          onHome: _goHomeActive,
                        ),
                      ),
                    ),
                ],
              ),
            ),
            // 0.8.0：底部工具条整段删除。后退交给系统返回；
            // 前进不做（Chrome Android 也没有）；标签入口在右上角。
          ],
        ),
      ),
    );
  }

  /// 首页形态的顶栏（0.8.0）：品牌 + 收藏 + 下载 + 标签数 + ⋮。
  ///
  /// **没有 `+`**：新建标签只留在切换器顶栏（低频动作不占顶部空间），
  /// 这与 Chrome 首页的形态一致。其右是收藏 / 下载图标与“方框数字”，后者点进切换器。
  Widget _buildHomeTopBar(AppPalette p, BrowserWindow? active) {
    final state = context.read<WindowsState>();
    return Container(
      color: p.bg,
      padding: const EdgeInsets.fromLTRB(kHomePad, 8, 6, 4),
      child: Row(
        children: <Widget>[
          Container(
            width: 26,
            height: 26,
            alignment: Alignment.center,
            decoration: BoxDecoration(
              color: p.accent.withValues(alpha: 0.14),
              borderRadius: BorderRadius.circular(8),
            ),
            child: Icon(Icons.travel_explore, size: 16, color: p.accent),
          ),
          const SizedBox(width: 9),
          Text(
            'Nerelict',
            style: TextStyle(
              fontSize: 17,
              fontWeight: FontWeight.w700,
              letterSpacing: -0.2,
              color: p.text,
            ),
          ),
          const Spacer(),
          _buildTopActions(p, active),
          TabCountButton(
            count: state.count,
            max: maxTabs,
            onTap: _openGrid,
          ),
          _buildMoreMenu(p, active),
        ],
      ),
    );
  }

  /// 顶栏的常用动作（0.9.14）：收藏本页、下载任务从 ⋮ 提出来，两种形态同排。
  Widget _buildTopActions(AppPalette p, BrowserWindow? active) {
    final hasPage =
        active != null && !active.isHome && (active.url?.isNotEmpty ?? false);
    final isFavorite = hasPage && _isFavorite(active);
    final unfinished =
        context.select<AppState, int>((s) => s.unfinishedTaskCount);
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        IconButton(
          tooltip: _favoriteLabel,
          onPressed: hasPage ? _toggleFavorite : null,
          visualDensity: VisualDensity.compact,
          padding: EdgeInsets.zero,
          constraints: const BoxConstraints.tightFor(width: 36, height: 36),
          icon: Icon(
            isFavorite ? Icons.bookmark : Icons.bookmark_border,
            size: 20,
            color:
                !hasPage ? p.textDisabled : (isFavorite ? p.accent : p.textSub),
          ),
        ),
        IconButton(
          tooltip: unfinished > 0 ? '下载任务 · $unfinished 个未完成' : '下载任务',
          onPressed: _openDownloadTasks,
          visualDensity: VisualDensity.compact,
          padding: EdgeInsets.zero,
          constraints: const BoxConstraints.tightFor(width: 36, height: 36),
          icon: Stack(
            clipBehavior: Clip.none,
            children: <Widget>[
              Icon(Icons.download_outlined, size: 20, color: p.textSub),
              if (unfinished > 0)
                Positioned(
                  right: -6,
                  top: -6,
                  child: Container(
                    constraints:
                        const BoxConstraints(minWidth: 15, minHeight: 15),
                    padding: const EdgeInsets.symmetric(horizontal: 3),
                    alignment: Alignment.center,
                    decoration: BoxDecoration(
                      color: p.accent,
                      borderRadius: BorderRadius.circular(8),
                      border: Border.all(color: p.bg, width: 1.2),
                    ),
                    child: Text(
                      unfinished > 9 ? '9+' : '$unfinished',
                      style: TextStyle(
                        fontSize: 8.5,
                        height: 1.1,
                        fontWeight: FontWeight.w700,
                        color: p.onAccent,
                      ),
                    ),
                  ),
                ),
            ],
          ),
        ),
      ],
    );
  }

  /// 右上角的 ⋮：两种形态共用一份，只管“这一页”的事（0.8.1）。
  ///
  /// 归位：页面只留嗅探资源 / 历史记录 / 书签 / 设置 / 关闭当前标签；
  /// 最近关闭、关闭其他、关闭全部属于标签管理，只在切换器 ⋮ 里出现
  /// （0.8.0 §12 已定，只是代码当时没跟上）。首页形态下顶栏“收藏本页”图标置灰。
  ///
  /// “书签”是“全部网页收藏”的别名入口（0.9.12）：收藏页本来只有首页
  /// 收藏段一个入口，从任意页面都得先回首页才能打开，这里补一条直达。
  /// 与“收藏本页”不是一回事——那条只管当前这一页加不加。
  /// 0.9.14：收藏 / 下载提到顶栏图标，余下每项都用 `showAppMenu` 并带前置图标。
  Widget _buildMoreMenu(AppPalette p, BrowserWindow? active) {
    final state = context.read<WindowsState>();
    final sniffCount = active == null ? 0 : _sniffCountOf(active);
    return AppMenuIconButton(
      icon: Icons.more_vert,
      size: 20,
      color: p.textSub,
      tooltip: '更多',
      items: <AppMenuItem<Object?>>[
        AppMenuItem<Object?>(
          value: 'sniff',
          label: '嗅探资源',
          icon: Icons.bolt,
          enabled: active != null &&
              !active.isHome &&
              _sessions.containsKey(active.id),
          trailingText: sniffCount > 0 ? '$sniffCount' : null,
        ),
        const AppMenuItem<Object?>(
          value: 'history',
          label: '历史记录',
          icon: Icons.history,
        ),
        const AppMenuItem<Object?>(
          value: 'bookmarks',
          label: '书签',
          icon: Icons.collections_bookmark_outlined,
        ),
        const AppMenuItem<Object?>(
          value: 'settings',
          label: '设置',
          icon: Icons.settings_outlined,
        ),
        AppMenuItem<Object?>(
          value: 'close',
          label: '关闭当前标签',
          icon: Icons.close,
          enabled: active != null && state.count > 1,
        ),
      ],
      onSelected: (value) {
        switch (value) {
          case 'history':
            _openHistory();
            break;
          case 'close':
            if (active != null) _closeWindow(active.id);
            break;
          case 'bookmarks':
            unawaited(_openBookmarks());
            break;
          case 'sniff':
            final session = _sessions[active?.id ?? ''];
            if (session != null) unawaited(_showSniffSheet(session));
            break;
          case 'settings':
            unawaited(_openSettings());
            break;
        }
      },
    );
  }

  /// 顶部地址栏：首页 + 地址输入 + 收藏 + 下载 + 标签数 + 更多。
  ///
  /// 0.9.12：最左侧补回“首页”。0.8.0 删掉的是“回到浏览器”（根路由下没有
  /// 浏览器可回，点了没反应），不是“回首页”——后者是标签自己的动作
  /// （`goHome`），任何形态下都有意义，不该只能靠错误卡片里的“回到首页”。
  /// 0.9.14：移除地址栏右侧的嗅探角标，嗅探统一走 ⋮ 菜单。
  /// 0.9.15：未聚焦只显示 host[:port]；聚焦时展开完整 URL，并临时收起右侧三个图标。
  Widget _buildAddressBar(AppPalette p, BrowserWindow? active) {
    final editing = _urlFocus.hasFocus || (_editingAddress && active != null);
    final host = compactAddressLabel(active?.url ?? '');
    return Container(
      color: p.navBg,
      padding: const EdgeInsets.fromLTRB(2, 6, 2, 6),
      child: Row(
        children: <Widget>[
          // 首页：把当前标签退回首页（清地址与标题，WebView 停到 about:blank）。
          Tooltip(
            message: '首页',
            child: InkWell(
              onTap: _goHomeActive,
              borderRadius: BorderRadius.circular(10),
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 8),
                child: Icon(Icons.home_outlined, size: 18, color: p.textSub),
              ),
            ),
          ),
          Expanded(
            // 0.11.2：聚焦时描边换强调色 + 高度 38→42 轻微展开（150ms）；
            // 减少动效时立即切换。
            child: AnimatedContainer(
              duration: MotionScope.reduceOf(context)
                  ? Duration.zero
                  : const Duration(milliseconds: 150),
              curve: MotionTokens.enterCurve,
              height: editing ? 42 : 38,
              decoration: BoxDecoration(
                color: p.surfaceAlt,
                borderRadius: BorderRadius.circular(19),
                // 聚焦时描边换成强调色，配合“自动全选”告诉用户“可以直接覆盖输入”
                border: Border.all(
                  color: editing ? p.accent : p.border,
                  width: editing ? 1.4 : 1,
                ),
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
                    child: editing
                        ? TextField(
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
                          )
                        : InkWell(
                            onTap: active == null ? null : _beginAddressEdit,
                            child: Text(
                              host.isEmpty ? '搜索或输入网址' : host,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 13,
                                color: host.isEmpty ? p.textFaint : p.text,
                              ),
                            ),
                          ),
                  ),
                  if (editing)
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
          if (!editing) _buildTopActions(p, active),
          // 0.8.0：网页形态也补上标签入口——以前这里没有，切标签得先回首页
          if (!editing)
            TabCountButton(
              count: context.read<WindowsState>().count,
              max: maxTabs,
              onTap: _openGrid,
            ),
          _buildMoreMenu(p, active),
        ],
      ),
    );
  }

  void _syncUrlBar(BrowserWindow? active) {
    final expected = active?.url ?? '';
    if (_syncedUrl == expected) return;
    // 0.8.2：用户正在输地址时，页面跳转不许改输入框。重定向 / SPA pushState /
    // 自动刷新都会走到这里，写回就等于把半个网址吃掉、光标跳位。
    // **不能**先记 `_syncedUrl` 再 return：那样失焦后永远同步不回来，
    // 地址栏会停在用户上次手输的半截内容上。
    if (_urlFocus.hasFocus) return;
    _syncedUrl = expected;
    // 不能在 build 里直接给 TextEditingController.text 赋值：它会 notifyListeners，
    // 触发正在 build 的 TextField 重建。推到帧末再同步。
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || _syncedUrl != expected) return;
      if (_urlCtrl.text != expected) _urlCtrl.text = expected;
    });
  }

  Future<void> _refreshNav(
    String id,
    WebViewController controller, {
    String? expectedUrl,
  }) async {
    try {
      final back = await controller.canGoBack();
      final forward = await controller.canGoForward();
      if (!mounted) return;
      if (expectedUrl != null &&
          !sameWebLoadUrl(_windows.byId(id)?.url, expectedUrl)) {
        return;
      }
      _windows.setNavigation(id, canGoBack: back, canGoForward: forward);
    } catch (_) {}
  }

  /// 把一段输入交给指定窗口：搜索词按当前搜索引擎转地址，网址直接加载。
  void _loadInWindow(String id, String raw) {
    final parsed = normalizeWindowInput(raw);
    if (parsed.isEmpty || parsed.isInvalid) {
      _toast(parsed.message ?? '地址无效');
      return;
    }
    final url = _resolveInput(parsed);
    final load = _pageLoaders[id];
    if (load == null) {
      _toast('标签尚未就绪，请稍后再试');
      return;
    }
    final uri = Uri.tryParse(url);
    if (uri == null || (uri.scheme != 'http' && uri.scheme != 'https')) {
      _toast('地址无效');
      return;
    }
    // 在某个标签里导航：它本来就是“进入的标签”，离开的标签由
    // `_onActiveWindowChanged` 统一停声。
    _wakeTab(id);
    _windows.activate(id);
    _windows.markStarted(id, url);
    // 切到目标标签 + 进入网页形态：自己重建一次
    if (mounted) setState(() {});
    unawaited(load(uri, autoScheme: parsed.autoScheme));
  }

  void _loadInActive(String raw) {
    final id = _windows.activeId;
    if (id == null) {
      // 没有标签时，地址栏输入等价于“开一个标签并加载它”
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

  /// 打开浏览历史（0.8.0：底栏删除后 ⋮ 里补的入口）。
  Future<void> _openHistory() async {
    if (!mounted) return;
    await _pushCovered<void>(
      motionPageRoute<void>(context, (_) => const HistoryPage()),
    );
    if (mounted) setState(() {});
  }

  /// 当前标签是否已在收藏里（决定顶栏收藏图标的提示）。
  ///
  /// `context.watch` 在 build 里已经订阅了收藏状态；这里用 read 取快照，
  /// 只在 build 时读一次，不影响重建。
  String get _favoriteLabel {
    final w = _windows.active;
    if (w == null || w.isHome || w.url == null) return '收藏本页';
    final fav = context.read<WebFavoritesState>();
    return fav.contains(w.url!) ? '取消收藏' : '收藏本页';
  }

  /// 当前标签页是否已收藏，供顶栏书签图标高亮（0.9.14）。
  bool _isFavorite(BrowserWindow? active) {
    final url = active?.url;
    if (url == null || url.isEmpty) return false;
    return context.select<WebFavoritesState, bool>(
      (fav) => fav.contains(url),
    );
  }

  /// 收藏 / 取消收藏当前标签页（0.7.9）。
  ///
  /// 一个入口覆盖两个方向：`toggle` 自己判断该加还是该删，省掉一处状态判断。
  Future<void> _toggleFavorite() async {
    final w = _windows.active;
    if (w == null || w.isHome || w.url == null || w.url!.isEmpty) {
      _toast('首页没有可收藏的网址');
      return;
    }
    final fav = context.read<WebFavoritesState>();
    final nowFav = await fav.toggle(
      url: w.url!,
      title: w.title ?? '',
      iconUrl: w.iconUrl,
    );
    if (!mounted) return;
    if (nowFav) {
      // 0.9.0：收藏这种“做完就找不到”的动作给一个出口，别让用户自己去翻
      _app.showToast(
        '已收藏本页',
        actionLabel: '查看收藏',
        onAction: () => unawaited(_openBookmarks()),
      );
    } else {
      _toast('已取消收藏');
    }
    setState(() {}); // 收藏图标与提示跟着换（收藏本页 / 取消收藏）
  }

  /// 打开“最近关闭”弹层（0.7.9）。
  Future<void> _showClosedTabs() async {
    final p = paletteOf(context);
    final picked = await _whileCovered<String>(
      () => showModalBottomSheet<String>(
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
                                style: TextStyle(
                                    fontSize: 12, color: p.textFaint)),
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
                                style: TextStyle(
                                    fontSize: 10.5, color: p.textFaint)),
                            trailing:
                                Icon(Icons.restore, size: 16, color: p.accent),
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
    // 0.7.4：退出网页时把播放器一起收掉（小窗除外——它本来就是“离开页面继续播”）。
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
    // 重建被合并掉，界面停在“地址栏 + 空白”——就是用户报的“点首页回不去”。
    if (mounted) setState(() {});
  }

  /// 关闭一个标签。关到 0 个就回到浏览器首页（标签页留着也是空的）。
  ///
  /// 关掉当前标签时由注册表挑相邻的接上（优先右侧，没有则左侧）；
  /// 停声与缩略图由 `_onActiveWindowChanged` 统一处理，这里只管清本标签的快照。
  void _closeWindow(String id) {
    // 0.7.9：关之前留一份快照进“最近关闭”，误关才找得回来。
    // 必须在 close 之前取——关了就拿不到 url / title / iconUrl 了。
    final snapshot = _windows.byId(id);
    if (snapshot != null) unawaited(_windows.rememberClosed(snapshot));
    _forgetTab(id);
    _windows.close(id);
    // 关掉当前标签会换一个活动标签：自己重建一次（见 _onActiveWindowChanged 的说明）
    if (mounted) setState(() {});
    // 0.8.3 起：只剩一个标签就没有“切换”可言，收起切换器（0.8.4 是 pop 路由）
    if (_windows.count <= 1) _closeGrid();
    // 0.8.0：根路由下不能 pop（标签数恒 ≥1，总有页面可画）。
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
    // 0.7.9：整组关闭也逐条入“最近关闭”，与单个关闭、关闭全部一致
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
    if (_windows.count <= 1) _closeGrid();
    // 0.8.0：根路由不能 pop（标签数恒 ≥1）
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

  /// 归档区“全部恢复”：逐个取回，只唤醒第一个（其余保持冻结，由预算决定）。
  void _restoreAllArchived() {
    final ids = _windows.archivedWindows.map((w) => w.id).toList();
    for (final id in ids) {
      _windows.unarchiveTab(id);
    }
    if (ids.isNotEmpty) _openTab(ids.first);
    if (mounted) setState(() {});
  }

  /// 归档区“删除全部”：这些标签的页面已经卸了，直接关掉即可。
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
    // 切换器若是开着的，点卡片就等于“关掉它”，走同一条 pop
    _closeGrid();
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

  /// 打开标签页总览。页面留在树上不卸载（0.8.1），所以进总览时先暂停网页媒体。
  ///
  /// 0.8.2：**先开总览，再截图**。以前是 `await _captureThumbnail` 之后才
  /// `setState`，大页面上要等几十到上百毫秒，按钮看着像没反应；而且截图带
  /// 单飞锁，上一张还在截时这次返回 null，旧图会被抹掉（见 `_onThumbnail`）。
  /// 缩略图只是卡片上的锦上添花，晚一帧补上来没人会注意。
  ///
  /// 退出总览不自动续播，与 0.6.1“切走即停声”一致。
  Future<void> _openGrid() async {
    if (!mounted || _gridOpen) return;
    // 地址栏在下层路由里还活着：先收键盘，否则输入框被盖住、键盘还举着
    _urlFocus.unfocus();
    final id = _windows.activeId;
    if (id != null) {
      _pauseWindowMedia(id);
      // 0.8.2：截图不挡着打开；0.8.4 起它正好在转场那 200ms 里补上
      unawaited(_captureThumbnail(id));
    }
    _gridOpen = true;
    await _pushCovered<void>(_gridRoute());
    // 被系统返回 pop 掉时也要归位（`_closeGrid` 那条路已经先置 false）
    if (mounted && _gridOpen) _gridOpen = false;
  }

  /// 切换器路由（0.8.4）。
  ///
  /// `opaque: false` 是这里的关键：下层那条（页面）继续存活并继续绘制，
  /// 所以进出切换器不 reload，滚动 / 表单 / 播放进度都留着。
  /// 用 `opaque: true` 的话，转场期间下层不会被绘制，动画会露出黑底。
  Route<void> _gridRoute() {
    final reduce = MotionScope.reduceOf(context);
    return PageRouteBuilder<void>(
      opaque: false,
      transitionDuration: reduce ? Duration.zero : MotionTokens.component,
      reverseTransitionDuration: reduce ? Duration.zero : MotionTokens.micro,
      pageBuilder: (context, animation, secondaryAnimation) =>
          ListenableBuilder(
        // 路由的 builder 只跑一次，数据靠这个合并监听刷新
        listenable: _gridListenable,
        builder: (context, _) => _buildGrid(),
      ),
      transitionsBuilder: (context, animation, secondaryAnimation, child) {
        if (reduce) return child;
        final curved = CurvedAnimation(
          parent: animation,
          curve: MotionTokens.enterCurve,
          reverseCurve: MotionTokens.exitCurve,
        );
        return FadeTransition(
          opacity: curved,
          child: ScaleTransition(
            scale: Tween<double>(begin: 0.96, end: 1).animate(curved),
            child: child,
          ),
        );
      },
    );
  }

  /// 切换器的内容。数据全部现取，所以每次重建都是最新的。
  Widget _buildGrid() {
    final p = paletteOf(context);
    return Material(
      color: p.bg,
      child: TabGridView(
        tabs: _windows.windows,
        activeId: _windows.activeId,
        thumbnails: _thumbnails,
        sniffCounts: <String, int>{
          for (final entry in _sessions.entries)
            entry.key: entry.value.store.count,
        },
        onOpen: _openTab,
        onClose: _closeWindow,
        // 0.9.2：新建后**留在切换器里**。以前先 `_closeGrid()` 再建，用户看不到
        // 标签数 +1，也没法连着建第二个；现在建完仍停在网格/列表上。
        onNew: _newWindow,
        onCloseAll: _confirmCloseAll,
        onOpenDownloads: _openDownloadTasks,
        // 0.7.3：分组与归档
        groups: _windows.groups,
        archived: _windows.archivedWindows,
        autoArchive: _settings.autoArchiveTabs,
        onToggleAutoArchive: _settings.setAutoArchiveTabs,
        onAddGroup: (name) => _windows.addGroup(name).id,
        onRenameGroup: _windows.renameGroup,
        onDeleteGroup: _windows.deleteGroup,
        onCloseGroup: _closeGroup,
        onSetGroup: _windows.moveToGroup,
        onArchive: (id) => _archiveTab(id),
        onUnarchive: (id) {
          _windows.unarchiveTab(id);
          _openTab(id);
        },
        onRestoreArchived: _restoreAllArchived,
        onDeleteArchived: _deleteAllArchived,
        // 0.7.9：最近关闭入口在这里；页面 ⋮ 已不重复放一份（0.8.1）
        onShowClosedTabs: _showClosedTabs,
        closedTabCount: _windows.closedTabs.length,
        onCloseOthers: _confirmCloseOthers,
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
    required this.onRetryReady,
    required this.onRetryGone,
    required this.onPullRefresh,
    required this.takeRestoreScroll,
    required this.onLongPressOpen,
    required this.onLongPressToast,
    required this.onCoverStart,
    required this.onCoverEnd,
  });

  final String windowId;

  /// 首次创建时加载的地址；后续导航由 controller 驱动，不再因该值变化重载。
  final String? initialUrl;
  final void Function(String id, WebViewController controller)
      onControllerReady;
  final void Function(String id, WebViewController controller)
      onControllerReleased;

  /// 页面顶部下拉松手（0.8.7）：由宿主决定重载哪一条。
  final void Function(String id) onPullRefresh;

  /// 窗口的能力包建好后登记给父级（顶部角标与抽屉要读它）。
  final void Function(String id, BrowserSession session) onSessionReady;

  /// 本窗口的嗅探结果变了：父级的“⚡”角标与总览卡片要跟着重算。
  final VoidCallback onSessionChanged;

  /// 标签 view 建好时把“截一张缩略图”的方法登记给父级：切走标签、进标签页总览时
  /// 父级靠它要快照。取不到（WebView 不在树上 / 尺寸为 0）时返回 null，
  /// 卡片退化成主色首字。
  final void Function(String id, Future<ui.Image?> Function() capture)
      onCaptureReady;

  /// 标签 view 销毁时注销，避免父级向一个已卸载的 WebView 要图。
  final void Function(String id) onCaptureGone;

  /// 登记“读页面滚动位置”的方法：冻结 / 切走时父级记一次。
  final void Function(String id, Future<double?> Function() read)
      onScrollReaderReady;

  /// 同上，view 销毁时注销。
  final void Function(String id) onScrollReaderGone;

  /// 登记“按快照重载”与“直接加载指定地址”两种入口。
  final void Function(
    String id,
    Future<void> Function() reload,
    Future<void> Function(Uri uri, {bool autoScheme}) load,
  ) onLoaderReady;

  /// 登记错误卡片上的“重试”与“改用 HTTP”（0.8.0）：卡片在父级画，
  /// 但重试要清错误态 + 重新加载，这两件事只有 view 知道怎么做。
  final void Function(
    String id,
    void Function() retry,
    void Function()? retryHttp,
  ) onRetryReady;

  /// 同上，view 销毁时注销。
  final void Function(String id) onRetryGone;

  /// 同上，view 销毁时注销。
  final void Function(String id) onLoaderGone;

  /// 长按菜单“新标签打开”（0.7.10）：交给父级开标签，
  /// 满额 / 复用已有标签这些规则都在父级的 `_newWindow` 里。
  final void Function(String url) onLongPressOpen;

  /// 长按菜单的轻提示（复制成功等）。
  final void Function(String message) onLongPressToast;

  /// 模态菜单盖住网页时通知宿主，避免点击归属与切标签的状态互相污染。
  final VoidCallback onCoverStart;
  final VoidCallback onCoverEnd;

  /// 取走“唤醒后要滚回的位置”。父级持有这份数据，**由 view 主动来取**：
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
  Map<String, String> _floatHeaders = const <String, String>{};
  MediaFormatHint? _floatFormatHint;
  bool _floatEphemeral = false;

  /// 浮标是否来自“点击后浮层播放”的捕获（文案会不同）。
  bool _floatOverlay = false;

  // ---- 0.8.0：从主界面下沉过来的页面能力 ----
  //
  // 主界面 `browser_tab.dart` 那套（广告跳转拦截、http 自动回退、25 秒看门狗、
  // HTTP 状态错误兜底）以前只有主界面有；0.8.0 主界面改为渲染活动标签后，
  // 这些能力必须由这一份承担，否则是实打实的功能回退。

  /// 本次地址是否由我们补的 `https://`：只支持 HTTP 的站点失败后据此自动回退。
  bool _autoScheme = false;

  /// 地址栏刚发起、尚未收到首个 `onPageStarted` 的自动 HTTPS 加载。
  ///
  /// 首个页面开始回调保留资格；此后由页面内部触发的新导航必须清掉它，
  /// 否则一次地址栏输入会让这个标签里的 HTTPS 链接也自动降级。
  bool _autoSchemePending = false;

  /// 已经对哪些 host 试过 http 回退，避免 https → http → https 来回跳。
  final Set<String> _httpRetried = <String>{};

  /// 主框架加载超时兜底：WebView 会卡在“请求已发出但没有响应”，
  /// 既不回调错误也不回调 `onPageFinished`，进度条就一直转。
  Timer? _loadWatchdog;

  /// 加载令牌与页面身份统一由护栏维护：令牌挡异步回调，地址挡晚到的旧页回调。
  final WebLoadGuard _loadGuard = WebLoadGuard();
  int get _loadToken => _loadGuard.token;

  /// 最近一次点击的时间：用于判断“点击后立刻跳到广告页”这类跳转。
  DateTime? _lastClickAt;

  /// 本页是否已经因为广告命中提示过 / 自动回退过，避免反复弹。
  bool _adSkipNotified = false;
  bool _autoSkippedAd = false;
  bool _adDetour = false;

  /// MSE 回扫的提示每页只弹一次，避免连续点击刷屏。
  bool _mseNotified = false;

  /// 遮挡层 / 点击弹窗的提示每页只弹一次（0.8.0：从主界面下沉）。
  bool _shieldNotified = false;

  /// 本页已清掉的广告遮挡层数量（面板里显示）。
  int _shieldedLayers = 0;

  /// 播放期间的网页弹窗守卫是否已挂上（避免每次 AppState 通知都重复执行脚本）。
  bool _popupGuardOn = false;

  /// 只有登录常用的几个 scheme 才自动交给系统。
  /// 其余深链（`intent://` 等）保持拦截——广告页常靠它们顺手拉起不相干的 App。
  static const Set<String> _loginSchemes = <String>{
    'weixin',
    'wechat',
    'mqqapi',
    'mqqwpa',
    'mqqticket',
    'wtlogin',
    'alipays',
    'alipay',
    'openlogin',
    'sinaweibo',
    'taobao',
  };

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
        // 0.7.10：补上 0.6.0“能力对等”漏掉的一条——标签页里长按视频
        // 以前不出浮标（主界面有、标签页没有），现在两处一致。
        onFloatMessage: _onFloatMessage,
        onClickEvent: _onClickEvent,
        onOpenPlayer: _onTakeoverOpen,
        onManualFloat: _onTakeoverManualFloat,
        onUnresolvedTakeover: _onTakeoverUnresolved,
        onBlank: _onBlank,
        onAttach: _onAttach,
        onLongPress: _showLongPressMenu,
        onPullRefresh: () => widget.onPullRefresh(widget.windowId),
      ),
    );
    _app.addListener(_syncPopupGuard);
    _app.browserHost.register(_session);
    // 文档开始注入：平台视图创建后把嗅探脚本注册到本标签 WebView 的
    // document-start 阶段；已打开的旧页面需要刷新一次才吃到这层包装，
    // 之后 hls.js 最早的 m3u8 请求也会带着它自己的精确头像一起被捕获。
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || _disposed) return;
      unawaited(WebViewEarlyHooks.install());
    });
    widget.onSessionReady(widget.windowId, _session);
    widget.onCaptureReady(widget.windowId, captureThumbnail);
    widget.onScrollReaderReady(widget.windowId, readScrollY);
    widget.onLoaderReady(widget.windowId, reloadFromSnapshot, loadFromHost);
    widget.onRetryReady(
      widget.windowId,
      _retryCurrent,
      _retryAsHttp,
    );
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
    _loadWatchdog?.cancel();
    _app.removeListener(_syncPopupGuard);
    widget.onCaptureGone(widget.windowId);
    widget.onScrollReaderGone(widget.windowId);
    widget.onLoaderGone(widget.windowId);
    widget.onRetryGone(widget.windowId);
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
            // 0.8.0：只有登录常用的几个 scheme 才交给系统（主界面原有能力）；
            // 其余深链（intent:// 等）保持拦截——广告页常靠它们拉起不相干的 App
            final scheme = Uri.tryParse(url)?.scheme.toLowerCase() ?? '';
            if (_loginSchemes.contains(scheme)) {
              unawaited(_openDeepLink(url, scheme));
            }
            return NavigationDecision.prevent;
          },
          onPageStarted: (url) {
            final keepAutoScheme = _autoSchemePending;
            _autoSchemePending = false;
            if (!keepAutoScheme || _isBlank(url)) _autoScheme = false;
            _loadGuard.started(url);
            _session.beginDocument(url);
            if (_isBlank(url)) {
              _loadWatchdog?.cancel();
              return;
            }
            _armLoadWatchdog();
            // 换页了：上一页的标记全部作废（0.8.0：从主界面下沉）
            _shieldNotified = false;
            _mseNotified = false;
            _shieldedLayers = 0;
            PageCookieProbe.clear(Uri.tryParse(url)?.host ?? '');
            // 0.8.0：广告跳转拦截（从主界面下沉）
            _handleAdNavigation(url);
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
            // 回首页时会把窗口载到 about:blank：不能拿它覆盖“首页”状态
            if (_isBlank(url) || !_alive) return;
            final token = _loadToken;
            if (!_acceptPageCallback(token, url)) return;
            _loadWatchdog?.cancel();
            String? title;
            try {
              title = await _controller.getTitle();
            } catch (_) {}
            if (!_alive || token != _loadToken) return;
            final current = _windows.byId(widget.windowId);
            if (current == null ||
                !_loadGuard.isActiveWindow(windowUrl: current.url)) {
              return;
            }
            if (!_loadGuard.isStillCurrent(
              token: token,
              url: url,
              windowUrl: current.url,
            )) {
              final activeUrl = _loadGuard.currentUrl;
              if (activeUrl == null) return;
              _windows.markFinished(widget.windowId, null);
              await _refreshNav(expectedUrl: activeUrl);
              final now = _windows.byId(widget.windowId);
              if (!_alive ||
                  token != _loadToken ||
                  now == null ||
                  !_loadGuard.isCurrentPage(
                    url: activeUrl,
                    windowUrl: now.url,
                  )) {
                return;
              }
              _session.pageFinished(activeUrl, title: now.title ?? '');
              unawaited(_inject());
              return;
            }
            _windows.markFinished(widget.windowId, title);
            await _refreshNav(expectedUrl: url);
            if (!_alive ||
                token != _loadToken ||
                !_isStillCurrent(token, url)) {
              return;
            }
            // 0.9.0：失败页不写历史——以前会把“网页无法打开”当标题记进去，
            // 用户翻历史看到一堆打不开的地址。判定与下面的兜底同源。
            final isErrorPage = _isErrorPageTitle(title);
            if (!isErrorPage) {
              _session.pageFinished(url, title: title ?? '');
              await _recordHistory(url, title);
            }
            if (!_alive || !_isStillCurrent(token, url)) return;
            unawaited(_inject());
            unawaited(_syncIconFromJs(token, url));
            // 唤醒重建的标签：页面加载完再滚回原位
            unawaited(_restoreScrollIfAny(token: token, url: url));
            // 页面加载完再读一次“页面可见 Cookie”：
            // 挑战与登录态都是在这一步之后才落到 Cookie 上的
            unawaited(PageCookieProbe.refresh(
              Uri.tryParse(url)?.host ?? '',
              _readDocumentCookieLength,
            ));
            // 0.8.0：WebView 自己的错误页也会回调 onPageFinished，标题固定是
            // “网页无法打开”。HTTP 状态错误（4xx/5xx）不走 onWebResourceError，
            // 只能靠这一步兜底，否则用户看到的是没有重试入口的原生错误页。
            if (isErrorPage) await _reportErrorPage(url, token);
          },
          onUrlChange: (change) {
            final url = change.url;
            if (url == null || _isBlank(url) || !_alive) return;
            _loadGuard.urlChanged(url);
            _windows.setUrl(widget.windowId, url);
            _session.noteSpaUrlChanged(url);
            // SPA 用 pushState 换地址时不触发 onPageFinished，补读一次标题
            unawaited(_syncTitleFromJs(token: _loadToken, url: url));
          },
          onWebResourceError: (error) {
            if (!_alive || error.isForMainFrame == false) return;
            // 0.8.0：走主界面那套完整处理（http 自动回退 + 错误码翻译）
            _onLoadFailed(error);
          },
        ),
      );

    final platform = controller.platform;
    if (platform is AndroidWebViewController) {
      platform.setMediaPlaybackRequiresUserGesture(false);
      platform.setAllowFileAccess(false);
    }
    // 0.8.1：把 WebView 的真实 UA 交给下载器与播放代理（0.8.0 拆主界面时弄丢了）。
    // 源站是按 WebView 的 UA 发地址的，下载器拿兜底 UA 去取等于“同一个地址、另一个
    // 客户端”，不少 CDN 直接 403——这就是 0.4.4“能播不能下”的根因，别再丢第二次。
    unawaited(_adoptWebViewUserAgent(controller));
    return controller;
  }

  /// 采纳 WebView 的 UA（`UserAgent.adopt` 只接受看起来像浏览器的值）。
  Future<void> _adoptWebViewUserAgent(WebViewController controller) async {
    try {
      final ua = await controller.getUserAgent();
      UserAgent.adopt(ua);
      logD('Web', 'adopt UA ${UserAgent.current.length} chars');
    } catch (_) {}
  }

  /// 轻提示统一走 AppState（与本页父级同一个出口）。
  void _toast(String message) {
    if (!mounted) return;
    context.read<AppState>().showToast(message);
  }

  static const String _kBlank = 'about:blank';

  bool _isBlank(String? url) => url == null || url.isEmpty || url == _kBlank;

  bool _isCurrentWindowPage(String url) {
    final window = _windows.byId(widget.windowId);
    return window != null &&
        _loadGuard.isCurrentPage(url: url, windowUrl: window.url);
  }

  bool _isStillCurrent(int token, String url) {
    final window = _windows.byId(widget.windowId);
    return window != null &&
        _loadGuard.isStillCurrent(
          token: token,
          url: url,
          windowUrl: window.url,
        );
  }

  bool _acceptPageCallback(int token, String url) {
    final window = _windows.byId(widget.windowId);
    final accepted = _loadGuard.acceptsPageCallback(
      token: token,
      url: url,
      windowUrl: window?.url,
    );
    if (!accepted) {
      logD('Tabs', 'stale finish ignored: $url');
      return false;
    }
    final currentUrl = _loadGuard.currentUrl;
    if (window != null &&
        currentUrl != null &&
        !sameWebLoadUrl(window.url, currentUrl)) {
      _windows.setUrl(widget.windowId, currentUrl);
    }
    return true;
  }

  Future<void> _load(Uri? uri, {bool autoScheme = false}) async {
    if (uri == null || (uri.scheme != 'http' && uri.scheme != 'https')) {
      if (_alive) {
        _windows.setError(widget.windowId, '地址无效，请重新输入');
      }
      return;
    }
    final url = uri.toString();
    _loadGuard.request(url);
    _autoScheme = autoScheme;
    _autoSchemePending = autoScheme;
    _armLoadWatchdog();
    if (_alive) _windows.markStarted(widget.windowId, url);
    try {
      await _controller.loadRequest(uri);
      if (!_alive || !_isCurrentWindowPage(url)) return;
      await _refreshNav(expectedUrl: url);
    } catch (_) {
      if (_alive && _isCurrentWindowPage(url)) {
        _windows.setError(widget.windowId, '页面加载失败，请检查网址后重试');
      }
    }
  }

  // ---- 0.8.0：从主界面下沉的页面能力（广告拦截 / http 回退 / 看门狗 / 错误兜底）----

  /// 主框架加载超时兜底（25 秒）。
  ///
  /// WebView 在“连接已建立但服务器一直不回包”时会既不报错也不回调
  /// `onPageFinished`：没有这个超时，进度条就会一直转，用户面对一片空白。
  void _armLoadWatchdog() {
    _loadWatchdog?.cancel();
    _loadWatchdog = Timer(const Duration(seconds: 25), () {
      if (!_alive) return;
      final w = _windows.byId(widget.windowId);
      if (w == null || !w.loading || w.error != null) return;
      logD('Tabs', 'load watchdog fired: ${w.url}');
      _windows.setError(
        widget.windowId,
        '等了 25 秒仍没有响应，服务器可能暂时不可用',
      );
    });
  }

  /// 主框架加载失败：先判断能不能自动回退 http，再落到可重试的错误卡片。
  void _onLoadFailed(WebResourceError err) {
    // 回退 http 之后，https 那次的错误回调可能才姗姗来迟：地址已经变了，
    // 不要把旧地址的失败盖到正在加载的新页面上
    final token = _loadToken;
    final w = _windows.byId(widget.windowId);
    if (!_alive || w == null) return;
    final failing = (err.url != null && err.url!.isNotEmpty) ? err.url! : w.url;
    if (failing == null || failing.isEmpty) return;
    if (!_loadGuard.acceptsFailure(
      token: token,
      url: failing,
      windowUrl: w.url,
    )) {
      logD('Tabs', 'stale failure ignored: $failing');
      return;
    }
    final failedUrl = _loadGuard.currentUrl ?? failing;
    if (!sameWebLoadUrl(w.url, failedUrl)) {
      _windows.setUrl(widget.windowId, failedUrl);
    }
    _loadWatchdog?.cancel();
    final uri = Uri.tryParse(failedUrl);
    final retryHttp = canAutoRetryHttp(
      autoScheme: _autoScheme,
      failedUrl: failedUrl,
      retriedHosts: _httpRetried,
    );
    _autoScheme = false;
    _autoSchemePending = false;
    // 只支持 HTTP 的站点：我们补出来的 https 走不通，自动退回 http 再试
    if (retryHttp && uri != null) {
      logD('Tabs', 'https failed (${err.errorCode}), retry http: $failedUrl');
      unawaited(_load(uri.replace(scheme: 'http')));
      _toast('该站点不支持 HTTPS，已改用 HTTP 重新打开');
      return;
    }
    logD('Tabs', 'load failed ${err.errorCode} $failedUrl ${err.description}');
    _windows.setError(widget.windowId, _describeLoadError(err));
  }

  /// HTTP 状态错误（404 / 403 / 5xx）只会渲染成 WebView 自带的错误页，
  /// 不会触发 `onWebResourceError`。这里从错误页正文里挖出 `net::ERR_*`，
  /// 换成应用自己的可重试卡片。
  Future<void> _reportErrorPage(String url, int token) async {
    final w = _windows.byId(widget.windowId);
    // 已经在加载 / 已经有错误了就别再盖一层（自动回退 http 时会出现这个时序）
    if (!_alive ||
        w == null ||
        w.loading ||
        w.error != null ||
        !_loadGuard.isStillCurrent(
          token: token,
          url: url,
          windowUrl: w.url,
        )) {
      return;
    }
    var code = '';
    try {
      final raw = await _controller.runJavaScriptReturningResult(
        'String(document.body&&document.body.innerText||"").slice(0,400)',
      );
      final hit = RegExp(r'net::[A-Z_]+').firstMatch(raw.toString());
      code = hit?.group(0) ?? '';
    } catch (_) {}
    final now = _windows.byId(widget.windowId);
    if (!_alive ||
        now == null ||
        now.loading ||
        now.error != null ||
        !_loadGuard.isStillCurrent(
          token: token,
          url: url,
          windowUrl: now.url,
        )) {
      return;
    }
    logD('Tabs', 'error page $url code=${code.isEmpty ? '-' : code}');
    _windows.setError(
      widget.windowId,
      code.isEmpty ? '站点没有返回可用内容，连接被中断或请求被拒绝' : '站点没有返回可用内容（$code）',
    );
  }

  bool _isErrorPageTitle(String? title) {
    final text = title ?? '';
    return text.contains('网页无法打开') || text.contains('Webpage not available');
  }

  /// 把 `net::ERR_*` 翻译成一句能指导下一步的中文，原始错误码附在后面。
  String _describeLoadError(WebResourceError err) {
    final hint = switch (err.errorType) {
      WebResourceErrorType.hostLookup => '域名解析失败，网址可能写错，或当前网络无法解析',
      WebResourceErrorType.timeout => '连接超时，服务器一直没有响应',
      WebResourceErrorType.connect => '无法连接到服务器，站点可能拒绝访问或被网络拦截',
      WebResourceErrorType.failedSslHandshake => 'HTTPS 握手失败，证书可能已过期或不受信任',
      WebResourceErrorType.io => '连接被中途断开，服务器没有返回完整内容',
      WebResourceErrorType.redirectLoop => '重定向次数过多，站点配置可能有误',
      WebResourceErrorType.badUrl => '网址格式不正确',
      WebResourceErrorType.tooManyRequests => '请求过于频繁，被站点临时限制',
      WebResourceErrorType.authentication ||
      WebResourceErrorType.proxyAuthentication =>
        '需要先通过身份验证',
      _ => '连接被中断或服务器没有返回内容',
    };
    final raw = err.description.trim();
    return raw.isEmpty ? hint : '$hint（$raw）';
  }

  /// 错误卡片上的“重试”：按当前地址重新加载一次。
  void _retryCurrent() {
    final w = _windows.byId(widget.windowId);
    final url = w?.url;
    if (url == null || url.isEmpty) return;
    _windows.clearError(widget.windowId);
    unawaited(_load(Uri.tryParse(url)));
  }

  /// 错误卡片上的“改用 HTTP”：https 站点在部分网络下握手被掐、
  /// 而站点本身也提供 http 时，这一步往往能直接打开。
  void _retryAsHttp() {
    final w = _windows.byId(widget.windowId);
    final url = w?.url;
    final uri = url == null ? null : Uri.tryParse(url);
    if (uri == null || uri.scheme != 'https') return;
    _windows.clearError(widget.windowId);
    unawaited(_load(uri.replace(scheme: 'http')));
  }

  /// 广告跳转拦截：点了视频却被带到广告页时自动退回。
  void _handleAdNavigation(String url) {
    final verdict = AdFilter.inspectPage(url);
    if (!verdict.isAd) {
      if (_adDetour) {
        _adDetour = false;
        _adSkipNotified = false;
        _toast('已从广告页返回，再点一次视频即可播放');
      }
      _autoSkippedAd = false;
      return;
    }
    final clickedAt = _lastClickAt;
    final fromClick = clickedAt != null &&
        DateTime.now().difference(clickedAt) < const Duration(seconds: 6);
    if (!fromClick) return;

    logD('Ad', 'detour ${verdict.reason} $url');
    _adDetour = true;
    if (!verdict.isHighConfidenceAd) {
      _notifyAdSkipped(verdict.reason);
      return;
    }
    if (_autoSkippedAd) return;
    _autoSkippedAd = true;
    // 高置信广告页：给它半秒开始渲染就退回，用户不必手动按返回
    Timer(const Duration(milliseconds: 500), () async {
      if (!_alive) return;
      try {
        if (!await _controller.canGoBack()) return;
        await _controller.goBack();
        _toast('已自动跳过广告页，再点一次视频即可播放');
      } catch (_) {}
    });
  }

  /// 播放中接管网页的弹窗出口（`window.open` / `alert` / `confirm` / `prompt`）。
  ///
  /// 原生 JS 对话框是系统窗口，会压在 Flutter 浮层之上：用户想点播放键，
  /// 实际点到的是弹窗，还会被拖走。播放器一关就把出口原样还原，
  /// 不影响站点后续用 `window.open` 打开登录页这类正常功能。
  /// （0.8.0：从主界面下沉）
  void _syncPopupGuard() {
    if (!_alive) return;
    final settings = context.read<SettingsState>();
    final want = _app.player != null && settings.playerBlockPagePopups;
    if (want == _popupGuardOn) return;
    _popupGuardOn = want;
    final js = want ? kPlaybackGuardJs : kPlaybackGuardRestoreJs;
    unawaited(_controller.runJavaScript(js).catchError((Object _) {}));
  }

  /// 把登录深链递交给系统：能起 App 就切过去，起不来给一句人话，
  /// 不让用户面对一个“点了没反应”的按钮。（0.8.0：从主界面下沉）
  Future<void> _openDeepLink(String url, String scheme) async {
    if (!_loginSchemes.contains(scheme)) return;
    logD('Web', 'deeplink $scheme');
    final ok = await OpenExternal.open(url);
    if (_alive) _toast(ok ? '已交给外部应用，授权完成后返回' : '没有找到能打开该登录方式的应用');
  }

  /// 读本页 `document.cookie` 的字符数。
  ///
  /// 只用来区分两种 403：该域压根没有 Cookie，还是 Cookie 存在但都是 HttpOnly
  /// （`CookieManager.getCookie` 看不到）。返回 null 表示读不到，绝不返回 0 冒充。
  Future<int?> _readDocumentCookieLength() async {
    final token = _loadToken;
    final pageUrl = _windows.byId(widget.windowId)?.url;
    if (pageUrl == null) return null;
    try {
      final raw = await _controller
          .runJavaScriptReturningResult('document.cookie.length');
      if (!_alive || !_isStillCurrent(token, pageUrl)) return null;
      return int.tryParse(raw.toString().trim());
    } catch (_) {
      return null;
    }
  }

  /// 广告命中的提示：每页只弹一次，避免连续点击刷屏。
  void _notifyAdSkipped(String reason) {
    if (_adSkipNotified) return;
    _adSkipNotified = true;
    _toast('已跳过广告页（$reason）');
  }

  Future<void> _refreshNav({String? expectedUrl}) async {
    try {
      final back = await _controller.canGoBack();
      final forward = await _controller.canGoForward();
      if (!_alive) return;
      if (expectedUrl != null && !_isCurrentWindowPage(expectedUrl)) return;
      _windows.setNavigation(
        widget.windowId,
        canGoBack: back,
        canGoForward: forward,
      );
    } catch (_) {}
  }

  /// 标题同步的第二条路：`getTitle()` 只在 onPageFinished 触发，
  /// 单页应用换路由时标题变了却不会回调，这里用 `document.title` 补一次。
  Future<void> _syncTitleFromJs({
    required int token,
    required String url,
  }) async {
    try {
      final result =
          await _controller.runJavaScriptReturningResult('document.title');
      if (!_alive || !_isStillCurrent(token, url)) return;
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
    // 0.8.0：浮标与错误卡片都换成了共用组件，这里不再需要调色板
    return RepaintBoundary(
      key: _previewKey,
      child: Stack(
        children: <Widget>[
          WebViewWidget(controller: _controller),
          // 0.7.10：长按 <video> 的“用 Nerelict 打开”浮标（与主界面对等）
          // 0.8.0：换用共用的 VideoFloatEntry（带“浮层视频已捕获”文案）
          if (_floatUrl != null)
            Positioned(
              right: 14,
              bottom: 18,
              child: VideoFloatEntry(
                overlay: _floatOverlay,
                onOpen: _openFloatPlayer,
                onDismiss: () => setState(() {
                  _floatUrl = null;
                  _floatOverlay = false;
                }),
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
    // 唤醒冻结标签必然重载一次：日志里要能和“普通导航”分开，否则排查时会误判
    logD('Tabs', 'wake-reload ${widget.windowId} url=$url');
    await _load(Uri.parse(url));
  }

  /// 由宿主直接把目标地址交给本标签加载（地址栏 / 跨域候选）。
  Future<void> loadFromHost(Uri uri, {bool autoScheme = false}) async {
    if (_disposed) return;
    await _load(uri, autoScheme: autoScheme);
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
  Future<void> _restoreScrollIfAny({
    required int token,
    required String url,
  }) async {
    if (_restoredOnce || !_isStillCurrent(token, url)) return;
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
      if (_disposed || !_alive || !_isStillCurrent(token, url)) return;
      try {
        await _controller.runJavaScript(js);
      } catch (_) {
        return;
      }
    }
    logD('Tabs',
        'restored scroll ${widget.windowId} -> ${target.toStringAsFixed(0)}');
  }

  /// 读页面声明的站点图标，记进窗口快照（标签卡片用）。
  Future<void> _syncIconFromJs(int token, String url) async {
    try {
      final raw = await _controller.runJavaScriptReturningResult(kPageIconJs);
      final text = raw.toString().replaceAll('"', '').trim();
      if (!_alive || !_isStillCurrent(token, url)) return;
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
    // 换页会丢掉上一页的守卫：播放器还开着就补挂一次
    if (_popupGuardOn) {
      try {
        await _controller.runJavaScript(kPlaybackGuardJs);
      } catch (_) {}
    }
  }

  /// 仲裁落定且原页面已成功停声：按决策一次性打开内置播放器。
  void _onTakeoverOpen(OpenPlayerEffect effect) {
    if (!_alive) return;
    final decision = effect.decision;
    final window = _windows.byId(widget.windowId);
    final title = decision.title.trim().isNotEmpty
        ? decision.title
        : (window?.title ?? '');
    final openAt = _session.takeoverNow;
    logD(
      'Takeover',
      'open window=${widget.windowId} session=${decision.session} '
          'format=${decision.formatHint.wireName} '
          'confirmedAt=${(_session.confirmedAt ?? openAt).inMilliseconds} '
          'decisionAt=${(_session.decisionAt ?? openAt).inMilliseconds} '
          'pauseDoneAt=${(_session.pauseDoneAt ?? openAt).inMilliseconds} '
          'openAt=${openAt.inMilliseconds}',
    );
    final media = _session.store.findMedia(decision.url);
    final picked = media == null
        ? null
        : _pickPlaybackCandidate(_session.store, media, 'takeover');
    final item = picked?.item;
    final candidate = picked?.candidate;
    final chosenUrl = candidate?.url ?? decision.url;
    final exactHeaders = candidate?.headers ?? const <String, String>{};
    final chosenHeaders =
        exactHeaders.isNotEmpty ? exactHeaders : decision.headers;
    _app.openPlayer(
      url: chosenUrl,
      title: title,
      referer: decision.referer.isEmpty ? window?.url : decision.referer,
      headers: chosenHeaders,
      headersByOrigin: item?.headersByOriginFor(chosenUrl) ??
          const <String, Map<String, String>>{},
      credentialsByOrigin:
          item?.credentialsByOriginFor(chosenUrl) ?? const <String, String>{},
      formatHint: item?.formatHint ?? decision.formatHint,
      ephemeralHeaders: decision.ephemeralHeaders,
      relaySessionId: widget.windowId,
    );
  }

  /// 自动接管关闭时，浮层命中只留一个手动入口浮标，不打断浏览。
  void _onTakeoverManualFloat(ManualFloatEffect effect) {
    if (!_alive || _app.player != null) return;
    final entry = effect.entry;
    if (_floatUrl == entry.url && _floatOverlay) return;
    if (!mounted) return;
    setState(() {
      _floatUrl = entry.url;
      _floatPage = entry.referer;
      _floatTitle = entry.title;
      _floatHeaders = entry.headers;
      _floatFormatHint = entry.formatHint;
      _floatEphemeral = entry.ephemeralHeaders;
      _floatOverlay = true;
    });
  }

  /// 拿不到唯一主视频时保留列表并提示一次，绝不猜地址打开。
  void _onTakeoverUnresolved(UnresolvedTakeoverEffect effect) {
    if (!_alive) return;
    final message =
        effect.reason == TakeoverUnresolvedReason.ambiguousCandidates
            ? '发现多个候选视频，未自动打开，请在嗅探列表中选择'
            : '未确认到主视频，已保留在嗅探列表';
    _toast(message);
  }

  /// 点击捕获：媒体命中已由 `BrowserSession` 交给仲裁器，宿主只处理提示。
  Future<void> _onClickEvent(ClickSniffEvent event) async {
    if (!_alive) return;
    switch (event.type) {
      case ClickEventType.click:
      case ClickEventType.confirm:
        // 记下点击时刻：广告跳转拦截靠它判断“是不是刚点完就被带走”
        _lastClickAt = DateTime.now();
        break;
      case ClickEventType.mse:
        // blob 地址拿不到真实 URL：退回被动嗅探，把请求记录再扫一遍
        try {
          await _controller.runJavaScript(kManualSniffJs);
          await _controller.runJavaScript(kClickSniffScanJs);
        } catch (_) {}
        if (_alive && !_mseNotified) {
          _mseNotified = true;
          _toast('页面使用 MSE 播放，无法取得视频直链，已重新扫描请求记录');
        }
        break;
      case ClickEventType.shield:
        // 遮挡层：第一次命中就说清楚为什么用户“点播放没反应”
        if (event.kind == 'layer' || event.kind == 'manual') {
          _shieldedLayers =
              event.kind == 'manual' ? event.sessionId : _shieldedLayers + 1;
          logD('Ad', 'shield ${event.kind} total=$_shieldedLayers');
          if (!_shieldNotified) {
            _shieldNotified = true;
            _toast('已移除广告遮挡层，再点一次即可播放');
          }
        } else if (event.kind == 'blocked') {
          // 同一次点击的第二条消息：层已经计过数，不再累加也不再提示
          logD('Ad', 'shield blocked-tap');
        } else if (event.kind == 'popup') {
          logD('Ad', 'shield popup #${event.sessionId}');
          if (!_shieldNotified) {
            _shieldNotified = true;
            _toast('已拦截广告弹窗，如未开始播放请再点一次');
          }
        }
        break;
      default:
        break;
    }
  }

  /// `target=_blank`：开新窗口；满了就在本窗口打开并提示。
  Future<void> _onBlank(String url) async {
    if (!_alive) return;
    // 0.9.1：把“谁打开的”记进新标签，返回时才知道回到哪
    final op = _windows.open(url, openerId: widget.windowId);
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
          _floatHeaders = const <String, String>{};
          _floatFormatHint = MediaFormatHint.inferFromUrl(url);
          _floatEphemeral = false;
          _floatOverlay = false;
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
    final headers = _floatHeaders;
    final formatHint = _floatFormatHint;
    final ephemeral = _floatEphemeral;
    setState(() {
      _floatUrl = null;
      _floatOverlay = false;
      _floatHeaders = const <String, String>{};
      _floatFormatHint = null;
      _floatEphemeral = false;
    });
    try {
      await _controller.runJavaScript(takeoverPauseInvokeJs(''));
    } catch (_) {}
    if (_disposed || !_alive || !mounted) return;
    _app.selectResource(url);
    final media = _session.store.findMedia(url);
    final picked = media == null
        ? null
        : _pickPlaybackCandidate(_session.store, media, 'float');
    final item = picked?.item;
    final candidate = picked?.candidate;
    final chosenUrl = candidate?.url ?? url;
    final exactHeaders = candidate?.headers ?? const <String, String>{};
    final chosenHeaders = exactHeaders.isNotEmpty ? exactHeaders : headers;
    _app.openPlayer(
      url: chosenUrl,
      title: title,
      referer: page.startsWith('http') ? page : null,
      headers: chosenHeaders,
      headersByOrigin: item?.headersByOriginFor(chosenUrl) ??
          const <String, Map<String, String>>{},
      credentialsByOrigin:
          item?.credentialsByOriginFor(chosenUrl) ?? const <String, String>{},
      formatHint: item?.formatHint ?? formatHint,
      ephemeralHeaders: ephemeral,
      relaySessionId: widget.windowId,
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
    widget.onCoverStart();
    String? action;
    try {
      action = await showModalBottomSheet<String>(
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
                leading:
                    Icon(Icons.download_outlined, size: 20, color: p.accent),
                title:
                    Text('下载', style: TextStyle(fontSize: 14, color: p.text)),
                onTap: () => Navigator.of(ctx).pop('download'),
              ),
              const SizedBox(height: 8),
            ],
          ),
        ),
      );
    } finally {
      widget.onCoverEnd();
    }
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
          Text('没有打开的标签', style: TextStyle(color: p.textSub, fontSize: 14)),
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

/// 读页面滚动位置。
///
/// 只读 `window.scrollY` 不够：相当一部分站点（含 bing 移动版）把内容放在
/// `documentElement` 或独立的滚动容器里，`window.scrollY` 一直是 0。
/// 这里取“三处里最大的那个”，读不到就是 0。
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

/// 切换器路由的重建信号（0.8.4）。
///
/// 缩略图、会话就绪这些只存在宿主 State 里，`WindowsState` 不知道它们变了；
/// 路由的 `builder` 又只跑一次——不单独 tick，切换器就永远停在打开那一刻的图。
class _HostTicker extends ChangeNotifier {
  void tick() => notifyListeners();
}
