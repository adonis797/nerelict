import 'dart:async';

import '../models/media_format_hint.dart';
import 'ad_filter.dart';
import 'header_policy.dart';
import 'playback_identity.dart';
import 'takeover_exceptions.dart';

/// 返回单调递增的时钟读数。测试可注入可控实现，避免依赖墙钟。
typedef TakeoverNow = Duration Function();

/// 仲裁器需要的最小定时器接口。
///
/// 生产环境用 [DartTakeoverTimerScheduler]；测试里可以用可控时钟一次推进
/// 多个事件，验证 700ms、500ms、16s 与 300ms 边界。
abstract interface class TakeoverTimerScheduler {
  Object schedule(Duration delay, void Function() callback);
  void cancel(Object handle);
}

final class DartTakeoverTimerScheduler implements TakeoverTimerScheduler {
  @override
  Object schedule(Duration delay, void Function() callback) =>
      Timer(delay, callback);

  @override
  void cancel(Object handle) {
    if (handle is Timer) handle.cancel();
  }
}

/// 一次自动接管所处的阶段。
enum TakeoverPhase {
  idle,
  provisional,
  observing,
  stoppingSound,
  consumed,
  cancelled,
}

/// 响应前 4KB 文本给出的 HLS 清单证据。
enum ManifestEvidence {
  none,
  media,
  master;

  bool get isHls => this != none;

  bool get isMaster => this == master;

  static ManifestEvidence fromWire(Object? raw) {
    final value = raw is String ? raw.trim().toLowerCase() : '';
    return switch (value) {
      'master' || 'stream-inf' => ManifestEvidence.master,
      'media' || 'hls' => ManifestEvidence.media,
      _ => ManifestEvidence.none,
    };
  }
}

/// 仲裁的固定四档优先级，枚举顺序即优先级从高到低。
enum TakeoverCandidateTier {
  activeVideo,
  flashvars,
  newPlayerPlaylist,
  verifiedMaster,
  mediaAddress,
}

/// 不自动打开时给出一次提示的原因。
enum TakeoverUnresolvedReason {
  ambiguousCandidates,
  noStrongCandidate,
}

/// 窗口 + 页面代次 + 页面内点击序号，重载后序号复用也不会碰撞。
class TakeoverSessionId {
  const TakeoverSessionId({
    required this.windowId,
    required this.pageGeneration,
    required this.sessionId,
  });

  final String windowId;
  final int pageGeneration;

  /// 页面脚本自增序号；媒体直链的隐式会话固定为 0。
  final int sessionId;

  @override
  bool operator ==(Object other) =>
      other is TakeoverSessionId &&
      other.windowId == windowId &&
      other.pageGeneration == pageGeneration &&
      other.sessionId == sessionId;

  @override
  int get hashCode => Object.hash(windowId, pageGeneration, sessionId);

  @override
  String toString() => '$windowId:$pageGeneration:$sessionId';
}

/// `SnifferJs` 为一次 fetch / XHR 留下的有界证据。
class TakeoverRequestMeta {
  const TakeoverRequestMeta({
    required this.requestSeq,
    required this.requestUrl,
    required this.effectiveUrl,
    this.headerOrigin = '',
    this.headers = const <String, String>{},
    this.contentType = '',
    this.manifest = ManifestEvidence.none,
    this.crossOriginRedirect = false,
    this.generation,
  });

  /// 页面内请求序号；与完整 URL 共同绑定一次身份。
  final int requestSeq;
  final String requestUrl;
  final String effectiveUrl;
  final String headerOrigin;
  final Map<String, String> headers;
  final String contentType;
  final ManifestEvidence manifest;
  final bool crossOriginRedirect;
  final int? generation;
}

class TakeoverPointerDown {
  const TakeoverPointerDown({
    required this.sessionId,
    required this.x,
    required this.y,
    this.pageUrl = '',
    this.title = '',
    this.trusted = true,
    this.generation,
  });

  final int sessionId;
  final double x;
  final double y;
  final String pageUrl;
  final String title;
  final bool trusted;
  final int? generation;
}

class TakeoverPointerUp {
  const TakeoverPointerUp({
    required this.sessionId,
    required this.x,
    required this.y,
    this.trusted = true,
    this.generation,
  });

  final int sessionId;
  final double x;
  final double y;
  final bool trusted;
  final int? generation;
}

class TakeoverClick {
  const TakeoverClick({
    required this.sessionId,
    required this.x,
    required this.y,
    required this.pageUrl,
    this.title = '',
    this.trusted = true,
    this.generation,
  });

  final int sessionId;
  final double x;
  final double y;
  final String pageUrl;
  final String title;
  final bool trusted;
  final int? generation;
}

/// 点击 / 播放通道上报的原始候选。
///
/// 不带鉴权头与 MIME：这些由 [TakeoverRequestMeta] 提供，Dart 按完整
/// URL + 请求序号绑定，聚合键不参与鉴权归属。
class TakeoverCandidate {
  const TakeoverCandidate({
    required this.url,
    this.sessionId,
    this.requestSeq,
    this.formatHint,
    this.visible = true,
    this.activePlayback = false,
    this.playbackEvidence = false,
    this.newPlayer = false,
    this.overlay = false,
    this.overlayScore = 0,
    this.isSegment = false,
    this.targetKey,
    this.title = '',
    this.from = '',
    this.quality = 0,
    this.generation,
  });

  final String url;
  final int? sessionId;
  final int? requestSeq;
  final MediaFormatHint? formatHint;

  /// 隐藏预载、离屏或不可见节点传 false，仲裁时直接丢弃。
  final bool visible;

  /// 点击后新起播，或从暂停转为播放。
  final bool activePlayback;

  /// 可见 `<video>` / `play()` 等播放证据；MIME 为 `video/mp4` 时必须具备。
  final bool playbackEvidence;

  /// 同次点击新建播放器或浮层容器。
  final bool newPlayer;
  final bool overlay;
  final int overlayScore;
  final bool isSegment;

  /// 停声脚本用来优先定位本次点击对应的媒体元素。
  final int? targetKey;
  final String title;
  final String from;

  /// flashvars 档位数字（360 / 480 / 720 / 1080），其它来源为 0
  final int quality;
  final int? generation;

  bool get isOverlay => overlay || overlayScore >= kTakeoverOverlayThreshold;
}

const int kTakeoverOverlayThreshold = 50;

