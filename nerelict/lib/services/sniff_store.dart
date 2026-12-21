import 'dart:convert';

import '../models/media_format_hint.dart';
import '../models/sniffed_media.dart';
import 'click_sniff.dart';
import 'resource_aggregator.dart';

/// 一个浏览器窗口的嗅探状态。
///
/// 0.5.3 之前这些数据挂在 `AppState` 上——全局只有一份，多窗口里任一窗口换页
/// 就会把别人的列表一起清掉。现在每个窗口一份 `SniffStore`（`BrowserSession` 持有），
/// 主界面也用它，语义从“当前页面”变成“这个窗口的当前页面”。
///
/// 纯 Dart：不 import Flutter，`tool/verify_browser_session.dart` 可以直接跑。
/// 增删 / 去重 / 广告判定 / 阈值归因仍走 [ResourceAggregator] 与 [ClickSniffEvent] 的
/// 纯函数，这里只做“这份状态属于谁”的收纳。
class SniffStore {
  SniffStore({this.label = ''});

  /// 归属标记，只用于日志与断言（`main` / `w1` …）。
  final String label;

  final ResourceAggregator _aggregator = ResourceAggregator();
  final List<SniffedMedia> _items = <SniffedMedia>[];
  final List<ClickSniffEvent> _hints = <ClickSniffEvent>[];
  ClickSniffEvent? _lastClick;
  SniffedMedia? _latest;
  String? _selectedUrl;

  /// 每次内容变化自增，UI 侧用它判断要不要重建（比列表引用比对便宜）。
  int _revision = 0;

  List<SniffedMedia> get items => List.unmodifiable(_items);
  int get count => _items.length;
  bool get isEmpty => _items.isEmpty;
  SniffedMedia? get latest => _latest;
  List<ClickSniffEvent> get hints => List.unmodifiable(_hints);
  ClickSniffEvent? get lastClick => _lastClick;
  int get clickSession => _lastClick?.sessionId ?? 0;
  String? get selectedUrl => _selectedUrl;
  int get revision => _revision;

  /// 处理一条 `SniffChannel` 消息；返回是否真的改变了内容。
  bool acceptRaw(String raw) {
    try {
      final Map<String, dynamic> data = jsonDecode(raw) as Map<String, dynamic>;
      final type = data['t'];
      if (type == 'pagehide') return false;
      if (type == 'request') return _acceptRequest(data);
      final url = _str(data['url']).isNotEmpty
          ? _str(data['url'])
          : _str(data['effectiveUrl']);
      if (url.isEmpty) return false;
      final declaredHint =
          MediaFormatHint.fromWire(data['formatHint'] ?? data['format']);
      final inferredHint = MediaFormatHint.inferFromUrl(url);
      final formatHint = declaredHint ?? inferredHint;
      final rawKind = _str(data['kind']);
      final kind = rawKind.isNotEmpty
          ? rawKind
          : switch (formatHint) {
              MediaFormatHint.progressive => 'progressive',
              MediaFormatHint.hls || MediaFormatHint.dash => 'playlist',
              _ => 'playlist',
            };
      if (type == 'candidate' && formatHint == null) return false;
      final requestId = _int(data['requestId'] ?? data['rid']);
      final headers = _headersFor(data, url);
      final result = _aggregator.accept(
        url: url,
        kind: kind,
        page: _str(data['page']),
        source: _str(data['from']).isEmpty ? 'unknown' : _str(data['from']),
        title: _str(data['title']),
        parent: data['parent'] as String?,
        headers: headers,
        headerUrl: url,
        requestId: requestId,
        formatHint: formatHint,
      );
      if (!result.changed) return false;
      _sync();
      return true;
    } catch (_) {
      // 忽略非法消息：页面里任何脚本都能往通道里塞东西
      return false;
    }
  }

