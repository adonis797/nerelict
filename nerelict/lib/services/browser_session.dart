import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:webview_flutter/webview_flutter.dart';

import '../models/media_format_hint.dart';
import 'app_log.dart';
import 'click_sniff.dart';
import 'click_sniff_js.dart';
import 'long_press.dart';
import 'long_press_js.dart';
import 'player_probe_js.dart';
import 'pull_refresh_js.dart';
import 'sniffer_js.dart';
import 'sniff_request_log.dart';
import 'sniff_store.dart';
import 'takeover_arbiter.dart';
import 'video_float_js.dart';
import 'webview_console_log.dart';
import 'webview_relay.dart';

/// 一个浏览器窗口的“能力包”：controller + 嗅探状态 + 四个 JS 通道 + 注入。
///
/// 每个会话独占一份 [TakeoverArbiter]、页面代次、请求元数据与消费标记；
/// 宿主只转发生命周期事件并执行仲裁器交出的效果，不自行保存候选。
class BrowserSession {
  BrowserSession._({
    required this.id,
    required this.controller,
    required this.store,
    required this.handlers,
  }) {
    _arbiter = TakeoverArbiter(
      windowId: id,
      onEffect: _handleEffect,
    );
  }

  final String id;
  final WebViewController controller;
  final SniffStore store;
  final SessionHandlers handlers;

  late final TakeoverArbiter _arbiter;
  late final WebViewRelay _relay;

  bool _disposed = false;
  bool _attached = false;
  bool _pageReady = false;
  bool _relayKeepAliveOn = false;
  String _currentPageUrl = '';
  String _pageTitle = '';
  final Stopwatch _takeoverClock = Stopwatch()..start();
  TakeoverSessionId? _confirmedSession;
  Duration? _confirmedAt;
  Duration? _decisionAt;
  Duration? _pauseDoneAt;

  int _nextTargetKeyHandle = 1;
  final Map<int, _PointerOrigin> _pointerOrigins = <int, _PointerOrigin>{};
  final Map<String, int> _targetHandleByWire = <String, int>{};
  final Map<int, String> _targetWireByHandle = <int, String>{};
  final Map<int, String> _targetWireBySession = <int, String>{};

  final Map<String, _DirectRequestInfo> _directRequests =
      <String, _DirectRequestInfo>{};
  final List<String> _directRequestOrder = <String>[];
  final Set<int> _seenRequestSeqs = <int>{};
  final Set<String> _sniffReqLogSeen = <String>{};
  bool _sniffReqLogCapped = false;

  bool get disposed => _disposed;

  /// 页面中继是否可用于本会话：文档已就绪且中继未失效。
  bool get relayReady => !_disposed && _pageReady && _relay.available;

  /// P3 页面中继取流器；调用方用它的 `fetch` 作为代理的 relayFetcher。
  WebViewRelay? get relay => _disposed ? null : _relay;

  /// 页面中继兜底期间把来源页媒体静音保活（重新 play），让站点自己的
  /// 取流 / 续签逻辑不要因为接管前的 pause 而注销会话。
  Future<void> setRelayKeepAlive(bool on) async {
    if (_disposed || _relayKeepAliveOn == on) return;
    _relayKeepAliveOn = on;
    try {
      await controller.runJavaScript(relayKeepAliveInvokeJs(on));
    } catch (_) {}
  }

  int get pageGeneration => _arbiter.pageGeneration;
  TakeoverPhase get takeoverPhase => _arbiter.phase;
  TakeoverSessionId? get activeTakeoverSession => _arbiter.activeSession;
  Duration get takeoverNow => _takeoverClock.elapsed;
  Duration? get confirmedAt => _confirmedAt;
  Duration? get decisionAt => _decisionAt;
  Duration? get pauseDoneAt => _pauseDoneAt;

  /// 把四个通道挂到一个已经建好的 controller 上。
  ///
  /// [controller] 必须已经设置好 JavaScript 模式与导航委托——这里只管通道与注入，
  /// 不接管导航，避免主界面已经跑通的加载兜底被重写一遍。
  static BrowserSession attach({
    required String id,
    required WebViewController controller,
    required SniffStore store,
    required SessionHandlers handlers,
  }) {
    final session = BrowserSession._(
      id: id,
      controller: controller,
      store: store,
      handlers: handlers,
    );
    session._relay = WebViewRelay(
      (js) => controller.runJavaScript(js),
      onDiagnostic: (message) => logD('Relay', message),
    );
    session._wire();
    return session;
  }

