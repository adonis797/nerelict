/// 浏览器多窗口：一次进入会话里可以开多个独立 WebView 窗口。
///
/// 设计取舍（与单窗口主界面刻意分开）：
/// - 每个窗口一个 `WebViewController` + 一份 `BrowserWindow` 快照，用 `IndexedStack`
///   保活，切换窗口只换 index，不重建别人的 State；
/// - 多窗口与主界面**能力对等**（0.6.0）：每个窗口一个 `BrowserSession`，
///   自带嗅探列表、点击捕获、浮层播放与下载；状态按窗口隔离，切窗口不丢、不清别人。
///   `target=_blank` 与附件直链也在这里接管（开新窗口 / 进下载队列）；
/// - 窗口元数据留在 `WindowsState`，`WebViewController` 由 `BrowserWindowView` 持有，
///   关闭窗口或退出页面时统一走 `_releaseController()`：先换掉导航回调，
///   再卸载到 `about:blank`，让页面里的媒体、定时器和请求停下来。
///
/// 交互按主流手机浏览器的习惯摆：顶部一条地址栏、底部一条工具条
/// （后退 / 前进 / 首页 / 窗口 / 关闭），窗口列表收进「窗口」里以卡片总览，
/// 不再常驻一条标签条——常驻标签条在窄屏上会挤掉地址栏，切窗口也不直观。
/// 新建窗口直接落在首页（搜索框 + 常用站点），而不是先弹一个要网址的对话框。
///
/// 0.6.1 收口三件事：
/// - 切走窗口时暂停被离开窗口里的网页媒体（`_onActiveWindowChanged` → `kPauseWebVideosJs`），
///   不自动续播；进入多窗口页之前主界面同样先停声；
/// - 系统返回 / 左上角箭头在 ≥2 个窗口时二次确认，单个窗口直接退出（`PopScope`）；
/// - ⋮ 菜单多了「下载任务」，有任务在跑时底部「窗口」按钮带一个小圆点。
library;

import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import 'package:webview_flutter/webview_flutter.dart';
import 'package:webview_flutter_android/webview_flutter_android.dart';

import '../models/browser_window.dart';
import '../models/sniffed_media.dart';
import '../services/ad_filter.dart';
import '../services/app_log.dart';
import '../services/browser_session.dart';
import '../services/click_sniff.dart';
import '../services/player_probe_js.dart';
import '../services/session_policy.dart';
import '../services/sniff_store.dart';
import '../state/app_state.dart';
import '../state/history_state.dart';
import '../state/settings_state.dart';
import '../state/window_registry.dart';
import '../state/windows_state.dart';
import 'app_theme.dart';
import 'download_tasks_page.dart';
import 'neon_progress_bar.dart';
import 'widgets/home_search_box.dart';

/// 多窗口会话的入口。
///
/// [initialUrl] 由主界面传入当前地址，进入后作为第一个窗口打开；为空则直接开一个
/// 落在首页的空白窗口。每次 push 都是一份新的 `WindowsState`，退出页面不会留下
/// 后台常驻的 WebView，也不会有跨会话的重复实例。
class BrowserWindowsPage extends StatelessWidget {
  const BrowserWindowsPage({super.key, this.initialUrl});

  final String? initialUrl;

  @override
  Widget build(BuildContext context) {
    return ChangeNotifierProvider<WindowsState>(
      create: (_) => WindowsState(),
      child: _BrowserWindowsView(initialUrl: initialUrl),
    );
  }
}

class _BrowserWindowsView extends StatefulWidget {
  const _BrowserWindowsView({required this.initialUrl});

  final String? initialUrl;

  @override
  State<_BrowserWindowsView> createState() => _BrowserWindowsViewState();
}

class _BrowserWindowsViewState extends State<_BrowserWindowsView> {
  late final WindowsState _windows;

  /// 窗口 id → controller。控制条的前进 / 后退 / 刷新按活动窗口从这里取。
  final Map<String, WebViewController> _controllers =
      <String, WebViewController>{};

