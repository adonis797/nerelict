import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nerelict/ui/motion/motion.dart';

class _Counter extends StatefulWidget {
  const _Counter();

  static int builds = 0;

  @override
  State<_Counter> createState() => _CounterState();
}

class _CounterState extends State<_Counter> {
  @override
  Widget build(BuildContext context) {
    _Counter.builds++;
    return const Text('child', textDirection: TextDirection.ltr);
  }
}

void main() {
  testWidgets('MotionTabSwitcher：切标签淡入 + 方向位移，动画帧不重建子树', (tester) async {
    _Counter.builds = 0;
    Widget host(int index, {bool reduce = false}) => MaterialApp(
          home: MotionScope(
            reduce: reduce,
            child: MotionTabSwitcher(
              index: index,
              child: const _Counter(),
            ),
          ),
        );
    Opacity opacity() => tester.widget<Opacity>(find.descendant(
        of: find.byType(MotionTabSwitcher), matching: find.byType(Opacity)));
    Transform transform() => tester.widget<Transform>(find.descendant(
        of: find.byType(MotionTabSwitcher), matching: find.byType(Transform)));

    await tester.pumpWidget(host(0));
    expect(_Counter.builds, 1);
    final stateBefore = tester.state(find.byType(_Counter));
    expect(opacity().opacity, 1.0);

    // 0 → 1：向前切，新页从右侧 12~16px 处淡入。
    await tester.pumpWidget(host(1));
    expect(opacity().opacity, closeTo(0.0, 1e-6));
    expect(transform().transform.getTranslation().x,
        closeTo(MotionTokens.tabShiftX, 1e-6));
    final buildsAtSwitch = _Counter.builds;
    await tester.pump(const Duration(milliseconds: 110));
    expect(opacity().opacity, greaterThan(0.0));
    expect(opacity().opacity, lessThan(1.0));
    expect(_Counter.builds, buildsAtSwitch);
    expect(identical(stateBefore, tester.state(find.byType(_Counter))), isTrue);
    await tester.pumpAndSettle();
    expect(opacity().opacity, 1.0);

    // 1 → 0：往回切，新页从左侧进入。
    await tester.pumpWidget(host(0));
    expect(transform().transform.getTranslation().x,
        closeTo(-MotionTokens.tabShiftX, 1e-6));
    await tester.pumpAndSettle();
    expect(identical(stateBefore, tester.state(find.byType(_Counter))), isTrue);
  });

  testWidgets('MotionTabSwitcher：减少动效直接返回子树，不包动画层', (tester) async {
    _Counter.builds = 0;
    Widget host(int index) => MaterialApp(
          home: MotionScope(
            reduce: true,
            child: MotionTabSwitcher(index: index, child: const _Counter()),
          ),
        );
    await tester.pumpWidget(host(0));
    expect(_Counter.builds, 1);
    expect(
      find.descendant(
          of: find.byType(MotionTabSwitcher), matching: find.byType(Opacity)),
      findsNothing,
    );
    final stateBefore = tester.state(find.byType(_Counter));
    await tester.pumpWidget(host(1));
    expect(
      find.descendant(
          of: find.byType(MotionTabSwitcher), matching: find.byType(Opacity)),
      findsNothing,
    );
    expect(identical(stateBefore, tester.state(find.byType(_Counter))), isTrue);
    expect(_Counter.builds, 1);
  });

  testWidgets('motionPageRoute 按当前 MotionScope 解析减少动效', (tester) async {
    MotionPageRoute<void>? normal;
    MotionPageRoute<void>? reduced;
    await tester.pumpWidget(MaterialApp(
      home: Column(
        children: <Widget>[
          MotionScope(
            reduce: false,
            child: Builder(builder: (context) {
              normal = motionPageRoute<void>(context, (_) => const SizedBox());
              return const SizedBox.shrink();
            }),
          ),
          MotionScope(
            reduce: true,
            child: Builder(builder: (context) {
              reduced = motionPageRoute<void>(context, (_) => const SizedBox());
              return const SizedBox.shrink();
            }),
          ),
        ],
      ),
    ));
    expect(normal, isNotNull);
    expect(reduced, isNotNull);
    expect(normal!.transitionDuration, MotionTokens.routeEnter);
    expect(normal!.reverseTransitionDuration, MotionTokens.routeExit);
    expect(reduced!.transitionDuration, Duration.zero);
    expect(reduced!.reverseTransitionDuration, Duration.zero);
  });
}
