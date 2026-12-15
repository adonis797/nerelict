// 主机端回归：0.9.7 下载恢复与多跳重定向。
//
//   dart run tool/verify_v097_download_recovery.dart
//
// 行为部分用本地 HTTP 服务真实跑下载器与清晰度探测；其余用源码断言
// 锁住失败重试入口、设置触发调度与 Android 原生重定向的最终 URI。
import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:nerelict/models/download_task.dart';
import 'package:nerelict/services/app_paths.dart';
import 'package:nerelict/services/hls_downloader.dart';

int passed = 0;
final List<String> failures = <String>[];
final List<String> requestedPaths = <String>[];

void check(bool ok, String label) {
  if (ok) {
    passed++;
    stdout.writeln('  ✓ $label');
  } else {
    failures.add(label);
    stdout.writeln('  ✗ $label');
  }
}

String playlist() => '#EXTM3U\n'
    '#EXT-X-VERSION:3\n'
    '#EXT-X-TARGETDURATION:4\n'
    '#EXT-X-MEDIA-SEQUENCE:0\n'
    '#EXTINF:4,\n'
    'seg0.ts\n'
    '#EXTINF:4,\n'
    'seg1.ts\n'
    '#EXT-X-ENDLIST\n';

const String masterPlaylist = '#EXTM3U\n'
    '#EXT-X-STREAM-INF:BANDWIDTH=2000000,RESOLUTION=1280x720\n'
    'v/index.m3u8\n';

Future<void> handle(HttpRequest req) async {
  final path = req.uri.path;
  requestedPaths.add(path);
  final res = req.response;

  if (path == '/multi/start.m3u8') {
    res.statusCode = HttpStatus.found;
    res.headers.set(HttpHeaders.locationHeader, '../one/step.m3u8');
    await res.close();
    return;
  }
  if (path == '/one/step.m3u8') {
    res.statusCode = HttpStatus.found;
    res.headers.set(HttpHeaders.locationHeader, 'final/index.m3u8');
    await res.close();
    return;
  }
  if (path == '/one/final/index.m3u8') {
    res.headers.contentType =
        ContentType('application', 'vnd.apple.mpegurl', charset: 'utf-8');
    res.write(playlist());
    await res.close();
    return;
  }
  if (path == '/one/final/seg0.ts') {
    res.add(Uint8List.fromList(<int>[1, 2, 3]));
    await res.close();
    return;
  }
  if (path == '/one/final/seg1.ts') {
    res.add(Uint8List.fromList(<int>[4, 5, 6]));
    await res.close();
    return;
  }

  if (path == '/multi/master.m3u8') {
    res.statusCode = HttpStatus.found;
    res.headers.set(HttpHeaders.locationHeader, '../one/mstep.m3u8');
    await res.close();
    return;
  }
  if (path == '/one/mstep.m3u8') {
    res.statusCode = HttpStatus.found;
    res.headers.set(HttpHeaders.locationHeader, 'mfinal/index.m3u8');
    await res.close();
    return;
  }
  if (path == '/one/mfinal/index.m3u8') {
    res.headers.contentType =
        ContentType('application', 'vnd.apple.mpegurl', charset: 'utf-8');
    res.write(masterPlaylist);
    await res.close();
    return;
  }

  res.statusCode = HttpStatus.notFound;
  await res.close();
}

Future<DownloadTask> runDownload({
  required Directory root,
  required String base,
  required String name,
  Dio? dio,
}) async {
  final outDir = Directory(joinPath(root.path, '${name}_out'));
  final tmpDir = Directory(joinPath(root.path, '${name}_tmp'));
  await outDir.create(recursive: true);
  await tmpDir.create(recursive: true);
  final downloader = HlsDownloader(
    dio: dio,
    resolveOutputDir: () async => outDir,
    resolveTempDir: () async => tmpDir,
  );
  final task = DownloadTask(
    id: 'v097_$name',
    url: '$base/multi/start.m3u8',
    title: name,
  );
  await downloader.run(task);
  return task;
}

String source(String path) => File(path).readAsStringSync();