  void _wire() {
    if (_attached) return;
    _attached = true;
    // 页面里 fetch 被拒时只有 Chromium 控制台说得清是 CORS、CSP 还是网络错。
    // 只保留相关错误 / 警告，并对 URL、长 token 脱敏后写日志。
    unawaited(
      controller.setOnConsoleMessage((message) {
        if (_disposed) return;
        final line = consoleMessageForLog(
          message.message,
          isError: message.level == JavaScriptLogLevel.error,
        );
        if (line != null) logD('WebConsole', '${message.level.name}: $line');
      }),
    );
    controller
      ..addJavaScriptChannel(
        'SniffChannel',
        onMessageReceived: (msg) => _onSniffRaw(msg.message),
      )
      ..addJavaScriptChannel(
        'PlayerChannel',
        onMessageReceived: (msg) => _onPlayerRaw(msg.message),
      )
      ..addJavaScriptChannel(
        'FloatChannel',
        onMessageReceived: (msg) {
          if (_disposed) return;
          handlers.onFloatMessage?.call(msg.message);
        },
      )
      ..addJavaScriptChannel(
        'ClickChannel',
        onMessageReceived: (msg) => _onClickRaw(msg.message),
      )
      // 0.8.7：下拉刷新。单独一条通道——塞进 ClickChannel 会污染点击归因的状态机
      ..addJavaScriptChannel(
        'PullChannel',
        onMessageReceived: (msg) {
          if (_disposed) return;
          if (msg.message.trim() == 'pull') handlers.onPullRefresh?.call();
        },
      )
      // P3：页面中继取流的回传通道，只承载 WebViewRelay 协议消息
      ..addJavaScriptChannel(
        'RelayChannel',
        onMessageReceived: (msg) {
          if (_disposed) return;
          _relay.onMessage(msg.message);
        },
      );
  }

  /// 新文档开始：推进网页代次并清掉上一页的请求、指针与目标元素映射。
  int beginDocument(String url, {String title = ''}) {
    if (_disposed) return pageGeneration;
    final clean = url.trim();
    _relay.reset();
    _relayKeepAliveOn = false;
    _pageReady = false;
    _currentPageUrl = clean;
    _pageTitle = title.trim();
    _pointerOrigins.clear();
    _confirmedSession = null;
    _confirmedAt = null;
    _decisionAt = null;
    _pauseDoneAt = null;
    _targetWireBySession.clear();
    _targetHandleByWire.clear();
    _targetWireByHandle.clear();
    _nextTargetKeyHandle = 1;
    _directRequests.clear();
    _directRequestOrder.clear();
    _seenRequestSeqs.clear();
    _sniffReqLogSeen.clear();
    _sniffReqLogCapped = false;
    store.resetPage();
    return _arbiter.beginDocument(clean);
  }

  /// SPA `pushState` / `replaceState` 只更新当前页，不取消待决任务。
  void noteSpaUrlChanged(String url) {
    if (_disposed) return;
    final clean = url.trim();
    if (clean.isEmpty) return;
    _currentPageUrl = clean;
    _arbiter.noteSpaUrlChanged(clean);
  }

  void pageHide() {
    if (_disposed) return;
    _pointerOrigins.clear();
    _arbiter.pageHide();
  }

  void spaPop() {
    if (_disposed) return;
    _pointerOrigins.clear();
    _arbiter.spaPop();
  }

  void setAutoTakeover(bool value) {
    if (_disposed) return;
    _arbiter.setAutoTakeover(value);
    if (value) _maybeStartDirectMedia();
  }

  /// 按站点跳过自动接管的例外规则（0.10.3）
  void setTakeoverExceptions(List<String> rules) {
    if (_disposed) return;
    _arbiter.setTakeoverExceptions(rules);
  }

  void setClickCapture(bool value) {
    if (_disposed) return;
    final wasEnabled = _arbiter.clickCapture;
    _arbiter.setClickCapture(value);
    if (value && !wasEnabled && _pageReady) {
      unawaited(
        run(
          'window.__ssGen = $pageGeneration;\n'
          'try{\n$kClickSniffJs\n}catch(e){}\n',
        ),
      );
    }
  }

  void setVisible(bool value) {
    if (_disposed) return;
    _arbiter.setVisible(value);
    if (value) _maybeStartDirectMedia();
  }

  /// 停声脚本完成后的宿主回执入口；页面内部自动执行时也会走这里。
  void completeStopSound(int stopToken, {required bool success}) {
    if (_disposed) return;
    _pauseDoneAt = _takeoverClock.elapsed;
    _arbiter.completeStopSound(stopToken, success: success);
  }