class TakeoverDecision {
  TakeoverDecision({
    required this.session,
    required this.url,
    required this.title,
    required this.referer,
    required Map<String, String> headers,
    required this.formatHint,
    required this.requestSeq,
    required this.targetKey,
    required this.tier,
  })  : headers = Map<String, String>.unmodifiable(headers),
        requiresProxy = headers.isNotEmpty;

  final TakeoverSessionId session;
  final String url;
  final String title;

  /// 始终取确认点击时记录的原始页面；SPA `pushState` 不覆盖它。
  final String referer;
  final Map<String, String> headers;
  final MediaFormatHint formatHint;
  final int? requestSeq;
  final int? targetKey;
  final TakeoverCandidateTier tier;

  /// 带自动采集鉴权头时必须走本地代理。
  final bool requiresProxy;

  /// 自动入口采集的头只属于本次内存请求，进度记录不得落盘。
  bool get ephemeralHeaders => true;
}

class TakeoverManualEntry {
  TakeoverManualEntry({
    required this.session,
    required this.url,
    required this.title,
    required this.referer,
    required Map<String, String> headers,
    required this.formatHint,
    required this.overlayScore,
  })  : headers = Map<String, String>.unmodifiable(headers),
        requiresProxy = headers.isNotEmpty;

  final TakeoverSessionId session;
  final String url;
  final String title;
  final String referer;
  final Map<String, String> headers;
  final MediaFormatHint? formatHint;
  final int overlayScore;
  final bool requiresProxy;

  bool get ephemeralHeaders => true;
}

class StopSoundCommand {
  const StopSoundCommand({
    required this.session,
    required this.targetKey,
  });

  final TakeoverSessionId session;
  final int? targetKey;
}

/// 仲裁器输出的类型化效果；宿主只执行，不保存候选状态。
sealed class TakeoverEffect {
  const TakeoverEffect();
}

final class StopSoundEffect extends TakeoverEffect {
  const StopSoundEffect({
    required this.token,
    required this.command,
  });

  final int token;
  final StopSoundCommand command;
}

final class OpenPlayerEffect extends TakeoverEffect {
  const OpenPlayerEffect(this.decision);

  final TakeoverDecision decision;
}

final class ManualFloatEffect extends TakeoverEffect {
  const ManualFloatEffect(this.entry);

  final TakeoverManualEntry entry;
}

final class UnresolvedTakeoverEffect extends TakeoverEffect {
  const UnresolvedTakeoverEffect({
    required this.session,
    required this.reason,
  });

  final TakeoverSessionId session;
  final TakeoverUnresolvedReason reason;
}

/// 单个 `BrowserSession` 独占的点击接管仲裁器。
///
/// 纯 Dart：不依赖 Flutter / WebView。宿主把指针、请求元数据、候选与生命周期
/// 事件送进来，再执行产出的 effect；所有计时、优先级、停声状态和一次性消费
/// 都收在这里，可用注入时钟完整复现。
class TakeoverArbiter {
  TakeoverArbiter({
    required this.windowId,
    required void Function(TakeoverEffect effect) onEffect,
    TakeoverNow? now,
    TakeoverTimerScheduler? timers,
  })  : _onEffect = onEffect,
        _now = now ?? _defaultNow,
        _timers = timers ?? DartTakeoverTimerScheduler();

  static final Stopwatch _processClock = Stopwatch()..start();
  static Duration _defaultNow() => _processClock.elapsed;

  static const Duration pressLimit = Duration(milliseconds: 700);
  static const double moveLimitPx = 12;
  static const Duration observationWindow = Duration(milliseconds: 500);
  static const Duration clickDeadline = Duration(seconds: 16);
  static const Duration stopSoundDeadline = Duration(milliseconds: 300);
  static const Duration requestMetaTtl = Duration(seconds: 30);
  static const int requestMetaLimit = 256;
  static const int candidateLimit = 64;

  final String windowId;
  final void Function(TakeoverEffect effect) _onEffect;
  final TakeoverNow _now;
  final TakeoverTimerScheduler _timers;

  bool _disposed = false;
  bool _autoTakeover = true;
  List<String> _takeoverExceptions = const <String>[];
  bool _clickCapture = true;
  bool _visible = true;
  int _pageGeneration = 0;
  int _directGeneration = -1;
  String _currentPageUrl = '';
  int _nextStopToken = 0;
  TakeoverPhase _terminalPhase = TakeoverPhase.idle;

  _Provisional? _press;
  Object? _pressTimer;
  final List<_CandidateEntry> _pressCandidates = <_CandidateEntry>[];
  final Set<int> _seenSessionIds = <int>{};

  _ActiveSession? _active;
  _TerminalCallback? _lastPointerConfirm;
  Duration? _suppressClickUntil;

  final Map<int, _MetaRecord> _metaBySeq = <int, _MetaRecord>{};
  final List<_MetaRecord> _metaOrder = <_MetaRecord>[];

  bool get disposed => _disposed;
  int get pageGeneration => _pageGeneration;
  bool get autoTakeover => _autoTakeover;
  bool _autoFor(String pageUrl) =>
      _autoTakeover &&
      !TakeoverExceptions.matchesPage(pageUrl, _takeoverExceptions);
  bool get clickCapture => _clickCapture;
  bool get visible => _visible;
  bool get hasPending => _press != null || _active != null;
  TakeoverSessionId? get activeSession => _active?.id;

  TakeoverPhase get phase {
    if (_disposed) return TakeoverPhase.idle;
    if (_press != null) return TakeoverPhase.provisional;
    final active = _active;
    if (active != null) {
      return active.awaitingStop
          ? TakeoverPhase.stoppingSound
          : TakeoverPhase.observing;
    }
    return _terminalPhase;
  }

  /// 新文档开始：递增页面代次，旧代次会话、元数据和计时器全部作废。
  int beginDocument(String url) {
    if (_disposed) return _pageGeneration;
    _cancelAll(clearPress: true, markCancelled: false);
    _metaBySeq.clear();
    _metaOrder.clear();
    _seenSessionIds.clear();
    _lastPointerConfirm = null;
    _suppressClickUntil = null;
    _pageGeneration += 1;
    _currentPageUrl = url.trim();
    _directGeneration = -1;
    _terminalPhase = TakeoverPhase.idle;
    return _pageGeneration;
  }

  /// 重载当前文档，等价于同一地址开启新一代页面。
  int reload() => beginDocument(_currentPageUrl);

