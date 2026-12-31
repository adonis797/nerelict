import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'models/player_request.dart' show PlayerMode;
import 'services/app_log.dart';
import 'services/bottom_sheet_signal.dart';
import 'services/back_router.dart';
import 'services/download_notify.dart';
import 'services/media_url_refresh_native.dart';
import 'services/screen_awake.dart';
import 'state/app_state.dart';
import 'state/history_state.dart';
import 'state/settings_state.dart';
import 'state/windows_state.dart';
import 'state/web_favorites_state.dart';
import 'ui/app_theme.dart';
import 'ui/browser_windows_page.dart';
import 'ui/cyber_backdrop.dart';
import 'ui/download_tasks_page.dart';
import 'ui/motion/motion.dart';
import 'ui/player_page.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  installNativeMediaRefresh();
  installGlobalErrorLogging();
  AppLog.instance.d('App', 'launch');
  final settings = SettingsState();
  await settings.load(); // 启动前载入，避免主题闪一下
  runApp(M8BrowserApp(settings: settings));
}

class M8BrowserApp extends StatelessWidget {
  const M8BrowserApp({super.key, required this.settings});

  final SettingsState settings;

  @override
  Widget build(BuildContext context) {
    return MultiProvider(
      providers: [
        ChangeNotifierProvider<SettingsState>.value(value: settings),
        ChangeNotifierProvider(
          create: (_) => AppState(
            autoConvertMp4: () => settings.mp4Conversion,
            downloadConcurrency: () => settings.downloadConcurrency,
            wifiOnly: () => settings.wifiOnly,
            downloadRetries: () => settings.downloadRetries,
            downloadSettings: settings,
            resolveExportDir: () async {
              final prefs = await SharedPreferences.getInstance();
              return prefs.getString(SettingsState.kDownloadDirUri);
            },
            loadPlayerOffset: () async {
              final prefs = await SharedPreferences.getInstance();
              final dx = prefs.getDouble('player_offset_dx');
              final dy = prefs.getDouble('player_offset_dy');
              if (dx == null || dy == null) return null;
              return Offset(dx, dy);
            },
            savePlayerOffset: (offset) async {
              final prefs = await SharedPreferences.getInstance();
              await prefs.setDouble('player_offset_dx', offset.dx);
              await prefs.setDouble('player_offset_dy', offset.dy);
            },
          ),
        ),
        ChangeNotifierProvider(
          create: (_) {
            final history = HistoryState();
            history.load();
            return history;
          },
        ),
        ChangeNotifierProvider(
          create: (_) {
            final favorites = WebFavoritesState();
            favorites.load();
            return favorites;
          },
        ),
        // 0.7.0：标签状态提到应用级。退出标签页不再销毁标签，
        // 首页的窗口按钮也能读到真实标签数。
        // 0.7.2：启动时从盘上恢复上一次的标签；离开前台时强制写一次。
        ChangeNotifierProvider(
          create: (_) {
            final windows = WindowsState();
            // 只触发一次；标签页那边用 `ensureRestored()` 等它跑完再决定建不建新标签
            windows.ensureRestored();
            return windows;
          },
        ),
      ],
      child: Consumer<SettingsState>(
        builder: (context, s, _) => _ScreenAwake(
          enabled: s.keepScreenOn,
          child: MaterialApp(
            title: 'Nerelict',
            debugShowCheckedModeBanner: false,
            theme: buildAppTheme(s.themeMode),
            // builder 位于 Navigator 之上：浮层盖住页面、底部弹窗、SnackBar 与对话框，
            // 始终是当前应用里层级最高的内容。
            //
            // 这里刻意用 Selector 而不是 Consumer：AppState 还会因为下载进度高频通知，
            // 而这一层只关心“哪个视频、什么形态、有没有提示、小窗在哪”。
            // 若整层跟着进度重建，播放面板与浮层每 120ms 就要重新 build + layout 一次，
            // 与网页滚动争同一帧预算。
            // 0.11.1：MotionScope 放在 Navigator 之上，所有路由与浮层都能读到
            // 同一个“是否减少动效”结果（设置三态 + 系统 disableAnimations）。
            builder: (context, child) => MotionScope(
              reduce: MotionScope.resolve(context, s.reduceMotion),
              child: Selector<AppState, Object?>(
                selector: (_, s) => (
                  s.player,
                  s.playerMode,
                  s.pipActive,
                  s.hint,
                  s.playerOffset,
                ),
                builder: (context, _, __) => _PlayerLayer(
                  state: context.read<AppState>(),
                  navigator: child ?? const SizedBox.shrink(),
                ),
              ),
            ),
            // 0.9.0：让小窗知道“底部面板开着”——播放器层在 Navigator 之上，
            // 否则右下角的小窗会盖住面板自己的按钮。
            navigatorObservers: <NavigatorObserver>[BottomSheetObserver()],
            home: const HomeScreen(),
          ),
        ),
      ),
    );
  }
}

