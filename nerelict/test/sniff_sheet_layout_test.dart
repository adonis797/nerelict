import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nerelict/services/sniff_store.dart';
import 'package:nerelict/state/app_state.dart';
import 'package:nerelict/ui/sniff_sheet.dart';

/// SniffSheet 在测试里只读取 `clearSniffed`，其余成员用 noSuchMethod 占位，
/// 避免拉起 AppState 的磁盘 / 平台通道初始化。
class _FakeAppState extends ChangeNotifier implements AppState {
  @override
  void clearSniffed() {}

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Ticker extends ChangeNotifier {}

void _request(
  SniffStore store, {
  required String url,
  String kind = 'playlist',
  String formatHint = 'hls',
}) {
  store.acceptRaw(jsonEncode(<String, Object?>{
    'url': url,
    'kind': kind,
    'formatHint': formatHint,
    'from': 'perf',
    'page': 'https://site.example/watch/1',
    'title': '布局测试视频',
  }));
}

void _hit(
  SniffStore store, {
  required String url,
  required int id,
  required String kind,
  required String formatHint,
  required String evidence,
  int overlayScore = 0,
}) {
  store.acceptClick(jsonEncode(<String, Object?>{
    't': 'hit',
    'id': id,
    'url': url,
    'kind': kind,
    'from': 'video',
    'formatHint': formatHint,
    'evidence': evidence,
    'score': overlayScore,
    'page': 'https://site.example/watch/1',
    'title': '布局测试视频',
  }));
}

void main() {
  testWidgets('320dp 窄屏 + 1.3 字号：分类徽标、范围筛选、操作面板不溢出', (tester) async {
    tester.view.physicalSize = const Size(320, 640);
    tester.view.devicePixelRatio = 1;
    addTearDown(() {
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
    });

    final state = _FakeAppState();
    final ticker = _Ticker();
    addTearDown(() {
      state.dispose();
      ticker.dispose();
    });
    final store = SniffStore(label: 'layout');
    const mainUrl = 'https://cdn.example.com/video/main_story.m3u8';
    _request(store, url: mainUrl);
    _hit(
      store,
      url: mainUrl,
      id: 1,
      kind: 'playlist',
      formatHint: 'hls',
      evidence: 'video-play',
      overlayScore: 80,
    );
    _request(
      store,
      url: 'https://cdn.example.com/video/extra_clip.m3u8',
    );
    _request(
      store,
      url: 'https://cdn.example.com/ads/preroll.mp4',
      kind: 'progressive',
      formatHint: 'progressive',
    );
    _request(
      store,
      url: 'https://cdn.example.com/music/background.mp3',
      kind: 'progressive',
      formatHint: 'progressive',
    );

    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData.dark(useMaterial3: true),
        home: Builder(
          builder: (context) => MediaQuery(
            data: MediaQuery.of(context)
                .copyWith(textScaler: const TextScaler.linear(1.3)),
            child: Scaffold(
              body: SniffSheet(
                pageContext: context,
                state: state,
                store: store,
                onPlay: (_) async {},
                onOpenPage: (_) {},
                hasPlayer: false,
                onResniff: () async {},
                ticker: ticker,
                onPlayAll: (_) {},
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    expect(tester.takeException(), isNull);
    expect(find.textContaining('检测到正在播放'), findsWidgets);
    expect(find.text('视频候选'), findsWidgets);
    expect(find.textContaining('extra_clip.m3u8'), findsWidgets);
    expect(find.textContaining('地址命中 路径段 /ads'), findsNothing);

    // 疑似广告默认折叠；点范围后只列广告，而不是重新混进全部。
    await tester.tap(find.text('疑似广告').first);
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.textContaining('地址命中 路径段 /ads'), findsOneWidget);
    expect(find.textContaining('extra_clip.m3u8'), findsNothing);

    // 点条目打开底部操作面板，展示分类依据、完整地址与操作入口。
    await tester.tap(find.textContaining('preroll.mp4').first);
    await tester.pumpAndSettle();
    expect(find.text('资源操作'), findsOneWidget);
    expect(find.textContaining('判定依据：地址命中 路径段 /ads'), findsOneWidget);
    expect(find.text('复制地址'), findsOneWidget);
    expect(find.text('加入下载'), findsOneWidget);
    await tester.tapAt(const Offset(8, 8));
    await tester.pumpAndSettle();

    // 回“全部”后只列非广告；再筛“主要视频”只剩有证据的那一条。
    await tester.tap(find.text('全部').first);
    await tester.pumpAndSettle();
    expect(find.textContaining('extra_clip.m3u8'), findsWidgets);
    expect(find.textContaining('地址命中 路径段 /ads'), findsNothing);

    await tester.tap(find.text('主要视频').first);
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.textContaining('main_story.m3u8'), findsWidgets);
    expect(find.textContaining('extra_clip.m3u8'), findsNothing);
    expect(find.textContaining('background.mp3'), findsNothing);

    await tester.tap(find.textContaining('main_story.m3u8').first);
    await tester.pumpAndSettle();
    expect(find.text('资源操作'), findsOneWidget);
    expect(find.text('判定依据：检测到正在播放'), findsOneWidget);
    expect(find.text('用 Nerelict 播放'), findsOneWidget);
    await tester.tapAt(const Offset(8, 8));
    await tester.pumpAndSettle();
  });
}