  /// 每个窗口的能力包（嗅探列表 + 四个通道）。窗口 view 建好之后登记进来，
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

  /// 上一次看到的活动窗口 id：活动窗口一变，就给离开的那个窗口注入暂停脚本（0.6.1）。
  String? _lastActiveId;

  @override
  void initState() {
    super.initState();
    _windows = context.read<WindowsState>();
    // 切窗口的路径不止一条：点卡片、长按「窗口」、点「+」新建、`target=_blank`
    // 开新窗口、在某个窗口里导航……逐个入口加暂停都会漏（0.6.1 真机验证时
    // 「点 + 新建」就没停声）。统一收口在这里：活动窗口换了就停掉离开的那个。
    _windows.addListener(_onActiveWindowChanged);
    // 放在首帧之后：`open()` / `openBlank()` 会 notifyListeners，
    // 不能在 build 阶段改状态
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || _initialOpened) return;
      _initialOpened = true;
      final url = widget.initialUrl;
      if (url != null && url.startsWith('http')) {
        final op = _windows.open(url);
        if (!op.ok) _toast(op.message ?? '无法打开窗口');
      } else {
        // 没有可接管的地址就开一个首页窗口，用户进来就有地方输入
        _newWindow();
      }
      _lastActiveId = _windows.activeId;
    });
  }

  /// 活动窗口变了：暂停被离开的那个窗口里的网页媒体。
  ///
  /// `IndexedStack` 只换可见性——被切走的窗口仍在树上，WebView 里的 `<video>`
  /// 会继续出声，用户会以为是当前窗口自己在响。
  /// 只暂停、不恢复：自动续播会在公共场合突然出声，要不要播由用户点一下决定。
  void _onActiveWindowChanged() {
    if (_disposed) return;
    final current = _windows.activeId;
    final previous = _lastActiveId;
    _lastActiveId = current;
    if (previous == null || previous == current) return;
    _pauseWindowMedia(previous);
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
    // 兜底：正常路径下每个窗口的 view 会先 dispose 并注销自己的 controller；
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
      _toast('窗口 ${(next < 0 ? windows.count - 1 : next % windows.count) + 1}'
          '/${windows.count}');
    }
  }

  /// 退出多窗口页：≥2 个窗口时二次确认，单个窗口直接返回（确认是打扰）。
  Future<void> _requestExit() async {
    if (!mounted) return;
    final count = _windows.count;
    if (count < 2) {
      Navigator.of(context).pop();
      return;
    }
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('退出多窗口'),
        content: Text('关闭全部 $count 个标签？窗口里的页面与进度不会保留。'),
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
    Navigator.of(context).pop();
  }

  Future<void> _openDownloadTasks() async {
    if (!mounted) return;
    await Navigator.of(context).push<void>(
      MaterialPageRoute<void>(builder: (_) => const DownloadTasksPage()),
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

    final children = <Widget>[
      for (final w in windows)
        BrowserWindowView(
          // key 必须按窗口 id：IndexedStack 按位置复用 child，移除中间一个窗口时
          // 没有 key 会把旧窗口的 State / controller 错配到新窗口上
          key: ValueKey<String>('browser-window-${w.id}'),
          windowId: w.id,
          initialUrl: w.url,
          onControllerReady: _onControllerReady,
          onControllerReleased: _onControllerReleased,
          onSessionReady: _onSessionReady,
          onSessionChanged: () {
            if (mounted) setState(() {});
          },
        ),
    ];
    final index = state.activeIndex;
    final stackIndex = index < 0
        ? 0
        : (index < children.length ? index : children.length - 1);
    final showHome = active != null && active.isHome;

    return PopScope(
      // 一律接管：系统返回与左上角箭头都走 `_requestExit`，
      // 命令式 `pop()` 仍会触发回调（`didPop == true`），那里直接放行。
      canPop: false,
      onPopInvokedWithResult: (didPop, _) {
        if (didPop) return;
        unawaited(_requestExit());
      },
      child: Scaffold(
        backgroundColor: p.bg,
        body: SafeArea(
          bottom: false,
          child: Column(
            children: <Widget>[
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
                        child: _WindowHomeView(
                          key: ValueKey<String>('window-home-${active.id}'),
                          onOpen: (text) => _loadInWindow(active.id, text),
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
              if (windows.isNotEmpty) _buildBottomBar(p, state, active),
            ],
          ),
        ),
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
            tooltip: '返回主界面',
            constraints: const BoxConstraints.tightFor(width: 38, height: 38),
            padding: EdgeInsets.zero,
            icon: Icon(Icons.arrow_back, size: 20, color: p.textSub),
            onPressed: _requestExit,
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
            tooltip: '新建窗口',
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
              }
            },
            itemBuilder: (_) => <PopupMenuEntry<String>>[
              const PopupMenuItem<String>(value: 'refresh', child: Text('刷新')),
              const PopupMenuItem<String>(value: 'home', child: Text('回到首页')),
              // 0.6.1：加入下载后要能直接看到进度，不必退出多窗口回文件页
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

  /// 底部工具条：后退 / 前进 / 首页 / 窗口 / 关闭。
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
              // 长按 = 切到上一个窗口（0.6.0），点击仍然打开卡片总览
              child: InkWell(
                onTap: _showWindowManager,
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
                        '窗口 ${state.count}',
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
      _toast('窗口尚未就绪，请稍后再试');
      return;
    }
    final uri = Uri.tryParse(url);
    if (uri == null || (uri.scheme != 'http' && uri.scheme != 'https')) {
      _toast('地址无效');
      return;
    }
    // 在某个窗口里导航：它本来就是「进入的窗口」，离开的窗口由
    // `_onActiveWindowChanged` 统一停声。
    _windows.activate(id);
    _windows.markStarted(id, url);
    unawaited(_performLoad(id, controller, uri));
  }

  void _loadInActive(String raw) {
    final id = _windows.activeId;
    if (id == null) {
      // 没有窗口时，地址栏输入等价于「开一个窗口并加载它」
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

  /// 新建窗口：默认落在首页；[url] 非空时直接加载该地址。
  void _newWindow({String? url}) {
    final raw = url?.trim() ?? '';
    if (raw.isEmpty) {
      final op = _windows.openBlank();
      if (!op.ok) {
        _toast(op.message ?? '无法新建窗口');
        return;
      }
      _urlCtrl.clear();
      return;
    }
    final parsed = normalizeWindowInput(raw);
    if (parsed.isInvalid) {
      _toast(parsed.message ?? '地址无效');
      return;
    }
    final op = _windows.open(_resolveInput(parsed));
    if (!op.ok) {
      _toast(op.message ?? '无法新建窗口');
    } else if (op.reused && op.message != null) {
      _toast(op.message!);
    }
  }

  /// 当前窗口回到首页：清掉地址与标题，WebView 停到 about:blank 等着下一次导航。
  void _goHomeActive() {
    final id = _windows.activeId;
    if (id == null) return;
    _windows.goHome(id);
    final controller = _controllers[id];
    if (controller != null) {
      unawaited(_reloadOnly(controller, Uri.parse('about:blank')));
    }
    _urlCtrl.clear();
  }

  /// 关闭一个窗口。关掉最后一个就直接退出多窗口页——`_requestExit` 的确认只针对
  /// 「还有别的窗口会被一起带走」的情况，已经只剩一个时再问一遍是打扰。
  void _closeWindow(String id) {
    if (_windows.count <= 1) {
      // `pop()` 是命令式的：PopScope 的 `canPop: false` 只拦系统返回，不会重复弹确认
      Navigator.of(context).pop();
      return;
    }
    _windows.close(id);
  }

  Future<void> _confirmCloseAll() async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('关闭全部窗口'),
        content: Text('将关闭当前 ${_windows.count} 个窗口，浏览状态不会保留。'),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text('关闭'),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    // 已经在菜单里确认过：命令式 `pop()` 不走 PopScope 的询问，不会再弹一遍
    Navigator.of(context).pop();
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

  /// 窗口总览：卡片网格，点卡片切换、点 × 关闭，底部可继续新建。
  Future<void> _showWindowManager() async {
    final p = paletteOf(context);
    final state = context.read<WindowsState>();
    await showModalBottomSheet<void>(
      context: context,
      backgroundColor: p.surface,
      showDragHandle: true,
      isScrollControlled: true,
      builder: (ctx) => SafeArea(
        child: ConstrainedBox(
          constraints: BoxConstraints(
            maxHeight: MediaQuery.of(ctx).size.height * 0.66,
          ),
          child: AnimatedBuilder(
            animation: state,
            builder: (context, _) {
              final windows = state.windows;
              return Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: <Widget>[
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 0, 12, 8),
                    child: Row(
                      children: <Widget>[
                        Text(
                          '窗口 ${windows.length} / ${WindowRegistry.maxWindows}',
                          style: TextStyle(
                            fontSize: 15,
                            fontWeight: FontWeight.w700,
                            color: p.text,
                          ),
                        ),
                        const Spacer(),
                        TextButton.icon(
                          onPressed: () {
                            Navigator.of(ctx).pop();
                            _newWindow();
                          },
                          icon: const Icon(Icons.add, size: 17),
                          label: const Text('新建窗口',
                              style: TextStyle(fontSize: 12.5)),
                        ),
                      ],
                    ),
                  ),
                  Flexible(
                    child: GridView.builder(
                      padding: const EdgeInsets.fromLTRB(12, 0, 12, 16),
                      gridDelegate:
                          const SliverGridDelegateWithFixedCrossAxisCount(
                        crossAxisCount: 2,
                        mainAxisSpacing: 10,
                        crossAxisSpacing: 10,
                        childAspectRatio: 1.45,
                      ),
                      itemCount: windows.length,
                      itemBuilder: (context, i) {
                        final w = windows[i];
                        return _WindowCard(
                          window: w,
                          selected: w.id == state.activeId,
                          sniffCount: _sessions[w.id]?.store.count ?? 0,
                          onTap: () {
                            // 停声由 `_onActiveWindowChanged` 统一处理；
                            // 已经停在当前窗口时 `activate` 返回 false，点一下仍要收起总览。
                            state.activate(w.id);
                            Navigator.of(ctx).pop();
                          },
                          onClose: () {
                            if (windows.length <= 1) {
                              // 只剩一个窗口还点 ×：与底部「关闭」同一条规则，直接退出
                              Navigator.of(ctx).pop();
                              Navigator.of(context).pop();
                              return;
                            }
                            state.close(w.id);
                          },
                        );
                      },
                    ),
                  ),
                ],
              );
            },
          ),
        ),
      ),
    );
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

/// 窗口总览里的一张卡片。
class _WindowCard extends StatelessWidget {
  const _WindowCard({
    required this.window,
    required this.selected,
    required this.onTap,
    required this.onClose,
    this.sniffCount = 0,
  });

  final BrowserWindow window;
  final bool selected;

  /// 这个窗口这一页捕获到的资源数（0 时不显示角标）。
  final int sniffCount;
  final VoidCallback onTap;
  final VoidCallback onClose;

  @override
  Widget build(BuildContext context) {
    final p = paletteOf(context);
    final host = window.url == null ? '' : (Uri.tryParse(window.url!)?.host ?? '');
    return GestureDetector(
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.fromLTRB(11, 9, 6, 8),
        decoration: BoxDecoration(
          color: p.surfaceAlt,
          borderRadius: BorderRadius.circular(12),
          border: Border.all(
            color: selected ? kAccent : p.border,
            width: selected ? 1.4 : 1,
          ),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Row(
              children: <Widget>[
                Expanded(
                  child: Text(
                    window.displayTitle,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 12.5,
                      height: 1.3,
                      color: p.text,
                      fontWeight:
                          selected ? FontWeight.w600 : FontWeight.w400,
                    ),
                  ),
                ),
                if (sniffCount > 0)
                  Container(
                    margin: const EdgeInsets.only(right: 2),
                    padding:
                        const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
                    decoration: BoxDecoration(
                      color: p.surface,
                      borderRadius: BorderRadius.circular(8),
                      border: Border.all(color: p.border),
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: <Widget>[
                        Icon(Icons.bolt, size: 10, color: p.accent),
                        const SizedBox(width: 1),
                        Text('$sniffCount',
                            style:
                                TextStyle(fontSize: 9.5, color: p.textSub)),
                      ],
                    ),
                  ),
                InkWell(
                  customBorder: const CircleBorder(),
                  onTap: onClose,
                  child: Padding(
                    padding: const EdgeInsets.all(4),
                    child: Icon(Icons.close, size: 14, color: p.textFaint),
                  ),
                ),
              ],
            ),
            const Spacer(),
            Text(
              host.isEmpty ? '首页' : host,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(fontSize: 10.5, color: p.textFaint),
            ),
          ],
        ),
      ),
    );
  }
}

