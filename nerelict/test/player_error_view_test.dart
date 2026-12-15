import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nerelict/ui/player_error_view.dart';

void main() {
  testWidgets('错误卡优先展示代理诊断并可重试', (tester) async {
    var retries = 0;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          backgroundColor: Colors.black,
          body: SizedBox(
            height: 180,
            child: PlayerErrorCard(
              message: '代理回源 403 text/html（cdn.example.com/vod/index.m3u8）'
                  '（已回退直连仍失败） · 视频源打不开',
              onRetry: () async => retries++,
            ),
          ),
        ),
      ),
    );
    expect(find.textContaining('代理回源 403 text/html'), findsOneWidget);
    expect(find.text('重试'), findsOneWidget);
    await tester.tap(find.text('重试'));
    await tester.pump();
    expect(retries, 1);
  });

  testWidgets('迷你小窗错误卡在 212dp 宽度内不溢出', (tester) async {
    await tester.binding.setSurfaceSize(const Size(212, 150));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          backgroundColor: Colors.black,
          body: SizedBox(
            width: 212,
            height: 150,
            child: PlayerErrorCard(
              compact: true,
              message: '代理回源 超时（cdn.example.com/vod/segments/0001.ts）'
                  '（已回退直连仍失败） · 视频源打不开',
              onRetry: () async {},
            ),
          ),
        ),
      ),
    );
    expect(tester.takeException(), isNull);
    expect(find.text('重试'), findsOneWidget);
  });
}