  bool _acceptRequest(Map<String, dynamic> data) {
    final declared =
        MediaFormatHint.fromWire(data['formatHint'] ?? data['format']);
    final requestUrl = _str(data['requestUrl']);
    final effectiveUrl = _str(data['effectiveUrl']);
    final url = effectiveUrl.isNotEmpty ? effectiveUrl : requestUrl;
    if (url.isEmpty || !url.startsWith('http')) return false;

    final formatHint = declared ?? _requestFormatHint(data, url);
    final kind = _requestKind(data, url, formatHint);
    if (kind == null) return false;
    final requestId = _int(data['requestId'] ?? data['rid']);
    final headers = _headersFor(data, url);
    final result = _aggregator.accept(
      url: url,
      kind: kind,
      page: _str(data['page']),
      source: _str(data['from']).isEmpty ? 'unknown' : _str(data['from']),
      title: _str(data['title']),
      parent: data['parent'] as String?,
      headers: headers,
      headerUrl: url,
      requestId: requestId,
      formatHint: kind == 'segment' ? null : formatHint,
    );
    if (!result.changed) return false;
    _sync();
    return true;
  }

  static MediaFormatHint? _requestFormatHint(
    Map<String, dynamic> data,
    String url,
  ) {
    final contentType = _str(data['contentType']).toLowerCase();
    final manifest = data['manifest'] is bool && data['manifest'] as bool;
    final manifestKind = _str(data['manifestKind']).toLowerCase();
    final path = Uri.tryParse(url)?.path.toLowerCase() ?? '';
    if (manifest || manifestKind.isNotEmpty) {
      if (contentType.contains('dash') ||
          contentType.contains('mpd') ||
          manifestKind == 'dash' ||
          path.endsWith('.mpd')) {
        return MediaFormatHint.dash;
      }
      if (manifestKind == 'master' ||
          manifestKind == 'media' ||
          manifestKind == 'stream-inf' ||
          manifestKind == 'hls' ||
          contentType.contains('mpegurl') ||
          path.endsWith('.m3u8') ||
          path.endsWith('.m3u') ||
          (manifest && manifestKind.isEmpty)) {
        return MediaFormatHint.hls;
      }
      return MediaFormatHint.unknown;
    }
    final base = contentType.split(';').first.trim();
    if (base.contains('mpegurl')) return MediaFormatHint.hls;
    if (base.contains('dash+xml')) return MediaFormatHint.dash;
    final byUrl = MediaFormatHint.inferFromUrl(url);
    if (byUrl != null) return byUrl;
    if (base.startsWith('video/') || base.startsWith('audio/')) {
      return MediaFormatHint.progressive;
    }
    return null;
  }

  static String? _requestKind(
    Map<String, dynamic> data,
    String url,
    MediaFormatHint? formatHint,
  ) {
    final path = Uri.tryParse(url)?.path.toLowerCase() ?? '';
    if (path.endsWith('.ts') || path.endsWith('.m4s')) return 'segment';
    final declaredKind = _str(data['kind']);
    if (declaredKind == 'segment') return 'segment';
    if (formatHint == null) {
      return null;
    }
    if (declaredKind.isNotEmpty) return declaredKind;
    if (formatHint == MediaFormatHint.unknown) return 'playlist';
    return formatHint == MediaFormatHint.progressive
        ? 'progressive'
        : 'playlist';
  }

  static Map<String, String>? _headersFor(
    Map<String, dynamic> data,
    String effectiveUrl,
  ) {
    final raw = readHeaders(data['headers']);
    if (raw == null || raw.isEmpty) return null;
    if (data['crossOriginRedirect'] == true) return null;
    final headerOrigin = _str(data['headerOrigin']);
    if (headerOrigin.isNotEmpty && !_sameOrigin(effectiveUrl, headerOrigin)) {
      return null;
    }
    return raw;
  }

