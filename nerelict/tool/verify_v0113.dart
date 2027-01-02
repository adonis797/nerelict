// 0.11.3 回归：HLS 清单地址因路径里带 `.mp4/` 被误判为直链。
//
// 纯 Dart，可 `dart run tool/verify_v0113.dart`，不依赖 Flutter 引擎 / 公网 / 设备。
//   1. isDirectMediaUrl / isManifestUrl：`…/xxx.mp4/index.m3u8` 必须按清单处理，
//      而 rule34video 形态的 `…/xxx.mp4/?v-acctoken=…`（末尾斜杠）仍然是直链；
//   2. 本地 HTTP 服务：清单地址经下载器得到全部 `.ts` 分片拼出的文件，而不是 m3u8 文本；
//   3. 产物文本护栏：直链返回 m3u8 / 网页、HLS 分片指向子清单时一律失败，不报完成。
import 'dart:io';
import 'dart:typed_data';

import 'package:nerelict/models/download_task.dart';
import 'package:nerelict/services/app_paths.dart';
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

/// 与用户反馈一致的路径形态：`.mp4/` 只是目录段，真正的资源是 `index.m3u8`。
const String kManifestPath = '/video_1/204087-demo%20clip.mp4/index.m3u8';
const String kManifestDir = '/video_1/204087-demo%20clip.mp4';

final Uint8List segBytes = Uint8List.fromList(<int>[0x47, 0x40, 0x11, 0x10]);
final Uint8List segBytes2 = Uint8List.fromList(<int>[0x47, 0x40, 0x12, 0x20]);
// 普通 MP4 的 ftyp 盒开头：直链正常下载不能被文本护栏误伤
final Uint8List okMp4Bytes = Uint8List.fromList(<int>[
  0x00, 0x00, 0x00, 0x18, 0x66, 0x74, 0x79, 0x70, // ....ftyp
  0x69, 0x73, 0x6F, 0x6D, 0x00, 0x00, 0x02, 0x00, // isom....
  0x69, 0x73, 0x6F, 0x6D, 0x6D, 0x70, 0x34, 0x31, // isommp41
]);

const String kMediaPlaylist = '#EXTM3U\n'
    '#EXT-X-VERSION:3\n'
    '#EXT-X-TARGETDURATION:4\n'
    '#EXTINF:4.0,\n'
    'seg0.ts\n'
    '#EXTINF:4.0,\n'
    'seg1.ts\n'
    '#EXT-X-ENDLIST\n';

final List<String> requested = <String>[];

Future<void> handle(HttpRequest req) async {
  final path = req.uri.path;
  requested.add(path);
  final res = req.response;
  void text(String body, [String mime = 'application/vnd.apple.mpegurl']) {
    res.headers.contentType = ContentType('application', mime, charset: 'utf-8');
    res.write(body);
  }

  if (path == kManifestPath) {
    text(kMediaPlaylist);
  } else if (path == '$kManifestDir/seg0.ts') {
    res.add(segBytes);
  } else if (path == '$kManifestDir/seg1.ts') {
    res.add(segBytes2);
  } else if (path == '/clip.mp4/') {
    // 末尾斜杠仍按直链请求，但服务器给的是清单文本：护栏应拒绝而不是报完成
    text('#EXTM3U\n#EXT-X-VERSION:3\n#EXTINF:4.0,\nseg0.ts\n#EXT-X-ENDLIST\n');
  } else if (path == '/ok.mp4/') {
    // 末尾斜杠的普通直链（0.9.19 的 rule34 形态）：应正常走直链下载
    res.headers.contentType = ContentType('video', 'mp4');
    res.add(okMp4Bytes);
  } else if (path == '/landing.mp4') {
    text('<!DOCTYPE html><html><body>human check</body></html>', 'html');
  } else if (path == '/nested/index.m3u8') {
    text('#EXTM3U\n'
        '#EXT-X-VERSION:3\n'
        '#EXT-X-TARGETDURATION:4\n'
        '#EXTINF:4.0,\n'
        'child.ts\n'
        '#EXT-X-ENDLIST\n');
  } else if (path == '/nested/child.ts') {
    // 分片 URL 实际返回另一层清单文本
    text('#EXTM3U\n#EXT-X-VERSION:3\n#EXTINF:4.0,\nreal.ts\n#EXT-X-ENDLIST\n');
  } else {
    res.statusCode = HttpStatus.notFound;
  }
  await res.close();
}

