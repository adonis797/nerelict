// 0.9.19 回归：直链判定补漏（/ 结尾）+ flashvars 兜底 + iwara 过期重取。
// 纯 Dart，可 `dart run tool/verify_v919.dart`，不依赖 Flutter 引擎 / 网络 / 设备。
import 'dart:io';

import 'package:nerelict/services/hls_downloader.dart';
import 'package:nerelict/services/player_probe_js.dart';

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
  stdout.writeln('=== 1. isDirectMediaUrl：/ 结尾的 .mp4 也认（0.9.16 遗留）===');
  {
    final u = Uri.parse(
        'https://rule34video.com/get_file/54/h/4789916_1080p.mp4/?v-acctoken=abc');
    check(isDirectMediaUrl(u), 'rule34video 的 .mp4/?v-acctoken= 直链判 true');
    check(directMediaExtension(u) == 'mp4', 'directMediaExtension 仍取到 mp4');
    check(isDirectMediaUrl(Uri.parse('https://cdn/x.mp4')), '普通 .mp4 照旧 true');
    check(isDirectMediaUrl(Uri.parse('https://cdn/x.mp4?a=1')), '? 后仍 true');
    check(!isDirectMediaUrl(Uri.parse('https://cdn/x.mp4x')), 'xxx.mp4x 不误判');
    check(!isDirectMediaUrl(Uri.parse('https://cdn/index.m3u8')), 'm3u8 不判直链');
    check(isDirectMediaUrl(Uri.parse('https://acheron.iwara.tv/view?hash=h&filename=f_360.mp4&expires=1')),
        'iwara /view 仍认直链（0.9.17）');
  }

  stdout.writeln('=== 2. flashvars 兜底（0.9.19）===');
  {
    // 原写法还能用
    const a = "<script>var flashvars = {'video_url': 'https://x/a.mp4', video_url_text: '720p', video_title: 'T'};</script>";
    final pa = parseFlashvarsHtml(a);
    check(pa != null && pa.tracks.isNotEmpty && pa.tracks.first.quality == 720,
        '原 var flashvars 写法照旧解析');
    // window.flashvars = {}
    const b = "<script>window.flashvars = {video_url: 'https://x/a.mp4', video_url_text: '720p'};</script>";
    check(parseFlashvarsHtml(b) != null, 'window.flashvars = {…} 能解析');
    // let / const
    const c = "<script>const flashvars = {video_url: 'https://x/a.mp4', video_url_text: '720p'};</script>";
    check(parseFlashvarsHtml(c) != null, 'const flashvars = {…} 能解析');
    // "flashvars": {}
    const d = '<script>{"flashvars": {"video_url": "https://x/a.mp4", "video_url_text": "720p"}}</script>';
    check(parseFlashvarsHtml(d) != null, 'JSON 形 "flashvars": {…} 能解析');
    // 没有就是 null
    check(parseFlashvarsHtml('<html>no flashvars</html>') == null, '无 flashvars 返回 null');
    // JS 侧同一个放宽：源码断言
    final js = read('lib/services/player_probe_js.dart');
    check(js.contains('FLASHVARS_HEAD') && js.contains('"flashvars"'), 'JS 侧 readFlashvarsLiteral 也放宽写法');
  }

  stdout.writeln('=== 3. iwara 过期重取 Dart helper ===');
  {
    const page = 'https://www.iwara.tv/video/xy4GdrAqwvWohA/70-rio';
    check(iwaraVideoIdFromUrl(page) == 'xy4GdrAqwvWohA', '从 referer 的 /video/<id> 取 videoId');
    check(iwaraVideoIdFromUrl('https://www.iwara.tv/videos?sort=recent') == '', '列表页取不到 id');
    check(iwaraVideoIdFromUrl(null) == '', 'null 安全');
    const videoJson = '{"id":"xy4GdrAqwvWohA","title":"t","fileUrl":"https://filesq.iwara.tv/file/x?expires=1&hash=h"}';
    check(iwaraFileUrlFromVideoJson(videoJson) == 'https://filesq.iwara.tv/file/x?expires=1&hash=h',
        'video JSON → fileUrl');
    check(iwaraFileUrlFromVideoJson('not json') == null, '非 JSON 返回 null');

    const sources = '[{"name":"360","src":{"view":"//acheron.iwara.tv/view?hash=h1&filename=f_360.mp4&expires=1"}},{"name":"preview","src":{"view":"//youhu.iwara.tv/view?hash=h2&filename=f_preview.mp4&expires=1"}}]';
    final views = iwaraViewsFromSourcesJson(sources);
    check(views.length == 1 && views.first.startsWith('https://acheron.iwara.tv/view?'),
        'sources → view 列表（不含 preview，// 补 https）: ${views.length}');
    check(iwaraResolutionOfUrl('https://acheron.iwara.tv/view?hash=h&filename=f_360.mp4&expires=1') == '360',
        '从 filename 取分辨率 360');
    final pick = pickIwaraViewFor(
      staleUrl: 'https://acheron.iwara.tv/view?hash=old&filename=f_360.mp4&expires=1',
      freshViews: views,
    );
    check(pick == views.first, '同分辨率换新 view URL 成功');
    check(
      pickIwaraViewFor(
              staleUrl: 'https://acheron.iwara.tv/view?hash=old&filename=f_1080p.mp4&expires=1',
              freshViews: views) ==
          null,
      '无同分辨率的新地址返回 null',
    );
    check(
      pickIwaraViewFor(
              staleUrl: views.first,
              freshViews: views) ==
          null,
      '地址没变返回 null',
    );
  }

  stdout.writeln('=== 4. 源码层面：iwara 过期重取已迁入通用取址器 ===');
  final pp = read('lib/ui/player_page.dart');
  final refresher = read('lib/services/media_url_refresh.dart');
  check(refresher.contains('class IwaraUrlResolver') &&
          refresher.contains('canHandle(MediaSource source)'),
      '通用取址器内置 iwara 配方（0.10.7 从播放页迁出）');
  check(refresher.contains('_isIwaraViewUri') &&
          refresher.contains('iwaraVideoIdFromUrl'),
      '用 _isIwaraViewUri + iwaraVideoIdFromUrl 判定');
  check(refresher.contains('api.iwara.tv/video/'), '调 api.iwara.tv/video/<id>');
  check(refresher.contains('iwaraFileUrlFromVideoJson') &&
          refresher.contains('iwaraViewsFromSourcesJson') &&
          refresher.contains('pickIwaraViewFor'),
      '用 iwara 解析三件套');
  check(pp.contains('MediaUrlRefresher.instance.refresh('),
      'player_page 经 MediaUrlRefresher 走统一换址（不再写站点逻辑）');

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