Future<void> main() async {
  final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  server.listen(handle);
  final base = 'http://127.0.0.1:${server.port}';
  final root = await Directory.systemTemp.createTemp('nerelict_v097_');

  try {
    stdout.writeln('=== 1. Dio 多跳相对重定向 ===');
    requestedPaths.clear();
    final dioTask = await runDownload(
      root: root,
      base: base,
      name: 'dio',
    );
    check(dioTask.status == TaskStatus.done, '两跳相对 Location 后下载完成');
    check(
      requestedPaths.contains('/one/final/seg0.ts') &&
          requestedPaths.contains('/one/final/seg1.ts'),
      '分片按每一跳 Location 解析到最终目录',
    );
    check(
      !requestedPaths.contains('/multi/final/seg0.ts'),
      '没有把最后一跳套回原始请求目录',
    );
    if (dioTask.filePath != null) {
      final bytes = await File(dioTask.filePath!).readAsBytes();
      check(
        bytes.length == 6 && bytes.first == 1 && bytes.last == 6,
        '合并产物来自最终目录的两个真实分片',
      );
    } else {
      check(false, '合并产物来自最终目录的两个真实分片');
    }

    stdout.writeln('=== 2. dart:io 回退链路多跳重定向 ===');
    requestedPaths.clear();
    final noRedirectDio = Dio(BaseOptions(
      followRedirects: false,
      responseType: ResponseType.bytes,
      validateStatus: (_) => true,
    ));
    final fallbackTask = await runDownload(
      root: root,
      base: base,
      name: 'fallback',
      dio: noRedirectDio,
    );
    check(fallbackTask.status == TaskStatus.done, 'Dio 不跟随时回退链路仍能完成');
    check(
      requestedPaths.contains('/one/final/seg0.ts') &&
          requestedPaths.contains('/one/final/seg1.ts'),
      'HttpClient 回退同样逐跳解析最终 URI',
    );
    check(
      !requestedPaths.contains('/multi/final/seg0.ts'),
      '回退链路没有复用最后一跳的错误目录',
    );

    stdout.writeln('=== 3. 清晰度探测多跳重定向 ===');
    requestedPaths.clear();
    final probe = HlsDownloader();
    final master = await probe.probeMaster('$base/multi/master.m3u8');
    check(master != null && master.variants.length == 1, '多跳后识别到主播放列表');
    check(
      master?.variants.first.uri.toString() == '$base/one/mfinal/v/index.m3u8',
      '探测结果的相对变体按最终地址解析',
    );

    stdout.writeln('=== 4. 失败重试与设置即时调度 ===');
    final appState = source('lib/state/app_state.dart');
    final mainDart = source('lib/main.dart');
    final tasksPage = source('lib/ui/download_tasks_page.dart');
    check(
      appState.contains('Future<void> retryTask(DownloadTask task)') &&
          appState.contains("task.status = TaskStatus.queued;") &&
          appState.contains('task.retryCount = 0;') &&
          appState.contains('task.retryAt = null;'),
      '失败任务可清空错误与冷却后重新排队',
    );
    check(
      tasksPage.contains('state.retryTask(task)') &&
          tasksPage.contains("label: const Text('重试下载')"),
      '任务卡片为失败态提供显式重试按钮',
    );
    check(
      appState.contains(
              'downloadSettings?.addListener(_onDownloadSettingsChanged)') &&
          appState.contains('refreshDownloadSchedule()') &&
          mainDart.contains('downloadSettings: settings'),
      '下载设置变化会立即触发调度',
    );

    stdout.writeln('=== 5. Android 原生回源逐跳重定向 ===');
    final native = source(
      'android/app/src/main/kotlin/com/nerelict/nerelict/MainActivity.kt',
    );
    check(
      native.contains('instanceFollowRedirects = false') &&
          native.contains('URL(currentUrl, location.trim())') &&
          native.contains('"url" to currentUrl.toString()'),
      '原生网络栈逐跳解析 Location 并回传真实最终地址',
    );
    check(
      native.contains('NATIVE_HTTP_MAX_REDIRECTS') &&
          native.contains('nextProtocol != "http" && nextProtocol != "https"'),
      '原生重定向限制最大跳数且只允许 HTTP(S)',
    );
  } finally {
    await server.close(force: true);
    try {
      await root.delete(recursive: true);
    } catch (_) {}
  }

  stdout.writeln();
  if (failures.isEmpty) {
    stdout.writeln('全部通过：$passed 项行为断言');
  } else {
    stdout.writeln('失败 ${failures.length} 项：');
    for (final failure in failures) {
      stdout.writeln(' - $failure');
    }
    exitCode = 1;
  }
}