/// 负责 Nerelict 浮层的定位与拖动。
///
/// 默认仍贴在底部（保持原布局）；用户从标题栏拖动后改用绝对定位，
/// 位置写入 SharedPreferences，关闭再打开、甚至重启应用都保持不变。
class _PlayerLayer extends StatefulWidget {
  const _PlayerLayer({required this.state, required this.navigator});

  final AppState state;
  final Widget navigator;

  @override
  State<_PlayerLayer> createState() => _PlayerLayerState();
}

class _PlayerLayerState extends State<_PlayerLayer> {
  /// 小窗贴边留白
  static const double _sideMargin = 8;

  /// 底部避让高度：0.7.0 去掉底部导航后，小窗与面板只需要避开系统手势条。
  /// 原来这里是 62（导航栏高），留着会让小窗悬空 62dp。
  static const double _navBarHeight = 0;

  /// 面板顶部的安全间距（状态栏下沿再留一点）
  static const double _topInset = 6;
  final GlobalKey _panelKey = GlobalKey();

  Offset? _dragOffset;
  Offset? _dragStart;
  Offset _dragDelta = Offset.zero;
  double? _dragHeight;

  /// 播放面板在本次播放会话内的位置：
  /// 新视频默认贴着页面顶部，拖动后保持到本次播放结束（不跨视频持久化）。
  Offset? _panelOffset;
  String? _playerKey;

  @override
  void initState() {
    super.initState();
    widget.state.addListener(_syncPlayerSession);
    bottomSheetDepth.addListener(_onSheetChanged);
    _playerKey = _currentPlayerKey;
  }

  @override
  void dispose() {
    widget.state.removeListener(_syncPlayerSession);
    bottomSheetDepth.removeListener(_onSheetChanged);
    super.dispose();
  }

  void _onSheetChanged() {
    if (mounted) setState(() {});
  }

  String? get _currentPlayerKey {
    final player = widget.state.player;
    return player == null ? null : '${player.url}_${player.local}';
  }

  /// 换了视频就回到顶部：避免上一个视频拖到半屏的位置影响新视频。
  /// 这里只改字段不 setState，AppState 的同一次通知已会让本层重建。
  /// “小窗可拖动”只提示一次（进程内）。真要跨启动只提示一次得加持久化键，
  /// 这条提示的价值不值一个键位。
  static bool _miniHintShown = false;

  void _syncPlayerSession() {
    final key = _currentPlayerKey;
    if (key == _playerKey) return;
    _playerKey = key;
    if (widget.state.playerMode == PlayerMode.mini && !_miniHintShown) {
      _miniHintShown = true;
      // 提示放在会话切换之后，避免和“开始播放”的 toast 抢同一条
      Future<void>.microtask(() {
        if (mounted) widget.state.showToast('小窗可拖动，松手会自动贴边');
      });
    }
    _panelOffset = null;
    _dragOffset = null;
    _dragStart = null;
    _dragDelta = Offset.zero;
  }

