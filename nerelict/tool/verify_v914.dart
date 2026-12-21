// 0.9.14 回归：顶栏快捷图标、⋮ 菜单图标、嗅探资源分类与面板布局接线。
// 纯 Dart，可直接 `dart run tool/verify_v914.dart`，不依赖 Flutter 引擎 / 网络 / 设备。
import 'dart:convert';
import 'dart:io';

import 'package:nerelict/models/media_format_hint.dart';
import 'package:nerelict/models/sniffed_media.dart';
import 'package:nerelict/services/resource_aggregator.dart';
import 'package:nerelict/services/sniff_store.dart';
import 'package:nerelict/services/sniff_verdict.dart';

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

String bodyOf(String src, String needle, int len) {
  final i = src.indexOf(needle);
  return i < 0 ? '' : src.substring(i, (i + len).clamp(0, src.length));
}

SniffedMedia media(
  String url, {
  MediaKind kind = MediaKind.playlist,
  MediaFormatHint? formatHint = MediaFormatHint.hls,
}) =>
    SniffedMedia(
      url: url,
      pageUrl: 'https://site.example/watch/1',
      source: 'perf',
      pageTitle: '测试视频',
      kind: kind,
      formatHint: formatHint,
    );

void main() {
  stdout.writeln('=== 1. 单一候选与多候选的保守判定 ===');
  final single = media('https://cdn.example.com/v/203/master.m3u8');
  var report = buildSniffReport(<SniffedMedia>[single]);
  check(
      report.mainCount == 1 &&
          report.candidateCount == 0 &&
          report.verdictFor(single).isMainVideo &&
          report.verdictFor(single).reason == '当前唯一视频候选',
      '唯一的非广告视频项标“主要视频”（没有证据也不猜别的）');

  final a = media('https://cdn.example.com/a/index.m3u8');
  final b = media('https://cdn.example.com/b/index.m3u8');
  final ad = media('https://cdn.example.com/ads/preroll.m3u8')
    ..markSuspectAd('路径段 /ads');
  report = buildSniffReport(<SniffedMedia>[a, b, ad]);
  check(
      report.mainCount == 0 &&
          report.candidateCount == 2 &&
          report.adCount == 1 &&
          report.otherCount == 0 &&
          report.regularCount == 2,
      '多个无证据候选不猜主要视频，计数为 0 主要 / 2 候选 / 1 广告');
  check(report.verdictFor(a).isCandidate && report.verdictFor(b).isCandidate,
      '无证据候选都标“视频候选”');
  check(
      report.verdictFor(ad).isAd &&
          report.verdictFor(ad).label == '疑似广告' &&
          report.verdictFor(ad).reason.contains('路径段 /ads'),
      '广告标“疑似广告”并带地址判定依据');

  stdout.writeln('=== 2. 播放 / 点击证据与广告优先级 ===');
  final ev1 = media('https://cdn.example.com/e1/index.m3u8');
  final ev2 = media('https://cdn.example.com/e2/index.m3u8');
  final ev3 = media('https://cdn.example.com/e3/index.m3u8');
  check(
      ev1.noteAttribution(
          const ClickAttribution(sessionId: 1, overlayScore: 80)),
      '第一次点击归因带新信息');
  check(
      !ev1.noteAttribution(
          const ClickAttribution(sessionId: 1, overlayScore: 80)),
      '同一会话重复归因不重复算变化');
  check(
      ev1.noteAttribution(const ClickAttribution(
        sessionId: 1,
        overlayScore: 80,
        activePlayback: true,
        playbackEvidence: true,
      )),
      '后到的 activePlayback / playbackEvidence 也触发变化');
  check(ev1.activePlayback && ev1.playbackEvidence, '归因把播放证据写进资源项');
  ev2.noteAttribution(const ClickAttribution(
      sessionId: 2, overlayScore: 0, playbackEvidence: true));
  ev3.noteAttribution(const ClickAttribution(
      sessionId: 3, overlayScore: 0, activePlayback: true));
  report = buildSniffReport(<SniffedMedia>[ev1, ev2, ev3]);
  check(
      report.mainCount == 3 &&
          report.candidateCount == 0 &&
          report.verdictFor(ev1).reason == '检测到正在播放' &&
          report.verdictFor(ev2).reason == '页面内视频播放证据' &&
          report.verdictFor(ev3).reason == '检测到正在播放',
      '同页多个有播放证据的视频可同时标主要视频，并写明依据');

  final clickOnly = media('https://cdn.example.com/c/index.m3u8')
    ..noteAttribution(const ClickAttribution(sessionId: 4, overlayScore: 0));
  final overlay = media('https://cdn.example.com/o/index.m3u8')
    ..noteAttribution(const ClickAttribution(sessionId: 5, overlayScore: 75));
  report = buildSniffReport(<SniffedMedia>[clickOnly, overlay]);
  check(
      report.verdictFor(clickOnly).isMainVideo &&
          report.verdictFor(clickOnly).reason == '点击后捕获' &&
          report.verdictFor(overlay).isMainVideo &&
          report.verdictFor(overlay).reason == '点击后浮层播放',
      '点击捕获 / 浮层播放是主视频证据');

  ad.noteAttribution(const ClickAttribution(
      sessionId: 6, overlayScore: 95, activePlayback: true));
  report = buildSniffReport(<SniffedMedia>[ad, ev1]);
  check(report.verdictFor(ad).isAd && !report.verdictFor(ad).isMainVideo,
      '疑似广告优先级最高：即使有浮层与播放证据也不误标主要视频');

  stdout.writeln('=== 3. 音频 / 分片组 / 聚合与 Store 传播 ===');
  final audio = media('https://cdn.example.com/track.mp3?a=1',
      kind: MediaKind.progressive, formatHint: MediaFormatHint.progressive);
  check(isAudioResource(audio), '按扩展名识别音频（查询参数不影响）');
  check(!isAudioResource(single), 'HLS 视频不是音频');
  final video = media('https://cdn.example.com/movie/index.m3u8');
  report = buildSniffReport(<SniffedMedia>[audio, video]);
  check(
      report.verdictFor(audio).isAuxiliary &&
          report.otherCount == 1 &&
          report.verdictFor(video).isMainVideo,
      '音频归“其他”，不参与主要视频候选；唯一视频仍是主要视频');
  report = buildSniffReport(<SniffedMedia>[audio]);
  check(report.mainCount == 0 && report.otherCount == 1, '只有音频时不误标主要视频');

  final seg = media('https://cdn.example.com/seg/index.ts',
      kind: MediaKind.segmentGroup, formatHint: null);
  report = buildSniffReport(<SniffedMedia>[seg]);
  check(!isAudioResource(seg) && report.verdictFor(seg).isMainVideo,
      '分片组视为视频项，唯一时标主要视频');

  final agg = ResourceAggregator();
  final aggAd = agg
      .accept(
        url: 'https://ads.example.com/preroll/master.m3u8',
        kind: 'playlist',
        page: 'https://site.example/watch/1',
        source: 'perf',
        title: '视频',
        formatHint: MediaFormatHint.hls,
      )
      .item!;
  final aggMain = agg
      .accept(
        url: 'https://cdn.example.com/v/master.m3u8',
        kind: 'playlist',
        page: 'https://site.example/watch/1',
        source: 'perf',
        title: '视频',
        formatHint: MediaFormatHint.hls,
        attribution: const ClickAttribution(
          sessionId: 1,
          overlayScore: 0,
          activePlayback: true,
          playbackEvidence: true,
        ),
      )
      .item!;
  report = buildSniffReport(agg.items);
  check(
      aggAd.suspectAd &&
          report.verdictFor(aggAd).isAd &&
          aggMain.activePlayback &&
          report.verdictFor(aggMain).isMainVideo,
      '聚合层自动标广告，归因的播放证据随资源项进入分类');

  final store = SniffStore(label: 'v914');
  store.acceptClick(jsonEncode(<String, Object?>{
    't': 'hit',
    'id': 3,
    'url': 'https://cdn.example.com/live/stream.mp4',
    'kind': 'progressive',
    'from': 'video',
    'formatHint': 'progressive',
    'evidence': 'video-play',
    'label': 'div.player',
    'page': 'https://site.example/watch/1',
    'title': '直播测试',
  }));
  final stored = store.items.single;
  check(
      stored.activePlayback &&
          stored.playbackEvidence &&
          buildSniffReport(store.items).verdictFor(stored).isMainVideo,
      'SniffStore 从点击 hit 的 evidence=video-play 推导播放证据并标主要视频');

  final domStore = SniffStore(label: 'v914-dom');
  domStore.acceptClick(jsonEncode(<String, Object?>{
    't': 'hit',
    'id': 4,
    'url': 'https://cdn.example.com/watch/ep1.m3u8',
    'kind': 'playlist',
    'from': 'dom',
    'formatHint': 'hls',
    'evidence': 'dom',
    'page': 'https://site.example/watch/1',
    'title': '页面视频',
  }));
  final domItem = domStore.items.single;
  check(
      !domItem.activePlayback &&
          domItem.playbackEvidence &&
          buildSniffReport(domStore.items).verdictFor(domItem).isMainVideo,
      'SniffStore 把 evidence=dom 记为播放证据，不冒称正在播放');

  stdout.writeln('=== 4. 顶栏 / 菜单 / 面板接线 ===');
  final tabs = read('lib/ui/browser_windows_page.dart');
  final homeBar = bodyOf(tabs, 'Widget _buildHomeTopBar(', 2600);
  final addressBar = bodyOf(tabs, 'Widget _buildAddressBar(', 5600);
  final actions = bodyOf(tabs, 'Widget _buildTopActions(', 2400);
  final menu = bodyOf(tabs, 'Widget _buildMoreMenu(', 3400);
  check(
      homeBar.contains('_buildTopActions(p, active)') &&
          addressBar.contains('_buildTopActions(p, active)'),
      '首页顶栏与网页地址栏共用一排收藏 / 下载图标');
  check(
      actions.contains("unfinished > 0 ? '下载任务 · \$unfinished 个未完成' : '下载任务'") &&
          actions.contains('onPressed: _openDownloadTasks') &&
          actions.contains('_toggleFavorite') &&
          actions.contains('Icons.bookmark') &&
          actions.contains('Icons.download_outlined'),
      '收藏本页与下载任务是带 tooltip 的图标按钮，图标随收藏状态变化');
  check(
      !addressBar.contains('_sniffCountOf(') &&
          !addressBar.contains('Icons.bolt'),
      '地址栏右侧的嗅探角标已整个移除');
  check(
      menu.contains('AppMenuIconButton') &&
          menu.contains('AppMenuItem<Object?>'),
      '⋮ 统一走主题化 AppMenu（不是系统 PopupMenuButton）');
  for (final label in <String>['嗅探资源', '历史记录', '书签', '设置', '关闭当前标签']) {
    final i = menu.indexOf("label: '$label'");
    final slice =
        i < 0 ? '' : menu.substring(i, (i + 240).clamp(0, menu.length));
    check(i >= 0 && slice.contains('icon:'), '⋮“$label”前置图标');
  }
  check(
      !menu.contains("value: 'downloads'") &&
          !menu.contains("value: 'favorite'") &&
          menu.contains('trailingText: sniffCount > 0'),
      '⋮ 不再有收藏 / 下载项，嗅探项有结果数角标');

  final sheet = read('lib/ui/sniff_sheet.dart');
  check(
      sheet.contains('buildSniffReport(all)') &&
          sheet.contains('SniffVerdict') &&
          sheet.contains('_SniffRoleBadge'),
      '嗅探面板用纯 Dart 分类给每个条目渲染徽标');
  check(
      sheet.contains('verdict.reason') &&
          sheet.contains('判定依据：'),
      '条目与完整地址弹窗都展示判定依据');
  check(
      sheet.contains('_SniffScope.regular') &&
          sheet.contains('_SniffScope.main') &&
          sheet.contains('_SniffScope.ads') &&
          sheet.contains('_matchesScope(verdict)') &&
          sheet.contains('_selectScope(_SniffScope.ads)'),
      '筛选分“全部（非广告）/ 主要视频 / 疑似广告”三个范围');
  check(
      sheet.contains('SafeArea(') &&
          sheet.contains('Wrap(') &&
          sheet.contains("Text('全部下载 \${items.length}')") &&
          sheet.contains("Text('播放全部 \${items.length} 个')") &&
          sheet.contains("Text(m.isPlayable ? '播放' : '边下边播')"),
      '窄屏布局：SafeArea、批量按钮可换行、单条操作用文字按钮');
  check(
      sheet.contains('showSniffMediaActions(') &&
          sheet.contains('enum SniffMediaAction') &&
          sheet.contains('m.isPlayable || m.needsSegmentDownload'),
      '条目的播放 / 下载能力保持不变，点条目带分类进操作面板');
  check(
      read('lib/models/sniffed_media.dart')
              .contains('bool get activePlayback => _activePlayback;') &&
          read('lib/services/sniff_store.dart')
              .contains("event.evidence == 'video-play'"),
      '模型与 SniffStore 的播放证据链路已接通');

  stdout.writeln('=== 5. 版本与文档 ===');
  check(read('pubspec.yaml').contains('version: 0.9.15+75'),
      'pubspec 版本为 0.9.15+75（跳过中间版本号）');
  check(read('lib/ui/settings_tab.dart').contains("appVersion = '0.9.15'"),
      '设置页版本为 0.9.15');
  final readme = read('README.md');
  check(
      readme.contains('v0.9.14') &&
          readme.contains('主要视频') &&
          readme.contains('疑似广告') &&
          readme.contains('顶栏快捷图标'),
      'README 版本历史 / 功能说明已同步');
  final spec = read('docs/SPECS/v0.9.14-top-actions-sniff-labels.md');
  check(
      spec.contains('0.9.14+74') && spec.contains('## 范围内') && spec.isNotEmpty,
      '0.9.14 规格存在并写有版本与范围');
  check(read('docs/SPECS/README.md').contains('| 0.9.14 | 顶栏快捷图标与嗅探资源标注 |'),
      'SPECS 索引已加 0.9.14 行');

  stdout.writeln();
  if (failures.isEmpty) {
    stdout.writeln('全部通过：$passed 项断言');
  } else {
    stdout.writeln('失败 ${failures.length} 项：');
    for (final f in failures) {
      stdout.writeln(' - $f');
    }
    exitCode = 1;
  }
}
