// 0.10.5 回归：视频页真实封面缓存键与原生 / Dart / UI 接线。
import 'dart:io';

import 'package:nerelict/services/video_thumbnail_key.dart';

int passed = 0;
final List<String> failures = <String>[];

void check(bool ok, String label) {
  if (ok) {
    passed++;
    stdout.writeln('  ✓ $label');
  } else {
    failures.add(label);
    stdout.writeln('  ✗ $label');
  }
}

String get projectRoot =>
    File.fromUri(Platform.script).parent.parent.path.replaceAll('\\', '/');

String read(String path) {
  final f = File('$projectRoot/$path');
  return f.existsSync() ? f.readAsStringSync() : '';
}

void main() {
  stdout.writeln('=== 1. 封面缓存键（纯 Dart）===');
  final a = videoThumbnailCacheName(
    path: '/sdcard/Movies/a.mp4',
    size: 123456,
    modifiedMs: 1790000000000,
  );
  final b = videoThumbnailCacheName(
    path: '/sdcard/Movies/a.mp4',
    size: 123456,
    modifiedMs: 1790000000000,
  );
  check(a == b && RegExp(r'^v1_[0-9a-f]{16}\.jpg$').hasMatch(a),
      '同路径 / 大小 / 修改时间生成稳定的 v1_16hex.jpg');
  check(
      videoThumbnailCacheName(
            path: '/sdcard/Movies/b.mp4',
            size: 123456,
            modifiedMs: 1790000000000,
          ) !=
          a,
      '不同路径生成不同缓存名');
  check(
      videoThumbnailCacheName(
            path: '/sdcard/Movies/a.mp4',
            size: 123457,
            modifiedMs: 1790000000000,
          ) !=
          a,
      '文件大小变化使旧封面失效');
  check(
      videoThumbnailCacheName(
            path: '/sdcard/Movies/a.mp4',
            size: 123456,
            modifiedMs: 1790000000001,
          ) !=
          a,
      '修改时间变化使旧封面失效');
  final v2 = videoThumbnailCacheName(
    path: '/sdcard/Movies/a.mp4',
    size: 123456,
    modifiedMs: 1790000000000,
    version: 2,
  );
  check(v2.startsWith('v2_') && v2 != a, '生成版本升级自动换键');
  check(!a.contains('/') && !a.contains(' ') && a.length == 23,
      '缓存名仅含安全十六进制与固定长度');

  stdout.writeln('=== 2. 原生抽帧与 Dart 服务接线 ===');
  final native = read(
      'android/app/src/main/kotlin/com/nerelict/nerelict/MainActivity.kt');
  check(
      native.contains('"thumbnail" ->') &&
          native.contains('getScaledFrameAtTime') &&
          native.contains('OPTION_CLOSEST_SYNC') &&
          native.contains('Bitmap.CompressFormat.JPEG') &&
          native.contains('build.gradle') == false,
      'MEDIA 通道含 thumbnail 方法、原生缩放抽帧与 JPEG 编码');
  check(
      native.contains('call.argument<String>("outPath")') &&
          native.contains('FileOutputStream(tmp).use') &&
          native.contains('tmp.renameTo(out)') &&
          native.contains('scaled.recycle()') &&
          native.contains('retriever?.release()') &&
          native.contains('result.success(outPath)'),
      '工作线程抽帧、.tmp 原子 rename、bitmap / retriever 释放与成功回传');
  final service = read('lib/services/video_thumbnail_service.dart');
  check(
      service.contains("MethodChannel('com.nerelict/media')") &&
          service.contains("invokeMethod<String>(\n        'thumbnail'") &&
          service.contains('maxConcurrent = 2') &&
          service.contains('maxDimension = 384') &&
          service.contains('maxCachedFiles = 500') &&
          service.contains('timeout(const Duration(seconds: 15))'),
      'Dart 服务经 MEDIA 通道请求，限制并发 / 尺寸 / 缓存数量 / 超时');
  check(
      service.contains('getApplicationSupportDirectory()') &&
          service.contains(r"'thumbnails${Platform.pathSeparator}video'") &&
          service.contains('_inflight') &&
          service.contains('_failed') &&
          service.contains('videoThumbnailCacheName') &&
          service.contains('_prune(') &&
          service.contains('f.lastModified()'),
      '应用私有目录缓存、并发去重、会话失败记忆与旧文件淘汰');

  stdout.writeln('=== 3. 视频卡片封面与回退 ===');
  final page = read('lib/ui/file_category_page.dart');
  check(
      page.contains('class _VideoThumbnail extends StatefulWidget') &&
          page.contains('VideoThumbnailService.instance.thumbnail(widget.file)') &&
          page.contains('didUpdateWidget(covariant _VideoThumbnail oldWidget)') &&
          page.contains(r"'${widget.file.path}|${widget.file.size}|'") &&
          page.contains('_VideoThumbnail(file: f, p: p)'),
      '视频卡片按路径 / 大小 / 修改时间异步请求封面并在变化时重载');
  check(
      page.contains('Image.file(') &&
          page.contains('cacheWidth: 320') &&
          page.contains('FilterQuality.low') &&
          page.contains('errorBuilder: (_, __, ___) => _placeholder()') &&
          page.contains('Icons.play_arrow_rounded') &&
          page.contains('Icons.play_circle_fill_rounded'),
      '真实封面圆角裁剪 + 解码降采样 + 播放叠标 + 占位 / 失败回退');

  stdout.writeln('');
  if (failures.isEmpty) {
    stdout.writeln('全部通过：$passed 项断言');
  } else {
    stdout.writeln('通过 $passed 项，失败 ${failures.length} 项：');
    for (final f in failures) {
      stdout.writeln('  - $f');
    }
    exitCode = 1;
  }
}
