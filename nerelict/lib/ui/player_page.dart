import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import 'package:video_player/video_player.dart';

import '../models/media_format_hint.dart';
import '../models/player_request.dart';
import '../services/favorites.dart';
import '../services/hls_downloader.dart' show isDirectMediaUrl;
import '../services/hls_parser.dart' show HlsVariant;
import '../services/media_source.dart';
import '../services/media_url_refresh.dart';
import '../services/native_http.dart';
import '../services/playback_memory.dart';
import '../services/app_log.dart';
import '../services/download_notify.dart';
import '../services/browser_session.dart';
import '../services/header_policy.dart';
import '../services/log_fingerprint.dart';
import '../services/playback_fallback.dart';
import '../services/playback_error.dart';
import '../services/file_share.dart';
import '../services/floating_handoff.dart';
import '../services/player_core.dart';
import '../services/player_platform.dart';
import '../services/proxy_diagnostics.dart';
import '../services/share_policy.dart' show shareSizeText;
import '../services/sleep_timer.dart';
import '../services/streaming_proxy.dart';
import '../state/app_state.dart';
import '../state/settings_state.dart';
import 'app_theme.dart';
import 'player_error_view.dart';

/// 播放器所有可点控件的热区下限（dp）。Material 建议 48、iOS 44，这里取 44。
const double kPlayerMinTap = 44;

enum _MoreAction {
  pip,
  cast,
  snapshot,
  share,
  favorite,
  favorites,
  loop,
  lock,
  clearMemory,
}

/// Nerelict：浮层 / 全屏 / 迷你小窗三态共用同一个播放内核。
///
/// 位置与置顶层级由 material app builder 里的 _PlayerLayer 负责；
/// 本组件只处理播放、交互与不同形态下的布局。
class PlayerPanel extends StatefulWidget {
  const PlayerPanel({
    super.key,
    required this.request,
    required this.onClose,
    this.onDragStart,
    this.onDragUpdate,
    this.onDragEnd,
    this.pip = false,
  });

  final PlayerRequest request;
  final VoidCallback onClose;

  /// 仅标题栏响应拖动，视频画面与播放控件仍按原方式交互
  final GestureDragStartCallback? onDragStart;
  final GestureDragUpdateCallback? onDragUpdate;
  final GestureDragEndCallback? onDragEnd;

  /// 系统画中画窗口里：整块区域只画画面，不要标题栏、控制条与浮层提示。
  /// 换形态（mini / panel / fullscreen）会重建布局，而 PiP 只是“换个渲染方式”，
  /// 播放内核、进度、轨道选择都不受影响。
  final bool pip;

  @override
  State<PlayerPanel> createState() => _PlayerPanelState();
}

class _PlayerPanelState extends State<PlayerPanel> with WidgetsBindingObserver {
  late MediaSource _source;
  late final SettingsState _settings;
  final PlaybackMemory _memory = PlaybackMemory();
  final FavoritesStore _favorites = FavoritesStore();

  PlayerCore? _core;
  String? _error;
  MediaProbe _probe = const MediaProbe(isMaster: false, hasDrm: false);

  double _speed = 1.0;
  double _volume = 1.0;
  double _brightness = 0.5;
  bool _looping = false;
  bool _favorite = false;
  bool _locked = false;
  bool _controlsVisible = true;
  final PlaybackFallback _fallback = PlaybackFallback();
  String? _proxySessionId;
  int _initRun = 0;

  /// 回源换址（P0）：一次播放尝试周期里只在 403 时换一次，避免死循环。
  bool _tokenRefreshTried = false;
  bool _refreshingToken = false;
  bool _jitRefreshDone = false;

  /// WAF 站点回退「页面中继取流」（P3）：只在代理、直连都失败后试一次。
  bool _relayTried = false;
  bool _relayActive = false;
  String? _relaySessionId;
  Map<String, String> _relayCredentials = const <String, String>{};
  BrowserSession? _relayKeepAliveSession;

  /// 本次播放是否见过 403。
  ///
  /// 代理回源 403 后会自动回退直连；若直连成功起播、之后运行期才报错，
  /// `PlaybackFallback.directStartedSuccessfully()` 已经清掉了 `proxyFailure`，
  /// 那时就看不到 403 了，所以要在第一次失败时就记下来。
  bool _sawForbidden = false;

  String? _hint;
  String? _subtitleName;
  Duration? _seekTarget;
  Duration _seekBase = Duration.zero;

  List<VideoTrack> _videoTracks = <VideoTrack>[];
  List<VideoAudioTrack> _audioTracks = <VideoAudioTrack>[];

  Timer? _tick;
  Timer? _hideTimer;
  Timer? _hintTimer;
  final TextEditingController _subtitleCtrl = TextEditingController();

  // ---- 定时关闭 ----
  //
  // 按“截止时刻”而不是“累计秒数”计时：切到后台、悬浮小窗接手播放时，
  // 本机内核会 pause，若按播放时间累加就等于定时器也跟着停了；
  // 用户设置了 30 分钟，30 分钟之后就一定该关。
  SleepTimerMode _sleepMode = SleepTimerMode.off;
  DateTime? _sleepDeadline;
  Timer? _sleepTick;

  /// 应用是否在后台。进入 / 回前台由 [didChangeAppLifecycleState] 维护，
  /// 交接的每个 await 之后都用它复查——用户可能在首帧就绪前就切回来。
  bool _inBackground = false;

  /// 浮层内嵌面板（倍速 / 画质 / 音轨 / 字幕 / 截图 / 收藏）。
  /// 不用 Navigator 弹窗，避免被“始终置顶”的播放器自己盖住。
  Widget? _inlinePanel;

  PlayerMode _lastMode = PlayerMode.panel;

  /// 播放器出现的时刻：350ms 内的点击不算用户操作。
  /// 网页上“封面/浮层”被点开的同一串触摸事件，可能会落到刚弹出的播放器上，
  /// 结果是刚打开就被自己的手指点成暂停（或把控制条点没）。
  final DateTime _openedAt = DateTime.now();

  DateTime _lastSave = DateTime.fromMillisecondsSinceEpoch(0);
  bool _completedSaved = false;
  bool _disposed = false;

  /// 实际交给播放内核的地址：直连是源地址，开了边下边播则是本机回环代理。
  /// 后台悬浮窗必须指着同一个地址，否则等于换了一条链路重新起播。
  String? _activeUrl;