  /// 页面加载完成：仅此时允许当前页媒体直链建立每代次一次的隐式会话。
  void pageFinished(String url, {String title = ''}) {
    if (_disposed) return;
    final clean = url.trim();
    if (!_isHttpUrl(clean)) return;
    _pageReady = true;
    _currentPageUrl = clean;
    _pageTitle = title.trim();
    _arbiter.noteSpaUrlChanged(clean);
    _maybeStartDirectMedia();
  }

  void _onSniffRaw(String raw) {
    if (_disposed) return;
    final data = _decodeMap(raw);
    if (data == null) return;
    if (!_acceptGeneration(_nullableInt(data['gen'] ?? data['generation']))) {
      return;
    }
    final type = _str(data['t']);
    if (type == 'early') {
      final originHost = Uri.tryParse(_str(data['origin']))?.host ?? '';
      logD(
        'Sniff',
        'early document-start script ran '
            'origin=${originHost.isEmpty ? "?" : originHost} '
            'top=${_bool(data['top']) ? 1 : 0}',
      );
      return;
    }
    if (type == 'pagehide') {
      pageHide();
      return;
    }
    if (type == 'request') {
      _handleRequest(data, raw);
      return;
    }
    if (store.acceptRaw(raw)) handlers.onChanged?.call();
    _maybeStartDirectMedia();
  }

  void _handleRequest(Map<String, dynamic> data, String raw) {
    _logRequestRecord(data);
    final parsed = _parseRequest(data);
    if (parsed == null) {
      if (store.acceptRaw(raw)) handlers.onChanged?.call();
      return;
    }
    _arbiter.observeRequest(parsed.meta);
    _seenRequestSeqs.add(parsed.meta.requestSeq);
    _rememberDirectRequest(parsed);
    if (store.acceptRaw(raw)) handlers.onChanged?.call();
    _maybeStartDirectMedia();
  }

  /// 嗅探请求记录诊断：只记录媒体清单（m3u8/mpd）和带自定义鉴权头的请求，
  /// 按“from/kind/host/frame/headers 指纹”去重，每页最多 80 条。
  /// 不写头值；用 [describeSniffRequestForLog] 输出 host、frame、headers 指纹。
  void _logRequestRecord(Map<String, dynamic> data) {
    final requestUrl = _str(data['requestUrl']);
    final effectiveUrl = _str(data['effectiveUrl']);
    final url = effectiveUrl.isNotEmpty ? effectiveUrl : requestUrl;
    if (url.isEmpty) return;
    final headers =
        SniffStore.readHeaders(data['headers']) ?? const <String, String>{};
    final line = describeSniffRequestForLog(
      requestUrl: requestUrl,
      effectiveUrl: effectiveUrl,
      headers: headers,
      from: _str(data['from']),
      pageUrl: _str(data['page']),
      frameOrigin: _str(data['origin']),
      top: _bool(data['top']),
      early: _bool(data['early']),
      contentType: _str(data['contentType']),
      manifest: _bool(data['manifest']),
      manifestKind: _str(data['manifestKind']),
      crossOriginRedirect: _bool(data['crossOriginRedirect']),
    );
    final hasCustomHeader = headers.keys.any((name) {
      final lower = name.toLowerCase();
      return lower.startsWith('x-') || lower == 'authorization';
    });
    if (!line.contains('kind=playlist') && !hasCustomHeader) return;
    if (_sniffReqLogSeen.contains(line)) return;
    if (_sniffReqLogSeen.length >= 80) {
      if (!_sniffReqLogCapped) {
        _sniffReqLogCapped = true;
        logD('Sniff', 'req log cap reached（后续同类请求记录省略）');
      }
      return;
    }
    _sniffReqLogSeen.add(line);
    logD('Sniff', 'req $line');
  }

  void _onPlayerRaw(String raw) {
    if (_disposed) return;
    final data = _decodeMap(raw);
    if (data == null) return;
    final type = _str(data['t']);
    if (type.isNotEmpty && type != 'candidate') {
      handlers.onPlayerMessage?.call(raw);
      return;
    }
    if (!_acceptGeneration(_nullableInt(data['gen'] ?? data['generation']))) {
      return;
    }
    final candidate = _candidateFromMap(data);
    if (candidate == null) return;
    _observeInlineRequest(data);
    if (store.acceptRaw(raw)) handlers.onChanged?.call();
    if (_bool(data['takeover'])) _arbiter.observeCandidate(candidate);
    _maybeStartDirectMedia();
  }

