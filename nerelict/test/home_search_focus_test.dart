import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nerelict/state/history_state.dart';
import 'package:nerelict/state/settings_state.dart';
import 'package:nerelict/state/web_favorites_state.dart';
import 'package:nerelict/ui/widgets/home_search_box.dart';
import 'package:provider/provider.dart';

void _noop(String _) {}

Widget _app({VoidCallback? onOutsideTap}) {
  return MultiProvider(
    providers: <ChangeNotifierProvider<ChangeNotifier>>[
      ChangeNotifierProvider<SettingsState>(create: (_) => SettingsState()),
      ChangeNotifierProvider<WebFavoritesState>(
          create: (_) => WebFavoritesState()),
      ChangeNotifierProvider<HistoryState>(create: (_) => HistoryState()),
    ],
    child: MaterialApp(
      home: Scaffold(
        body: Column(
          children: <Widget>[
            const SizedBox(
              height: 80,
              child: HomeSearchBox(onSubmit: _noop),
            ),
            Expanded(
              child: Center(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: <Widget>[
                    const Text('首页其它区域',
                        key: ValueKey<String>('outside')),
                    TextButton(
                      key: const ValueKey<String>('outsideBtn'),
                      onPressed: onOutsideTap ?? () {},
                      child: const Text('其它按钮'),
                    ),
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
    ),
  );
}

bool _focused(WidgetTester tester) {
  final editable =
      tester.widget<EditableText>(find.byType(EditableText));
  return editable.focusNode.hasFocus;
}

void main() {
  testWidgets('点搜索框之外：收起键盘并取消光标焦点', (tester) async {
    await tester.pumpWidget(_app());
    expect(_focused(tester), isFalse);

    await tester.tap(find.byType(TextField));
    await tester.pump();
    expect(_focused(tester), isTrue);
    expect(tester.testTextInput.isVisible, isTrue);

    await tester.tap(find.byKey(const ValueKey<String>('outside')));
    await tester.pump();
    expect(_focused(tester), isFalse);
    expect(tester.testTextInput.isVisible, isFalse);

    // 再次点击搜索框可以重新进入输入态。
    await tester.tap(find.byType(TextField));
    await tester.pump();
    expect(_focused(tester), isTrue);

    // 输入文字后再点框外：框外收起同样生效。
    await tester.enterText(find.byType(TextField), 'abc');
    await tester.pump();
    expect(_focused(tester), isTrue);
    await tester.tap(find.byKey(const ValueKey<String>('outside')));
    await tester.pump();
    expect(_focused(tester), isFalse);
    expect(tester.testTextInput.isVisible, isFalse);
  });

  testWidgets('点搜索框之外的按钮：按钮照常生效且焦点收起', (tester) async {
    var taps = 0;
    await tester.pumpWidget(_app(onOutsideTap: () => taps++));
    await tester.tap(find.byType(TextField));
    await tester.pump();
    expect(_focused(tester), isTrue);

    await tester.tap(find.byKey(const ValueKey<String>('outsideBtn')));
    await tester.pump();
    expect(taps, 1);
    expect(_focused(tester), isFalse);
    expect(tester.testTextInput.isVisible, isFalse);
  });

  testWidgets('点搜索框内部：保持焦点，不触发框外收起', (tester) async {
    await tester.pumpWidget(_app());
    await tester.tap(find.byType(TextField));
    await tester.pump();
    expect(_focused(tester), isTrue);

    await tester.tap(find.byType(TextField));
    await tester.pump();
    expect(_focused(tester), isTrue);
    expect(tester.testTextInput.isVisible, isTrue);
  });
}