  /// 当前画面是否已经交给系统悬浮窗（此时本机内核处于暂停待命状态）。
  bool _floating = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _settings = context.read<SettingsState>();
    _source = MediaSource.parse(
      url: widget.request.url,
      title: widget.request.title,
      referer: widget.request.referer,
      local: widget.request.local,
      headers: widget.request.headers,
      originHeaders: widget.request.headersByOrigin,
      formatHint: widget.request.formatHint,
      ephemeralHeaders: widget.request.ephemeralHeaders,
    );
    _relaySessionId = widget.request.relaySessionId ??
        context.read<AppState>().browserHost.activeId;
    _relayCredentials = widget.request.credentialsByOrigin;
    if (!widget.request.local) {
      final uri = Uri.tryParse(widget.request.url);
      final originLines = widget.request.headersByOrigin.entries
          .map(
            (entry) => '${Uri.tryParse(entry.key)?.host ?? entry.key}:'
                '${describeHeadersForLog(entry.value)}',
          )
          .join(' | ');
      logD(
        'Player',
        'open host=${uri?.host ?? ""} '
            'exact=${describeHeadersForLog(widget.request.headers)} '
            'origins=[$originLines] '
            'credentials=${widget.request.credentialsByOrigin}',
      );
    }
    _speed = _settings.playerSpeed;
    _init();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final mode = context.read<AppState>().playerMode;
    if (mode == _lastMode) return;
    _lastMode = mode;
    PlayerPlatform.instance.setOrientation(
      mode == PlayerMode.fullscreen ? 'landscape' : 'auto',
    );
    if (mode == PlayerMode.fullscreen) _showControls();
  }

  /// 切后台 / 回前台时在“原生悬浮窗”与“本机内核”之间交接播放。
  ///
  /// 为什么交接而不是让本机内核继续播：Activity 一停，Flutter 的纹理就被系统收走，
  /// 画面不可能再画到别的应用上面。要让用户切出去还能看见小窗，只能起一层
  /// `TYPE_APPLICATION_OVERLAY` 窗口，由原生 ExoPlayer 直接渲染。
  /// 两边指同一个地址，交接只换渲染端，进度按当前位置对齐。
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (!mounted) return;
    logD('Player', 'lifecycle -> ${state.name}');
    if (state == AppLifecycleState.paused) {
      _inBackground = true;
      unawaited(_enterFloating());
    } else if (state == AppLifecycleState.resumed) {
      _inBackground = false;
      unawaited(_exitFloating());
    }
  }

  /// 现在是否在前台。
  ///
  /// 用自己记的标志，不读 `WidgetsBinding.instance.lifecycleState`：
  /// 后者在这一轮的实测里与“刚收到 paused”不一致（进入后台后仍报 resumed），
  /// 会让快速折返的检查误判成“已经回来了”，把刚起好的小窗立刻收掉。
  /// 这个标志由 `didChangeAppLifecycleState` 维护，与触发交接的是同一个信号。
  bool get _isForegroundNow => !_inBackground;

  /// 切后台：**先接后放**。
  ///
  /// 0.5.2 的做法是“起窗 → 立刻 pause 本机”，而 `showFloating` 返回时新实例
  /// 只是 prepare 过、还没出帧，于是黑窗 + 断音能拖一两秒。现在改成：
  /// 本机继续播 → 悬浮窗报告首帧 → 按**就绪时刻**的位置对齐 → 原生恢复音量并淡入
  /// → 本机才让位。三态里的 `timeout` / `failed` 处置相反，见 [floatingEnterSteps]。
  Future<void> _enterFloating() async {
    if (_floating || _disposed || _error != null) return;
    if (!_settings.playerFloatingWindow) return;
    final core = _core;
    final url = _activeUrl;
    if (core == null || url == null) return;
    final platform = PlayerPlatform.instance;
    // 权限随时可能被用户收回，每次都现查，不缓存
    if (!await platform.hasOverlayPermission()) return;
    // 查权限是异步的：这期间用户可能已经回到前台，或者播放器被关掉
    if (_floating || _disposed || !mounted || _core == null) return;
    final target = _source.local ? Uri.file(_source.raw).toString() : url;
    // 交接耗时要能量化：起点在这里，终点是 showFloating 的三态返回
    final startedAt = DateTime.now();
    final state = await platform.showFloating(
      url: target,
      kind: _source.kind.name,
      headers: _source.headers,
      positionMs: core.position.inMilliseconds,
      playing: core.isPlaying,
      aspectRatio: core.aspectRatio,
      speed: _speed,
      title: _source.displayTitle,
    );
    if (_disposed || !mounted) return;
    final elapsed = DateTime.now().difference(startedAt).inMilliseconds;
    logD('Player', 'floating state=${state.name} after ${elapsed}ms');
    if (state == FloatingShowState.failed) {
      // 窗口根本没起来：本机继续播，什么都不用做
      logD('Player', 'floating unavailable, keep in-process playback');
      return;
    }
    _floating = true;
    // await 期间用户可能已经切回前台（首帧就绪要几十到几百毫秒，双击 Home 就能踩到）。
    // 这时不能再按“切后台”往下走：那样前台画面会停在暂停状态、小窗压在应用上面。
    // 直接按回前台的顺序把小窗收掉，画面与进度都交回本机。
    if (_isForegroundNow) {
      logD('Player', 'foreground returned during handoff, abort to in-app');
      await _exitFloating();
      return;
    }
    if (core is NativePlayerCore) {
      // 0.12.0 共享实例：悬浮窗挂的是同一个 ExoPlayer，声音与进度从未中断。
      // 不暂停、不 seek，只让窗口淡入即可。
      await platform.alignFloating(core.position.inMilliseconds);
      logD('Player', 'floating shared @${core.position.inSeconds}s');
      _saveMemory();
      return;
    }
    if (state == FloatingShowState.timeout) {
      // 窗口已经在播了，只是首帧还没到（弱网）。这时必须让本机让位：
      // 宁可短暂断音，也不能等首帧到齐后两路同时出声。
      logD('Player', 'floating timeout, pause local to avoid double audio');
      await core.pause();
      return;
    }
    // 就绪：用“现在”的位置对齐（差值就是 prepare 期间播掉的时长），
    // 原生在 align 里恢复音量并 150ms 淡入；之后本机才暂停
    await platform.alignFloating(core.position.inMilliseconds);
    logD('Player', 'floating ready @${core.position.inSeconds}s');
    await core.pause();
    _saveMemory();
  }

  /// 回前台：**先起本机、再收窗**。
  ///
  /// 顺序写死在 [kFloatingExitSteps]：取小窗进度 → 本机 seek 并等缓冲 →
  /// 静音起播 → 小窗淡出收掉 → 恢复本机音量 → 落播放记忆。
  /// 先收窗再起本机，中间那段就是用户说的“黑一下再亮”。
  Future<void> _exitFloating() async {
    if (!_floating) return;
    final core = _core;
    final platform = PlayerPlatform.instance;
    final state = core == null ? null : await platform.floatingState();
    if (core == null || _disposed) {
      _floating = false;
      return;
    }
    if (core is NativePlayerCore) {
      // 0.12.0 共享实例：收起悬浮窗，引擎把同一个 ExoPlayer 的画面挂回 Flutter 纹理；
      // 不 seek、不暂停、不动音量，进度与声音连续。
      await platform.hideFloating();
      _floating = false;
      if (!_disposed) _saveMemory();
      if (mounted) _showControls();
      return;
    }
    if (state != null) {
      final startedAt = DateTime.now();
      logD('Player', 'floating off @${(state.positionMs / 1000).round()}s');
      final volume = core.values.value.volume;
      await core.seekTo(Duration(milliseconds: state.positionMs));
      await _waitLocalBuffer(core);
      final beforeHide = DateTime.now();
      try {
        // 先静音起播：小窗还在淡出的 150ms 里，两边同时出声就是重音
        await core.setVolume(0);
        await core.play();
        logD('Player',
            'local resumed in ${beforeHide.difference(startedAt).inMilliseconds}ms');
        await platform.hideFloating();
      } finally {
        // 原样恢复：用户把内核音量按到 0 也要恢复成 0，
        // 这里只负责把“交接期间的静音”还原，不改用户的选择
        await core.setVolume(volume);
      }
      logD('Player',
          'floating window closed in ${DateTime.now().difference(beforeHide).inMilliseconds}ms');
      if (!_disposed) _saveMemory();
    } else {
      // 旧原生层没有 floatingState：退回一次性交回（0.5.2 的行为）
      final fallback = await platform.hideFloating();
      if (fallback != null && !_disposed) {
        await core.seekTo(Duration(milliseconds: fallback.positionMs));
        if (fallback.playing) {
          await core.play();
        } else {
          await core.pause();
        }
        _saveMemory();
      }
    }
    _floating = false;
    if (mounted) _showControls();
  }

  /// 等本机缓冲就位，最多 [kFloatingLocalBufferWait]。
  ///
  /// 等不到也继续：本机那边会自己转圈，总比停在小窗的画面上强。
  Future<void> _waitLocalBuffer(PlayerCore core) async {
    final deadline = DateTime.now().add(kFloatingLocalBufferWait);
    while (!_disposed && DateTime.now().isBefore(deadline)) {
      final v = core.values.value;
      if (v.isInitialized && !v.isBuffering) return;
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
  }

  bool _initStillActive(int run) => mounted && !_disposed && _initRun == run;

  void _releaseProxySession() {
    final sessionId = _proxySessionId;
    if (sessionId == null) return;
    _proxySessionId = null;
    StreamingProxy.instance.closeSession(sessionId);
  }

  Future<void> _init() async {
    final run = ++_initRun;
    _tick?.cancel();
    _tick = null;
    _error = null;
    _releaseProxySession();
    _fallback.startDirectAttempt();
    if (!_source.supported) {
      _fail(_source.unsupportedReason!);
      return;
    }
    try {
      // P0：嗅探到的地址只是“某一次观测”，按下播放时先按站点配方换一次新址。
      // 失败不拦起播：旧地址仍可能有效，后面的 403 兜底会再试。
      if (!_jitRefreshDone && _canRefreshSource) {
        _jitRefreshDone = true;
        final fresh = await _refreshSource(MediaRefreshReason.beforePlayback);
        if (!_initStillActive(run)) return;
        if (fresh != null) _source = fresh;
      }
      // 起播不再等 m3u8 探测：探测与内核初始化并行，先出画面再补全码率信息。
      // 同一地址的探测结果有短缓存，重复打开时几乎零成本。
      final cached = cachedProbe(_source);
      if (cached != null) _probe = cached;
      final probeFuture = (cached == null &&
              _source.kind == MediaKind.hls &&
              !_source.local &&
              !(_source.ephemeralHeaders &&
                  (_source.customHeaders.isNotEmpty ||
                      _source.headersByOrigin.isNotEmpty)))
          ? probePlaylist(_source)
          : Future<MediaProbe>.value(_probe);

      Duration? resumeAt;
      if (_settings.playerAutoResume) {
        var record = await _memory.get(
          _source.memoryKey,
          legacyKey: _source.legacyMemoryKey,
        );
        if (!_initStillActive(run)) return;
        if (record != null &&
            record.key == _source.legacyMemoryKey &&
            _source.legacyMemoryKey != _source.memoryKey) {
          await _memory.migrateLegacy(
            from: _source.legacyMemoryKey,
            to: _source.memoryKey,
          );
          if (!_initStillActive(run)) return;
          record = await _memory.get(_source.memoryKey) ?? record;
        }
        if (record != null && record.resumable) {
          resumeAt = Duration(milliseconds: record.positionMs);
        }
      }

      String? playbackUrl;
      // 分片组合成的播放列表本身就是本机代理地址，再包一层只是白跑一遍，
      // 还会把已经带好的 Referer 二次编码。
      final alreadyLocal = _source.url.startsWith('http://127.0.0.1:');
      // HLS 与渐进式 MP4 经本地代理回源；缓存开关只决定分片是否落盘。
      // 直连时 ExoPlayer 的 HLS 子请求（分片 / 密钥）不保证带凭证，渐进式视频
      // 也无法把页面带来的鉴权头逐跳带齐。代理在每一跳都带 UA / Referer / Cookie，
      // 并保留 Range / HEAD 语义；DASH 暂不经过这层。
      final canProxy = _source.kind == MediaKind.hls ||
          _source.kind == MediaKind.progressive;
      final requiresProxy = _source.ephemeralHeaders &&
          (_source.customHeaders.isNotEmpty ||
              _source.headersByOrigin.isNotEmpty);
      if (requiresProxy &&
          (_source.local ||
              !canProxy ||
              alreadyLocal ||
              !_fallback.canUseProxy)) {
        _fail('自动采集的鉴权请求只能通过本地代理播放');
        return;
      }
      if (!_source.local &&
          !alreadyLocal &&
          _fallback.canUseProxy &&
          canProxy) {
        try {
          StreamingProxy.instance.cacheSegments =
              _settings.playerStreamingCache;
          // 0.9.8：回源优先走原生栈（HttpURLConnection，与 ExoPlayer 同层 TLS）。
          // 上游按客户端栈指纹拒绝 dart:io 时，这条才能过；不可用时自动回退 dart:io。
          StreamingProxy.instance.nativeFetcher = NativeHttp.fetchStream;
          NativeFetcher? relayFetcher;
          if (_relayActive) {
            relayFetcher = _relayFetcher();
            if (relayFetcher == null) _relayActive = false;
          }
          final playback = await StreamingProxy.instance.playbackUrl(
            _source,
            relayFetcher: relayFetcher,
          );
          if (!_initStillActive(run)) {
            StreamingProxy.instance.closeSession(playback.sessionId);
            return;
          }
          playbackUrl = playback.url;
          _proxySessionId = playback.sessionId;
          _fallback.startProxyAttempt();
        } catch (error) {
          if (!_initStillActive(run)) return;
          _fallback.markProxyStartFailure(error);
          logD('Player', 'proxy start failed, retry direct: $error');
          if (requiresProxy) {
            _fail('自动采集的鉴权请求无法通过本地代理播放');
            return;
          }
          playbackUrl = null;
        }
      }

      final core = await NativePlayerCore.create(
        source: _source,
        playbackUrl: playbackUrl,
        initialSpeed: _speed,
        resumeAt: resumeAt,
      );
      if (!_initStillActive(run)) {
        await core.dispose();
        return;
      }
      _core = core;
      if (!_fallback.usingProxy) _fallback.directStartedSuccessfully();
      _activeUrl = playbackUrl ?? _source.url;
      core.values.addListener(_onValue);
      setState(() {});

      // 画面已就绪后再收探测结果（失败也只是少一份码率列表）
      _probe = await probeFuture;
      if (!_initStillActive(run)) return;

      if (!await _preparePlatform(run)) return;
      await _loadTracks(run);
      if (!_initStillActive(run)) return;
      _favorite = await _favorites.contains(_source.url);
      if (!_initStillActive(run)) return;
      setState(() {});

      if (resumeAt != null) _toast('已从 ${_fmt(resumeAt)} 继续播放');
      if (_probe.hasDrm) {
        _toast('检测到加密流，系统解码器可能无法播放');
      }
      _showGestureTipIfNeeded();
      _tick = Timer.periodic(const Duration(seconds: 2), (_) {
        if (!_initStillActive(run)) return;
        _saveMemory();
        _publishSession();
      });
      _showControls();
    } catch (e) {
      if (!_initStillActive(run)) return;
      _fail(e.toString().replaceFirst('Exception: ', ''));
    }
  }

  Future<bool> _preparePlatform(int run) async {
    final platform = PlayerPlatform.instance;
    _brightness = await platform.getBrightness();
    if (!_initStillActive(run)) return false;
    _volume = await platform.getVolume();
    if (!_initStillActive(run)) return false;
    await platform.keepScreenOn(true);
    await platform.setOrientation(
      _lastMode == PlayerMode.fullscreen ? 'landscape' : 'auto',
    );
    if (!_initStillActive(run)) {
      await platform.keepScreenOn(false);
      await platform.setOrientation('auto');
      return false;
    }
    // 后台播放保活：挂一个 mediaPlayback 前台服务，切后台时解码与音频继续。
    // 与“媒体控制”设置无关——关掉通知栏控制也照样要能后台播。
    platform.onPipChanged = (inPip) {
      if (!mounted) return;
      context.read<AppState>().setPipActive(inPip);
    };
    // 悬浮窗的 × 与失败回落：和“媒体通知控制”开不开无关，必须常挂
    platform.onFloatingClosed = () {
      if (!mounted || _disposed) return;
      logD('Player', 'floating closed by user');
      widget.onClose();
    };
    platform.onFloatingFailed = () {
      if (!mounted || _disposed) return;
      logD('Player', 'floating failed, resume in-app');
      // 不直接 play 本机：小窗还在（只是解码失败），按回前台的顺序
      // “本机先起、再收窗”，否则中间会黑一下
      unawaited(_exitFloating());
    };
    await platform.keepAlive(true);
    if (!_initStillActive(run)) {
      await platform.keepAlive(false);
      return false;
    }
    if (_settings.playerMediaControls) {
      platform.onMediaAction = _onMediaAction;
      await platform.enableMediaControls(true);
      if (!_initStillActive(run)) {
        platform.onMediaAction = null;
        await platform.enableMediaControls(false);
        await platform.keepAlive(false);
        return false;
      }
      await platform.ensureNotificationPermission();
      if (!_initStillActive(run)) {
        platform.onMediaAction = null;
        await platform.enableMediaControls(false);
        await platform.clearSession();
        await platform.keepAlive(false);
        return false;
      }
      _publishSession();
    }
    return _initStillActive(run);
  }

  Future<void> _loadTracks(int run) async {
    final core = _core;
    if (core == null || !_initStillActive(run)) return;
    // 两条查询互不依赖，并行取回，减少起播后的等待
    final results = await Future.wait<Object>(<Future<Object>>[
      core.videoTracks(),
      core.audioTracks(),
    ]);
    if (!_initStillActive(run) || !identical(core, _core)) return;
    setState(() {
      _videoTracks = results[0] as List<VideoTrack>;
      _audioTracks = results[1] as List<VideoAudioTrack>;
    });
  }

  /// 重建播放内核再试一次：换掉可能已失效的握手 / 连接，保留进度与轨道选择。
  ///
  /// [retryProxy] 为真表示这是**用户点重试**：上次若已因代理失败回退直连，这次重新尝试
  /// 代理（“边下边播缓存”类能力不至于因为一次偶发失败在本场会话里永久失效）。
  Future<void> _retry({bool retryProxy = false}) async {
    final retryRun = ++_initRun;
    if (retryProxy) {
      _fallback.manualRetry();
      _tokenRefreshTried = false;
      _jitRefreshDone = false;
      _relayTried = false;
      _relayActive = false;
      _sawForbidden = false;
      final keep = _relayKeepAliveSession;
      _relayKeepAliveSession = null;
      if (keep != null) unawaited(keep.setRelayKeepAlive(false));
    }
    _tick?.cancel();
    _tick = null;
    _releaseProxySession();
    final old = _core;
    _core = null;
    _error = null;
    try {
      old?.values.removeListener(_onValue);
      await old?.dispose();
    } catch (_) {}
    if (!_initStillActive(retryRun)) return;
    setState(() {});
    await _init();
  }

  /// 当前来源是否有可用的取址配方（flashvars / iwara / 站点适配器）。
  bool get _canRefreshSource =>
      !_source.url.startsWith('http://127.0.0.1:') &&
      MediaUrlRefresher.instance.canRefresh(_source);

  Future<MediaSource?> _refreshSource(MediaRefreshReason reason) async {
    final before = _source.url;
    try {
      final fresh = await MediaUrlRefresher.instance.refresh(
        _source,
        reason: reason,
      );
      if (fresh == null || fresh.url == before) return null;
      logD(
        'Player',
        'source refreshed (${reason.name}) '
            'host=${Uri.tryParse(fresh.url)?.host ?? ''}',
      );
      return fresh;
    } catch (error) {
      logD('Player', 'source refresh failed: $error');
      return null;
    }
  }

  /// 统一收口失败原因：原始错误先记日志，再翻译成人话给用户看。
  ///
  /// `PlatformException(VideoError, ... Source error, null, null)` 这种字符串
  /// 直接甩到界面上，用户既看不懂也不知道下一步做什么。
  void _fail(String message) {
    if (!mounted || _disposed || _refreshingToken) return;
    final sessionId = _proxySessionId;
    final liveFailure = sessionId == null
        ? null
        : StreamingProxy.instance.failureForSession(sessionId);
    final liveProxyError = sessionId == null
        ? null
        : StreamingProxy.instance.errorForSession(sessionId);
    if (_looksForbidden(message, liveProxyError, liveFailure)) {
      _sawForbidden = true;
    }
    // P0：403 且有取址配方 → 先换新地址（保留代理重试），再谈回退直连。
    if (_sawForbidden && !_tokenRefreshTried && _canRefreshSource) {
      _tokenRefreshTried = true;
      unawaited(_refreshSourceThenRetry(message));
      return;
    }
    // 代理失败先别急着报错：这个域的 Dart 侧可能被拦（站点按 TLS 指纹识别客户端），
    // 而 ExoPlayer 直连是通的。自动换直连再试一次，别让“开缓存”变成“播不了”。
    if (_fallback.onFailure(liveProxyError: liveProxyError) ==
        PlaybackFallbackAction.fallbackDirect) {
      logD(
          'Player',
          'proxy failed, retry direct: $message '
              '${_fallback.proxyFailure ?? ''}');
      _releaseProxySession();
      _error = null;
      unawaited(_retry());
      return;
    }
    // P3：代理与直连都失败（403、超时、HTML 挑战都算）→ 用来源标签的活
    // WebView 中继取流，自动只试一次。403 只是最常见的一种，不再是唯一入口。
    if (!_relayTried && _canUseWebViewRelay) {
      logD(
        'Player',
        _sawForbidden
            ? 'forbidden on native stacks, retry via webview relay'
            : 'native stacks failed, retry via webview relay',
      );
      unawaited(_retryViaWebViewRelay(manual: false));
      return;
    }
    _showFailure(message, liveProxyError);
  }

  Future<void> _refreshSourceThenRetry(String message) async {
    _refreshingToken = true;
    final fresh = await _refreshSource(MediaRefreshReason.forbidden);
    if (!mounted || _disposed) {
      _refreshingToken = false;
      return;
    }
    _refreshingToken = false;
    if (fresh == null) {
      // 配方没换出新址：回到原本的回退 / 报错流程（_tokenRefreshTried 已置位防循环）
      _fail(message);
      return;
    }
    _source = fresh;
    _fallback.manualRetry();
    await _retry();
  }

  /// 播放错误或代理回源原因里是否出现 401/403：结构化失败优先，文本兜底。
  ///
  /// 直连失败时 ExoPlayer 往往只给一句 Source error，代理那一层记下的 403
  /// 仍在 `_fallback.proxyFailure` 里，必须一起看。
  bool _looksForbidden(
    String message,
    String? liveProxyError, [
    ProxyFailure? failure,
  ]) {
    final code = failure?.statusCode;
    if (code == 401 || code == 403) return true;
    final combined = '$message ${liveProxyError ?? ''} '
        '${failure?.detail ?? ''} ${_fallback.proxyFailure ?? ''}';
    return RegExp(r'(?<!\d)(401|403)(?!\d)|forbidden', caseSensitive: false)
        .hasMatch(combined);
  }

  /// 来源标签还活着、且来源属于可代理的媒体时才谈页面中继。
  bool get _canUseWebViewRelay {
    final id = _relaySessionId;
    if (id == null || _source.local) return false;
    if (_source.url.startsWith('http://127.0.0.1:')) return false;
    if (_source.kind != MediaKind.hls &&
        _source.kind != MediaKind.progressive) {
      return false;
    }
    final session = context.read<AppState>().browserHost.byId(id);
    return session != null && session.relayReady;
  }

  NativeFetcher? _relayFetcher() {
    final id = _relaySessionId;
    if (id == null) return null;
    final session = context.read<AppState>().browserHost.byId(id);
    final relay = session?.relay;
    if (relay == null) return null;
    final modes = _relayCredentials;
    return (
      String url,
      Map<String, String> headers, {
      String method = 'GET',
      String? range,
      Duration timeout = const Duration(seconds: 40),
    }) {
      final uri = Uri.tryParse(url);
      final mode = uri == null ? null : modes[originKeyOf(uri)];
      return relay.fetch(
        url,
        headers,
        method: method,
        range: range,
        timeout: timeout,
        credentials: mode,
      );
    };
  }

  /// 中继兜底：先让来源页媒体静音保活（重新 play），再经同一会话的
  /// [WebViewRelay] 走真实 Chromium 栈取流。自动只一次，手动可反复触发。
  Future<void> _retryViaWebViewRelay({required bool manual}) async {
    if (!mounted || _disposed) return;
    if (!_canUseWebViewRelay) {
      if (manual) {
        _toast('来源页面已不可用，无法用网页方式重试');
      }
      return;
    }
    _relayTried = true;
    _relayActive = true;
    _error = null;
    _fallback.manualRetry();
    if (manual) {
      final sid = _relaySessionId;
      if (sid != null) {
        context
            .read<AppState>()
            .browserHost
            .byId(sid)
            ?.relay
            ?.clearUnavailableHosts();
      }
    }
    logD(
      'Player',
      manual ? 'manual webview relay retry' : 'webview relay fallback',
    );
    await _setRelayKeepAlive(true);
    if (!mounted || _disposed) return;
    await _retry();
  }

  Future<void> _setRelayKeepAlive(bool on) async {
    if (!mounted) return;
    final id = _relaySessionId;
    if (id == null) return;
    final session = context.read<AppState>().browserHost.byId(id);
    if (session == null) return;
    if (on) {
      _relayKeepAliveSession = session;
    } else {
      _relayKeepAliveSession = null;
    }
    await session.setRelayKeepAlive(on);
  }

  /// 错误卡上的第二个动作：只要来源标签还活着就允许手动再走一次中继。
  Future<void> Function()? get _relayRetryAction =>
      _canUseWebViewRelay ? () => _retryViaWebViewRelay(manual: true) : null;

  String? _relayDiagnostic() {
    if (!mounted) return null;
    final id = _relaySessionId;
    if (id == null) return null;
    final note =
        context.read<AppState>().browserHost.byId(id)?.relay?.lastDiagnostic;
    final trimmed = note?.trim();
    return trimmed == null || trimmed.isEmpty ? null : trimmed;
  }

  void _showFailure(String message, String? liveProxyError) {
    if (!mounted || _disposed) return;
    logD('Player', 'fail: $message');
    var friendly = playbackErrorSummary(message);
    // 播放内核只会甩一句 Source error，真正的原因在代理那一层：
    // 可能是 m3u8 被 403、分片防盗链、或站点回了 HTML 防盗页。
    // 回退直连之后也要保留代理那一步的原因，否则卡片又变成一句没头绪的“打不开”。
    friendly = _fallback.formatError(friendly, liveProxyError: liveProxyError);
    if (_relayTried) {
      final note = _relayDiagnostic();
      if (note != null) friendly = '$friendly · 中继：$note';
      // 最终失败时别让页面在后台静音空转；手动点“网页重试”会再次唤醒。
      unawaited(_setRelayKeepAlive(false));
    }
    final clipped = friendly.length > PlayerErrorCard.maxMessageChars
        ? '${friendly.substring(0, PlayerErrorCard.maxMessageChars - 1)}…'
        : friendly;
    final core = _core;
    if (core != null) unawaited(_pauseAfterFailure(core));
    setState(() => _error = clipped);
  }

  Future<void> _pauseAfterFailure(PlayerCore core) async {
    try {
      await core.pause();
    } catch (_) {}
  }

  void _onValue() {
    final core = _core;
    if (core == null || _disposed) return;
    // 初始化之后的错误（403、分片断开、解码失败）过去没有任何提示，
    // 用户只看到一块黑；这里如实显示并给出重试入口。
    final runtimeError = core.error;
    if (runtimeError != null) {
      if (_error == null) _fail('播放中断：$runtimeError');
      return;
    }
    final v = core.values.value;
    // “播完当前”只看播放位置与总时长：起播时记下的时长在直播、
    // 变码率与分段流上都不可靠，拿它硬算会提前把播放停掉。
    if (_sleepMode == SleepTimerMode.endOfCurrent &&
        sleepReachedTail(v.position, v.duration)) {
      unawaited(_fireSleepTimer());
      return;
    }
    if (v.duration > Duration.zero &&
        v.position >= v.duration - const Duration(milliseconds: 300) &&
        !_completedSaved) {
      _completedSaved = true;
      _saveMemory(finished: true);
      // 0.9.3：队列里还有下一条就自动续播。延后到微任务——在监听回调里直接换
      // `_player` 会把当前 core 连同这个回调一起 dispose 掉。
      // 播放失败（runtimeError）与定时关闭（上面已 return）都不会走到这里。
      final app = context.read<AppState>();
      if (app.playlistHasNext) {
        unawaited(Future<void>.microtask(() {
          if (!_disposed) app.playNextInPlaylist();
        }));
      }
    }
  }

  Future<void> _saveMemory({bool finished = false}) async {
    final core = _core;
    if (core == null) return;
    final now = DateTime.now();
    if (!finished && now.difference(_lastSave) < const Duration(seconds: 5)) {
      return;
    }
    _lastSave = now;
    await _memory.save(
      PlaybackRecord(
        key: _source.memoryKey,
        url: _source.url,
        title: _source.displayTitle,
        positionMs: finished ? 0 : core.position.inMilliseconds,
        durationMs: core.duration.inMilliseconds,
        speed: _speed,
        updatedAt: now.millisecondsSinceEpoch,
        local: _source.local,
        referer: _source.referer,
        customHeaders: PlaybackRecord.headersForStorage(
          headers: _source.customHeaders,
          ephemeral: _source.ephemeralHeaders,
        ),
        formatHint: _source.formatHint,
      ),
    );
  }

  void _publishSession() {
    if (!_settings.playerMediaControls) return;
    // 悬浮窗接管期间会话状态由原生侧维护（它每秒回报真实进度），
    // 这里再发一次只会把冻结的位置写回去
    if (_floating) return;
    final core = _core;
    if (core == null) return;
    PlayerPlatform.instance.updateSession(
      title: _source.displayTitle,
      playing: core.isPlaying,
      positionMs: core.position.inMilliseconds,
      durationMs: core.duration.inMilliseconds,
      speed: _speed,
    );
  }

  void _onMediaAction(String action, int positionMs) {
    final core = _core;
    if (core == null) return;
    switch (action) {
      case 'play':
        core.play();
        break;
      case 'pause':
        core.pause();
        break;
      case 'toggle':
        core.isPlaying ? core.pause() : core.play();
        break;
      case 'forward':
        core.seekTo(core.position + const Duration(seconds: 10));
        break;
      case 'rewind':
        core.seekTo(core.position - const Duration(seconds: 10));
        break;
      case 'seek':
        core.seekTo(Duration(milliseconds: positionMs));
        break;
      case 'stop':
        // 系统侧 stop（通知栏被滑掉、音频焦点被抢、会话被停）不应该把迷你小窗顶掉：
        // 小窗是“后台播放”形态，这里只暂停；浮层形态才按关闭处理。
        if (context.read<AppState>().playerMode == PlayerMode.mini) {
          core.pause();
          break;
        }
        widget.onClose();
        return;
    }
    _showControls();
  }

  void _showControls() {
    if (!mounted) return;
    setState(() => _controlsVisible = true);
    _hideTimer?.cancel();
    _hideTimer = Timer(const Duration(seconds: 4), () {
      if (!mounted || _locked) return;
      final core = _core;
      if (core?.isPlaying ?? false) {
        setState(() => _controlsVisible = false);
      }
    });
  }

  /// 触摸屏蔽窗口内不响应播放器手势（打开播放器的那一下还没结束）
  bool get _inputShielded =>
      DateTime.now().difference(_openedAt) < const Duration(milliseconds: 350);

  void _toggleControls() {
    if (_inputShielded) return;
    if (_controlsVisible) {
      setState(() => _controlsVisible = false);
      _hideTimer?.cancel();
    } else {
      _showControls();
    }
  }

  void _togglePlay() {
    final core = _core;
    if (core == null) return;
    core.isPlaying ? core.pause() : core.play();
    _showControls();
  }

  // ---- 定时关闭 ----

  /// 菜单项上的回显：定时器开着时把剩余时间挂上去。
  String get _sleepMenuLabel =>
      sleepTimerMenuLabel(_sleepMode, remaining: _sleepRemaining);

  Duration? get _sleepRemaining {
    final deadline = _sleepDeadline;
    if (deadline == null) return null;
    final left = deadline.difference(DateTime.now());
    return left.isNegative ? Duration.zero : left;
  }

  void _setSleepTimer(SleepTimerMode mode) {
    _sleepTick?.cancel();
    _sleepTick = null;
    final minutes = mode.minutes;
    setState(() {
      _sleepMode = mode;
      _sleepDeadline = minutes == null ? null : DateTime.now().add(minutes);
    });
    logD('Player', 'sleep timer -> ${mode.name}');
    if (mode == SleepTimerMode.off) {
      _toast('已取消定时关闭');
      return;
    }
    if (minutes == null) {
      // “播完当前”交给位置监听，不需要计时器
      _toast('当前视频播完后关闭');
      return;
    }
    _toast('${mode.label}后关闭播放');
    _sleepTick =
        Timer.periodic(const Duration(seconds: 1), (_) => _tickSleep());
  }

  void _tickSleep() {
    if (_disposed) return;
    final deadline = _sleepDeadline;
    if (deadline == null) return;
    if (DateTime.now().isBefore(deadline)) {
      // 只在面板打开时刷新剩余时间：每秒重建整块播放面板没有意义，
      // 玩家在看的画面上也没有任何地方显示倒计时。
      if (mounted && _inlinePanel != null) setState(() {});
      return;
    }
    unawaited(_fireSleepTimer());
  }

  /// 关掉播放并清空档位。
  ///
  /// 悬浮窗在播时本机内核是“暂停待命”的，直接 `core.pause()` 只会停掉
  /// 一个已经在待命的播放器，原生小窗那边还在出声——所以先把画面收回来。
  Future<void> _fireSleepTimer() async {
    logD(
        'Player',
        'sleep timer fired (mode=${_sleepMode.name}, '
            'floating=$_floating)');
    _sleepTick?.cancel();
    _sleepTick = null;
    if (mounted) {
      setState(() {
        _sleepMode = SleepTimerMode.off;
        _sleepDeadline = null;
      });
    }
    final core = _core;
    if (_floating && core != null) {
      _floating = false;
      final result = await PlayerPlatform.instance.hideFloating();
      if (result != null && !_disposed) {
        await core.seekTo(Duration(milliseconds: result.positionMs));
      }
    }
    await core?.pause();
    if (mounted) _toast('定时关闭：已暂停播放');
  }

  void _showSleepSheet() {
    final p = paletteOf(context);
    final active = _sleepMode != SleepTimerMode.off;
    _openMenu('定时关闭', <Widget>[
      Padding(
        padding: const EdgeInsets.fromLTRB(14, 0, 14, 8),
        child: Text(
          active
              ? (_sleepMode == SleepTimerMode.endOfCurrent
                  ? '当前视频播完后自动暂停'
                  : '${sleepRemainingText(_sleepRemaining ?? Duration.zero)}'
                      '（切到后台也照常计时）')
              : '到点自动暂停播放，适合睡前看片',
          style: TextStyle(fontSize: 11.5, color: p.textFaint),
        ),
      ),
      for (final mode in kSleepTimerChoices)
        ListTile(
          dense: true,
          title: Text(
            mode == SleepTimerMode.endOfCurrent ? '播完当前' : '${mode.label}后关闭',
            style: TextStyle(fontSize: 13, color: p.text),
          ),
          trailing: _sleepMode == mode
              ? const Icon(Icons.check, color: kAccent, size: 18)
              : null,
          onTap: () {
            _closeInline();
            _setSleepTimer(mode);
          },
        ),
      if (active) ...[
        Divider(height: 1, color: p.border),
        ListTile(
          dense: true,
          leading: Icon(Icons.timer_off_outlined, size: 18, color: p.textSub),
          title: Text('关闭定时', style: TextStyle(fontSize: 13, color: p.text)),
          onTap: () {
            _closeInline();
            _setSleepTimer(SleepTimerMode.off);
          },
        ),
      ],
    ]);
  }

  @override
  void dispose() {
    _disposed = true;
    _initRun++;
    final keep = _relayKeepAliveSession;
    _relayKeepAliveSession = null;
    if (keep != null) unawaited(keep.setRelayKeepAlive(false));
    _releaseProxySession();
    WidgetsBinding.instance.removeObserver(this);
    _tick?.cancel();
    _hideTimer?.cancel();
    _hintTimer?.cancel();
    // 定时器必须在这里取消：播放器关掉之后它还活着，
    // 到点就会在别的页面把（另一个）播放暂停掉。
    _sleepTick?.cancel();
    _sleepTick = null;
    _subtitleCtrl.dispose();
    _core?.values.removeListener(_onValue);
    _saveMemory();
    final platform = PlayerPlatform.instance;
    platform.onMediaAction = null;
    platform.onPipChanged = null;
    platform.onFloatingClosed = null;
    platform.onFloatingFailed = null;
    // 播放器关了就把悬浮窗一起收掉，别在别人屏幕上留一块没主的画面
    if (_floating) {
      _floating = false;
      unawaited(platform.hideFloating());
    }
    // 播放器没了就撤掉前台服务与常驻通知，别在后台留一个空转的保活
    platform.keepAlive(false);
    platform.enableMediaControls(false);
    platform.clearSession();
    platform.keepScreenOn(false);
    platform.setOrientation('auto');
    platform.abandonAudioFocus();
    _core?.dispose();
    super.dispose();
  }

  String get _displayTitle => _source.displayTitle;

  void _toast(String message) {
    if (!mounted) return;
    setState(() => _hint = message);
    _hintTimer?.cancel();
    _hintTimer = Timer(const Duration(milliseconds: 2200), () {
      if (mounted && _hint == message) setState(() => _hint = null);
    });
  }

  void _openInline(Widget panel) {
    if (!mounted) return;
    setState(() => _inlinePanel = panel);
  }

  void _closeInline() {
    if (!mounted) return;
    setState(() => _inlinePanel = null);
  }

  Widget _inlineOverlay() {
    final p = paletteOf(context);
    return Positioned.fill(
      child: GestureDetector(
        onTap: _closeInline,
        child: Container(
          color: Colors.black.withValues(alpha: 0.62),
          alignment: Alignment.center,
          child: GestureDetector(
            onTap: () {},
            child: Container(
              margin: const EdgeInsets.all(14),
              decoration: BoxDecoration(
                color: p.surface,
                borderRadius: BorderRadius.circular(12),
                border: Border.all(color: p.border),
              ),
              child: _inlinePanel ?? const SizedBox.shrink(),
            ),
          ),
        ),
      ),
    );
  }

  // ---- 播放动作 ----

  Future<void> _download() async {
    final state = context.read<AppState>();
    final p = paletteOf(context);
    final title = _displayTitle;
    final url = _source.url;
    final referer = _source.referer;
    final headers = _source.customHeaders;

    void enqueue({String? key, String? label}) {
      state.startDownload(
        url: url,
        title: title,
        referer: referer,
        variantKey: key,
        variantLabel: label,
        headers: headers,
      );
      // 不切页、不关闭播放器：只在底部给一个约 0.5 秒的悬停提示
      // 0.9.0：给一个“查看任务”出口（播放器层在 Navigator 之上，借用通知点击那条钩子）
      state.showToast(
        label == null ? '已加入下载队列' : '已加入下载队列 · $label',
        actionLabel: '查看任务',
        onAction: DownloadNotify.instance.onOpenDownloads,
      );
    }

    // 直链没有码率可选，直接入队
    final uri = Uri.tryParse(url);
    if (uri != null && isDirectMediaUrl(uri)) {
      enqueue();
      return;
    }

    // 播放器是置顶浮层，这里用内嵌面板而不是 modal，否则会被浮层盖住
    _toast('正在读取清晰度…');
    final master = await state.probeDownloadOptions(
      url,
      referer: referer,
      headers: headers,
    );
    if (!mounted) return;
    if (master == null || master.variants.length < 2) {
      enqueue();
      return;
    }

    _openMenu('选择清晰度', <Widget>[
      for (var i = 0; i < master.variants.length; i++)
        Builder(builder: (ctx) {
          final v = master.variants[i];
          final blocked = master.separateAudioFor(v).isNotEmpty;
          final subs = master.subtitlesFor(v);
          final notes = <String>[
            v.bandwidthLabel,
            if (blocked) '音轨独立，暂无法合并',
            if (subs.isNotEmpty) '字幕 ${subs.length} 条',
          ];
          return ListTile(
            dense: true,
            enabled: !blocked,
            title: Text(
              v.resolution ?? v.bandwidthLabel,
              style: TextStyle(
                fontSize: 13,
                color: blocked ? p.textDisabled : p.text,
              ),
            ),
            subtitle: Text(
              notes.join(' · '),
              style: TextStyle(
                fontSize: 11,
                color: blocked ? p.textDisabled : p.textSub,
              ),
            ),
            onTap: blocked
                ? null
                : () {
                    _closeInline();
                    enqueue(key: v.key, label: v.label);
                  },
          );
        }),
    ]);
  }

  Future<void> _setSpeed(double value) async {
    await _core?.setSpeed(value);
    _speed = value;
    await _settings.setPlayerSpeed(value);
    if (mounted) setState(() {});
    _showControls();
  }

  /// 统一的内嵌选择面板：限高 + 可滚动，且始终在置顶浮层之内。
  ///
  /// 每次给面板一个按标题区分的 key：内嵌面板是同一个位置上的同类型组件，
  /// 不给 key 的话 Element 会被复用，上一个面板滚到哪、新的就接着从哪开始——
  /// 从滚到底的“更多”点进“定时关闭”，标题会被顶出可视区。
  void _openMenu(String title, List<Widget> rows) {
    _openInline(_InlineCard(
      key: ValueKey<String>('menu-$title'),
      title: title,
      onClose: _closeInline,
      children: rows,
    ));
  }

  void _showSpeedSheet() {
    _openMenu(
      '播放倍速',
      <Widget>[
        for (final s in kPlaybackSpeeds)
          ListTile(
            dense: true,
            title: Text(formatSpeed(s),
                style: TextStyle(fontSize: 13, color: paletteOf(context).text)),
            trailing: _speed == s
                ? const Icon(Icons.check, color: kAccent, size: 18)
                : null,
            onTap: () {
              _closeInline();
              _setSpeed(s);
            },
          ),
      ],
    );
  }

  void _showQualitySheet() {
    final p = paletteOf(context);
    final items = <_Choice<VideoTrack?>>[
      const _Choice<VideoTrack?>('自动（自适应）', null),
      for (final t in _videoTracks)
        _Choice<VideoTrack?>(
          '${videoTrackLabel(t)}${t.isSelected ? ' · 当前' : ''}',
          t,
        ),
    ];
    if (items.length == 1 && _probe.variants.length < 2) {
      _toast('当前播放器暂不支持切换清晰度');
      return;
    }
    _openMenu(
      '清晰度 / 画质',
      <Widget>[
        for (final c in items)
          ListTile(
            dense: true,
            title: Text(c.label, style: TextStyle(fontSize: 13, color: p.text)),
            onTap: () {
              _closeInline();
              _core?.selectVideoTrack(c.value);
            },
          ),
        if (_probe.variants.length > 1) ...[
          Divider(height: 1, color: p.border),
          _SheetTitle('播放列表码率', p),
          for (final v in _probe.variants)
            ListTile(
              dense: true,
              title:
                  Text(v.label, style: TextStyle(fontSize: 13, color: p.text)),
              onTap: () {
                _closeInline();
                _openVariant(v);
              },
            ),
        ],
      ],
    );
  }

  void _openVariant(HlsVariant variant) {
    _saveMemory();
    context.read<AppState>().openPlayer(
          url: variant.uri.toString(),
          title:
              _source.title.isNotEmpty ? _source.title : _source.displayTitle,
          referer: _source.referer,
          headers: _source.customHeaders,
          headersByOrigin: _source.headersByOrigin,
          credentialsByOrigin: widget.request.credentialsByOrigin,
          formatHint: MediaFormatHint.hls,
          ephemeralHeaders: _source.ephemeralHeaders,
          relaySessionId: widget.request.relaySessionId,
        );
    _toast('已切换到所选码率');
  }

  void _showAudioSheet() {
    final p = paletteOf(context);
    if (_audioTracks.isEmpty) {
      _toast('当前视频没有可切换的音轨');
      return;
    }
    _openMenu(
      '音轨',
      <Widget>[
        for (final t in _audioTracks)
          ListTile(
            dense: true,
            title: Text(
              '${audioTrackLabel(t)}${t.isSelected ? ' · 当前' : ''}',
              style: TextStyle(fontSize: 13, color: p.text),
            ),
            onTap: () {
              _closeInline();
              _core?.selectAudioTrack(t.id);
              Future.delayed(
                const Duration(milliseconds: 600),
                () => _loadTracks(_initRun),
              );
            },
          ),
      ],
    );
  }

  void _showSubtitleDialog() {
    final p = paletteOf(context);
    _openInline(_InlineCard(
      key: const ValueKey<String>('menu-subtitle'),
      title: '外挂字幕',
      onClose: _closeInline,
      children: <Widget>[
        Padding(
          padding: const EdgeInsets.fromLTRB(14, 0, 14, 8),
          child: Text('支持 SRT / WebVTT 的网络地址或本机文件路径',
              style: TextStyle(fontSize: 11.5, color: p.textFaint)),
        ),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 14),
          child: TextField(
            controller: _subtitleCtrl,
            style: TextStyle(fontSize: 12.5, color: p.text),
            decoration: const InputDecoration(
              isDense: true,
              hintText: 'https://…/subtitle.srt',
            ),
          ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(8, 6, 8, 8),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.end,
            children: [
              if (_subtitleName != null)
                TextButton(
                  onPressed: () async {
                    _closeInline();
                    await _core?.clearSubtitle();
                    if (mounted) setState(() => _subtitleName = null);
                    _toast('已关闭字幕');
                  },
                  child: const Text('关闭字幕', style: TextStyle(fontSize: 12)),
                ),
              TextButton(
                onPressed: _closeInline,
                child: Text('取消',
                    style: TextStyle(fontSize: 12, color: p.textFaint)),
              ),
              FilledButton(
                onPressed: () => _loadSubtitleInput(_subtitleCtrl.text.trim()),
                child: const Text('加载', style: TextStyle(fontSize: 12)),
              ),
            ],
          ),
        ),
      ],
    ));
  }

  Future<void> _loadSubtitleInput(String input) async {
    _closeInline();
    if (input.isEmpty) return;
    try {
      final String content;
      if (input.toLowerCase().startsWith('http')) {
        final client = HttpClient()
          ..connectionTimeout = const Duration(seconds: 8);
        final req = await client.getUrl(Uri.parse(input));
        final resp = await req.close().timeout(const Duration(seconds: 10));
        content = await resp.transform(utf8.decoder).join();
        client.close(force: true);
      } else {
        content = await File(input).readAsString();
      }
      await _core?.setSubtitle(content, input);
      if (mounted) {
        setState(() => _subtitleName = input.split(RegExp(r'[/\\]')).last);
      }
      _toast('字幕已加载');
    } catch (e) {
      _toast('字幕加载失败：${e.toString().replaceFirst('Exception: ', '')}');
    }
  }

  /// 右上角唯一的三点菜单：收纳全部播放增强操作。
  /// 用内嵌面板而不是系统弹窗，避免被置顶的播放器自身遮挡。
  void _showMoreMenu() {
    final p = paletteOf(context);
    Widget row(String label, IconData icon, VoidCallback onTap,
        {Color? color}) {
      return ListTile(
        dense: true,
        leading: Icon(icon, size: 18, color: color ?? p.textSub),
        title: Text(label, style: TextStyle(fontSize: 12.5, color: p.text)),
        onTap: () {
          _closeInline();
          onTap();
        },
      );
    }

    _openMenu(
      '更多',
      <Widget>[
        row(
            _favorite ? '取消收藏' : '收藏当前视频',
            _favorite ? Icons.favorite : Icons.favorite_border,
            () => _onMore(_MoreAction.favorite),
            color: _favorite ? kAccent : null),
        row('我的收藏', Icons.video_library_outlined,
            () => _onMore(_MoreAction.favorites)),
        Divider(height: 1, color: p.border),
        row(_looping ? '关闭循环播放' : '循环播放', Icons.repeat,
            () => _onMore(_MoreAction.loop),
            color: _looping ? kAccent : null),
        row('系统画中画', Icons.picture_in_picture_outlined,
            () => _onMore(_MoreAction.pip)),
        row('投屏设置', Icons.cast_outlined, () => _onMore(_MoreAction.cast)),
        row('截取当前画面', Icons.photo_camera_outlined,
            () => _onMore(_MoreAction.snapshot)),
        row('分享', Icons.share_outlined, () => _onMore(_MoreAction.share)),
        row(_sleepMenuLabel, Icons.bedtime_outlined, _showSleepSheet,
            color: _sleepMode == SleepTimerMode.off ? null : kAccent),
        Divider(height: 1, color: p.border),
        row('锁定控件', Icons.lock_outline, () => _onMore(_MoreAction.lock)),
        row('清除播放进度', Icons.restart_alt,
            () => _onMore(_MoreAction.clearMemory)),
      ],
    );
  }

  Future<void> _onMore(_MoreAction action) async {
    switch (action) {
      case _MoreAction.pip:
        final ok = await PlayerPlatform.instance
            .enterPip(aspectRatio: _core?.aspectRatio);
        if (!ok) _toast('当前设备或系统版本不支持画中画');
        break;
      case _MoreAction.cast:
        final ok = await PlayerPlatform.instance.openCastSettings();
        if (!ok) _toast('没有找到系统投屏设置；当前版本不支持搜索投屏设备');
        break;
      case _MoreAction.snapshot:
        await _snapshot();
        break;
      case _MoreAction.share:
        // 本地文件走 ACTION_SEND 分享文件本身；网络流没有可交付的文件，
        // 只把标题与地址当文本分享（对方点开仍能在应用内打开）。
        if (_source.local) {
          await _shareLocalFile();
        } else {
          final text = '${_source.displayTitle}\n${_source.url}';
          await PlayerPlatform.instance.shareText(text);
        }
        break;
      case _MoreAction.favorite:
        await _favorites.toggle(FavoriteItem(
          url: _source.url,
          title: _source.displayTitle,
          addedAt: DateTime.now().millisecondsSinceEpoch,
          local: _source.local,
          referer: _source.referer,
          headers: _source.customHeaders,
          formatHint: _source.formatHint,
        ));
        _favorite = await _favorites.contains(_source.url);
        if (mounted) setState(() {});
        _toast(_favorite ? '已加入收藏' : '已取消收藏');
        break;
      case _MoreAction.favorites:
        await _showFavorites();
        break;
      case _MoreAction.loop:
        _looping = !_looping;
        await _core?.setLooping(_looping);
        _toast(_looping ? '已开启循环播放' : '已关闭循环播放');
        break;
      case _MoreAction.lock:
        setState(() {
          _locked = true;
          _controlsVisible = false;
        });
        break;
      case _MoreAction.clearMemory:
        await _memory.remove(
          _source.memoryKey,
          legacyKey: _source.legacyMemoryKey,
        );
        _toast('已清除本视频的播放进度');
        break;
    }
  }

  Future<void> _snapshot() async {
    if (!_source.local) {
      _toast('网络视频暂不支持截图，下载到本地后可以截取');
      return;
    }
    final path = await PlayerPlatform.instance.captureFrame(
      _source.raw,
      _core?.position.inMilliseconds ?? 0,
    );
    if (!mounted) return;
    if (path == null) {
      _toast('当前画面无法截取');
      return;
    }
    _openInline(_InlineCard(
      key: const ValueKey<String>('menu-snapshot'),
      title: '画面截图',
      onClose: _closeInline,
      children: <Widget>[
        Padding(
          padding: const EdgeInsets.fromLTRB(14, 0, 14, 6),
          child: ClipRRect(
            borderRadius: BorderRadius.circular(8),
            child: Image.file(File(path), fit: BoxFit.contain),
          ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(14, 0, 14, 10),
          child: Text('已保存到应用图片目录',
              style:
                  TextStyle(fontSize: 11, color: paletteOf(context).textFaint)),
        ),
      ],
    ));
  }

  /// 分享本地文件：声明目录内直接给 `content://`，目录外先复制临时副本。
  ///
  /// 确认框用内嵌面板而不是 `showDialog`：播放器是置顶浮层，
  /// Navigator 上的对话框会被它自己盖住。
  Future<void> _shareLocalFile() async {
    final plan = await FileShare.plan(_source.raw);
    if (!mounted) return;
    if (plan == null) {
      _toast('找不到本地文件，无法分享');
      return;
    }
    if (plan.needsConfirm && !await _confirmBigShare(plan)) return;
    if (!mounted) return;
    final result = await FileShare.share(plan);
    if (!mounted) return;
    _toast(result.message);
  }

  Future<bool> _confirmBigShare(FileSharePlan plan) {
    final done = Completer<bool>();
    void finish(bool value) {
      if (!done.isCompleted) done.complete(value);
      _closeInline();
    }

    final p = paletteOf(context);
    _openInline(_InlineCard(
      key: const ValueKey<String>('menu-share-confirm'),
      title: '分享大文件',
      onClose: () => finish(false),
      children: <Widget>[
        Padding(
          padding: const EdgeInsets.fromLTRB(14, 0, 14, 8),
          child: Text(
            '“${plan.name}”大小为 ${shareSizeText(plan.bytes)}，不在共享目录内。'
            '需要先复制一份临时副本才能分享，可能要等一会儿。',
            style: TextStyle(fontSize: 11.5, color: p.textSub),
          ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(8, 0, 8, 10),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.end,
            children: <Widget>[
              TextButton(
                onPressed: () => finish(false),
                child: Text('取消',
                    style: TextStyle(fontSize: 12, color: p.textFaint)),
              ),
              FilledButton(
                onPressed: () => finish(true),
                child: const Text('继续分享', style: TextStyle(fontSize: 12)),
              ),
            ],
          ),
        ),
      ],
    ));
    return done.future;
  }

  Future<void> _showFavorites() async {
    final items = await _favorites.all();
    if (!mounted) return;
    final p = paletteOf(context);
    _openMenu(
      '我的收藏 · ${items.length}',
      <Widget>[
        if (items.isEmpty)
          Padding(
            padding: const EdgeInsets.all(20),
            child: Text('还没有收藏视频',
                style: TextStyle(fontSize: 12, color: p.textFaint)),
          )
        else
          for (final item in items)
            ListTile(
              dense: true,
              leading: const Icon(Icons.favorite, size: 17, color: kAccent),
              title: Text(item.title,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: 12.5, color: p.text)),
              onTap: () {
                _closeInline();
                context.read<AppState>().openPlayer(
                      url: item.url,
                      title: item.title,
                      referer: item.referer,
                      local: item.local,
                      headers: item.headers,
                      formatHint: item.formatHint,
                      relaySessionId: widget.request.relaySessionId,
                    );
              },
            ),
      ],
    );
  }

  // ---- 手势 ----

  Widget _gestureLayer(double width, double height) {
    if (!_settings.playerGestures || _locked || _core == null) {
      return const SizedBox.shrink();
    }
    return GestureDetector(
      behavior: HitTestBehavior.translucent,
      onTap: _toggleControls,
      onDoubleTapDown: (d) => _doubleTapPosition = d.localPosition,
      onDoubleTap: () => _handleDoubleTap(width),
      onLongPressStart: (_) => _longPressSpeed(true),
      onLongPressEnd: (_) => _longPressSpeed(false),
      onHorizontalDragStart: (_) {
        _seekBase = _core!.position;
        _seekTarget = _seekBase;
      },
      onHorizontalDragUpdate: (d) {
        final delta = (d.delta.dx / (width < 1 ? 1 : width)) * 90;
        final maxMs = _core!.duration.inMilliseconds;
        var ms =
            (_seekTarget ?? _seekBase).inMilliseconds + (delta * 1000).round();
        ms = ms.clamp(0, maxMs > 0 ? maxMs : ms);
        setState(() {
          _seekTarget = Duration(milliseconds: ms);
          _hint = '快进至 ${_fmt(_seekTarget!)}';
        });
      },
      onHorizontalDragEnd: (_) async {
        final target = _seekTarget;
        _seekTarget = null;
        setState(() => _hint = null);
        if (target != null) await _core?.seekTo(target);
        _showControls();
      },
      onHorizontalDragCancel: () {
        _seekTarget = null;
        if (mounted) setState(() => _hint = null);
      },
      onVerticalDragStart: (d) {
        _verticalIsLeft = d.localPosition.dx < width / 2;
      },
      onVerticalDragUpdate: (d) {
        final delta = -d.delta.dy / (height < 1 ? 1 : height);
        if (_verticalIsLeft) {
          _brightness = (_brightness + delta).clamp(0.02, 1.0);
          PlayerPlatform.instance.setBrightness(_brightness);
          setState(() => _hint = '亮度 ${(_brightness * 100).round()}%');
        } else {
          _volume = (_volume + delta).clamp(0.0, 1.0);
          PlayerPlatform.instance.setVolume(_volume);
          setState(() => _hint = '音量 ${(_volume * 100).round()}%');
        }
      },
      onVerticalDragEnd: (_) {
        if (mounted) setState(() => _hint = null);
        _showControls();
      },
      onVerticalDragCancel: () {
        if (mounted) setState(() => _hint = null);
      },
    );
  }

  bool _verticalIsLeft = true;
  double _speedBeforeLongPress = 1.0;
  Offset? _doubleTapPosition;

  /// 双击分区：左 1/3 快退、右 1/3 快进、中间暂停/播放。
  /// 比原来“整块双击=暂停”更符合视频应用习惯，也避免想快进时误暂停。
  void _handleDoubleTap(double width) {
    if (_inputShielded) return;
    final pos = _doubleTapPosition;
    if (pos == null || width <= 0) {
      _togglePlay();
      return;
    }
    if (pos.dx < width / 3) {
      _seekBy(const Duration(seconds: -10));
    } else if (pos.dx > width * 2 / 3) {
      _seekBy(const Duration(seconds: 10));
    } else {
      _togglePlay();
    }
  }

  void _seekBy(Duration delta) {
    final core = _core;
    if (core == null) return;
    var target = core.position + delta;
    if (target < Duration.zero) target = Duration.zero;
    final total = core.duration;
    if (total > Duration.zero && target > total) target = total;
    core.seekTo(target);
    _toast(delta.isNegative ? '快退 10 秒' : '快进 10 秒');
    _showControls();
  }

  /// 首次进入播放器时提示一次手势用法（学会后写入设置，不再打扰）。
  void _showGestureTipIfNeeded() {
    if (!_settings.playerGestures || _settings.gestureTipSeen) return;
    const message = '双击左右两侧快退 / 快进 10 秒，双击中间暂停';
    _toast(message);
    _hintTimer?.cancel();
    _hintTimer = Timer(const Duration(milliseconds: 4200), () {
      if (mounted && _hint == message) setState(() => _hint = null);
    });
    unawaited(_settings.markGestureTipSeen());
  }

  void _longPressSpeed(bool start) {
    if (start) {
      _speedBeforeLongPress = _speed;
      _core?.setSpeed(2.0);
      setState(() => _hint = '2.0x 倍速中');
    } else {
      _core?.setSpeed(_speedBeforeLongPress);
      if (mounted) setState(() => _hint = null);
    }
  }

  // ---- 构建 ----

  @override
  Widget build(BuildContext context) {
    final mode = context.select<AppState, PlayerMode>((s) => s.playerMode);
    // PiP 优先于三态：系统小窗只有几十 dp，标题栏与控制条都会挤成一团
    if (widget.pip) return _buildPip();
    if (mode == PlayerMode.mini) return _buildMini();
    if (mode == PlayerMode.fullscreen) return _buildFullscreen();
    return _buildPanel();
  }

  /// 系统画中画窗口：只画画面。
  ///
  /// 不画标题栏、控制条与提示：PiP 的尺寸由系统决定，控件放不下也用不了；
  /// 系统会在窗口上叠“展开 / 关闭”，所以这里只保留“单击暂停”。
  Widget _buildPip() {
    final core = _core;
    final error = _error;
    return ColoredBox(
      color: Colors.black,
      child: Stack(
        fit: StackFit.expand,
        children: <Widget>[
          if (core != null)
            Center(
              child: AspectRatio(
                aspectRatio: core.aspectRatio <= 0 ? 16 / 9 : core.aspectRatio,
                child: core.videoWidget(),
              ),
            )
          else
            const Center(
              child: SizedBox(
                width: 22,
                height: 22,
                child:
                    CircularProgressIndicator(strokeWidth: 2, color: kAccent),
              ),
            ),
          if (error != null)
            Center(
              child: Padding(
                padding: const EdgeInsets.all(10),
                child: Text(
                  error,
                  textAlign: TextAlign.center,
                  maxLines: 3,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(fontSize: 10, color: Colors.white70),
                ),
              ),
            ),
          if (error == null)
            // 单击暂停 / 继续：PiP 里没有控制条，这是唯一能用的手势
            Positioned.fill(
              child: GestureDetector(
                behavior: HitTestBehavior.translucent,
                onTap: _togglePlay,
              ),
            ),
        ],
      ),
    );
  }

  Widget _buildMini() {
    final core = _core;
    final error = _error;
    return Material(
      color: Colors.transparent,
      child: Container(
        decoration: BoxDecoration(
          color: Colors.black,
          borderRadius: BorderRadius.circular(10),
          border: Border.all(color: Colors.white24, width: 0.6),
        ),
        clipBehavior: Clip.antiAlias,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            GestureDetector(
              behavior: HitTestBehavior.translucent,
              onPanStart: widget.onDragStart,
              onPanUpdate: widget.onDragUpdate,
              onPanEnd: widget.onDragEnd,
              child: SizedBox(
                height: 26,
                child: Row(
                  children: [
                    const SizedBox(width: 6),
                    const Icon(Icons.drag_indicator,
                        size: 14, color: Colors.white54),
                    const Spacer(),
                    InkWell(
                      onTap: () => context
                          .read<AppState>()
                          .setPlayerMode(PlayerMode.panel),
                      child: const Padding(
                        padding: EdgeInsets.symmetric(horizontal: 6),
                        child: Icon(Icons.open_in_full,
                            size: 14, color: Colors.white70),
                      ),
                    ),
                    InkWell(
                      onTap: widget.onClose,
                      child: const Padding(
                        padding: EdgeInsets.symmetric(horizontal: 6),
                        child:
                            Icon(Icons.close, size: 14, color: Colors.white70),
                      ),
                    ),
                  ],
                ),
              ),
            ),
            AspectRatio(
              aspectRatio:
                  error == null && core != null ? core.aspectRatio : 16 / 9,
              child: error != null
                  ? PlayerErrorCard(
                      compact: true,
                      message: error,
                      onRetry: () => _retry(retryProxy: true),
                      onRelayRetry: _relayRetryAction,
                    )
                  : GestureDetector(
                      behavior: HitTestBehavior.translucent,
                      // 小窗双击画面直接还原成浮层，比去点 14px 的图标快得多
                      onDoubleTap: () => context
                          .read<AppState>()
                          .setPlayerMode(PlayerMode.panel),
                      child: Stack(
                        children: [
                          if (core != null)
                            Positioned.fill(child: core.videoWidget())
                          else
                            const Center(
                              child: CircularProgressIndicator(color: kAccent),
                            ),
                          Center(
                            child: IconButton(
                              iconSize: 30,
                              icon: Icon(
                                core?.isPlaying ?? false
                                    ? Icons.pause_circle_outline
                                    : Icons.play_circle_outline,
                                color: Colors.white70,
                              ),
                              onPressed: _togglePlay,
                            ),
                          ),
                          if (core != null)
                            Positioned(
                              left: 0,
                              right: 0,
                              bottom: 0,
                              child: _MiniProgress(core: core),
                            ),
                          if (core != null)
                            Positioned(
                              top: 5,
                              right: 6,
                              child: IgnorePointer(
                                child: _MiniBuffering(core: core),
                              ),
                            ),
                        ],
                      ),
                    ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildFullscreen() {
    final core = _core;
    final error = _error;
    return Material(
      color: Colors.black,
      child: Stack(
        children: [
          if (error != null)
            Center(child: _status())
          else if (core != null)
            Center(
              child: AspectRatio(
                aspectRatio: core.aspectRatio,
                child: core.videoWidget(),
              ),
            )
          else
            Center(child: _status()),
          if (core != null && error == null)
            Positioned.fill(
                child: _gestureLayerFor(MediaQuery.of(context).size)),
          if (_locked)
            Positioned(
              top: 20,
              left: 20,
              child: _roundButton(
                  Icons.lock_open,
                  () => setState(() {
                        _locked = false;
                        _controlsVisible = true;
                      })),
            )
          else ...[
            if (_controlsVisible)
              Positioned(
                top: 0,
                left: 0,
                right: 0,
                child: Container(
                  color: Colors.black54,
                  padding: EdgeInsets.only(
                    top: MediaQuery.of(context).padding.top + 6,
                    bottom: 8,
                    left: 10,
                    right: 10,
                  ),
                  child: Row(
                    children: [
                      IconButton(
                        icon: const Icon(Icons.arrow_back, color: Colors.white),
                        onPressed: () => context
                            .read<AppState>()
                            .setPlayerMode(PlayerMode.panel),
                      ),
                      Expanded(
                        child: Text(
                          _displayTitle,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                              color: Colors.white, fontSize: 13),
                        ),
                      ),
                      if (!_source.local)
                        IconButton(
                          tooltip: '下载当前视频',
                          icon: const Icon(Icons.download_for_offline_outlined,
                              color: Colors.white, size: 20),
                          onPressed: _download,
                        ),
                      IconButton(
                        tooltip: '迷你小窗',
                        icon: const Icon(Icons.picture_in_picture_alt,
                            color: Colors.white, size: 20),
                        onPressed: () => context
                            .read<AppState>()
                            .setPlayerMode(PlayerMode.mini),
                      ),
                      IconButton(
                        tooltip: '更多播放功能',
                        icon: const Icon(Icons.more_vert,
                            color: Colors.white, size: 20),
                        onPressed: _showMoreMenu,
                      ),
                      IconButton(
                        tooltip: '关闭',
                        icon: const Icon(Icons.close, color: Colors.white),
                        onPressed: widget.onClose,
                      ),
                    ],
                  ),
                ),
              ),
            if (_controlsVisible && core != null && error == null)
              Positioned(
                left: 0,
                right: 0,
                bottom: 0,
                child: _controlsBar(core, full: true),
              ),
          ],
          if (_hint != null) Center(child: _hintChip(_hint!)),
          if (_inlinePanel != null) _inlineOverlay(),
        ],
      ),
    );
  }

  Widget _gestureLayerFor(Size size) => _gestureLayer(size.width, size.height);

  Widget _buildPanel() {
    final p = paletteOf(context);
    final core = _core;
    final error = _error;
    final size = MediaQuery.of(context).size;

    // 面板默认贴合布局：左右铺满、底部贴住导航栏，因此只用上方圆角
    const panelRadius = BorderRadius.vertical(top: Radius.circular(16));

    // 半透明玻璃拟态：底色与描边跟随主题（赛博主题是洋红描边的深紫玻璃）
    final glassTint = p.glass;
    final glassBorder = p.glassBorder;

    // 0.9.0：菜单开着时把这一层撑到整屏。
    // 以前 `_inlineOverlay` 的 `Positioned.fill` 只铺满“面板那块区域”（竖屏 16:9 约 402dp），
    // 10 项菜单被截成 4 项、第 4 项压到 54px——看着像渲染故障。
    // 父级只把高度夹到“屏幕 − 顶部位置”，所以请求 screen.height 就能拿到接近整屏。
    final body = ConstrainedBox(
      // 顶部标题栏（含关闭按钮）永远在可视区内，竖屏视频只收窄不撑高。
      constraints: BoxConstraints(maxHeight: size.height * 0.72),
      child: DecoratedBox(
        decoration: BoxDecoration(
          borderRadius: panelRadius,
          boxShadow: <BoxShadow>[
            BoxShadow(
              color: Colors.black.withValues(
                  alpha: p.isCyber
                      ? 0.55
                      : (p.brightness == Brightness.dark ? 0.34 : 0.20)),
              blurRadius: 22,
              offset: const Offset(0, -4),
            ),
          ],
        ),
        child: ClipRRect(
          borderRadius: panelRadius,
          child: BackdropFilter(
            filter: ui.ImageFilter.blur(sigmaX: 22, sigmaY: 22),
            child: Container(
              decoration: BoxDecoration(
                color: glassTint,
                borderRadius: panelRadius,
                border: Border.all(color: glassBorder, width: 0.9),
              ),
              clipBehavior: Clip.antiAlias,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  _titleBar(p),
                  if (core != null && error == null)
                    _panelVideo(core)
                  else
                    Container(
                      color: Colors.black,
                      height: 180,
                      child: Center(child: _status()),
                    ),
                  _panelActions(p),
                ],
              ),
            ),
          ),
        ),
      ),
    );
    if (_inlinePanel == null) {
      return Material(
        color: Colors.transparent,
        child: Stack(children: [body]),
      );
    }
    return Material(
      color: Colors.transparent,
      child: SizedBox(
        height: size.height,
        child: Stack(
          children: [
            // 面板仍然贴底，菜单在整屏上居中
            Positioned(left: 0, right: 0, bottom: 0, child: body),
            _inlineOverlay(),
          ],
        ),
      ),
    );
  }

  Widget _titleBar(AppPalette p) {
    // 标题栏即拖动把手：面板默认贴顶，可上下拖动到任意位置
    return GestureDetector(
      behavior: HitTestBehavior.translucent,
      onPanStart: widget.onDragStart,
      onPanUpdate: widget.onDragUpdate,
      onPanEnd: widget.onDragEnd,
      child: Container(
        padding: const EdgeInsets.fromLTRB(10, 4, 2, 4),
        decoration: BoxDecoration(
          // 玻璃面上的霓虹反光，只做很淡的一层；赛博主题更明显
          gradient: LinearGradient(
            begin: Alignment.topLeft,
            end: Alignment.bottomRight,
            colors: <Color>[
              p.accentAlt.withValues(alpha: p.isCyber ? 0.20 : 0.10),
              Colors.transparent,
              p.accent.withValues(alpha: p.isCyber ? 0.18 : 0.08),
            ],
            stops: const <double>[0.0, 0.55, 1.0],
          ),
          border: Border(
            bottom: BorderSide(
              color: p.isCyber
                  ? p.accent.withValues(alpha: 0.30)
                  : Colors.white.withValues(alpha: 0.07),
            ),
          ),
        ),
        child: Row(
          children: [
            Icon(Icons.smart_display_outlined, color: p.accent, size: 18),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                _displayTitle,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 11.5,
                  fontWeight: FontWeight.w600,
                  color: p.textSub,
                ),
              ),
            ),
            if (!_source.local)
              _barIcon(
                Icons.download_for_offline_outlined,
                _download,
                tooltip: '下载当前视频',
                iconSize: 20,
                color: kAccent,
              ),
            // 小窗：与下方控制条的全屏按钮分工，不再重复放大入口
            _barIcon(
              Icons.picture_in_picture_alt_outlined,
              () => context.read<AppState>().setPlayerMode(PlayerMode.mini),
              tooltip: '迷你小窗',
              iconSize: 19,
              color: p.textSub,
            ),
            // 唯一的三点菜单：所有播放增强集中在这里，右上角收纳
            _barIcon(
              Icons.more_vert,
              _showMoreMenu,
              tooltip: '更多播放功能',
              iconSize: 19,
              color: p.textSub,
            ),
            _barIcon(
              Icons.close,
              widget.onClose,
              tooltip: '关闭 Nerelict 播放器',
              iconSize: 19,
              color: p.textSub,
            ),
          ],
        ),
      ),
    );
  }

  Widget _panelVideo(PlayerCore core) {
    const maxVideoHeight = 230.0;
    return Container(
      color: Colors.black,
      child: LayoutBuilder(
        builder: (context, constraints) {
          final ar = core.aspectRatio;
          // 全宽是浮层宽度，与视频比例无关：进度条与控制层永远用这个宽度。
          final fullWidth = constraints.maxWidth.isFinite
              ? constraints.maxWidth
              : MediaQuery.of(context).size.width - 24;
          final naturalHeight = fullWidth / ar;
          final height =
              naturalHeight > maxVideoHeight ? maxVideoHeight : naturalHeight;
          final videoWidth = (height * ar).clamp(0.0, fullWidth);
          return SizedBox(
            height: height,
            width: double.infinity,
            child: Stack(
              children: [
                // 画面按原始比例居中，竖屏时两侧留黑；
                // 控制层是 Stack 的兄弟节点，不再被 videoWidth 压缩。
                Center(
                  child: SizedBox(
                    width: videoWidth,
                    height: height,
                    child: core.videoWidget(),
                  ),
                ),
                Positioned.fill(child: _gestureLayer(fullWidth, height)),
                if (_locked)
                  Positioned(
                    top: 6,
                    left: 6,
                    child: _roundButton(
                        Icons.lock_open,
                        () => setState(() {
                              _locked = false;
                              _controlsVisible = true;
                            })),
                  )
                else if (_controlsVisible)
                  Positioned(
                    left: 0,
                    right: 0,
                    bottom: 0,
                    child: _controlsBar(core, full: false),
                  ),
                if (_hint != null) Center(child: _hintChip(_hint!)),
              ],
            ),
          );
        },
      ),
    );
  }

  Widget _controlsBar(PlayerCore core, {required bool full}) {
    return ValueListenableBuilder<VideoPlayerValue>(
      valueListenable: core.values,
      builder: (context, value, _) {
        const timeStyle = TextStyle(
          fontSize: 11,
          color: Colors.white,
          fontWeight: FontWeight.w600,
          shadows: <Shadow>[Shadow(color: Colors.black87, blurRadius: 3)],
        );
        final durationText =
            value.duration.inMilliseconds > 0 ? _fmt(value.duration) : '--:--';
        return Container(
          decoration: const BoxDecoration(
            gradient: LinearGradient(
              begin: Alignment.topCenter,
              end: Alignment.bottomCenter,
              colors: [Colors.transparent, Colors.black87],
            ),
          ),
          padding: EdgeInsets.fromLTRB(10, full ? 34 : 18, 10, full ? 12 : 6),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              // 时长信息独占一整行：不参与横向滚动，也不会被视频比例裁切
              Row(
                children: <Widget>[
                  Text('已播 ${_fmt(value.position)}', style: timeStyle),
                  const Spacer(),
                  Text('时长 $durationText', style: timeStyle),
                ],
              ),
              const SizedBox(height: 4),
              // 进度条铺满浮层宽度，与画面宽高比无关
              core.progressWidget(),
              const SizedBox(height: 2),
              // 单行布局：播放三键定宽，右侧胶囊用 Flexible + FittedBox 弹性缩放。
              // 不用横向滚动列表——滚动容器会和按钮抢手势，稍微带一点位移的点击
              // 就变成“滚动”，按钮彻底收不到 tap，这是“按不准”的主要来源；
              // 也不用 Wrap——真实浮层里它的可用宽度会被上层约束压窄，
              // 结果胶囊竖着排成一列盖在画面上（实测踩到）。
              Row(
                children: <Widget>[
                  // 0.9.3：只在播队列里的条目时才出现；到首条 / 末条各自禁用
                  if (context.read<AppState>().playlistActive)
                    _barIcon(
                      Icons.skip_previous,
                      context.read<AppState>().playlistHasPrev
                          ? context.read<AppState>().playPrevInPlaylist
                          : null,
                      tooltip: '播放上一个',
                    ),
                  _barIcon(
                    Icons.replay_10,
                    () => core
                        .seekTo(value.position - const Duration(seconds: 10)),
                    tooltip: '快退 10 秒',
                  ),
                  _barIcon(
                    value.isPlaying ? Icons.pause_circle : Icons.play_circle,
                    _togglePlay,
                    tooltip: value.isPlaying ? '暂停' : '播放',
                    iconSize: full ? 32 : 28,
                    width: kMinTap + 6,
                  ),
                  _barIcon(
                    Icons.forward_10,
                    () => core
                        .seekTo(value.position + const Duration(seconds: 10)),
                    tooltip: '快进 10 秒',
                  ),
                  if (context.read<AppState>().playlistActive)
                    _barIcon(
                      Icons.skip_next,
                      context.read<AppState>().playlistHasNext
                          ? context.read<AppState>().playNextInPlaylist
                          : null,
                      tooltip: '播放下一个',
                    ),
                  const SizedBox(width: 2),
                  Expanded(
                    child: Row(
                      mainAxisAlignment: MainAxisAlignment.end,
                      children: <Widget>[
                        for (final c in <Widget>[
                          _textChip(_speedChipLabel, _showSpeedSheet),
                          _textChip('画质', _showQualitySheet),
                          _textChip('音轨', _showAudioSheet),
                          _textChip('字幕', _showSubtitleDialog),
                        ])
                          Flexible(
                            child: FittedBox(
                              fit: BoxFit.scaleDown,
                              child: c,
                            ),
                          ),
                      ],
                    ),
                  ),
                  if (full)
                    _barIcon(
                      Icons.fullscreen_exit,
                      () => context
                          .read<AppState>()
                          .setPlayerMode(PlayerMode.panel),
                      tooltip: '退出全屏',
                    )
                  else
                    _barIcon(
                      Icons.fullscreen,
                      () => context
                          .read<AppState>()
                          .setPlayerMode(PlayerMode.fullscreen),
                      tooltip: '全屏',
                    ),
                ],
              ),
            ],
          ),
        );
      },
    );
  }

  Widget _panelActions(AppPalette p) {
    // 只展示真正有用的状态提示；画质档位 / 音轨数量不再在这里显示
    final status = _source.local ? '' : _statusLine();
    // 0.9.0：错误文案只留居中卡片那一处。
    // 以前同一句“Nerelict 无法直接播放该内容…”在居中卡与这条红色横幅各出现一次。
    if (status.isEmpty) {
      return const SizedBox.shrink();
    }
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 2, 12, 4),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (status.isNotEmpty)
            Text(
              status,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(fontSize: 10.5, color: p.textSub),
            ),
        ],
      ),
    );
  }

  String _statusLine() {
    final parts = <String>[
      if (_probe.hasDrm) '检测到加密标记',
      if (_fallback.usingProxy && _settings.playerStreamingCache) '边下边播缓存已启用',
      if (_subtitleName != null) '字幕 · $_subtitleName',
    ];
    return parts.join(' · ');
  }

  Widget _status() {
    if (_error != null) {
      return PlayerErrorCard(
        message: _error!,
        onRetry: () => _retry(retryProxy: true),
        onRelayRetry: _relayRetryAction,
      );
    }
    return const Center(child: CircularProgressIndicator(color: kAccent));
  }

  /// 触控目标下限（dp）。Material 建议 48、iOS 44，这里取下限 44。
  ///
  /// 播放器过去用 `VisualDensity.compact`，实际命中区只有 28~34dp，
  /// 手指稍偏就点空——在“页面广告盖过来、只能凭手感找按钮”的场景里，
  /// 点空一次就可能点到网页上的广告并跳走。
  static const double kMinTap = kPlayerMinTap;

  /// 固定尺寸的图标按钮：命中区就是视觉外框，不再依赖 IconButton 的默认内边距。
  Widget _barIcon(
    IconData icon,
    VoidCallback? onTap, {
    String? tooltip,
    double iconSize = 20,
    double width = kMinTap,
    Color color = Colors.white,
  }) {
    return SizedBox(
      width: width,
      height: kMinTap,
      child: IconButton(
        padding: EdgeInsets.zero,
        tooltip: tooltip,
        iconSize: iconSize,
        constraints: const BoxConstraints(
          minWidth: kMinTap,
          minHeight: kMinTap,
        ),
        onPressed: onTap,
        icon: Icon(icon, color: color, size: iconSize),
      ),
    );
  }

  /// 统一的胶囊尺寸：宽 50dp、高 44dp。
  ///
  /// 倍速胶囊过去按文字宽度自适应（1x 只有两个字、1.25x 是五个字符），
  /// 和旁边“画质 / 音轨 / 字幕”并排时高矮宽窄都不一致，看着像没对齐。
  /// 现在四个胶囊同宽、文字等宽数字居中，切换倍速时也不会让整行抖动。
  static const double kChipWidth = 50;

  Widget _textChip(String label, VoidCallback onTap) => Padding(
        padding: const EdgeInsets.symmetric(horizontal: 2),
        child: SizedBox(
          width: kChipWidth,
          child: InkWell(
            onTap: onTap,
            borderRadius: BorderRadius.circular(8),
            child: Container(
              height: kMinTap,
              alignment: Alignment.center,
              decoration: BoxDecoration(
                color: Colors.white.withValues(alpha: 0.14),
                borderRadius: BorderRadius.circular(8),
              ),
              child: Text(
                label,
                maxLines: 1,
                textAlign: TextAlign.center,
                style: const TextStyle(
                  fontSize: 11.5,
                  color: Colors.white,
                  // 等宽数字：1.0x / 1.25x 切换时胶囊内文字不会左右跳
                  fontFeatures: <FontFeature>[FontFeature.tabularFigures()],
                ),
              ),
            ),
          ),
        ),
      );

  /// 倍速胶囊文案：整数也补一位小数（1.0x），保证四个胶囊长度观感一致
  String get _speedChipLabel {
    final rounded = _speed == _speed.roundToDouble();
    return '${_speed.toStringAsFixed(rounded ? 1 : 2)}x';
  }

  Widget _hintChip(String text) => Container(
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
        decoration: BoxDecoration(
          color: Colors.black.withValues(alpha: 0.72),
          borderRadius: BorderRadius.circular(10),
        ),
        child: Text(text,
            style: const TextStyle(color: Colors.white, fontSize: 12.5)),
      );

  Widget _roundButton(IconData icon, VoidCallback onTap) => Material(
        color: Colors.black54,
        shape: const CircleBorder(),
        child: InkWell(
          customBorder: const CircleBorder(),
          onTap: onTap,
          child: SizedBox(
            width: kMinTap,
            height: kMinTap,
            child: Icon(icon, size: 20, color: Colors.white),
          ),
        ),
      );

  String _fmt(Duration d) => formatDuration(d);
}