  /// 点击通道：门控消息进仲裁器，媒体命中进状态机与仲裁器，出口类消息仍交宿主。
  void _onClickRaw(String raw) {
    if (_disposed) return;
    final data = _decodeMap(raw);
    final event = ClickSniffEvent.parse(raw);
    if (event == null) return;
    if (!_acceptGeneration(event.generation)) return;

    switch (event.type) {
      case ClickEventType.down:
        _rememberSessionTarget(event);
        if (event.sessionId > 0) {
          _pointerOrigins[event.sessionId] = _PointerOrigin(
            event.x ?? 0,
            event.y ?? 0,
          );
        }
        _arbiter.pointerDown(
          TakeoverPointerDown(
            sessionId: event.sessionId,
            x: event.x ?? 0,
            y: event.y ?? 0,
            pageUrl: event.page,
            title: event.title,
            generation: event.generation,
          ),
        );
        return;
      case ClickEventType.up:
        _handlePointerUp(event);
        return;
      case ClickEventType.confirm:
        _rememberSessionTarget(event);
        final origin = _pointerOrigins.remove(event.sessionId);
        _arbiter.trustedClick(
          TakeoverClick(
            sessionId: event.sessionId,
            x: origin?.x ?? event.x ?? 0,
            y: origin?.y ?? event.y ?? 0,
            pageUrl: event.page,
            title: event.title,
            generation: event.generation,
          ),
        );
        _noteConfirmed(event.sessionId);
        _acceptClickHint(raw, event);
        return;
      case ClickEventType.cancel:
        _pointerOrigins.remove(event.sessionId);
        _targetWireBySession.remove(event.sessionId);
        final active = _arbiter.activeSession;
        if (active != null && active.sessionId == event.sessionId) {
          _arbiter.cancelPending(reason: event.reason);
        } else {
          _arbiter.pointerCancel(
            event.sessionId,
            generation: event.generation,
          );
        }
        return;
      case ClickEventType.nav:
        if (event.kind == 'pop') {
          spaPop();
          noteSpaUrlChanged(event.url);
        } else if (event.kind == 'push' || event.kind == 'replace') {
          noteSpaUrlChanged(event.url);
        }
        return;
      case ClickEventType.pagehide:
        pageHide();
        return;
      case ClickEventType.blank:
        handlers.onBlank?.call(event.url);
        return;
      case ClickEventType.attach:
        handlers.onAttach?.call(event.url, event.title);
        return;
      case ClickEventType.longpress:
        // 解析放在纯 Dart 的 long_press.dart：脏消息在这里就被丢掉，
        // 不会进嗅探状态机（也就不会污染“本页资源”或弹出空菜单）
        final press = parseLongPress(raw);
        if (press != null) handlers.onLongPress?.call(press);
        return;
      case ClickEventType.hit:
        _handleHit(raw, data, event);
        return;
      case ClickEventType.click:
      case ClickEventType.overlay:
      case ClickEventType.mse:
      case ClickEventType.shield:
      case ClickEventType.iframe:
        _acceptClickHint(raw, event);
        return;
    }
  }

  void _handlePointerUp(ClickSniffEvent event) {
    final origin = _pointerOrigins.remove(event.sessionId);
    final accepted = event.accepted && event.distance <= 12.0001;
    if (!accepted) {
      _targetWireBySession.remove(event.sessionId);
      _arbiter.pointerCancel(event.sessionId, generation: event.generation);
      return;
    }
    _arbiter.pointerUp(
      TakeoverPointerUp(
        sessionId: event.sessionId,
        x: origin?.x ?? event.x ?? 0,
        y: origin?.y ?? event.y ?? 0,
        generation: event.generation,
      ),
    );
    _noteConfirmed(event.sessionId);
  }

  void _handleHit(
    String raw,
    Map<String, dynamic>? data,
    ClickSniffEvent event,
  ) {
    if (data != null) _observeInlineRequest(data);
    store.acceptClick(raw);
    handlers.onChanged?.call();

    final evidence = event.evidence;
    final activePlayback = event.activePlayback ||
        evidence == 'video-start' ||
        evidence == 'video-play';
    final playbackEvidence =
        event.playbackEvidence || activePlayback || evidence == 'dom';
    final sid = event.sessionId > 0 ? event.sessionId : null;
    final formatHint = event.formatHint ??
        (event.kind == 'progressive' ? MediaFormatHint.progressive : null);
    final target = _resolveTargetKey(sid, event.targetKeyRaw);
    _arbiter.observeCandidate(
      TakeoverCandidate(
        url: event.url,
        sessionId: sid,
        requestSeq: event.requestId,
        formatHint: formatHint,
        visible: event.visible,
        activePlayback: activePlayback,
        playbackEvidence: playbackEvidence,
        newPlayer: event.newPlayer,
        overlay: event.isOverlay,
        overlayScore: event.overlayScore,
        isSegment: event.kind == 'segment' || _isSegmentPath(event.url),
        targetKey: target,
        title: event.title,
        from: event.from,
        quality: event.quality,
        generation: event.generation,
      ),
    );
  }

