import 'thumbnail_key_core.dart';

/// 视频封面缓存键（0.10.5，纯 Dart）：路径 + 大小 + 修改时间 + 生成版本。
///
/// 文件被覆盖、改名或重新编码后键自然变化，旧封面不会被误用；
/// 双 32 位 FNV-1a 组合成 16 位十六进制文件名，避免单哈希碰撞。
String videoThumbnailCacheName({
  required String path,
  required int size,
  required int modifiedMs,
  int version = 1,
}) {
  return thumbnailCacheName(
    prefix: 'v',
    path: path,
    size: size,
    modifiedMs: modifiedMs,
    version: version,
  );
}
