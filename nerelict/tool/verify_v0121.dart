// 0.12.1 回归：直链下载 403 收口。
//
// 纯 Dart，可 `dart run tool/verify_v0121.dart`，不依赖 Flutter 引擎 / 公网 / 设备。
//   1. 403 诊断事实化：精简头 / 代取过时不再一律说“关键凭证是 HttpOnly”；
//   2. dio 403 后直链下载走原生栈流式回退（带 Cookie / Referer / UA，不带浏览器特征头）；
//   3. `_minimalHosts` 只在同一次运行内生效：下一次 run 重新从完整请求头（含 Cookie）开始。
import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:nerelict/models/download_task.dart';
import 'package:nerelict/services/app_paths.dart';
import 'package:nerelict/services/download_diagnosis.dart';
import 'package:nerelict/services/hls_downloader.dart';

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

final List<({String path, Map<String, String> headers})> requests =
    <({String path, Map<String, String> headers})>[];

Future<void> handle(HttpRequest req) async {
  final headers = <String, String>{};
  req.headers.forEach((name, values) {
    headers[name.toLowerCase()] = values.join(',');
  });
  requests.add((path: req.uri.path, headers: headers));
  // 这个测试服务的每个地址都像“按客户端栈拒绝”的站点：dio 一律 403
  req.response.statusCode = HttpStatus.forbidden;
  req.response.write('forbidden by test server');
  await req.response.close();
}

bool equalsBytes(List<int> a, List<int> b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}