/// 浮层内的通用选择面板：限高、可滚动，不受 Navigator 层级影响。
///
/// 0.9.0：上限从屏幕的 50% 提到 70%，并在**真的能滚**时于底部压一条渐隐提示——
/// 以前 10 项菜单在第 4 项处被截断，又没有滚动提示，用户会当成渲染故障。
class _InlineCard extends StatefulWidget {
  const _InlineCard({
    super.key,
    required this.title,
    required this.onClose,
    required this.children,
  });

  final String title;
  final VoidCallback onClose;
  final List<Widget> children;

  @override
  State<_InlineCard> createState() => _InlineCardState();
}

class _InlineCardState extends State<_InlineCard> {
  final ScrollController _scroll = ScrollController();

  /// 下面还有内容没露出来
  bool _moreBelow = false;

  @override
  void initState() {
    super.initState();
    _scroll.addListener(_onScroll);
    WidgetsBinding.instance.addPostFrameCallback((_) => _onScroll());
  }

  @override
  void dispose() {
    _scroll.removeListener(_onScroll);
    _scroll.dispose();
    super.dispose();
  }

  void _onScroll() {
    if (!mounted || !_scroll.hasClients) return;
    final pos = _scroll.position;
    final more =
        pos.maxScrollExtent > 0 && pos.pixels < pos.maxScrollExtent - 1;
    if (more != _moreBelow) setState(() => _moreBelow = more);
  }