  void _onPanStart(DragStartDetails _) {
    final box = _panelKey.currentContext?.findRenderObject() as RenderBox?;
    if (box == null) return;
    _dragHeight = box.size.height;
    _dragStart = box.localToGlobal(Offset.zero);
    _dragDelta = Offset.zero;
    _dragOffset = _dragStart;
  }

  void _onPanUpdate(DragUpdateDetails details) {
    final start = _dragStart;
    if (start == null) return;
    final size = MediaQuery.of(context).size;
    final mini = widget.state.playerMode == PlayerMode.mini;
    // 累加每帧位移：直接拿单帧 delta 叠加会“只动一下再回弹”
    _dragDelta += details.delta;
    final next = Offset(
      start.dx + _dragDelta.dx,
      start.dy + _dragDelta.dy,
    );
    setState(() {
      _dragOffset = mini ? _clampMini(next, size) : _clampPanel(next, size);
    });
  }

  void _onPanEnd(DragEndDetails _) {
    final offset = _dragOffset;
    if (offset == null) return;
    final size = MediaQuery.of(context).size;
    if (widget.state.playerMode == PlayerMode.mini) {
      final snapped = _clampMini(offset, size);
      // 迷你小窗：松手后贴到最近的一侧，避免停在屏幕中间挡内容
      final left = _sideMargin;
      final right = size.width - _miniWidth - _sideMargin;
      final snapRight = offset.dx + _miniWidth / 2 >= size.width / 2;
      widget.state.setPlayerOffset(
        Offset(snapRight ? right : left, snapped.dy),
      );
    } else {
      // 面板铺满两侧，只能上下移动；位置只在本次播放会话内保留
      _panelOffset = _clampPanel(offset, size);
    }
    setState(() {
      _dragOffset = null;
      _dragStart = null;
      _dragDelta = Offset.zero;
    });
  }

  /// 小窗可拖动范围：避开状态栏、底部导航与系统手势条。
  Offset _clampMini(Offset offset, Size size) {
    final media = MediaQuery.of(context);
    final minX = _sideMargin;
    final maxX = size.width - _miniWidth - _sideMargin;
    final minY = media.padding.top + 6;
    final maxY =
        size.height - media.padding.bottom - _navBarHeight - _miniHeight - 6;
    return Offset(
      offset.dx.clamp(minX, maxX < minX ? minX : maxX),
      offset.dy.clamp(minY, maxY < minY ? minY : maxY),
    );
  }

  /// 面板可拖动范围：左右铺满，所以只约束纵向，避免盖住状态栏/导航栏。
  Offset _clampPanel(Offset offset, Size size) {
    final media = MediaQuery.of(context);
    final height = _dragHeight ?? 320;
    final minY = media.padding.top + _topInset;
    final maxY =
        (size.height - media.padding.bottom - _navBarHeight - height - 6)
            .clamp(minY, size.height);
    return Offset(0, offset.dy.clamp(minY, maxY));
  }

  static const double _miniWidth = 212;
  static const double _miniHeight = 160;