Future<void> main() async {
  stdout.writeln('=== 1. 403 诊断：先讲事实，再谈推断 ===');
  {
    final onlyGuess = describeAuthFailure(
      cookieSent: false,
      cookieCount: 0,
      pageCookieLength: 432,
      challenged: false,
    );
    check(onlyGuess.hint.contains('HttpOnly'),
        '什么尝试都没有时，沿用“可能是 HttpOnly”的旧提示');

    final minimal = describeAuthFailure(
      cookieSent: false,
      cookieCount: 0,
      pageCookieLength: 432,
      challenged: false,
      minimalTried: true,
      headerNames: 'referer, user-agent',
    );
    check(minimal.cookieLabel.contains('精简请求头模式'),
        '没带 Cookie 是因为自己切了精简头：标签直说，不说“该域 0 项 = 读不到”');
    check(minimal.hint.contains('referer, user-agent') &&
            minimal.hint.contains('按设计不带 Cookie'),
        '把实际发了哪些头、为什么没带 Cookie 说清楚');
    check(!minimal.hint.contains('关键凭证是 HttpOnly'),
        '没发生 HttpOnly 推断时不再输出“关键凭证是 HttpOnly”');

    final captured = describeAuthFailure(
      cookieSent: false,
      cookieCount: 0,
      pageCookieLength: 432,
      challenged: false,
      minimalTried: true,
      captureTried: true,
      captureGotCookie: false,
      captureNote: '隐藏页面 5 个请求都没带 Cookie',
      headerNames: 'referer, user-agent',
    );
    check(captured.hint.contains('代取没拿到 Cookie') &&
            captured.hint.contains('隐藏页面 5 个请求都没带 Cookie'),
        '代取过且没拿到：写出代取的失败说明（不再劝“去代取”）');
    check(captured.hint.contains('页面有 432 个字符的可见 Cookie'),
        '页面可见 Cookie 长度作为事实保留');

    final got = describeAuthFailure(
      cookieSent: false,
      cookieCount: 0,
      pageCookieLength: 432,
      challenged: false,
      captureTried: true,
      captureGotCookie: true,
    );
    check(got.hint.contains('带着代取的 Cookie 仍被拒'),
        '代取到了 Cookie 且最后一次没带：说明带过仍被拒，指向签名 / 下载限制');

    final nativeNoCookie = describeAuthFailure(
      cookieSent: false,
      cookieCount: 0,
      pageCookieLength: 432,
      challenged: false,
      nativeTried: true,
    );
    check(
        nativeNoCookie.hint.contains('原生栈') &&
            !nativeNoCookie.hint.contains('关键凭证是 HttpOnly'),
        '直链换过原生栈仍被拒：先说“换栈也试过了”，不再推断 HttpOnly');

    final nativeWithCookie = describeAuthFailure(
      cookieSent: true,
      cookieCount: 3,
      pageCookieLength: 120,
      challenged: false,
      nativeTried: true,
    );
    check(nativeWithCookie.hint.contains('原生栈'),
        '带 Cookie 的那一轮也如实说明“已改用原生栈重试”');
  }

  final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  server.listen(handle);
  final base = 'http://127.0.0.1:${server.port}';
  final root = await Directory.systemTemp.createTemp('nerelict_v0121_');
  final outDir = Directory(joinPath(root.path, 'out'));
  final tmpDir = Directory(joinPath(root.path, 'tmp'));
  await outDir.create(recursive: true);
  await tmpDir.create(recursive: true);

  final okBytes = Uint8List.fromList(<int>[
    0x00, 0x00, 0x00, 0x18, 0x66, 0x74, 0x79, 0x70, 0x69, 0x73, 0x6f, 0x6d, // ....ftypisom
    0x00, 0x00, 0x02, 0x00, 0x69, 0x73, 0x6f, 0x6d, 0x6d, 0x70, 0x34, 0x31, // ....isommp41
    0x00, 0x00, 0x00, 0x08, 0x66, 0x72, 0x65, 0x65, 0x01, 0x02, 0x03, 0x04, // ....free....
  ]);

  try {
    stdout.writeln('=== 2. 直链：dio 403 → 原生栈流式回退成功 ===');
    requests.clear();
    var nativeCalls = 0;
    Map<String, String>? nativeHeaders;
    String? nativeRange;
    Future<({int status, String url, Map<String, String> headers, Stream<List<int>> body})?>
        fakeOk(String url, Map<String, String> headers,
            {String method = 'GET',
            String? range,
            Duration timeout = const Duration(seconds: 40)}) async {
      nativeCalls++;
      nativeHeaders = Map<String, String>.of(headers);
      nativeRange = range;
      final split = okBytes.sublist(0, 10);
      final rest = okBytes.sublist(10);
      return (
        status: 200,
        url: url,
        headers: <String, String>{'Content-Length': '${okBytes.length}'},
        body: Stream<List<int>>.fromIterable(<List<int>>[split, rest]),
      );
    }

    final dl = HlsDownloader(
      resolveOutputDir: () async => outDir,
      resolveTempDir: () async => tmpDir,
      resolveCookie: (url) async => 'sid=ok; theme=dark',
      nativeStreamFetch: fakeOk,
    );
    final task = DownloadTask(
      id: 'v0121_native_fallback',
      url: '$base/native-only.mp4/',
      title: 'native-fallback',
    )..referer = 'https://example.com/watch/1';
    await dl.run(task);
    check(task.status == TaskStatus.done,
        '下载完成（${task.status.name}${task.error == null ? '' : ' / ${task.error}'}）');
    final out = task.filePath == null ? null : File(task.filePath!);
    check(out != null && out.existsSync() && out.path.endsWith('.mp4'),
        '产物是 .mp4 且已落盘');
    check(out != null && equalsBytes(out.readAsBytesSync(), okBytes),
        '产物字节与原生栈流一致（分段到达也能正确拼回）');
    check(requests.isNotEmpty &&
            requests.every((r) => r.headers.containsKey('cookie')),
        'dio 第一次请求是完整头（带 Cookie）');
    check(nativeCalls == 1, '原生栈只回退一次（实际 $nativeCalls 次）');
    check((nativeHeaders?['Cookie'] ?? '').contains('sid=ok'),
        '原生栈回退带上了 Cookie（与播放代理同套身份）');
    check((nativeHeaders?['Referer'] ?? '') == 'https://example.com/watch/1',
        '原生栈回退带上了 Referer');
    check(nativeHeaders?.containsKey('User-Agent') ?? false, '原生栈回退带了 UA');
    check(
        !(nativeHeaders?.keys ?? <String>[])
            .any((k) => k.toLowerCase().startsWith('sec-fetch')),
        '原生栈回退不补浏览器特征头（与播放代理一致）');
    check(nativeRange == null, '首次下载不带 Range');

    stdout.writeln('=== 3. 原生栈也不可用 / 也非 2xx → 保留失败，不乱报完成 ===');
    requests.clear();
    Future<({int status, String url, Map<String, String> headers, Stream<List<int>> body})?>
        fakeNull(String url, Map<String, String> headers,
                {String method = 'GET',
                String? range,
                Duration timeout = const Duration(seconds: 40)}) async =>
            null;
    var rejectedCalls = 0;
    Future<({int status, String url, Map<String, String> headers, Stream<List<int>> body})?>
        fake403(String url, Map<String, String> headers,
            {String method = 'GET',
            String? range,
            Duration timeout = const Duration(seconds: 40)}) async {
      rejectedCalls++;
      return (
        status: 403,
        url: url,
        headers: const <String, String>{},
        body: const Stream<List<int>>.empty(),
      );
    }

    final dlNull = HlsDownloader(
      resolveOutputDir: () async => outDir,
      resolveTempDir: () async => tmpDir,
      resolveCookie: (url) async => 'sid=ok',
      nativeStreamFetch: fakeNull,
    );
    final tFail = DownloadTask(
      id: 'v0121_native_null',
      url: '$base/never-ok.mp4/',
      title: 'native-null',
    )..referer = 'https://example.com/watch/2';
    await dlNull.run(tFail);
    check(tFail.status == TaskStatus.failed, '原生通道不可用时保持失败');
    check(tFail.filePath == null, '失败时没有留下伪产物');

    final dlRejected = HlsDownloader(
      resolveOutputDir: () async => outDir,
      resolveTempDir: () async => tmpDir,
      resolveCookie: (url) async => 'sid=ok',
      nativeStreamFetch: fake403,
    );
    final tRejected = DownloadTask(
      id: 'v0121_native_403',
      url: '$base/still-forbidden.mp4/',
      title: 'native-403',
    )..referer = 'https://example.com/watch/3';
    await dlRejected.run(tRejected);
    check(rejectedCalls == 1 && tRejected.status == TaskStatus.failed,
        '原生栈也返回 403 时交回原错误路径并失败（调用 $rejectedCalls 次）');
    check(tRejected.filePath == null, '非 2xx 响应不会落盘');
    check(tRejected.error?.contains('原生栈') ?? false,
        '失败文案如实说明已换原生栈重试（${tRejected.error}）');

    stdout.writeln('=== 4. 精简头只在单次运行内生效 ===');
    requests.clear();
    final dlRetry = HlsDownloader(
      resolveOutputDir: () async => outDir,
      resolveTempDir: () async => tmpDir,
      resolveCookie: (url) async => 'sid=reset',
      nativeStreamFetch: fakeNull,
    );
    final first = DownloadTask(
      id: 'v0121_reset_1',
      url: '$base/retry-reset.mp4/',
      title: 'reset-1',
    )..referer = 'https://example.com/watch/4';
    await dlRetry.run(first);
    final second = DownloadTask(
      id: 'v0121_reset_2',
      url: '$base/retry-reset.mp4/',
      title: 'reset-2',
    )..referer = 'https://example.com/watch/4';
    await dlRetry.run(second);
    check(first.status == TaskStatus.failed && second.status == TaskStatus.failed,
        '两次运行都因 403 失败');
    final retryReqs = requests.where((r) => r.path.contains('retry-reset')).toList();
    check(retryReqs.length == 2, '每次运行各发一次 dio 请求（共 ${retryReqs.length}）');
    if (retryReqs.length == 2) {
      check(retryReqs[1].headers['cookie'] == 'sid=reset',
          '第二次运行第一轮重新带上了 Cookie（没有被上一次 403 永久降级）');
      check(
          retryReqs[1].headers.keys.any((k) => k.startsWith('sec-fetch')),
          '第二次运行第一轮恢复完整浏览器头（精简模式已随上次运行结束）');
    }

    stdout.writeln('=== 5. 源码护栏 ===');
    final dlDart = read('lib/services/hls_downloader.dart');
    final appState = read('lib/state/app_state.dart');
    final diagDart = read('lib/services/download_diagnosis.dart');
    check(dlDart.contains('typedef NativeStreamFetcher') &&
            dlDart.contains('Future<bool> tryNativeStack()') &&
            dlDart.contains('nativeStreamFetch') &&
            dlDart.contains('_minimalHosts.remove(runHost)') &&
            dlDart.contains('_nativeStackTriedHosts'),
        '下载器：原生流式回退 + _minimalHosts 随运行重置');
    check(appState.contains('nativeStreamFetch: NativeHttp.fetchStream'),
        'AppState 把 NativeHttp.fetchStream 注入下载器');
    check(diagDart.contains('该轮按设计不带 Cookie') &&
            diagDart.contains('WebView 上下文代取没拿到 Cookie') &&
            diagDart.contains('bool nativeTried = false') &&
            diagDart.contains('已改用原生栈'),
        '诊断：事实分支先于 HttpOnly 推断');
    check(projectFile('docs/SPECS/v0.12.1-direct-download-auth.md'),
        '0.12.1 规格就位');
  } finally {
    await server.close(force: true);
    try {
      await root.delete(recursive: true);
    } catch (_) {}
  }

  stdout.writeln();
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

bool projectFile(String relative) =>
    File('$projectRoot/$relative').existsSync();
