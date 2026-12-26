import 'thumbnail_key_core.dart';

/// 相册缩略图缓存键：路径 + 大小 + 修改时间 + 版本，前缀 p 与视频封面区分。
String imageThumbnailCacheName({
  required String path,
  required int size,
  required int modifiedMs,
  int version = 1,
}) {
  return thumbnailCacheName(
    prefix: 'p',
    path: path,
    size: size,
    modifiedMs: modifiedMs,
    version: version,
  );
}