  void _acceptClickHint(String raw, ClickSniffEvent event) {
    final accepted = store.acceptClick(raw);
    if (accepted == null) return;
    handlers.onClickEvent?.call(accepted);
    if (accepted.type == ClickEventType.iframe) handlers.onChanged?.call();
  }

  TakeoverCandidate? _candidateFromMap(Map<String, dynamic> data) {
    final url = _str(data['effectiveUrl']).isNotEmpty
        ? _str(data['effectiveUrl'])
        : _str(data['url']);
    if (!_isHttpUrl(url)) return null;

    final sidValue = _nullableInt(data['id'] ?? data['sessionId']);
    final sid = sidValue != null && sidValue > 0 ? sidValue : null;
    final evidence = _str(data['evidence']);
    var hint = MediaFormatHint.fromWire(
      data['formatHint'] ?? data['format'],
    );
    if (hint == null && (_nullableInt(data['isHls']) ?? 0) != 0) {
      hint = MediaFormatHint.hls;
    }
    if (hint == null && _str(data['kind']) == 'progressive') {
      hint = MediaFormatHint.progressive;
    }
    final activePlayback = _bool(data['activePlayback']) ||
        evidence == 'video-start' ||
        evidence == 'video-play';
    final playbackEvidence =
        _bool(data['playbackEvidence']) || activePlayback || evidence == 'dom';
    final score = _nullableInt(data['score'] ?? data['overlayScore']) ?? 0;
    final overlay =
        _bool(data['overlay']) || score >= kTakeoverOverlayThreshold;
    final target = _resolveTargetKey(
      sid,
      _wireString(data['targetKey'] ?? data['target'] ?? ''),
    );
    final generation = _nullableInt(data['gen'] ?? data['generation']);
    return TakeoverCandidate(
      url: url,
      sessionId: sid,
      requestSeq: _nullableInt(data['requestId'] ?? data['rid']),
      formatHint: hint,
      visible: data['visible'] is bool ? data['visible'] as bool : true,
      activePlayback: activePlayback,
      playbackEvidence: playbackEvidence,
      newPlayer: _bool(data['newPlayer']),
      overlay: overlay,
      overlayScore: score.clamp(0, 100),
      isSegment: _str(data['kind']) == 'segment' || _isSegmentPath(url),
      targetKey: target,
      title: _str(data['title']),
      from: _str(data['from']),
      quality: _nullableInt(data['quality']) ?? 0,
      generation: generation,
    );
  }

  void _observeInlineRequest(Map<String, dynamic> data) {
    final parsed = _parseRequest(data);
    if (parsed == null) return;
    if (_seenRequestSeqs.contains(parsed.meta.requestSeq)) return;
    _seenRequestSeqs.add(parsed.meta.requestSeq);
    _arbiter.observeRequest(parsed.meta);
    _rememberDirectRequest(parsed);
  }

  _ParsedRequest? _parseRequest(Map<String, dynamic> data) {
    final seq = _nullableInt(data['requestId'] ?? data['rid']);
    if (seq == null || seq < 0) return null;
    final requestUrl = _str(data['requestUrl']).isNotEmpty
        ? _str(data['requestUrl'])
        : _str(data['url']);
    if (!_isHttpUrl(requestUrl)) return null;
    final effectiveUrl = _str(data['effectiveUrl']).isNotEmpty
        ? _str(data['effectiveUrl'])
        : requestUrl;
    final contentType = _str(data['contentType']);
    final manifest = _manifestEvidence(
      data['manifest'],
      _str(data['manifestKind']),
      contentType,
      effectiveUrl,
    );
    final meta = TakeoverRequestMeta(
      requestSeq: seq,
      requestUrl: requestUrl,
      effectiveUrl: effectiveUrl,
      headerOrigin: _str(data['headerOrigin']),
      headers:
          SniffStore.readHeaders(data['headers']) ?? const <String, String>{},
      contentType: contentType,
      manifest: manifest,
      crossOriginRedirect: _bool(data['crossOriginRedirect']),
      generation: _nullableInt(data['gen'] ?? data['generation']),
    );
    final status = _nullableInt(data['status']) ?? 0;
    final hint = _formatHintForMeta(meta, effectiveUrl);
    return _ParsedRequest(
      meta: meta,
      title: _str(data['title']),
      formatHint: hint,
      status: status,
    );
  }

