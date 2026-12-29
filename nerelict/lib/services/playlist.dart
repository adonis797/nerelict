/// 播放列表（0.9.0）。
///
/// 只做一件事：**记住“接下来该放哪一条”**。队列本身不进盘——它是一次会话里的
/// 临时意图（“把这一页搜到的都放一遍”），重启后继续播单集才是合理预期。
/// 纯 Dart，可 `dart run` 测。
library;

/// 队列里的一项。与 `PlayerRequest` 的区别：打开时才转成请求，
/// 队列里只留“重开这一条需要的最小信息”。
import '../models/media_format_hint.dart';

class PlaylistItem {
  const PlaylistItem({
    required this.url,
    this.title = '',
    this.referer,
    this.headers = const <String, String>{},
    this.headersByOrigin = const <String, Map<String, String>>{},
    this.credentialsByOrigin = const <String, String>{},
    this.formatHint,
    this.ephemeralHeaders = false,
    this.relaySessionId,
  });

  final String url;
  final String title;

  /// 来源页地址：播放代理与下载都要它做 Referer。
  final String? referer;
  final Map<String, String> headers;

  /// 页面里观测到的「目标 origin → 请求头」表，跨域 CDN 子请求要用。
  final Map<String, Map<String, String>> headersByOrigin;
  final Map<String, String> credentialsByOrigin;
  final MediaFormatHint? formatHint;
  final bool ephemeralHeaders;
  final String? relaySessionId;

  @override
  String toString() => 'PlaylistItem($url)';
}

/// 有界队列 + 游标。
///
/// 规则（都有测试）：
/// - 按 url 去重，保留**第一次**出现的位置（面板里的顺序就是用户看到的顺序）；
/// - 超过 [maxItems] 直接丢弃尾部，并在 `truncated` 里记一笔，让 UI 能说明白；
/// - 游标不环绕：到最后一条就 `hasNext == false`，不回到第一条（自动连播不该循环）。
class Playlist {
  Playlist();

  /// 上限：50 条足够覆盖“一页几十个资源”的常见场景，也避免一次播放全部时
  /// 把几十个带鉴权的地址长期留在内存里。
  static const int maxItems = 50;

  final List<PlaylistItem> _items = <PlaylistItem>[];
  int _cursor = -1;
  bool _truncated = false;

  List<PlaylistItem> get items => List<PlaylistItem>.unmodifiable(_items);
  int get length => _items.length;
  bool get isEmpty => _items.isEmpty;

  /// 当前游标；空队列或还没开始时是 -1。
  int get index => _cursor;

  /// 建队列时是否有条目被上限截掉（UI 用它提一句，别静默少放）。
  bool get truncated => _truncated;

  PlaylistItem? get current =>
      (_cursor >= 0 && _cursor < _items.length) ? _items[_cursor] : null;

  bool get hasNext => _cursor >= 0 && _cursor + 1 < _items.length;
  bool get hasPrev => _cursor > 0;

  /// 整队替换：用于“播放全部”。重复 url 保留第一次出现的位置。
  ///
  /// [startAt] 是**替换后**的游标（默认 0）。它按过滤后的顺序计算，
  /// 所以调用方要先把自己的条目列表去重规整好，别传一个越界的下标。
  void replaceAll(Iterable<PlaylistItem> items, {int startAt = 0}) {
    _items.clear();
    _truncated = false;
    final seen = <String>{};
    for (final it in items) {
      if (it.url.isEmpty) continue;
      if (!seen.add(it.url)) continue;
      if (_items.length >= maxItems) {
        _truncated = true;
        break;
      }
      _items.add(it);
    }
    if (_items.isEmpty) {
      _cursor = -1;
      return;
    }
    _cursor = startAt.clamp(0, _items.length - 1);
  }

  /// 追加一条（“加入播放列表”）。已存在则不动游标、返回 false。
  bool add(PlaylistItem item) {
    if (item.url.isEmpty) return false;
    if (_items.any((e) => e.url == item.url)) return false;
    if (_items.length >= maxItems) {
      _truncated = true;
      return false;
    }
    _items.add(item);
    if (_cursor < 0) _cursor = 0;
    return true;
  }

  /// 游标直接跳到某一条；越界返回 false，不动游标。
  bool seekTo(int index) {
    if (index < 0 || index >= _items.length) return false;
    _cursor = index;
    return true;
  }

  /// 游标移到下一条并返回它；已在末尾返回 null（不环绕）。
  PlaylistItem? next() {
    if (!hasNext) return null;
    _cursor++;
    return _items[_cursor];
  }

  /// 游标移到上一条并返回它；已在开头返回 null。
  PlaylistItem? prev() {
    if (!hasPrev) return null;
    _cursor--;
    return _items[_cursor];
  }

  void clear() {
    _items.clear();
    _cursor = -1;
    _truncated = false;
  }
}