/// 空白窗口里的首页：搜索框 + 常用站点。不加载远端页面，也不做嗅探。
class _WindowHomeView extends StatelessWidget {
  const _WindowHomeView({super.key, required this.onOpen});

  final void Function(String) onOpen;

  @override
  Widget build(BuildContext context) {
    final p = paletteOf(context);
    return Container(
      color: p.bg,
      child: SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(22, 46, 22, 24),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            HomeSearchBox(onSubmit: onOpen),
            const SizedBox(height: 24),
            Text('常用站点',
                style: TextStyle(fontSize: 12.5, color: p.textFaint)),
            const SizedBox(height: 10),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: <Widget>[
                for (final site in const <(String, String)>[
                  ('hls.js 演示页', 'https://hlsjs.video-dev.org/demo/'),
                  ('Bing', 'https://www.bing.com'),
                  ('百度', 'https://m.baidu.com'),
                  ('谷歌', 'https://www.google.com'),
                ])
                  InkWell(
                    onTap: () => onOpen(site.$2),
                    borderRadius: BorderRadius.circular(9),
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                          horizontal: 12, vertical: 8),
                      decoration: BoxDecoration(
                        color: p.surface,
                        borderRadius: BorderRadius.circular(9),
                        border: Border.all(color: p.border),
                      ),
                      child: Text(
                        site.$1,
                        style: TextStyle(fontSize: 12, color: p.textSub),
                      ),
                    ),
                  ),
              ],
            ),
          ],
        ),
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
        onClickEvent: _onClickEvent,
        onBlank: _onBlank,
        onAttach: _onAttach,
      ),
    );
    _app.browserHost.register(_session);
    widget.onSessionReady(widget.windowId, _session);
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
            // about:blank 是关闭窗口 / 回首页时卸载页面用的，必须放行
            if (url == _kBlank ||
                url.startsWith('http://') ||
                url.startsWith('https://')) {
              return NavigationDecision.navigate;
            }
            // 多窗口里不把深链交给系统应用：切出去再回来容易造成窗口状态错乱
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
  Widget build(BuildContext context) => WebViewWidget(controller: _controller);

  // ---- 注入与消息 ----

  Future<void> _inject() async {
    if (!_alive) return;
    final capture = context.read<SettingsState>().clickCapture;
    await _session.inject(clickCapture: capture);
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
      _toast(op.message ?? '无法打开新窗口');
      unawaited(_controller.loadRequest(Uri.parse(url)));
      return;
    }
    _toast(op.reused ? '该地址已在窗口里打开' : '已在新窗口打开');
  }

  /// 附件直链：进下载任务，不在窗口里渲染。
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
          Text('还没有打开的窗口',
              style: TextStyle(color: p.textSub, fontSize: 14)),
          const SizedBox(height: 8),
          Text('每个窗口独立加载网址，互不干扰',
              style: TextStyle(color: p.textFaint, fontSize: 12)),
          const SizedBox(height: 20),
          FilledButton.icon(
            onPressed: onNew,
            icon: const Icon(Icons.add),
            label: const Text('新建窗口'),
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