  @override
  Widget build(BuildContext context) {
    final player = widget.state.player;
    final mode = widget.state.playerMode;
    // 系统画中画：整个 App 被系统缩成小窗，界面只该剩播放画面
    final pip = widget.state.pipActive;
    // 小窗用持久化位置；面板只用本次会话的位置（默认顶部）
    final offset = _dragOffset ??
        (mode == PlayerMode.mini ? widget.state.playerOffset : _panelOffset);
    final size = MediaQuery.of(context).size;
    final media = MediaQuery.of(context);
    final hint = widget.state.hint;
    final p = paletteOf(context);

    final children = <Widget>[
      // PiP 时把页面收起来但**不销毁**：Offstage 保留 State，
      // WebView 与浏览状态不会因为“切出去一次”被重建
      if (pip)
        Offstage(offstage: true, child: widget.navigator)
      else
        widget.navigator,
    ];

    if (player != null) {
      final panel = SizedBox(
        key: _panelKey,
        child: PlayerPanel(
          key: ValueKey('${player.url}_${player.local}'),
          request: player,
          pip: pip,
          onClose: widget.state.closePlayer,
          onDragStart: _onPanStart,
          onDragUpdate: _onPanUpdate,
          onDragEnd: _onPanEnd,
        ),
      );

      // 三种形态共用同一个 PlayerPanel 实例与播放内核：切换形态不会重建控制器。
      final Widget positioned;
      if (pip) {
        // 画中画窗口的比例由原生按视频宽高设置，这里直接铺满即可
        positioned = Positioned.fill(child: panel);
      } else {
        switch (mode) {
          case PlayerMode.fullscreen:
            positioned = Positioned.fill(child: panel);
            break;
          case PlayerMode.mini:
            final dockBottom = media.padding.bottom + _navBarHeight;
            final left = offset?.dx ?? size.width - _miniWidth - _sideMargin;
            // 0.9.0：底部面板开着时把小窗挪到顶部——面板高度不可预测，
            // “往上抬一点”总会漏；顶部是唯一能保证不盖住面板按钮的位置。
            final sheetOpen = bottomSheetDepth.value > 0;
            final top = offset?.dy ??
                (sheetOpen
                    ? media.padding.top + _topInset
                    : size.height - dockBottom - _miniHeight - _sideMargin);
            positioned = AnimatedPositioned(
              // 拖动时跟手（零动画），松手贴边时给一个短过渡
              duration: _dragOffset == null
                  ? const Duration(milliseconds: 220)
                  : Duration.zero,
              curve: Curves.easeOutCubic,
              left: left.clamp(
                  _sideMargin, size.width - _miniWidth - _sideMargin),
              top: top.clamp(
                media.padding.top + _topInset,
                size.height -
                    media.padding.bottom -
                    _navBarHeight -
                    _miniHeight -
                    6,
              ),
              width: _miniWidth,
              // 0.9.0：纯黑方块容易被当成“渲染失败”，给一圈描边把它和加载态分开
              child: DecoratedBox(
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(10),
                  border: Border.all(
                    color: Colors.white.withValues(alpha: 0.22),
                    width: 0.9,
                  ),
                ),
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(10),
                  child: panel,
                ),
              ),
            );
            break;
          case PlayerMode.panel:
            // 默认贴住页面顶部、左右铺满；拖动只改变纵向位置
            final minTop = media.padding.top + _topInset;
            final top = (offset?.dy ?? minTop).clamp(
              minTop,
              size.height - media.padding.bottom - _navBarHeight - 120,
            );
            positioned = Positioned(
              left: 0,
              right: 0,
              top: top,
              child: panel,
            );
        }
      }
      children.add(positioned);
    }

    // 悬停提示位于最上层：播放器浮层、页面、底部弹窗都盖不住它。
    if (hint != null && !pip) {
      children.add(Positioned(
        left: 0,
        right: 0,
        bottom: media.padding.bottom + (player == null ? 92 : 104),
        child: IgnorePointer(
          child: Center(
            child: _HintToast(
              text: hint,
              actionLabel: widget.state.hintAction,
              onAction: widget.state.hintActionTap,
              duration: widget.state.hintDuration,
              token: widget.state.hintToken,
              palette: p,
              onExpired: widget.state.clearHint,
            ),
          ),
        ),
      ));
    }

    return Stack(children: children);
  }
}

/// 约 0.5 秒后自动淡出的底部悬停提示。
class _HintToast extends StatefulWidget {
  const _HintToast({
    required this.text,
    required this.token,
    required this.palette,
    required this.onExpired,
    required this.duration,
    this.actionLabel,
    this.onAction,
  });

  final String text;
  final int token;
  final AppPalette palette;
  final void Function(int token) onExpired;
  final Duration duration;
  final String? actionLabel;
  final VoidCallback? onAction;

  @override
  State<_HintToast> createState() => _HintToastState();
}

class _HintToastState extends State<_HintToast> {
  Timer? _timer;
  Timer? _fade;
  bool _visible = false;

  @override
  void initState() {
    super.initState();
    _play();
  }