  static MediaFormatHint? _formatHintForMeta(
    TakeoverRequestMeta meta,
    String url,
  ) {
    final contentType = _mimeBase(meta.contentType);
    if (meta.manifest.isHls || contentType.contains('mpegurl')) {
      return MediaFormatHint.hls;
    }
    if (contentType.contains('dash') || contentType.contains('mpd')) {
      return MediaFormatHint.dash;
    }
    final byUrl = MediaFormatHint.inferFromUrl(url);
    if (byUrl != null) return byUrl;
    if (contentType.startsWith('video/') || contentType.startsWith('audio/')) {
      return MediaFormatHint.progressive;
    }
    return null;
  }

  static ManifestEvidence _manifestEvidence(
    Object? flagged,
    String kind,
    String contentType,
    String url,
  ) {
    final parsed = ManifestEvidence.fromWire(kind);
    if (kind.trim().isNotEmpty) return parsed;
    if (flagged != true) return ManifestEvidence.none;
    final base = _mimeBase(contentType);
    final path = Uri.tryParse(url)?.path.toLowerCase() ?? '';
    if (base.contains('dash') ||
        base.contains('mpd') ||
        path.endsWith('.mpd')) {
      return ManifestEvidence.none;
    }
    return ManifestEvidence.media;
  }

  void _rememberDirectRequest(_ParsedRequest parsed) {
    final status = parsed.status;
    if (status != 0 && (status < 200 || status >= 400)) return;
    final hint = parsed.formatHint;
    if (hint == null || hint == MediaFormatHint.unknown) return;
    final info = _DirectRequestInfo(
      meta: parsed.meta,
      title: parsed.title,
      formatHint: hint,
    );
    for (final url in <String>[
      parsed.meta.requestUrl,
      parsed.meta.effectiveUrl,
    ]) {
      final key = _urlKey(url);
      if (key.isEmpty) continue;
      _directRequests[key] = info;
      _directRequestOrder.remove(key);
      _directRequestOrder.add(key);
    }
    while (_directRequestOrder.length > 64) {
      final old = _directRequestOrder.removeAt(0);
      _directRequests.remove(old);
    }
  }

  void _maybeStartDirectMedia() {
    if (_disposed || !_pageReady) return;
    final pageUrl = _currentPageUrl;
    if (!_isHttpUrl(pageUrl) || _isSegmentPath(pageUrl)) return;
    final info = _directRequests[_urlKey(pageUrl)];
    final targetUrl = info?.meta.effectiveUrl ?? pageUrl;
    if (!_isHttpUrl(targetUrl)) return;
    final hint = info?.formatHint ?? MediaFormatHint.inferFromUrl(targetUrl);
    if (hint == null || hint == MediaFormatHint.unknown) return;
    final started = _arbiter.startDirectMedia(
      url: targetUrl,
      title: _pageTitle.isNotEmpty ? _pageTitle : (info?.title ?? ''),
      formatHint: hint,
      requestSeq: info?.meta.requestSeq,
    );
    if (started) {
      _confirmedSession = _arbiter.activeSession;
      _confirmedAt = _takeoverClock.elapsed;
      _decisionAt = null;
      _pauseDoneAt = null;
    }
  }

  void _noteConfirmed(int sessionId) {
    final active = _arbiter.activeSession;
    if (active == null || active.sessionId != sessionId) return;
    if (_confirmedSession == active) return;
    _confirmedSession = active;
    _confirmedAt = _takeoverClock.elapsed;
    _decisionAt = null;
    _pauseDoneAt = null;
  }

  void _rememberSessionTarget(ClickSniffEvent event) {
    final sid = event.sessionId;
    final wire = event.targetKeyRaw.trim();
    if (sid <= 0 || wire.isEmpty) return;
    if (!_targetWireBySession.containsKey(sid) &&
        _targetWireBySession.length >= 128) {
      _targetWireBySession.remove(_targetWireBySession.keys.first);
    }
    _targetWireBySession[sid] = wire;
    _targetHandle(wire);
  }

  int? _resolveTargetKey(int? sessionId, String wire) {
    final clean = wire.trim();
    if (clean.isEmpty) return null;
    if (sessionId != null && sessionId > 0) {
      _targetWireBySession[sessionId] = clean;
    }
    return _targetHandle(clean);
  }

  int _targetHandle(String raw) {
    final existing = _targetHandleByWire[raw];
    if (existing != null) return existing;
    if (_targetHandleByWire.length >= 512) {
      final oldest = _targetHandleByWire.keys.first;
      final oldHandle = _targetHandleByWire.remove(oldest);
      if (oldHandle != null) _targetWireByHandle.remove(oldHandle);
    }
    final handle = _nextTargetKeyHandle++;
    _targetHandleByWire[raw] = handle;
    _targetWireByHandle[handle] = raw;
    return handle;
  }

