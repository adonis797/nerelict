/// 长按网页对象的消息解析（0.7.10，纯 Dart）。
///
/// 只做「脏消息清洗 + 规则判定」，不碰 Widget：
/// 菜单的展开留在 UI 层，分开才测得了（`tool/verify_long_press.dart`）。
///
/// 解析刻意宽松，与 `ClickSniffEvent.parse` 同一套策略——页面里任何脚本都能往
/// 通道里塞消息，字段缺失或类型不对时一律返回 null，绝不让一条脏消息
/// 打断嗅探链路或弹出一个空菜单。
library;

import 'dart:convert';

/// 长按命中的对象种类。
enum LongPressKind {
  /// `a[href]`：菜单给「新标签打开 / 复制链接 / 下载」。
  link,

  /// `img`：菜单给「新标签打开图片 / 复制图片地址 / 下载」。
  image,
}

/// 一条长按事件。
class LongPressEvent {
  const LongPressEvent({
    required this.kind,
    required this.url,
    required this.pageUrl,
    this.text = '',
  });

  final LongPressKind kind;

  /// 被长按对象的地址（链接的 `href`、图片的 `src`），已解析成绝对地址。
  final String url;

  /// 发生长按的页面地址，用于下载时带 Referer。
  final String pageUrl;

  /// 链接文字或图片 `alt`，只用于菜单标题里的展示。
  final String text;

  /// 菜单标题里显示的对象描述。
  String get displayLabel {
    final t = text.trim();
    if (t.isNotEmpty) return t;
    return Uri.tryParse(url)?.host ?? url;
  }

  bool get isLink => kind == LongPressKind.link;
  bool get isImage => kind == LongPressKind.image;

  @override
  String toString() => 'LongPressEvent(${kind.name}, $url)';
}

/// 链接文字 / 图片 `alt` 的截断上限：菜单标题一行放不下再长。
const int kLongPressTextMax = 80;

/// 解析一条 `ClickChannel` 上报的 `t: 'longpress'` 消息。
///
/// 丢弃条件（任何一条不满足都返回 null）：
/// - 不是 JSON 对象；
/// - `kind` 不是 `link` / `image`；
/// - `url` 缺失或不是 http(s)。
///
/// 非 http(s)（`javascript:`、`mailto:`、`data:` 等）一律丢弃：
/// 「新标签打开」对它们没有意义，「下载」更是无从谈起。
LongPressEvent? parseLongPress(String raw) {
  Object? decoded;
  try {
    decoded = jsonDecode(raw);
  } catch (_) {
    return null;
  }
  if (decoded is! Map) return null;

  final kind = switch (_str(decoded['kind'])) {
    'link' => LongPressKind.link,
    'image' => LongPressKind.image,
    _ => null,
  };
  if (kind == null) return null;

  final url = _str(decoded['url']);
  if (!url.startsWith('http://') && !url.startsWith('https://')) return null;

  var text = _str(decoded['text']);
  if (text.length > kLongPressTextMax) {
    text = '${text.substring(0, kLongPressTextMax)}…';
  }

  return LongPressEvent(
    kind: kind,
    url: url,
    pageUrl: _str(decoded['page']),
    text: text,
  );
}

/// JS 侧该不该对某个标签名接管 `contextmenu`。
///
/// 第 0 步探针的结论：长按**文字**时系统菜单（复制 / 全选 / 网页搜索）与选择手柄
/// 都依赖 `contextmenu` 的默认行为——一刀切地 `preventDefault` 会把「长按选中文字」
/// 这个 WebView 自带能力弄坏。所以这里只认 `a` 与 `img`，其余一律放行。
bool shouldHandleLongPress(String tagName) {
  final t = tagName.trim().toLowerCase();
  return t == 'a' || t == 'img';
}

String _str(Object? v) => v is String ? v : '';