  /// SPA `pushState` / `replaceState` 只更新当前页，不取消待决任务；
  /// 待决会话的 Referer 仍保留确认点击时的原始页面。
  void noteSpaUrlChanged(String url) {
    if (_disposed) return;
    final value = url.trim();
    if (value.isNotEmpty) _currentPageUrl = value;
  }

  void pageHide() => cancelPending();
  void spaPop() => cancelPending();

  void setAutoTakeover(bool value) {
    if (_disposed || _autoTakeover == value) return;
    _autoTakeover = value;
    cancelPending();
  }

  /// 按站点跳过自动接管的例外规则；规则变化会取消待决自动接管（0.10.3）
  void setTakeoverExceptions(List<String> rules) {
    final normalized = <String>[
      for (final r in rules)
        if (TakeoverExceptions.normalizeRule(r) != null)
          TakeoverExceptions.normalizeRule(r)!,
    ];
    var same = normalized.length == _takeoverExceptions.length;
    if (same) {
      for (var i = 0; i < normalized.length; i++) {
        if (normalized[i] != _takeoverExceptions[i]) {
          same = false;
          break;
        }
      }
    }
    if (_disposed || same) return;
    _takeoverExceptions = normalized;
    cancelPending();
  }

  void setClickCapture(bool value) {
    if (_disposed || _clickCapture == value) return;
    _clickCapture = value;
    cancelPending(clearPress: true);
  }

  void setVisible(bool value) {
    if (_disposed || _visible == value) return;
    _visible = value;
    if (!value) cancelPending(clearPress: true);
  }

  /// 更新元数据。重复序号只允许更新同一请求，响应到达后可补齐 MIME / 清单。
  void observeRequest(TakeoverRequestMeta meta) {
    if (_disposed || !_acceptGeneration(meta.generation)) return;
    final now = _now();
    final requestUrl = _normalizeFullUrl(meta.requestUrl);
    if (requestUrl == null || meta.requestSeq < 0) return;
    final effectiveUrl = _normalizeFullUrl(meta.effectiveUrl) ?? requestUrl;
    final requestOrigin = _originOf(requestUrl);
    if (requestOrigin == null) return;

    final providedOrigin = _normalizeOrigin(meta.headerOrigin);
    final headerOrigin = providedOrigin ?? requestOrigin;
    final existing = _metaBySeq[meta.requestSeq];
    if (existing != null && existing.requestUrl != requestUrl) {
      // 同序号被挪给另一个请求会破坏“完整 URL + 序号”的身份绑定。
      return;
    }

    final record = _MetaRecord(
      requestSeq: meta.requestSeq,
      requestUrl: requestUrl,
      effectiveUrl: effectiveUrl,
      headerOrigin: headerOrigin,
      headers: HeaderPolicy.sanitize(meta.headers),
      contentType: meta.contentType.trim().toLowerCase(),
      manifest: meta.manifest,
      crossOriginRedirect:
          meta.crossOriginRedirect || _originOf(effectiveUrl) != requestOrigin,
      seenAt: now,
    );
    if (existing != null) {
      _metaOrder.remove(existing);
    }
    _metaBySeq[record.requestSeq] = record;
    _metaOrder.add(record);
    _pruneMeta(now);
    _refreshObservation(now);
  }

  void pointerDown(TakeoverPointerDown event) {
    if (_disposed || !_clickCapture || !event.trusted) return;
    if (!_acceptGeneration(event.generation)) return;
    if (event.sessionId <= 0 || _seenSessionIds.contains(event.sessionId)) {
      return;
    }
    final now = _now();
    final active = _active;
    if (active != null) {
      _cancelSessionTimers(active);
      _active = null;
    }
    _cancelPress();
    _seenSessionIds.add(event.sessionId);
    _press = _Provisional(
      sessionId: event.sessionId,
      pageGeneration: _pageGeneration,
      pageUrl: _pageUrlFor(event.pageUrl),
      title: event.title,
      downAt: now,
      downX: event.x,
      downY: event.y,
    );
    _pressCandidates.clear();
    _terminalPhase = TakeoverPhase.idle;
    _pressTimer = _timers.schedule(pressLimit, () {
      final p = _press;
      if (p == null || p.sessionId != event.sessionId) return;
      _press = null;
      _pressTimer = null;
      _pressCandidates.clear();
      _suppressClickUntil = _now() + const Duration(milliseconds: 1200);
    });
  }

  void pointerMove(int sessionId, double x, double y, {int? generation}) {
    if (_disposed || !_acceptGeneration(generation)) return;
    final p = _press;
    if (p == null || p.sessionId != sessionId) return;
    if (_distanceSquared(p.downX, p.downY, x, y) > moveLimitPx * moveLimitPx) {
      _cancelPress();
      _suppressClickUntil = _now() + const Duration(milliseconds: 1200);
    }
  }

  void pointerUp(TakeoverPointerUp event) {
    if (_disposed || !_acceptGeneration(event.generation)) return;
    final p = _press;
    if (p == null || p.sessionId != event.sessionId) return;
    final now = _now();
    final withinTime = now - p.downAt <= pressLimit;
    final withinMove = _distanceSquared(p.downX, p.downY, event.x, event.y) <=
        moveLimitPx * moveLimitPx;
    _cancelPress(keepSeen: true);
    if (!event.trusted || !withinTime || !withinMove) {
      _pressCandidates.clear();
      _suppressClickUntil = now + const Duration(milliseconds: 1200);
      return;
    }
    _lastPointerConfirm = _TerminalCallback(p.sessionId, now);
    _suppressClickUntil = null;
    final cached = List<_CandidateEntry>.of(_pressCandidates);
    _pressCandidates.clear();
    _startSession(
      sessionId: p.sessionId,
      pageUrl: p.pageUrl,
      title: p.title,
      confirmedAt: now,
      initialCandidates: cached,
    );
  }

  void pointerCancel(int sessionId, {int? generation}) {
    if (_disposed || !_acceptGeneration(generation)) return;
    final p = _press;
    if (p == null || p.sessionId != sessionId) return;
    _cancelPress();
    _pressCandidates.clear();
    _suppressClickUntil = _now() + const Duration(milliseconds: 1200);
  }