  String _targetWireFor(int? handle, int sessionId) {
    if (handle != null) {
      final raw = _targetWireByHandle[handle];
      if (raw != null && raw.isNotEmpty) return raw;
    }
    if (sessionId > 0) return _targetWireBySession[sessionId] ?? '';
    return '';
  }

  void _handleEffect(TakeoverEffect effect) {
    switch (effect) {
      case StopSoundEffect():
        _decisionAt = _takeoverClock.elapsed;
        final target = _targetWireFor(
          effect.command.targetKey,
          effect.command.session.sessionId,
        );
        unawaited(_runStopSound(effect, target));
      case OpenPlayerEffect():
        handlers.onOpenPlayer?.call(effect);
      case ManualFloatEffect():
        handlers.onManualFloat?.call(effect);
      case UnresolvedTakeoverEffect():
        handlers.onUnresolvedTakeover?.call(effect);
    }
  }

  Future<void> _runStopSound(
    StopSoundEffect effect,
    String targetKey,
  ) async {
    var success = false;
    try {
      final result = await controller.runJavaScriptReturningResult(
        takeoverPauseInvokeJs(targetKey),
      );
      success = _stopSoundSucceeded(result);
    } catch (_) {
      success = false;
    }
    if (_disposed) return;
    completeStopSound(effect.token, success: success);
  }

  static bool _stopSoundSucceeded(Object? raw) {
    Object? current = raw;
    for (var depth = 0; depth < 5; depth++) {
      if (current is bool) return current;
      if (current is Map) {
        final ok = current['ok'];
        if (ok is bool) return ok;
        if (ok is num) return ok != 0;
        if (ok is String) return ok.toLowerCase() == 'true';
        return false;
      }
      if (current is String) {
        final text = current.trim();
        if (text.isEmpty) return false;
        try {
          current = jsonDecode(text);
        } catch (_) {
          return false;
        }
        continue;
      }
      return false;
    }
    return false;
  }

  /// 注入嗅探 / 播放守卫 / 浮标脚本；点击捕获只在开关打开时注入。
  Future<void> inject({
    required bool clickCapture,
    bool longPress = true,
  }) async {
    if (_disposed) return;
    if (_arbiter.clickCapture != clickCapture) {
      _arbiter.setClickCapture(clickCapture);
    }
    // 三支脚本都在闭包里缓存 window.__ssGen；重载后必须使用新的页面代次。
    final generation = pageGeneration;
    final script = <String>[
      'window.__ssGen = $generation;',
      // 同源 iframe 扇出需要一份可 eval 的源码；主框架的嗅探脚本自己会把它
      // 复制给可访问的子框架，子框架里的 page 才是该帧真实的 location.href。
      'window.__ssSniffSource = ${jsonEncode(kSniffJs)};',
      kSniffJs,
      kPlayerProbeJs,
      kVideoFloatJs,
      // 0.8.7：下拉刷新（幂等注入，重复加载只补一次扫描）
      kPullRefreshJs,
      if (clickCapture) kClickSniffJs,
      // 0.7.10：设置里关掉“长按菜单”时**不注入**，长按回到原生行为
      if (longPress) kLongPressJs,
    ].map((s) => 'try{\n$s\n}catch(e){}\n').join();
    try {
      await controller.runJavaScript(script);
    } catch (_) {
      // 页面还没就绪或已经被卸载：下一次 onPageFinished 会再注入一次
    }
  }

  /// 单跑某支脚本（手动嗅探、清遮挡层、回扫等）。
  Future<void> run(String js) async {
    if (_disposed) return;
    try {
      await controller.runJavaScript(js);
    } catch (_) {}
  }

  /// 窗口关闭 / 页面销毁：取消全部计时器、映射与状态，不再产出效果。
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _relay.dispose();
    _arbiter.dispose();
    _pageReady = false;
    _pointerOrigins.clear();
    _confirmedSession = null;
    _confirmedAt = null;
    _decisionAt = null;
    _pauseDoneAt = null;
    _targetHandleByWire.clear();
    _targetWireByHandle.clear();
    _targetWireBySession.clear();
    _directRequests.clear();
    _directRequestOrder.clear();
    _seenRequestSeqs.clear();
    _sniffReqLogSeen.clear();
    _sniffReqLogCapped = false;
    store.resetPage();
  }

  /// `gen == 0` 来自文档开始就注入的早期嗅探脚本：那时 Dart 还没写页面代次，
  /// 但脚本在真正发消息时用 currentGen() 现读，主 frame 通常已是当前代次；
  /// 跨域 iframe / 极早期请求可能仍是 0，按当前页收下（旧文档有代次，不会混入）。
  bool _acceptGeneration(int? generation) =>
      generation == null || generation == 0 || generation == pageGeneration;
}

