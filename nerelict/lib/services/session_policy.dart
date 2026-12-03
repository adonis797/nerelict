import 'click_sniff.dart';

/// 多窗口与点击通道的纯策略。
///
/// 这些判断要在 `dart run` 下能验（`tool/verify_browser_session.dart`），
/// 所以单独放在这里：不 import Flutter、不认识 `WebViewController`。
/// `BrowserSession` / `BrowserHost` 只是按这里的结论去执行。

/// 一条 `ClickChannel` 消息该往哪走。
enum ClickRoute {
  /// 媒体事件（hit / overlay / mse / shield / iframe / click）：进嗅探状态机
  media,

  /// `target=_blank` / `window.open`：开新窗口
  blank,

  /// 附件直链：进下载任务
  attach,

  /// 缺字段 / 类型不认识：丢掉
  ignore,
}

ClickRoute routeClickMessage(String raw) {
  final event = ClickSniffEvent.parse(raw);
  if (event == null) return ClickRoute.ignore;
  return switch (event.type) {
    ClickEventType.blank => ClickRoute.blank,
    ClickEventType.attach => ClickRoute.attach,
    _ => ClickRoute.media,
  };
}

/// 开新窗口 / 复用已有 / 就在当前窗口打开。
enum WindowOpenAction { openNew, reuseExisting, openInCurrent }

/// 决定 `_blank` 点下去怎么处理。
///
/// - 同一地址已经开着：只切过去，不产生第二个实例（`WindowRegistry` 的约定）；
/// - 窗口已满：在当前窗口打开并提示，**不静默失败**——点链接没反应是最难解释的 bug；
/// - 其余：开新窗口。
WindowOpenAction decideWindowOpen({
  required int windowCount,
  required int maxWindows,
  required bool sameUrlOpen,
}) {
  if (sameUrlOpen) return WindowOpenAction.reuseExisting;
  if (windowCount >= maxWindows) return WindowOpenAction.openInCurrent;
  return WindowOpenAction.openNew;
}

/// 点下去应当交给下载任务、而不是留在 WebView 里渲染的附件扩展名。
///
/// 只覆盖「地址自带扩展名」的直链：`download.php?id=123` 这类动态附件拿不到
/// 后缀，而 `webview_flutter` 不提供 `onDownloadStart`，见规格的「明确不做」。
const Set<String> kAttachmentExtensions = <String>{
  'zip',
  'rar',
  '7z',
  'pdf',
  'apk',
  'doc',
  'docx',
  'xls',
  'xlsx',
  'ppt',
  'pptx',
};

/// 地址是否指向上述附件（按路径最后一段的扩展名判断，忽略大小写与查询串）。
bool isAttachmentUrl(String url) {
  final uri = Uri.tryParse(url);
  if (uri == null || (uri.scheme != 'http' && uri.scheme != 'https')) {
    return false;
  }
  final last = uri.pathSegments.isEmpty ? '' : uri.pathSegments.last;
  final dot = last.lastIndexOf('.');
  if (dot < 0 || dot == last.length - 1) return false;
  return kAttachmentExtensions.contains(last.substring(dot + 1).toLowerCase());
}

/// 附件落盘用的文件名：优先用页面给的链接文字，补回地址里的扩展名。
///
/// 链接文字常常是「点击下载」「附件1」，直接用会得到一堆同名文件，
/// 所以只把它当基名，扩展名仍取地址里的那一段。
String attachmentFileName(String url, {String title = ''}) {
  final uri = Uri.tryParse(url);
  var ext = '';
  if (uri != null && uri.pathSegments.isNotEmpty) {
    final last = uri.pathSegments.last;
    final dot = last.lastIndexOf('.');
    if (dot >= 0 && dot < last.length - 1) ext = last.substring(dot + 1).toLowerCase();
  }
  var base = title.trim();
  // 去掉文件名里非法的字符，避免写盘失败
  base = base.replaceAll(RegExp(r'[\\/:*?"<>|\r\n\t]'), ' ').trim();
  if (base.length > 60) base = base.substring(0, 60).trim();
  if (base.isEmpty) {
    final fromUrl = uri?.pathSegments.isNotEmpty == true ? uri!.pathSegments.last : '';
    base = fromUrl.isEmpty ? 'attachment' : fromUrl;
    if (ext.isNotEmpty && base.toLowerCase().endsWith('.$ext')) base = base.substring(0, base.length - ext.length - 1);
  }
  if (ext.isEmpty) return base;
  return base.toLowerCase().endsWith('.$ext') ? base : '$base.$ext';
}