  /// 可信 `click`：键盘 / TalkBack 没有 pointerdown 时直接确认；同一指针
  /// 已由 pointerup 确认或已因长按 / 拖拽作废时不得重复确认。
  void trustedClick(TakeoverClick event) {
    if (_disposed || !_clickCapture || !event.trusted) return;
    if (!_acceptGeneration(event.generation) || event.sessionId <= 0) return;
    final now = _now();
    final last = _lastPointerConfirm;
    if (last != null &&
        last.sessionId == event.sessionId &&
        now - last.at <= const Duration(milliseconds: 1200)) {
      return;
    }
    final suppress = _suppressClickUntil;
    if (suppress != null && now <= suppress) return;

    final p = _press;
    if (p != null && p.sessionId == event.sessionId) {
      _cancelPress(keepSeen: true);
      final withinTime = now - p.downAt <= pressLimit;
      final withinMove = _distanceSquared(p.downX, p.downY, event.x, event.y) <=
          moveLimitPx * moveLimitPx;
      if (!withinTime || !withinMove) {
        _pressCandidates.clear();
        _suppressClickUntil = now + const Duration(milliseconds: 1200);
        return;
      }
      _suppressClickUntil = null;
      final cached = List<_CandidateEntry>.of(_pressCandidates);
      _pressCandidates.clear();
      _startSession(
        sessionId: p.sessionId,
        pageUrl: p.pageUrl,
        title: p.title,
        confirmedAt: now,
        initialCandidates: cached,
      );
      return;
    }
    if (_seenSessionIds.contains(event.sessionId)) return;

    _seenSessionIds.add(event.sessionId);
    _startSession(
      sessionId: event.sessionId,
      pageUrl: _pageUrlFor(event.pageUrl),
      title: event.title,
      confirmedAt: now,
      initialCandidates: const <_CandidateEntry>[],
    );
  }

  /// 接收点击 / 播放原始候选。确认前到达的候选先缓存，确认后一起进入仲裁。
  void observeCandidate(TakeoverCandidate candidate) {
    if (_disposed || !_acceptGeneration(candidate.generation)) return;
    final now = _now();
    final entry = _CandidateEntry.fromCandidate(candidate);
    if (entry == null) return;

    final sid = candidate.sessionId;
    if (sid == null) return;
    if (_press != null && _press!.sessionId == sid) {
      _addCandidate(_pressCandidates, entry);
      return;
    }
    final active = _active;
    if (active == null || active.id.sessionId != sid) return;
    final targetActive = active;
    if (now - targetActive.confirmedAt > clickDeadline) return;

    _addCandidate(targetActive.candidates, entry);
    if (!_autoFor(targetActive.pageUrl)) {
      _maybeEmitManualFloat(targetActive, entry, now);
      return;
    }
    _refreshObservation(now);
  }

  /// 当前页本身就是媒体直链时，为这一页面代次建立一个隐式会话。
  ///
  /// 每个代次最多一次；不带鉴权头的直链在无点击捕获时也成立。
  bool startDirectMedia({
    required String url,
    String title = '',
    MediaFormatHint? formatHint,
    int? requestSeq,
  }) {
    if (_disposed || !_autoFor(url) || !_visible) return false;
    if (_directGeneration == _pageGeneration) return false;
    final normalized = _normalizeFullUrl(url);
    if (normalized == null) return false;
    final hint = formatHint ?? MediaFormatHint.inferFromUrl(normalized);
    if (requestSeq == null &&
        (hint == null || hint == MediaFormatHint.unknown)) {
      return false;
    }

    final now = _now();
    final entry = _CandidateEntry.fromCandidate(
      TakeoverCandidate(
        url: normalized,
        sessionId: 0,
        requestSeq: requestSeq,
        formatHint: hint,
        playbackEvidence: true,
        title: title,
        from: 'direct',
        generation: _pageGeneration,
      ),
    );
    if (entry == null) return false;
    _directGeneration = _pageGeneration;
    _seenSessionIds.add(0);
    _startSession(
      sessionId: 0,
      pageUrl: normalized,
      title: title,
      confirmedAt: now,
      initialCandidates: <_CandidateEntry>[entry],
      isImplicit: true,
    );
    return true;
  }

  /// 宿主执行完停声脚本后回执；迟到、重复或 token 不匹配的回执一律忽略。
  void completeStopSound(int stopToken, {required bool success}) {
    if (_disposed) return;
    final active = _active;
    if (active == null ||
        !active.awaitingStop ||
        active.stopToken != stopToken) {
      return;
    }
    _cancelTimer(active.stopTimer);
    active.stopTimer = null;
    if (!success) {
      _finishActive(TakeoverPhase.cancelled);
      return;
    }
    final decision = active.decision;
    if (decision == null) {
      _finishActive(TakeoverPhase.cancelled);
      return;
    }
    _finishActive(TakeoverPhase.consumed);
    _emit(OpenPlayerEffect(decision));
  }

  void cancelPending({
    bool clearPress = false,
    String reason = '',
  }) {
    if (_disposed) return;
    if (clearPress || _press != null) {
      _cancelPress();
      _pressCandidates.clear();
    }
    final active = _active;
    if (active != null) {
      _cancelSessionTimers(active);
      _finishActive(TakeoverPhase.cancelled);
    }
  }

  void dispose() {
    if (_disposed) return;
    _cancelAll(clearPress: true, markCancelled: false);
    _metaBySeq.clear();
    _metaOrder.clear();
    _lastPointerConfirm = null;
    _suppressClickUntil = null;
    _disposed = true;
  }

  // ---- 会话与计时 ----

  void _startSession({
    required int sessionId,
    required String pageUrl,
    required String title,
    required Duration confirmedAt,
    required List<_CandidateEntry> initialCandidates,
    bool isImplicit = false,
  }) {
    if (_active != null) {
      _cancelSessionTimers(_active!);
      _active = null;
    }
    final active = _ActiveSession(
      id: TakeoverSessionId(
        windowId: windowId,
        pageGeneration: _pageGeneration,
        sessionId: sessionId,
      ),
      pageUrl: pageUrl,
      title: title,
      confirmedAt: confirmedAt,
      deadlineAt: confirmedAt + clickDeadline,
      isImplicit: isImplicit,
    );
    _active = active;
    _terminalPhase = TakeoverPhase.idle;
    for (final entry in initialCandidates) {
      _addCandidate(active.candidates, entry);
    }
    active.deadlineTimer = _timers.schedule(clickDeadline, () {
      _onDeadline(active);
    });
    if (!_autoFor(pageUrl)) {
      for (final entry in initialCandidates) {
        _maybeEmitManualFloat(active, entry, confirmedAt);
      }
      return;
    }
    _refreshObservation(confirmedAt);
  }

