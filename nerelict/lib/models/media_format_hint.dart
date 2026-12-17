/// 媒体格式的显式提示。
///
/// 自动嗅探、播放请求、播放队列、收藏与续播共用这一份值：
/// - `null` 表示旧数据没有提示，调用方按 URL 后缀兼容推断；
/// - `unknown` 表示新链路拿到过证据但无法确认，禁止再靠后缀猜测。
enum MediaFormatHint {
  hls,
  dash,
  progressive,
  unknown;

  static const List<String> _progressiveExtensions = <String>[
    '.mp4',
    '.m4v',
    '.mov',
    '.webm',
    '.mkv',
    '.ts',
    '.flv',
    '.avi',
    '.3gp',
    '.3g2',
    '.m2ts',
    '.mts',
    '.m2v',
    '.mpg',
    '.mpeg',
    '.vob',
    '.ogv',
    '.wmv',
    '.asf',
    '.rm',
    '.rmvb',
    '.f4v',
    '.m4a',
    '.mp3',
    '.aac',
    '.flac',
    '.wav',
    '.ogg',
    '.oga',
    '.opus',
    '.amr',
    '.ape',
    '.mka',
    '.wma',
  ];

  /// JSON / JS 通道里使用的稳定拼写。
  String get wireName => name;

  bool get isKnown => this != unknown;

  /// 本地播放代理目前只覆盖 HLS 与渐进式。
  bool get isProxyable => this == hls || this == progressive;

  /// 解析可选字段。
  ///
  /// 字段缺失或为空返回 `null`，旧记录据此回退到后缀；
  /// 存在但不认识的值返回 `unknown`，宁可留列表也不猜。
  static MediaFormatHint? fromWire(Object? raw) {
    if (raw == null) return null;
    final value = raw is String ? raw.trim().toLowerCase() : raw.toString();
    if (value.isEmpty) return null;
    return switch (value) {
      'hls' => MediaFormatHint.hls,
      'progressive' => MediaFormatHint.progressive,
      'dash' => MediaFormatHint.dash,
      'unknown' => MediaFormatHint.unknown,
      _ => MediaFormatHint.unknown,
    };
  }

  /// 仅按 URL 路径后缀推断；无法确认时返回 `null`，不伪造 `unknown`。
  static MediaFormatHint? inferFromUrl(String raw) {
    final uri = Uri.tryParse(raw.trim());
    if (uri == null) return null;
    final path = uri.path.toLowerCase();
    if (path.endsWith('.m3u8') || path.endsWith('.m3u')) {
      return MediaFormatHint.hls;
    }
    if (path.endsWith('.mpd')) return MediaFormatHint.dash;
    if (_progressiveExtensions.any(path.endsWith)) {
      return MediaFormatHint.progressive;
    }
    return null;
  }
}
