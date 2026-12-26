/// 缩略图缓存键核心（纯 Dart）：前缀 + 版本 + 路径 + 大小 + 修改时间。
String thumbnailCacheName({
  required String prefix,
  required String path,
  required int size,
  required int modifiedMs,
  int version = 1,
}) {
  final input = '$prefix$version|$path|$size|$modifiedMs';
  var h1 = 0x811c9dc5;
  var h2 = 0x9e3779b9;
  for (final unit in input.codeUnits) {
    h1 = ((h1 ^ unit) * 0x01000193) & 0xFFFFFFFF;
    h2 = ((h2 ^ unit) * 0x27d4eb2d) & 0xFFFFFFFF;
  }
  final a = h1.toRadixString(16).padLeft(8, '0');
  final b = h2.toRadixString(16).padLeft(8, '0');
  return '$prefix${version}_$a$b.jpg';
}
