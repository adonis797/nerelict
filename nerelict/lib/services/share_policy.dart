/// 分享文件的路径策略（纯 Dart，可用 `dart run` 直接断言）。
///
/// 背景：`android/app/src/main/res/xml/file_paths.xml` **只**声明了
/// `cache/shared` 与默认下载目录 `Nerelict/`。这是刻意的——把 `root-path`
/// 或 `external-path` 的 `path="."` 写进去，等于把整个应用私有目录与整张
/// 存储卡交给任何拿到 URI 的应用读取，一次误分享就是全盘泄露。
///
/// 所以分享分两条路：
/// - 文件落在声明目录内 → 直接把 `content://` 交给 `ACTION_SEND`；
/// - 落在声明目录外（用户在「下载位置」里自选了目录、或从全盘浏览里分享）
///   → 先复制到 `cache/shared`，分享临时副本，下次回到应用时清理。
library;

/// 复制前需要用户确认的体积门槛（300 MB）。
///
/// 复制是整份拷贝：一张 4K 长片复制一遍要几十秒、还要临时占双份空间，
/// 不提示就直接卡住会被当成「点了没反应」。
const int kShareCopyConfirmBytes = 300 * 1024 * 1024;

/// 分享走哪条路。
enum ShareRoute {
  /// 已在 FileProvider 声明目录内，直接分享原文件。
  direct,

  /// 声明目录之外，复制到 `cache/shared` 再分享。
  copy,
}

/// 是不是 `path` 落在 `root` 之下（含 root 自身）。
///
/// 大小写不敏感：Android 的 `/storage/emulated/0` 与实际返回的大小写并不总一致。
/// 必须按分隔符边界比较，否则 `/…/Nerelict2/x.mp4` 会被误判成 `/…/Nerelict` 之内。
bool isUnderDeclaredRoot(String path, String root) {
  if (path.isEmpty || root.isEmpty) return false;
  final p = path.replaceAll('\\', '/').toLowerCase();
  var r = root.replaceAll('\\', '/').toLowerCase();
  while (r.endsWith('/')) {
    r = r.substring(0, r.length - 1);
  }
  // 空字符串是「根」的意思——绝不能当成「全都命中」
  if (r.isEmpty) return false;
  return p == r || p.startsWith('$r/');
}

/// 判定分享路径。任何一个声明根都算「直接分享」。
ShareRoute shareRouteFor({
  required String path,
  required List<String> declaredRoots,
}) {
  for (final root in declaredRoots) {
    if (isUnderDeclaredRoot(path, root)) return ShareRoute.direct;
  }
  return ShareRoute.copy;
}

/// 是否要先提示体积再复制。
///
/// 只对「需要复制」的文件提示：声明目录内的文件是零拷贝直传，
/// 2 GB 也不该多问一次。
bool shareNeedsSizeConfirm({
  required int bytes,
  required ShareRoute route,
  int threshold = kShareCopyConfirmBytes,
}) =>
    route == ShareRoute.copy && bytes >= threshold;

/// 临时副本的文件名：带 `share_` 前缀，清理时能一眼认出来。
String shareCopyName(String name, {int? millis}) {
  final flat = name.replaceAll(RegExp(r'[/\\]'), '_').trim();
  final base = flat.isEmpty ? 'file' : flat;
  final stamp = millis ?? DateTime.now().millisecondsSinceEpoch;
  return 'share_${stamp}_$base';
}

/// 给 `ACTION_SEND` 用的 MIME。
///
/// 国产 ROM 的分享面板对 `application/octet-stream` 往往只给「保存到文件」，
/// 能认出来的类型才会有微信 / 相册 / 播放器这些入口。
String shareMimeFor(String name) {
  final lower = name.toLowerCase();
  final dot = lower.lastIndexOf('.');
  final ext = dot > 0 ? lower.substring(dot) : '';
  return switch (ext) {
    '.mp4' || '.m4v' => 'video/mp4',
    '.ts' || '.m2ts' || '.mts' => 'video/mp2t',
    '.webm' => 'video/webm',
    '.mkv' => 'video/x-matroska',
    '.mov' => 'video/quicktime',
    '.avi' => 'video/x-msvideo',
    '.flv' => 'video/x-flv',
    '.3gp' => 'video/3gpp',
    '.m3u8' => 'application/vnd.apple.mpegurl',
    '.mpd' => 'application/dash+xml',
    '.mp3' => 'audio/mpeg',
    '.m4a' => 'audio/mp4',
    '.aac' => 'audio/aac',
    '.flac' => 'audio/flac',
    '.wav' => 'audio/wav',
    '.ogg' || '.opus' => 'audio/ogg',
    '.jpg' || '.jpeg' => 'image/jpeg',
    '.png' => 'image/png',
    '.webp' => 'image/webp',
    '.gif' => 'image/gif',
    '.bmp' => 'image/bmp',
    '.heic' || '.heif' => 'image/heic',
    '.pdf' => 'application/pdf',
    '.txt' || '.log' || '.md' => 'text/plain',
    '.srt' || '.vtt' => 'text/vtt',
    '.json' => 'application/json',
    '.xml' => 'application/xml',
    '.zip' => 'application/zip',
    '.rar' => 'application/vnd.rar',
    '.7z' => 'application/x-7z-compressed',
    '.apk' => 'application/vnd.android.package-archive',
    '.epub' => 'application/epub+zip',
    _ => 'application/octet-stream',
  };
}

/// 体积文案（分享确认、概览页共用）。纯 Dart，不依赖 Flutter。
String shareSizeText(int bytes) {
  if (bytes <= 0) return '0 B';
  const units = <String>['B', 'KB', 'MB', 'GB', 'TB'];
  var value = bytes.toDouble();
  var i = 0;
  while (value >= 1024 && i < units.length - 1) {
    value /= 1024;
    i++;
  }
  return '${value.toStringAsFixed(value >= 100 || i == 0 ? 0 : 1)} ${units[i]}';
}