  /// 处理一条 `ClickChannel` 消息，返回事件本身供 UI 决定要不要提示 / 弹浮标。
  ///
  /// `blank` / `attach` 不属于媒体事件，由调用方在进来之前分走（见
  /// `BrowserSession`），这里只收媒体相关的类型。
  ClickSniffEvent? acceptClick(String raw) {
    final event = ClickSniffEvent.parse(raw);
    if (event == null) return null;
    switch (event.type) {
      case ClickEventType.down:
      case ClickEventType.up:
      case ClickEventType.cancel:
      case ClickEventType.nav:
      case ClickEventType.pagehide:
        return event;
      case ClickEventType.click:
      case ClickEventType.confirm:
        _lastClick = event;
        break;
      case ClickEventType.hit:
        _lastClick = event;
        if (event.kind == 'playlist' ||
            event.kind == 'segment' ||
            event.kind == 'progressive') {
          final kind = event.kind == 'progressive' ||
                  event.formatHint == MediaFormatHint.progressive
              ? 'progressive'
              : event.kind;
          final result = _aggregator.accept(
            url: event.url,
            kind: kind,
            page: event.page,
            source: '点击/${event.from.isEmpty ? 'click' : event.from}',
            title: event.title,
            headerUrl: event.url,
            requestId: event.requestId,
            formatHint: event.formatHint,
            attribution: ClickAttribution(
              sessionId: event.sessionId,
              overlayScore: event.overlayScore,
              label: event.label,
              activePlayback: event.activePlayback ||
                  event.evidence == 'video-start' ||
                  event.evidence == 'video-play',
              playbackEvidence: event.playbackEvidence ||
                  event.activePlayback ||
                  event.evidence == 'video-start' ||
                  event.evidence == 'video-play' ||
                  event.evidence == 'dom',
            ),
          );
          if (result.changed) {
            _sync();
          }
        }
        break;
      case ClickEventType.overlay:
      case ClickEventType.mse:
      case ClickEventType.shield:
        // 广告防护事件只用于提示，不参与资源聚合
        _lastClick = event;
        break;
      case ClickEventType.iframe:
        _lastClick = event;
        if (!_hints.any((h) => h.url == event.url)) {
          _hints.insert(0, event);
          if (_hints.length > 6) _hints.removeLast();
        }
        break;
      case ClickEventType.blank:
      case ClickEventType.attach:
      case ClickEventType.longpress:
        // 这三种由 BrowserSession 直接分走，走到这里说明是调用方漏了
        break;
    }
    _revision++;
    return event;
  }

  void select(String url) {
    if (_selectedUrl == url) return;
    _selectedUrl = url;
    _revision++;
  }

  /// 手动清空列表（不改播放状态）。
  void clear() {
    _aggregator.clear();
    _items.clear();
    _latest = null;
    _selectedUrl = null;
    _revision++;
  }

  /// 换页：资源、点击归因、跨域候选全部作废。
  void resetPage() {
    _aggregator.clear();
    _items.clear();
    _latest = null;
    _selectedUrl = null;
    _lastClick = null;
    _hints.clear();
    _revision++;
  }

  void dismissBanner() {
    if (_latest == null) return;
    _latest = null;
    _revision++;
  }

  void clearHints() {
    if (_hints.isEmpty) return;
    _hints.clear();
    _revision++;
  }

  /// 页面脚本带来的鉴权头：只收字符串键值对。真正的白名单过滤在
  /// `HeaderPolicy.sanitize`（`SniffedMedia.mergeHeaders`）里做。
  static Map<String, String>? readHeaders(Object? raw) {
    if (raw is! Map) return null;
    final out = <String, String>{};
    for (final entry in raw.entries) {
      final name = entry.key;
      final value = entry.value;
      if (name is String && value is String) out[name] = value;
    }
    return out.isEmpty ? null : out;
  }

  static String _str(Object? value) => value is String ? value.trim() : '';

  static int? _int(Object? value) {
    if (value is int) return value;
    if (value is num) return value.toInt();
    if (value is String) return int.tryParse(value);
    return null;
  }

  static bool _sameOrigin(String a, String b) {
    final left = Uri.tryParse(a);
    final right = Uri.tryParse(b);
    if (left == null ||
        right == null ||
        left.host.isEmpty ||
        right.host.isEmpty) {
      return false;
    }
    return left.scheme.toLowerCase() == right.scheme.toLowerCase() &&
        left.host.toLowerCase() == right.host.toLowerCase() &&
        left.port == right.port;
  }

  /// 真实条目在前、疑似广告沉底：站点常把广告排在列表顶部。
  void _sync() {
    _items
      ..clear()
      ..addAll(orderForDisplay(_aggregator.items));
    _latest = _items.isEmpty ? null : _items.first;
    _revision++;
  }
}