/// 宿主侧要接住的消息与仲裁结果。
class SessionHandlers {
  const SessionHandlers({
    this.onChanged,
    this.onPlayerMessage,
    this.onFloatMessage,
    this.onClickEvent,
    this.onBlank,
    this.onAttach,
    this.onLongPress,
    this.onPullRefresh,
    this.onOpenPlayer,
    this.onManualFloat,
    this.onUnresolvedTakeover,
  });

  /// 嗅探列表变了（新增 / 清空）。主界面靠它触发 `notifyListeners`。
  final VoidCallback? onChanged;

  /// 旧式或非候选的 `PlayerChannel` 原始消息；新候选不从这里直开。
  final void Function(String raw)? onPlayerMessage;

  /// `FloatChannel`：网页 `<video>` 长按浮标。
  final void Function(String raw)? onFloatMessage;

  /// 媒体类提示事件（overlay / mse / shield / iframe / confirm / click）；
  /// `hit` 只进嗅探列表与仲裁器，由效果回调决定是否打开。
  final void Function(ClickSniffEvent event)? onClickEvent;

  /// `target=_blank` / `window.open`：去开新窗口。
  final void Function(String url)? onBlank;

  /// 附件直链：去下载。
  final void Function(String url, String title)? onAttach;

  /// 长按链接 / 图片（0.7.10）：去弹菜单。
  final void Function(LongPressEvent event)? onLongPress;

  /// `PullChannel`：页面顶部下拉松手，要求刷新（0.8.7）。
  final VoidCallback? onPullRefresh;

  /// 仲裁落定并停声成功：宿主按决策打开内置播放器。
  final void Function(OpenPlayerEffect effect)? onOpenPlayer;

  /// 自动接管关闭时，浮层命中留给宿主的手动入口。
  final void Function(ManualFloatEffect effect)? onManualFloat;

  /// 无强候选或同级歧义：宿主保留列表并提示一次。
  final void Function(UnresolvedTakeoverEffect effect)? onUnresolvedTakeover;
}

class _PointerOrigin {
  const _PointerOrigin(this.x, this.y);

  final double x;
  final double y;
}

class _DirectRequestInfo {
  const _DirectRequestInfo({
    required this.meta,
    required this.title,
    required this.formatHint,
  });

  final TakeoverRequestMeta meta;
  final String title;
  final MediaFormatHint formatHint;
}

class _ParsedRequest {
  const _ParsedRequest({
    required this.meta,
    required this.title,
    required this.formatHint,
    required this.status,
  });

  final TakeoverRequestMeta meta;
  final String title;
  final MediaFormatHint? formatHint;
  final int status;
}

Map<String, dynamic>? _decodeMap(String raw) {
  try {
    final decoded = jsonDecode(raw);
    if (decoded is! Map) return null;
    return Map<String, dynamic>.from(decoded);
  } catch (_) {
    return null;
  }
}

String _str(Object? value) => value is String ? value.trim() : '';

String _wireString(Object? value) {
  if (value is String) return value.trim();
  if (value is num) return value.toString();
  return '';
}

int? _nullableInt(Object? value) {
  if (value is int) return value;
  if (value is num) return value.round();
  if (value is String) return int.tryParse(value.trim());
  return null;
}

bool _bool(Object? value) => value is bool ? value : false;

bool _isHttpUrl(String raw) {
  final uri = Uri.tryParse(raw.trim());
  if (uri == null || uri.host.isEmpty) return false;
  final scheme = uri.scheme.toLowerCase();
  return scheme == 'http' || scheme == 'https';
}

bool _isSegmentPath(String raw) {
  final uri = Uri.tryParse(raw.trim());
  if (uri == null) return false;
  final path = uri.path.toLowerCase();
  return path.endsWith('.ts') || path.endsWith('.m4s');
}

String _mimeBase(String raw) {
  final semi = raw.indexOf(';');
  return (semi < 0 ? raw : raw.substring(0, semi)).trim().toLowerCase();
}

String _urlKey(String raw) {
  final uri = Uri.tryParse(raw.trim());
  if (uri == null || uri.host.isEmpty) return '';
  final clean = uri.removeFragment().normalizePath();
  final scheme = clean.scheme.toLowerCase();
  final port = clean.hasPort ? ':${clean.port}' : '';
  final path = clean.path.isEmpty ? '/' : clean.path;
  final query = clean.hasQuery ? '?${clean.query}' : '';
  return '$scheme://${clean.host.toLowerCase()}$port$path$query';
}
