import 'dart:convert';

import '../models/sniffed_media.dart';
import 'click_sniff.dart';
import 'resource_aggregator.dart';

/// 一个浏览器窗口的嗅探状态。
///
/// 0.5.3 之前这些数据挂在 `AppState` 上——全局只有一份，多窗口里任一窗口换页
/// 就会把别人的列表一起清掉。现在每个窗口一份 `SniffStore`（`BrowserSession` 持有），
/// 主界面也用它，语义从「当前页面」变成「这个窗口的当前页面」。
///
/// 纯 Dart：不 import Flutter，`tool/verify_browser_session.dart` 可以直接跑。
/// 增删 / 去重 / 广告判定 / 阈值归因仍走 [ResourceAggregator] 与 [ClickSniffEvent] 的
/// 纯函数，这里只做「这份状态属于谁」的收纳。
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
      final url = (data['url'] as String?)?.trim();
      if (url == null || url.isEmpty) return false;
      final result = _aggregator.accept(
        url: url,
        kind: (data['kind'] as String?) ?? 'playlist',
        page: (data['page'] as String?) ?? '',
        source: (data['from'] as String?) ?? 'unknown',
        title: (data['title'] as String?) ?? '',
        parent: data['parent'] as String?,
        headers: readHeaders(data['headers']),
      );
      if (!result.changed) return false;
      _sync();
      return true;
    } catch (_) {
      // 忽略非法消息：页面里任何脚本都能往通道里塞东西
      return false;
    }
  }

  /// 处理一条 `ClickChannel` 消息，返回事件本身供 UI 决定要不要提示 / 弹浮标。
  ///
  /// `blank` / `attach` 不属于媒体事件，由调用方在进来之前分走（见
  /// `BrowserSession`），这里只收媒体相关的类型。
  ClickSniffEvent? acceptClick(String raw) {
    final event = ClickSniffEvent.parse(raw);
    if (event == null) return null;
    switch (event.type) {
      case ClickEventType.click:
        _lastClick = event;
        break;
      case ClickEventType.hit:
        _lastClick = event;
        if (event.kind == 'playlist' || event.kind == 'segment') {
          final result = _aggregator.accept(
            url: event.url,
            kind: event.kind,
            page: event.page,
            source: '点击/${event.from.isEmpty ? 'click' : event.from}',
            title: event.title,
            attribution: ClickAttribution(
              sessionId: event.sessionId,
              overlayScore: event.overlayScore,
              label: event.label,
            ),
          );
          if (result.changed) _sync();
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

  /// 真实条目在前、疑似广告沉底：站点常把广告排在列表顶部。
  void _sync() {
    _items
      ..clear()
      ..addAll(orderForDisplay(_aggregator.items));
    _latest = _items.isEmpty ? null : _items.first;
    _revision++;
  }
}
