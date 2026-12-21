import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nerelict/models/player_request.dart'
    show PlayerMode, PlayerRequest;
import 'package:nerelict/services/sniff_store.dart';
import 'package:nerelict/state/app_state.dart';
import 'package:nerelict/ui/sniff_sheet.dart';

/// SniffSheet 在测试里只读取 `clearSniffed` / `showToast`，其余成员用
/// noSuchMethod 占位，避免拉起 AppState 的磁盘 / 平台通道初始化。
class _FakeAppState extends ChangeNotifier implements AppState {
  final List<String> toasts = <String>[];

  @override
  void clearSniffed() {}

  @override
  PlayerMode get playerMode => PlayerMode.panel;

  @override
  PlayerRequest? get player => null;

  @override
  void showToast(
    String text, {
    String? actionLabel,
    VoidCallback? onAction,
    Duration? duration,
  }) {
    toasts.add(text);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Ticker extends ChangeNotifier {}

const String _mainUrl = 'https://cdn.example.com/video/main_story.m3u8';
const String _extraUrl = 'https://cdn.example.com/video/extra_clip.m3u8';

void _request(SniffStore store, String url) {
  store.acceptRaw(jsonEncode(<String, Object?>{
    'url': url,
    'kind': 'playlist',
    'formatHint': 'hls',
    'from': 'perf',
    'page': 'https://site.example/watch/1',
    'title': '操作测试视频',
  }));
}

void _hitMain(SniffStore store) {
  store.acceptClick(jsonEncode(<String, Object?>{
    't': 'hit',
    'id': 1,
    'url': _mainUrl,
    'kind': 'playlist',
    'from': 'video',
    'formatHint': 'hls',
    'evidence': 'video-play',
    'score': 80,
    'page': 'https://site.example/watch/1',
    'title': '操作测试视频',
  }));
}

SniffStore _twoVideoStore({bool withHint = false}) {
  final store = SniffStore(label: 'actions');
  _request(store, _mainUrl);
  _hitMain(store);
  _request(store, _extraUrl);
  if (withHint) {
    store.acceptClick(jsonEncode(<String, Object?>{
      't': 'iframe',
      'id': 9,
      'url': 'https://player.example/embed/1',
      'page': 'https://site.example/watch/1',
    }));
  }
  return store;
}

Future<void> _pumpSheet(
  WidgetTester tester, {
  required SniffStore store,
  required _FakeAppState state,
  _Ticker? ticker,
  bool expanded = false,
  VoidCallback? onToggleExpanded,
}) async {
  tester.view.physicalSize = const Size(320, 640);
  tester.view.devicePixelRatio = 1;
  final ownTicker = ticker ?? _Ticker();
  addTearDown(() {
    tester.view.resetPhysicalSize();
    tester.view.resetDevicePixelRatio();
    state.dispose();
    ownTicker.dispose();
  });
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
              ticker: ownTicker,
              onPlayAll: (_) {},
              expanded: expanded,
              onToggleExpanded: onToggleExpanded,
            ),
          ),
        ),
      ),
    ),
  );
  await tester.pump();
}

void _mockClipboard(WidgetTester tester, List<String?> writes) {
  final messenger = tester.binding.defaultBinaryMessenger;
  messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
    if (call.method == 'Clipboard.setData') {
      final args = call.arguments;
      if (args is Map) writes.add(args['text'] as String?);
    }
    return null;
  });
  addTearDown(
    () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
  );
}

