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
  final input = 'v$version|$path|$size|$modifiedMs';
  var h1 = 0x811c9dc5;
  var h2 = 0x9e3779b9;
  for (final unit in input.codeUnits) {
    h1 = ((h1 ^ unit) * 0x01000193) & 0xFFFFFFFF;
    h2 = ((h2 ^ unit) * 0x27d4eb2d) & 0xFFFFFFFF;
  }
  final a = h1.toRadixString(16).padLeft(8, '0');
  final b = h2.toRadixString(16).padLeft(8, '0');
  return 'v${version}_$a$b.jpg';
}