  @override
  Widget build(BuildContext context) {
    final p = paletteOf(context);
    return ConstrainedBox(
      constraints: BoxConstraints(
        maxHeight: MediaQuery.of(context).size.height * 0.7,
      ),
      child: Stack(
        children: <Widget>[
          SingleChildScrollView(
            controller: _scroll,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: <Widget>[
                Padding(
                  padding: const EdgeInsets.fromLTRB(14, 6, 4, 2),
                  child: Row(
                    children: [
                      Expanded(
                        child: Text(
                          widget.title,
                          style: TextStyle(
                            fontSize: 14,
                            fontWeight: FontWeight.w700,
                            color: p.text,
                          ),
                        ),
                      ),
                      IconButton(
                        padding: EdgeInsets.zero,
                        constraints: const BoxConstraints(
                            minWidth: kPlayerMinTap, minHeight: kPlayerMinTap),
                        icon: Icon(Icons.close, size: 18, color: p.textFaint),
                        onPressed: widget.onClose,
                      ),
                    ],
                  ),
                ),
                Divider(height: 1, color: p.border),
                ...widget.children,
              ],
            ),
          ),
          if (_moreBelow)
            Positioned(
              left: 0,
              right: 0,
              bottom: 0,
              child: IgnorePointer(
                child: Container(
                  height: 26,
                  decoration: BoxDecoration(
                    gradient: LinearGradient(
                      begin: Alignment.topCenter,
                      end: Alignment.bottomCenter,
                      colors: <Color>[
                        p.surface.withValues(alpha: 0),
                        p.surface,
                      ],
                    ),
                  ),
                  alignment: Alignment.bottomCenter,
                  padding: const EdgeInsets.only(bottom: 2),
                  child: Icon(Icons.expand_more, size: 14, color: p.textFaint),
                ),
              ),
            ),
        ],
      ),
    );
  }
}