  void _refreshObservation(Duration now) {
    final active = _active;
    if (_disposed ||
        active == null ||
        active.awaitingStop ||
        !_autoFor(active.pageUrl)) {
      return;
    }
    if (now - active.confirmedAt > clickDeadline) return;
    if (active.firstStrongAt != null) return;
    for (final entry in active.candidates) {
      if (_resolve(active, entry, now) != null) {
        active.firstStrongAt = now;
        var due = now + observationWindow;
        if (due > active.deadlineAt) due = active.deadlineAt;
        final delay = due - now;
        active.windowTimer = _timers.schedule(
          delay.isNegative ? Duration.zero : delay,
          () => _onWindowDue(active),
        );
        return;
      }
    }
  }

  void _onWindowDue(_ActiveSession session) {
    if (_disposed || !identical(_active, session) || session.awaitingStop) {
      return;
    }
    final now = _now();
    if (now < session.deadlineAt) {
      _decide(session, now);
    } else {
      _onDeadline(session);
    }
  }

  void _onDeadline(_ActiveSession session) {
    if (_disposed || !identical(_active, session) || session.awaitingStop) {
      return;
    }
    final now = _now();
    if (_autoFor(session.pageUrl) && session.firstStrongAt != null) {
      _decide(session, now);
      return;
    }
    if (_autoFor(session.pageUrl) && session.candidates.isNotEmpty) {
      final id = session.id;
      _cancelSessionTimers(session);
      _finishActive(TakeoverPhase.cancelled);
      _emit(
        UnresolvedTakeoverEffect(
          session: id,
          reason: TakeoverUnresolvedReason.noStrongCandidate,
        ),
      );
      return;
    }
    _cancelSessionTimers(session);
    _finishActive(TakeoverPhase.cancelled);
  }

  void _decide(_ActiveSession session, Duration now) {
    _cancelTimer(session.windowTimer);
    _cancelTimer(session.deadlineTimer);
    session.windowTimer = null;
    session.deadlineTimer = null;

    final resolved = <_ResolvedCandidate>[];
    for (final entry in session.candidates) {
      final item = _resolve(session, entry, now);
      if (item != null) resolved.add(item);
    }
    if (resolved.isEmpty) {
      final id = session.id;
      _finishActive(TakeoverPhase.cancelled);
      _emit(
        UnresolvedTakeoverEffect(
          session: id,
          reason: TakeoverUnresolvedReason.noStrongCandidate,
        ),
      );
      return;
    }

    final bestTier = resolved
        .map((candidate) => candidate.tier)
        .reduce((a, b) => a.index <= b.index ? a : b);
    final top = resolved
        .where((candidate) => candidate.tier == bestTier)
        .toList(growable: false);
    final groups = <String, List<_ResolvedCandidate>>{};
    for (final candidate in top) {
      groups
          .putIfAbsent(
            candidate.resourceKey,
            () => <_ResolvedCandidate>[],
          )
          .add(candidate);
    }

    _ResolvedCandidate? chosen;
    if (groups.length == 1) {
      chosen = _bestRepresentative(groups.values.single);
    } else {
      final activeGroups = groups.entries
          .where(
            (group) => resolved.any(
              (candidate) =>
                  candidate.activePlayback &&
                  candidate.resourceKey == group.key,
            ),
          )
          .map((group) => group.key)
          .toList(growable: false);
      if (activeGroups.length == 1) {
        chosen = _bestRepresentative(groups[activeGroups.single]!);
      }
    }

    if (chosen == null) {
      final id = session.id;
      _finishActive(TakeoverPhase.cancelled);
      _emit(
        UnresolvedTakeoverEffect(
          session: id,
          reason: TakeoverUnresolvedReason.ambiguousCandidates,
        ),
      );
      return;
    }

    final title = chosen.title.isNotEmpty ? chosen.title : session.title;
    final decision = TakeoverDecision(
      session: session.id,
      url: chosen.url,
      title: title,
      referer: session.pageUrl,
      headers: chosen.headers,
      formatHint: chosen.formatHint,
      requestSeq: chosen.requestSeq,
      targetKey: chosen.targetKey,
      tier: chosen.tier,
    );
    final token = ++_nextStopToken;
    session
      ..decision = decision
      ..awaitingStop = true
      ..stopToken = token;
    session.stopTimer = _timers.schedule(stopSoundDeadline, () {
      _onStopSoundTimeout(session, token);
    });
    _emit(
      StopSoundEffect(
        token: token,
        command: StopSoundCommand(
          session: session.id,
          targetKey: decision.targetKey,
        ),
      ),
    );
  }

  void _onStopSoundTimeout(_ActiveSession session, int token) {
    if (_disposed ||
        !identical(_active, session) ||
        !session.awaitingStop ||
        session.stopToken != token) {
      return;
    }
    session.stopTimer = null;
    _finishActive(TakeoverPhase.cancelled);
  }

  void _finishActive(TakeoverPhase terminal) {
    final active = _active;
    if (active != null) {
      _cancelSessionTimers(active);
      _active = null;
    }
    _terminalPhase = terminal;
  }

  void _cancelSessionTimers(_ActiveSession session) {
    _cancelTimer(session.windowTimer);
    _cancelTimer(session.deadlineTimer);
    _cancelTimer(session.stopTimer);
    session.windowTimer = null;
    session.deadlineTimer = null;
    session.stopTimer = null;
  }

  void _cancelPress({bool keepSeen = false}) {
    _cancelTimer(_pressTimer);
    _pressTimer = null;
    _press = null;
    if (!keepSeen) _pressCandidates.clear();
  }

  void _cancelAll({
    required bool clearPress,
    required bool markCancelled,
  }) {
    if (clearPress || _press != null) {
      _cancelPress();
      _pressCandidates.clear();
    }
    final active = _active;
    if (active != null) {
      _cancelSessionTimers(active);
      _active = null;
      if (markCancelled) _terminalPhase = TakeoverPhase.cancelled;
    }
  }

  void _cancelTimer(Object? handle) {
    if (handle != null) _timers.cancel(handle);
  }

  // ---- 候选解析与主视频仲裁 ----