bool listEquals(List<int> a, List<int> b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}

Future<void> main() async {
  stdout.writeln('=== 1. 直链判定：清单优先，末尾斜杠的直链形态保留 ===');
  {
    const manifest =
        'https://video-7.ggjav.com/video_1/204087-FC2-PPV%205023461.mp4/index.m3u8';
    final u = Uri.parse(manifest);
    check(u.path.endsWith('.mp4/index.m3u8'), '反馈地址的路径确实是 .mp4/index.m3u8');
    check(isManifestUrl(u), 'isManifestUrl 认 .mp4/ 目录段下的 index.m3u8');
    check(!isDirectMediaUrl(u), '.mp4/index.m3u8 不再判成直链（0.11.3 修复点）');
    check(!isDirectMediaUrl(Uri.parse('https://cdn.example.com/a/b.mp4/hi.m3u8')),
        '.mp4/ 后跟别的清单名同样不是直链');
    check(!isDirectMediaUrl(Uri.parse('https://cdn.example.com/a/b.mp4/index.mpd')),
        '.mp4/ 后跟 DASH 清单不是直链');
    check(!isDirectMediaUrl(Uri.parse('https://cdn.example.com/a/b.mp4/playlist.m3u')),
        '.m3u 清单也不是直链');
    check(!isDirectMediaUrl(Uri.parse('https://cdn.example.com/a/index.m3u8/')),
        'm3u8 末尾多写一个斜杠仍按清单处理');
    check(!isDirectMediaUrl(Uri.parse('https://cdn.example.com/a/index.m3u8')),
        '普通 m3u8 不判直链');

    final r34 = Uri.parse(
        'https://cdn.example.com/get_file/54/h/4789916_1080p.mp4/?v-acctoken=abc');
    check(isDirectMediaUrl(r34), 'rule34video 形态的 .mp4/?v-acctoken= 仍判直链（0.9.19 行为不回退）');
    check(directMediaExtension(r34) == 'mp4', 'directMediaExtension 仍取到 mp4');
    check(isDirectMediaUrl(Uri.parse('https://cdn.example.com/a/x.mp4')),
        '普通 .mp4 照旧直链');
    check(isDirectMediaUrl(Uri.parse('https://cdn.example.com/a/x.mp4?name=a.m3u8')),
        'query 里出现 .m3u8 不影响路径判定');
    check(!isDirectMediaUrl(Uri.parse('https://cdn.example.com/a/x.mp4x')),
        'xxx.mp4x 不误判');
    check(
        isDirectMediaUrl(
            Uri.parse('https://acheron.iwara.tv/view?hash=h&filename=f_360.mp4&expires=1')),
        'iwara /view 仍认直链');
  }

  final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  server.listen(handle);
  final base = 'http://127.0.0.1:${server.port}';
  final root = await Directory.systemTemp.createTemp('nerelict_v0113_');
  final outDir = Directory(joinPath(root.path, 'out'));
  final tmpDir = Directory(joinPath(root.path, 'tmp'));
  await outDir.create(recursive: true);
  await tmpDir.create(recursive: true);
  final downloader = HlsDownloader(
    resolveOutputDir: () async => outDir,
    resolveTempDir: () async => tmpDir,
    resolveCookie: (url) async => null,
  );
  try {
    stdout.writeln('=== 2. 端到端：清单地址下载出分片拼成的 .ts，而不是 m3u8 文本 ===');
    requested.clear();
    final okTask = DownloadTask(
      id: 'v0113_manifest_in_mp4_dir',
      url: '$base$kManifestPath',
      title: 'demo',
    );
    await downloader.run(okTask);
    check(okTask.status == TaskStatus.done,
        '下载完成（${okTask.status.name}${okTask.error == null ? '' : ' / ${okTask.error}'}）');
    final out = okTask.filePath == null ? null : File(okTask.filePath!);
    check(out != null && out.existsSync(), '产物文件存在');
    check(okTask.filePath?.endsWith('.ts') ?? false,
        '产物扩展名是 .ts 而不是 .mp4（实际 ${out?.path.split('.').last}）');
    final bytes = out != null && out.existsSync() ? out.readAsBytesSync() : <int>[];
    final expected = <int>[...segBytes, ...segBytes2];
    check(listEquals(bytes, expected),
        '产物是两段分片按序拼接（${bytes.length} 字节，期望 ${expected.length}）');
    check(!String.fromCharCodes(bytes).contains('#EXTM3U'), '产物不是 m3u8 文本');
    check(
        requested.contains(kManifestPath) &&
            requested.contains('$kManifestDir/seg0.ts') &&
            requested.contains('$kManifestDir/seg1.ts'),
        '确实按 HLS 请求了清单与两个分片（${requested.length} 次请求）');

    stdout.writeln('=== 3. 正常的末尾斜杠直链仍走直链下载 ===');
    final directOk = DownloadTask(
      id: 'v0113_direct_ok',
      url: '$base/ok.mp4/',
      title: 'ok',
    );
    await downloader.run(directOk);
    check(directOk.status == TaskStatus.done, '末尾斜杠的 .mp4/ 直链正常下载完成');
    check(directOk.filePath?.endsWith('.mp4') ?? false, '直链产物仍是 .mp4');
    final directBytes = directOk.filePath == null
        ? <int>[]
        : File(directOk.filePath!).readAsBytesSync();
    check(listEquals(directBytes, okMp4Bytes), '直链产物字节与响应一致（文本护栏没有误伤 MP4）');

    stdout.writeln('=== 4. 文本护栏：清单 / 网页 / 子清单返回 200 也不能报完成 ===');
    final playlistTask = DownloadTask(
      id: 'v0113_direct_returns_playlist',
      url: '$base/clip.mp4/',
      title: 'clip',
    );
    await downloader.run(playlistTask);
    check(playlistTask.status == TaskStatus.failed, '直链 URL 返回 m3u8 文本时失败');
    check(playlistTask.error?.contains('m3u8 清单') ?? false,
        '失败原因说明返回的是 m3u8 清单（${playlistTask.error}）');
    check(playlistTask.filePath == null, '没有留下伪装成视频的产物');

    final htmlTask = DownloadTask(
      id: 'v0113_direct_returns_html',
      url: '$base/landing.mp4',
      title: 'landing',
    );
    await downloader.run(htmlTask);
    check(htmlTask.status == TaskStatus.failed, '直链 URL 返回网页文本时失败');
    check(htmlTask.error?.contains('网页') ?? false,
        '失败原因说明返回的是网页文本（${htmlTask.error}）');
    check(htmlTask.filePath == null, '网页不会被存成 .mp4 交付');

    final nestedTask = DownloadTask(
      id: 'v0113_segment_is_playlist',
      url: '$base/nested/index.m3u8',
      title: 'nested',
    );
    await downloader.run(nestedTask);
    check(nestedTask.status == TaskStatus.failed, '分片实际返回子清单文本时失败');
    check(nestedTask.error?.contains('不是视频') ?? false,
        '失败原因说明下载到的不是视频（${nestedTask.error}）');
    check(nestedTask.filePath == null, '子清单文本不会被当成 .ts 交付');

    stdout.writeln('=== 5. 源码护栏 ===');
    final dl = read('lib/services/hls_downloader.dart');
    check(dl.contains(r'\.(mp4|m4v|mov|webm|mkv)(?:[?#]|/?$)'),
        '_directMediaPattern 的 `/` 只在末尾生效，不再匹配 .mp4/ 后面的路径段');
    check(dl.contains('if (isManifestUrl(uri)) return false;'),
        'isDirectMediaUrl 先排除清单路径');
    check(dl.contains('_nonMediaPayload('), '直链与合并产物都接入了文本载荷护栏');
    check(read('tool/verify_v042.dart').contains('DownloadTask'),
        '既有下载行为回归脚本仍在（verify_v042）');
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