class _Choice<T> {
  const _Choice(this.label, this.value);

  final String label;
  final T value;
}

class _SheetTitle extends StatelessWidget {
  const _SheetTitle(this.text, this.p);

  final String text;
  final AppPalette p;

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.fromLTRB(16, 14, 16, 6),
        child: Align(
          alignment: Alignment.centerLeft,
          child: Text(
            text,
            style: TextStyle(
              fontSize: 14,
              fontWeight: FontWeight.w700,
              color: p.text,
            ),
          ),
        ),
      );
}

/// 迷你小窗底部的细进度条：显示缓冲与播放进度，点击可快速定位。
/// 之前小窗只有播放/暂停，切到别的页再回来时看不出播到哪。
class _MiniProgress extends StatelessWidget {
  const _MiniProgress({required this.core});

  final PlayerCore core;

  @override
  Widget build(BuildContext context) {
    final accent = paletteOf(context).accent;
    return ValueListenableBuilder<VideoPlayerValue>(
      valueListenable: core.values,
      builder: (context, value, _) {
        final total = value.duration.inMilliseconds;
        final played = total <= 0
            ? 0.0
            : (value.position.inMilliseconds / total).clamp(0.0, 1.0);
        final buffered = total <= 0 || value.buffered.isEmpty
            ? played
            : (value.buffered.last.end.inMilliseconds / total)
                .clamp(played, 1.0);
        return LayoutBuilder(
          builder: (context, constraints) {
            return GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTapDown: (details) {
                if (total <= 0) return;
                final frac = (details.localPosition.dx / constraints.maxWidth)
                    .clamp(0.0, 1.0);
                core.seekTo(Duration(milliseconds: (total * frac).round()));
              },
              child: SizedBox(
                height: 14,
                child: Align(
                  alignment: Alignment.bottomCenter,
                  child: Stack(
                    children: <Widget>[
                      Container(height: 3, color: Colors.white24),
                      FractionallySizedBox(
                        alignment: Alignment.centerLeft,
                        widthFactor: buffered,
                        child: Container(height: 3, color: Colors.white38),
                      ),
                      FractionallySizedBox(
                        alignment: Alignment.centerLeft,
                        widthFactor: played,
                        child: Container(height: 3, color: accent),
                      ),
                    ],
                  ),
                ),
              ),
            );
          },
        );
      },
    );
  }
}

/// 小窗缓冲指示：只在真正等待数据时出现，避免一直闪一个转圈。
class _MiniBuffering extends StatelessWidget {
  const _MiniBuffering({required this.core});

  final PlayerCore core;

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<VideoPlayerValue>(
      valueListenable: core.values,
      builder: (context, value, _) {
        if (!value.isBuffering) return const SizedBox.shrink();
        return Container(
          width: 18,
          height: 18,
          padding: const EdgeInsets.all(3),
          decoration: BoxDecoration(
            color: Colors.black54,
            borderRadius: BorderRadius.circular(9),
          ),
          child: const CircularProgressIndicator(
            strokeWidth: 1.8,
            valueColor: AlwaysStoppedAnimation<Color>(Colors.white70),
          ),
        );
      },
    );
  }
}