  _ResolvedCandidate? _resolve(
    _ActiveSession session,
    _CandidateEntry entry,
    Duration now,
  ) {
    final selection = _selectMeta(entry, now);
    if (selection.waiting) return null;
    final meta = selection.primary;

    var resolvedUrl = entry.url;
    var manifest = selection.safeManifest;
    if (meta != null) {
      resolvedUrl = meta.effectiveUrl;
      manifest = meta.manifest;
    }
    final resolvedUri = Uri.tryParse(resolvedUrl);
    if (resolvedUri == null ||
        (resolvedUri.scheme != 'http' && resolvedUri.scheme != 'https')) {
      return null;
    }

    final suffixHint = MediaFormatHint.inferFromUrl(resolvedUrl);
    final metaFormat = meta == null
        ? null
        : _formatFromMeta(
            meta,
            hasPlaybackEvidence: entry.activePlayback || entry.playbackEvidence,
          );
    final safeFormat = meta == null ? selection.safeFormat : null;
    final MediaFormatHint? formatHint;
    if (entry.formatHint == MediaFormatHint.unknown) {
      formatHint = MediaFormatHint.unknown;
    } else if (metaFormat != null && metaFormat != MediaFormatHint.unknown) {
      formatHint = metaFormat;
    } else if (safeFormat != null && safeFormat != MediaFormatHint.unknown) {
      formatHint = safeFormat;
    } else if (entry.formatHint != null &&
        entry.formatHint != MediaFormatHint.unknown) {
      formatHint = entry.formatHint;
    } else if (suffixHint != null) {
      formatHint = suffixHint;
    } else {
      formatHint = mediaFormatUnknown(metaFormat);
    }
    if (formatHint == null || formatHint == MediaFormatHint.unknown) {
      return null;
    }

    final mimeOnlyVideo = _isProgressiveMime(meta?.contentType ?? '');
    final hasSuffix = suffixHint != null;
    if (mimeOnlyVideo &&
        !entry.activePlayback &&
        !entry.playbackEvidence &&
        !hasSuffix) {
      // video/mp4 单独一条 MIME 不能认定主视频。
      return null;
    }

    var headers = const <String, String>{};
    if (meta != null &&
        !meta.crossOriginRedirect &&
        _headersMayFollow(meta, resolvedUrl)) {
      headers = HeaderPolicy.sanitize(meta.headers);
    }
    if (headers.isNotEmpty && !formatHint.isProxyable) {
      // 带自动鉴权头的候选仅允许已确认的 HLS / 渐进式。
      return null;
    }

    final tier = switch (formatHint) {
      MediaFormatHint.hls when entry.activePlayback =>
        TakeoverCandidateTier.activeVideo,
      MediaFormatHint.progressive when entry.activePlayback =>
        TakeoverCandidateTier.activeVideo,
      MediaFormatHint.dash when entry.activePlayback =>
        TakeoverCandidateTier.activeVideo,
      MediaFormatHint.progressive when entry.from == 'flashvars' =>
        TakeoverCandidateTier.flashvars,
      MediaFormatHint.hls when entry.newPlayer || entry.isOverlay =>
        TakeoverCandidateTier.newPlayerPlaylist,
      MediaFormatHint.hls when manifest.isMaster =>
        TakeoverCandidateTier.verifiedMaster,
      _ => TakeoverCandidateTier.mediaAddress,
    };

    return _ResolvedCandidate(
      url: resolvedUrl,
      title: entry.title,
      headers: headers,
      formatHint: formatHint,
      requestSeq: meta?.requestSeq,
      targetKey: entry.targetKey,
      tier: tier,
      resourceKey: _resourceKey(resolvedUrl),
      activePlayback: entry.activePlayback,
      quality: entry.quality,
      order: entry.order,
    );
  }

  MediaFormatHint? mediaFormatUnknown(MediaFormatHint? value) => value;

  _MetaSelection _selectMeta(_CandidateEntry entry, Duration now) {
    _pruneMeta(now);
    final seq = entry.requestSeq;
    if (seq != null) {
      final exact = _metaBySeq[seq];
      if (exact == null) {
        // 序号已知但元数据尚未到：等待，不用别的请求补位。
        return const _MetaSelection.waiting();
      }
      if (exact.requestUrl != entry.url && exact.effectiveUrl != entry.url) {
        // 正文/跳转派生的跨域地址与原始请求 URL 不同，只保留 URL 自身
        // 的提示，不带原请求的头，也不冒领该请求的序号。
        return const _MetaSelection.anonymous();
      }
      final format = _formatFromMeta(
        exact,
        hasPlaybackEvidence: entry.activePlayback || entry.playbackEvidence,
      );
      return _MetaSelection(
        primary: exact,
        safeManifest: format == MediaFormatHint.hls
            ? exact.manifest
            : ManifestEvidence.none,
      );
    }

    final matches = _metaOrder
        .where(
          (record) =>
              record.requestUrl == entry.url ||
              record.effectiveUrl == entry.url,
        )
        .toList(growable: false);
    if (matches.isEmpty) return const _MetaSelection.anonymous();
    if (matches.length == 1) {
      final only = matches.single;
      final format = _formatFromMeta(
        only,
        hasPlaybackEvidence: entry.activePlayback || entry.playbackEvidence,
      );
      return _MetaSelection(
        primary: only,
        safeManifest: format == MediaFormatHint.hls
            ? only.manifest
            : ManifestEvidence.none,
      );
    }

    // 同 URL 有多条请求但没有请求序号：格式只有在全部一致时才可采信，
    // 鉴权头绝不从其中任一条复制。
    final formats = matches.map(
      (record) => _formatFromMeta(
        record,
        hasPlaybackEvidence: entry.activePlayback || entry.playbackEvidence,
      ),
    );
    final first = formats.first;
    final same = first != null && formats.every((value) => value == first);
    var manifest = ManifestEvidence.none;
    if (same && first == MediaFormatHint.hls) {
      final marks = matches.map((record) => record.manifest).toList();
      if (marks.every((mark) => mark == marks.first)) {
        manifest = marks.first;
      }
    }
    return _MetaSelection(
      safeFormat: same ? first : null,
      safeManifest: manifest,
    );
  }

  MediaFormatHint? _formatFromMeta(
    _MetaRecord meta, {
    required bool hasPlaybackEvidence,
  }) {
    if (meta.manifest.isHls || _isHlsMime(meta.contentType)) {
      return MediaFormatHint.hls;
    }
    if (_isDashMime(meta.contentType)) return MediaFormatHint.dash;
    if (_isProgressiveMime(meta.contentType)) {
      return hasPlaybackEvidence ? MediaFormatHint.progressive : null;
    }
    return null;
  }

