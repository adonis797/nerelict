import 'media_format_hint.dart';

/// 播放器三态，共用同一个播放内核与同一个浮层实例。
enum PlayerMode {
  /// 可拖动的浮层（默认，保持原有布局）
  panel,

  /// 全屏，横屏显示
  fullscreen,

  /// 迷你小窗，仅显示画面与展开/关闭
  mini,
}

/// Nerelict 的一次播放请求。
///
/// 播放器以浮层形式挂在当前页面之上，不再通过路由跳转，
/// 因此任何页面（浏览器 / 下载）都可以提交同一个请求。
class PlayerRequest {
  const PlayerRequest({
    required this.url,
    this.title = '',
    this.referer,
    this.local = false,
    this.headers = const <String, String>{},
    this.formatHint,
    this.ephemeralHeaders = false,
  });

  final String url;
  final String title;
  final String? referer;

  /// 页面发起该请求时带的鉴权头（Authorization / X-*）。
  /// 由嗅探链路传入，播放代理与直连都会回放；为空表示匿名可访问。
  final Map<String, String> headers;

  /// true 表示播放设备上的本地文件（已下载 / 已转换的内容）
  final bool local;

  /// 显式媒体格式提示；旧入口 / 续播记录没有时由 URL 后缀兼容推断。
  final MediaFormatHint? formatHint;

  /// 页面自动采集的鉴权头只属于本次内存请求，保存进度时不得落盘。
  final bool ephemeralHeaders;
}