void main() {
  testWidgets('空嗅探隐藏搜索 / 筛选，只保留引导与重新嗅探', (tester) async {
    final state = _FakeAppState();
    await _pumpSheet(
      tester,
      store: SniffStore(label: 'empty'),
      state: state,
    );
    expect(tester.takeException(), isNull);
    expect(find.text('嗅探资源'), findsOneWidget);
    expect(find.text('重新嗅探'), findsOneWidget);
    expect(find.text('搜索资源名称或地址'), findsNothing);
    expect(find.text('全部'), findsNothing);
    expect(find.text('主要视频'), findsNothing);
    expect(find.textContaining('全部 0'), findsNothing);
  });

  testWidgets('点条目弹操作面板，复制地址走剪贴板并给提示', (tester) async {
    final state = _FakeAppState();
    final writes = <String?>[];
    _mockClipboard(tester, writes);
    await _pumpSheet(tester, store: _twoVideoStore(), state: state);

    await tester.tap(find.textContaining('main_story.m3u8').first);
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.text('资源操作'), findsOneWidget);
    expect(find.text('判定依据：检测到正在播放'), findsOneWidget);
    expect(find.text('加入下载'), findsOneWidget);
    expect(find.text('用 Nerelict 播放'), findsOneWidget);

    await tester.tap(find.text('复制地址'));
    await tester.pumpAndSettle();
    expect(find.text('资源操作'), findsNothing);
    expect(writes.single, _mainUrl);
    expect(state.toasts.last, '已复制资源地址');
  });

  testWidgets('长按进入多选，可复制所选并退出多选', (tester) async {
    final state = _FakeAppState();
    final writes = <String?>[];
    _mockClipboard(tester, writes);
    await _pumpSheet(tester, store: _twoVideoStore(), state: state);

    await tester.longPress(find.textContaining('extra_clip.m3u8').first);
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.text('已选 1 项'), findsOneWidget);
    expect(find.text('复制所选'), findsOneWidget);
    expect(find.text('下载所选'), findsOneWidget);
    expect(find.byTooltip('退出多选'), findsOneWidget);
    expect(find.text('播放'), findsNothing);

    await tester.tap(find.textContaining('main_story.m3u8').first);
    await tester.pump();
    expect(find.text('已选 2 项'), findsOneWidget);

    await tester.tap(find.text('复制所选'));
    await tester.pumpAndSettle();
    expect(find.text('已选 2 项'), findsNothing);
    expect(find.text('复制所选'), findsNothing);
    expect(state.toasts.last, '已复制 2 个资源地址');
    expect(writes.single, isNotNull);
    final copied = writes.single!.split('\n');
    expect(copied.toSet(), <String>{_mainUrl, _extraUrl});

    // 再次长按进入多选，然后显式退出；单项按钮恢复。
    await tester.longPress(find.textContaining('extra_clip.m3u8').first);
    await tester.pump();
    expect(find.text('已选 1 项'), findsOneWidget);
    await tester.tap(find.byTooltip('退出多选'));
    await tester.pump();
    expect(find.text('已选 1 项'), findsNothing);
    expect(find.text('下载'), findsWidgets);
  });

  testWidgets('全屏按钮回调与跨域提示折叠 / 展开', (tester) async {
    var toggled = 0;
    final state = _FakeAppState();
    await _pumpSheet(
      tester,
      store: _twoVideoStore(withHint: true),
      state: state,
      onToggleExpanded: () => toggled++,
    );
    expect(find.byTooltip('展开到全屏'), findsOneWidget);
    await tester.tap(find.byTooltip('展开到全屏'));
    await tester.pump();
    expect(toggled, 1);

    expect(find.text('跨域播放器 1 个'), findsOneWidget);
    expect(find.textContaining('player.example'), findsNothing);
    await tester.tap(find.text('跨域播放器 1 个'));
    await tester.pump();
    expect(find.textContaining('player.example'), findsOneWidget);
  });

  testWidgets('showSniffedSheet 的 82% ↔ 95% 全屏切换生效', (tester) async {
    tester.view.physicalSize = const Size(320, 640);
    tester.view.devicePixelRatio = 1;
    final state = _FakeAppState();
    final ticker = _Ticker();
    addTearDown(() {
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
      state.dispose();
      ticker.dispose();
    });
    final store = _twoVideoStore();
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData.dark(useMaterial3: true),
        home: Builder(
          builder: (context) => Scaffold(
            body: Center(
              child: FilledButton(
                onPressed: () async {
                  await showSniffedSheet(
                    context,
                    state,
                    store,
                    (_) async {},
                    onOpenPage: (_) {},
                    onResniff: () async {},
                    ticker: ticker,
                    onPlayAll: (_) {},
                  );
                },
                child: const Text('打开嗅探'),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('打开嗅探'));
    await tester.pumpAndSettle();
    FractionallySizedBox box() => tester.widget<FractionallySizedBox>(
          find.byType(FractionallySizedBox).last,
        );
    expect(box().heightFactor, 0.82);
    await tester.tap(find.byTooltip('展开到全屏'));
    await tester.pumpAndSettle();
    expect(box().heightFactor, 0.95);
    expect(find.byTooltip('恢复默认高度'), findsOneWidget);
    await tester.tap(find.byTooltip('恢复默认高度'));
    await tester.pumpAndSettle();
    expect(box().heightFactor, 0.82);
    expect(find.byTooltip('展开到全屏'), findsOneWidget);
  });
}