  bool _headersMayFollow(_MetaRecord meta, String resolvedUrl) {
    final resolvedOrigin = _originOf(resolvedUrl);
    final requestOrigin = _originOf(meta.requestUrl);
    if (resolvedOrigin == null ||
        requestOrigin == null ||
        meta.headerOrigin.isEmpty) {
      return false;
    }
    return resolvedOrigin == meta.headerOrigin &&
        requestOrigin == meta.headerOrigin &&
        _originOf(meta.effectiveUrl) == meta.headerOrigin;
  }

  void _maybeEmitManualFloat(
    _ActiveSession session,
    _CandidateEntry entry,
    Duration now,
  ) {
    if (!entry.isOverlay) return;
    if (!session.manualFloats.add(entry.url)) return;
    final selection = _selectMeta(entry, now);
    final candidates = _resolve(session, entry, now);
    String url = entry.url;
    MediaFormatHint? hint = entry.formatHint ??
        MediaFormatHint.inferFromUrl(entry.url) ??
        selection.safeFormat;
    Map<String, String> headers = const <String, String>{};
    if (candidates != null) {
      url = candidates.url;
      hint = candidates.formatHint;
      headers = candidates.headers;
    }
    if (headers.isNotEmpty && !(hint?.isProxyable ?? false)) {
      headers = const <String, String>{};
    }
    _emit(
      ManualFloatEffect(
        TakeoverManualEntry(
          session: session.id,
          url: url,
          title: entry.title.isNotEmpty ? entry.title : session.title,
          referer: session.pageUrl,
          headers: headers,
          formatHint: hint,
          overlayScore: entry.overlayScore,
        ),
      ),
    );
  }

  _ResolvedCandidate _bestRepresentative(List<_ResolvedCandidate> items) {
    var best = items.first;
    for (final candidate in items.skip(1)) {
      if (_better(candidate, best)) best = candidate;
    }
    return best;
  }

  bool _better(_ResolvedCandidate a, _ResolvedCandidate b) {
    if (a.quality != b.quality) return a.quality > b.quality;
    if (a.activePlayback != b.activePlayback) return a.activePlayback;
    final aTarget = a.targetKey != null;
    final bTarget = b.targetKey != null;
    if (aTarget != bTarget) return aTarget;
    if (a.headers.isNotEmpty != b.headers.isNotEmpty) {
      return a.headers.isNotEmpty;
    }
    if ((a.requestSeq != null) != (b.requestSeq != null)) {
      return a.requestSeq != null;
    }
    return a.order > b.order;
  }

  void _addCandidate(List<_CandidateEntry> list, _CandidateEntry entry) {
    for (var i = 0; i < list.length; i++) {
      final old = list[i];
      if (old.url == entry.url &&
          old.requestSeq == entry.requestSeq &&
          old.targetKey == entry.targetKey) {
        list[i] = old.merged(entry);
        return;
      }
    }
    if (list.length >= candidateLimit) {
      list.removeAt(0);
    }
    list.add(entry);
  }

  void _pruneMeta(Duration now) {
    final expired = _metaOrder
        .where((record) => now - record.seenAt > requestMetaTtl)
        .toList(growable: false);
    for (final record in expired) {
      _metaOrder.remove(record);
      if (identical(_metaBySeq[record.requestSeq], record)) {
        _metaBySeq.remove(record.requestSeq);
      }
    }
    while (_metaOrder.length > requestMetaLimit) {
      final record = _metaOrder.removeAt(0);
      if (identical(_metaBySeq[record.requestSeq], record)) {
        _metaBySeq.remove(record.requestSeq);
      }
    }
  }

  bool _acceptGeneration(int? generation) =>
      generation == null || generation == _pageGeneration;

  String _pageUrlFor(String raw) {
    final normalized = _normalizeFullUrl(raw);
    if (normalized != null) return normalized;
    return _currentPageUrl;
  }

  void _emit(TakeoverEffect effect) {
    if (!_disposed) _onEffect(effect);
  }

  static double _distanceSquared(double x1, double y1, double x2, double y2) {
    final dx = x2 - x1;
    final dy = y2 - y1;
    return dx * dx + dy * dy;
  }
}

class _Provisional {
  const _Provisional({
    required this.sessionId,
    required this.pageGeneration,
    required this.pageUrl,
    required this.title,
    required this.downAt,
    required this.downX,
    required this.downY,
  });

  final int sessionId;
  final int pageGeneration;
  final String pageUrl;
  final String title;
  final Duration downAt;
  final double downX;
  final double downY;
}

class _TerminalCallback {
  const _TerminalCallback(this.sessionId, this.at);

  final int sessionId;
  final Duration at;
}

class _ActiveSession {
  _ActiveSession({
    required this.id,
    required this.pageUrl,
    required this.title,
    required this.confirmedAt,
    required this.deadlineAt,
    required this.isImplicit,
  });

  final TakeoverSessionId id;
  final String pageUrl;
  final String title;
  final Duration confirmedAt;
  final Duration deadlineAt;
  final bool isImplicit;
  final List<_CandidateEntry> candidates = <_CandidateEntry>[];
  final Set<String> manualFloats = <String>{};
  Duration? firstStrongAt;
  Object? windowTimer;
  Object? deadlineTimer;
  Object? stopTimer;
  bool awaitingStop = false;
  int? stopToken;
  TakeoverDecision? decision;
}

class _MetaRecord {
  const _MetaRecord({
    required this.requestSeq,
    required this.requestUrl,
    required this.effectiveUrl,
    required this.headerOrigin,
    required this.headers,
    required this.contentType,
    required this.manifest,
    required this.crossOriginRedirect,
    required this.seenAt,
  });

  final int requestSeq;
  final String requestUrl;
  final String effectiveUrl;
  final String headerOrigin;
  final Map<String, String> headers;
  final String contentType;
  final ManifestEvidence manifest;
  final bool crossOriginRedirect;
  final Duration seenAt;
}

class _CandidateEntry {
  const _CandidateEntry({
    required this.url,
    required this.sessionId,
    required this.requestSeq,
    required this.formatHint,
    required this.activePlayback,
    required this.playbackEvidence,
    required this.newPlayer,
    required this.overlay,
    required this.overlayScore,
    required this.targetKey,
    required this.title,
    required this.from,
    required this.quality,
    required this.order,
  });