  @override
  void didUpdateWidget(covariant _HintToast oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.token != widget.token) _play();
  }

  void _play() {
    _timer?.cancel();
    _fade?.cancel();
    // 首次插帧后再显示，让淡入动画能跑起来
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) setState(() => _visible = true);
    });
    _timer = Timer(widget.duration, () => _dismiss());
  }

  void _dismiss() {
    if (!mounted) return;
    _timer?.cancel();
    setState(() => _visible = false);
    _fade?.cancel();
    _fade = Timer(const Duration(milliseconds: 160), () {
      if (mounted) widget.onExpired(widget.token);
    });
  }

  @override
  void dispose() {
    _timer?.cancel();
    _fade?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final p = widget.palette;
    final hasAction = widget.actionLabel != null;
    return AnimatedOpacity(
      opacity: _visible ? 1 : 0,
      duration: const Duration(milliseconds: 140),
      curve: Curves.easeOut,
      child: Container(
        margin: const EdgeInsets.symmetric(horizontal: 24),
        padding: const EdgeInsets.fromLTRB(16, 6, 6, 6),
        decoration: BoxDecoration(
          color: p.isCyber
              ? p.surfaceAlt.withValues(alpha: 0.96)
              : const Color(0xF21B2230),
          borderRadius: BorderRadius.circular(p.isCyber ? 3 : 20),
          border: Border.all(
            color: p.isCyber
                ? p.accent.withValues(alpha: 0.65)
                : Colors.white.withValues(alpha: 0.10),
          ),
          boxShadow: <BoxShadow>[
            BoxShadow(
              color: Colors.black.withValues(alpha: 0.28),
              blurRadius: 16,
              offset: const Offset(0, 4),
            ),
          ],
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            Icon(
              Icons.check_circle_outline,
              size: 15,
              color: p.isCyber ? p.accentAlt : const Color(0xFF7ED0A8),
            ),
            const SizedBox(width: 7),
            Flexible(
              child: Text(
                widget.text,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 12,
                  color: p.isCyber ? p.text : Colors.white,
                  fontWeight: FontWeight.w500,
                ),
              ),
            ),
            if (hasAction) ...<Widget>[
              const SizedBox(width: 4),
              TextButton(
                onPressed: () {
                  widget.onAction?.call();
                  _dismiss();
                },
                style: TextButton.styleFrom(
                  visualDensity: VisualDensity.compact,
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  padding: const EdgeInsets.symmetric(horizontal: 8),
                  minimumSize: const Size(0, 28),
                ),
                child: Text(
                  widget.actionLabel!,
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w700,
                    color: p.isCyber ? p.accent : const Color(0xFF8FD3FF),
                  ),
                ),
              ),
            ],
            const SizedBox(width: 2),
            InkWell(
              onTap: _dismiss,
              customBorder: const CircleBorder(),
              child: Padding(
                padding: const EdgeInsets.all(5),
                child: Icon(
                  Icons.close,
                  size: 14,
                  color: p.isCyber ? p.textFaint : Colors.white60,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// 主界面：单页浏览器（0.7.0 起没有底部导航），同时统一处理系统返回键。
///
/// 返回顺序：收播放器 → 页面拦截器（网页回退 / 收起筛选）→ 首页再按一次退出。
/// 文件与设置现在是首页与右上角菜单 push 出来的路由，返回键由路由自己 pop，
/// 不再需要“先切回浏览器标签”这一步。
class HomeScreen extends StatefulWidget {
  const HomeScreen({super.key});

  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen> with WidgetsBindingObserver {
  DateTime? _lastBackAt;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    // 点“下载完成”通知要落在下载页：原生侧发 `openDownloads`，由这里 push 下载任务页。
    DownloadNotify.instance.onOpenDownloads = _openDownloadsFromNotice;
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    DownloadNotify.instance.onOpenDownloads = null;
    super.dispose();
  }

  /// 离开前台时把标签立刻写盘（0.7.2）。
  ///
  /// 用户划掉进程前最后一个动作常常就是“切走”；只靠 600ms 的合并窗口，
  /// 那一次改动可能还没落盘就没了。
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.paused) {
      unawaited(context.read<WindowsState>().persistNow());
    }
  }

  Future<void> _openDownloadsFromNotice() async {
    if (!mounted) return;
    await Navigator.of(context).push(
      MaterialPageRoute<void>(builder: (_) => const DownloadTasksPage()),
    );
  }

  Future<void> _handleBack(AppState state) async {
    // 0.8.1：整条链只在这里，顺序见 `services/back_router.dart`。
    // 以前标签宿主自己也挂了一个 `PopScope`，两个回调同属根路由——
    // 框架会把一次返回广播给两边，于是“后退一页”与“再按一次退出”同时发生。
    final now = DateTime.now();
    final exitArmed = _lastBackAt != null &&
        now.difference(_lastBackAt!) < const Duration(seconds: 2);

    var action = resolveShellBack(
      hasPlayer: state.player != null,
      playerIsMini: state.playerMode == PlayerMode.mini,
      pageTried: false,
      exitArmed: exitArmed,
    );
    if (action == ShellBack.closePlayer) {
      logD('Back', 'close player first (mode=${state.playerMode.name})');
      state.closePlayer();
      return;
    }

    // 页面层：浏览器宿主（总览 / 网页后退 / 回首页）与文件页各自注册的拦截器。
    // **它消费掉就结束**，不再问第二趟，否则一次返回会走两步。
    //
    // 0.8.2：消费掉也意味着退出武装作废——用户已经换了个位置，
    // 下一次按返回不是“同一情境的第二次”，不该直接退出 App。
    final consumed = await state.handleBack();
    _lastBackAt = exitArmAfterPageBack(_lastBackAt, consumed);
    if (consumed) return;
    action = resolveShellBack(
      hasPlayer: state.player != null,
      playerIsMini: state.playerMode == PlayerMode.mini,
      pageTried: true,
      exitArmed: exitArmed,
    );
    switch (action) {
      case ShellBack.closeMini:
        logD('Back', 'close mini player after page back');
        state.closePlayer();
        return;
      case ShellBack.exitApp:
        _lastBackAt = null;
        await SystemNavigator.pop();
        return;
      case ShellBack.promptExit:
        _lastBackAt = now;
        state.showToast('再按一次退出');
        return;
      case ShellBack.closePlayer:
        state.closePlayer();
        return;
      case ShellBack.askPage:
        return;
    }
  }

  @override
  Widget build(BuildContext context) {
    final state = context.read<AppState>();
    final p = paletteOf(context);

    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) async {
        if (didPop) return;
        await _handleBack(state);
      },
      child: Scaffold(
        // 浏览器页是根，底色由这里兜住；设置页 / 文件页等路由各自带 p.bg。
        backgroundColor: p.bg,
        body: Stack(
          children: <Widget>[
            // 赛博朋克主题的装饰底：霓虹辉光 + 透视网格 + 扫描线 + 半调网点
            if (p.isCyber)
              const Positioned.fill(
                child: IgnorePointer(child: CyberBackdrop()),
              ),
            // 0.8.0：主界面就是标签 #1 —— 根路由不再自建 WebView，
            // 直接渲染当前活动标签的页面；标签数把它算进去。
            const TabBrowserHost(),
          ],
        ),
      ),
    );
  }
}

/// 把“屏幕常亮”设置同步到原生窗口 flag：
/// 应用在前台时保持亮屏，切到后台由系统恢复正常息屏策略。
class _ScreenAwake extends StatefulWidget {
  const _ScreenAwake({required this.enabled, required this.child});

  final bool enabled;
  final Widget child;

  @override
  State<_ScreenAwake> createState() => _ScreenAwakeState();
}

class _ScreenAwakeState extends State<_ScreenAwake> {
  @override
  void initState() {
    super.initState();
    ScreenAwake.setEnabled(widget.enabled);
  }

  @override
  void didUpdateWidget(covariant _ScreenAwake oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.enabled != widget.enabled) {
      ScreenAwake.setEnabled(widget.enabled);
    }
  }

  @override
  Widget build(BuildContext context) => widget.child;
}