  final String url;
  final int? sessionId;
  final int? requestSeq;
  final MediaFormatHint? formatHint;
  final bool activePlayback;
  final bool playbackEvidence;
  final bool newPlayer;
  final bool overlay;
  final int overlayScore;
  final int? targetKey;
  final String title;
  final String from;
  final int quality;
  final int order;

  bool get isOverlay => overlay || overlayScore >= kTakeoverOverlayThreshold;

  static int _orderSeq = 0;

  static _CandidateEntry? fromCandidate(TakeoverCandidate raw) {
    final url = _normalizeFullUrl(raw.url);
    if (url == null) return null;
    if (!raw.visible) return null;
    if (AdFilter.isAdUrl(url)) return null;
    if (raw.isSegment || _looksLikeSegment(url)) return null;
    final seq =
        raw.requestSeq != null && raw.requestSeq! >= 0 ? raw.requestSeq : null;
    return _CandidateEntry(
      url: url,
      sessionId: raw.sessionId,
      requestSeq: seq,
      formatHint: raw.formatHint,
      activePlayback: raw.activePlayback,
      playbackEvidence: raw.playbackEvidence,
      newPlayer: raw.newPlayer,
      overlay: raw.overlay,
      overlayScore: raw.overlayScore.clamp(0, 100),
      targetKey: raw.targetKey,
      title: raw.title.trim(),
      from: raw.from,
      quality: raw.quality,
      order: ++_orderSeq,
    );
  }

  _CandidateEntry merged(_CandidateEntry other) {
    return _CandidateEntry(
      url: url,
      sessionId: sessionId ?? other.sessionId,
      requestSeq: requestSeq ?? other.requestSeq,
      formatHint: _preferHint(formatHint, other.formatHint),
      activePlayback: activePlayback || other.activePlayback,
      playbackEvidence: playbackEvidence || other.playbackEvidence,
      newPlayer: newPlayer || other.newPlayer,
      overlay: overlay || other.overlay,
      overlayScore: overlayScore >= other.overlayScore
          ? overlayScore
          : other.overlayScore,
      targetKey: other.targetKey ?? targetKey,
      title: other.title.isNotEmpty ? other.title : title,
      from: other.from.isNotEmpty ? other.from : from,
      quality: quality >= other.quality ? quality : other.quality,
      order: other.order,
    );
  }

  static MediaFormatHint? _preferHint(
    MediaFormatHint? first,
    MediaFormatHint? second,
  ) {
    if (second == null) return first;
    if (second == MediaFormatHint.unknown) return second;
    if (first == null || first == MediaFormatHint.unknown) return second;
    return first;
  }
}

class _ResolvedCandidate {
  const _ResolvedCandidate({
    required this.url,
    required this.title,
    required this.headers,
    required this.formatHint,
    required this.requestSeq,
    required this.targetKey,
    required this.tier,
    required this.resourceKey,
    required this.activePlayback,
    required this.quality,
    required this.order,
  });

  final String url;
  final String title;
  final Map<String, String> headers;
  final MediaFormatHint formatHint;
  final int? requestSeq;
  final int? targetKey;
  final TakeoverCandidateTier tier;
  final String resourceKey;
  final bool activePlayback;
  final int quality;
  final int order;
}

class _MetaSelection {
  const _MetaSelection({
    this.primary,
    this.safeFormat,
    this.safeManifest = ManifestEvidence.none,
  }) : waiting = false;

  const _MetaSelection.waiting()
      : primary = null,
        safeFormat = null,
        safeManifest = ManifestEvidence.none,
        waiting = true;

  const _MetaSelection.anonymous()
      : primary = null,
        safeFormat = null,
        safeManifest = ManifestEvidence.none,
        waiting = false;

  final _MetaRecord? primary;
  final MediaFormatHint? safeFormat;
  final ManifestEvidence safeManifest;
  final bool waiting;
}

final RegExp _hlsMime = RegExp(
  r'^(application/(vnd\.apple\.mpegurl|x-mpegurl)|audio/(mpegurl|x-mpegurl))$',
);
final RegExp _dashMime = RegExp(r'^application/dash\+xml$');
final RegExp _progressiveMime = RegExp(r'^(video|audio)/');

bool _isHlsMime(String raw) => _hlsMime.hasMatch(_mimeBase(raw));
bool _isDashMime(String raw) => _dashMime.hasMatch(_mimeBase(raw));
bool _isProgressiveMime(String raw) {
  final base = _mimeBase(raw);
  return _progressiveMime.hasMatch(base) &&
      !_hlsMime.hasMatch(base) &&
      !_dashMime.hasMatch(base);
}

String _mimeBase(String raw) {
  final semi = raw.indexOf(';');
  return (semi < 0 ? raw : raw.substring(0, semi)).trim().toLowerCase();
}

bool _looksLikeSegment(String url) {
  final uri = Uri.tryParse(url);
  if (uri == null) return false;
  final path = uri.path.toLowerCase();
  return path.endsWith('.ts') || path.endsWith('.m4s');
}

String? _normalizeFullUrl(String raw) {
  final trimmed = raw.trim();
  if (trimmed.isEmpty) return null;
  final uri = Uri.tryParse(trimmed);
  if (uri == null || uri.host.isEmpty) return null;
  final scheme = uri.scheme.toLowerCase();
  if (scheme != 'http' && scheme != 'https') return null;
  final normalized = uri.removeFragment().normalizePath();
  final port = normalized.hasPort ? ':${normalized.port}' : '';
  final path = normalized.path.isEmpty ? '/' : normalized.path;
  final query = normalized.hasQuery ? '?${normalized.query}' : '';
  return '$scheme://${normalized.host.toLowerCase()}$port$path$query';
}

String? _normalizeOrigin(String raw) {
  final trimmed = raw.trim();
  if (trimmed.isEmpty) return null;
  return _originOf(trimmed);
}

String? _originOf(String raw) {
  final uri = Uri.tryParse(raw.trim());
  if (uri == null || uri.host.isEmpty) return null;
  final scheme = uri.scheme.toLowerCase();
  if (scheme != 'http' && scheme != 'https') return null;
  final port = uri.hasPort ? ':${uri.port}' : '';
  return '$scheme://${uri.host.toLowerCase()}$port';
}

String _resourceKey(String url) {
  final uri = Uri.tryParse(url);
  if (uri == null) return url;
  return playbackMemoryKeyForUri(uri);
}
