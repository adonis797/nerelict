import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nerelict/models/reduce_motion.dart';
import 'package:nerelict/state/settings_state.dart';
import 'package:nerelict/ui/motion/motion.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 记录 build 次数：验证动画帧不会重建子树。
class _BuildCounter extends StatefulWidget {
  const _BuildCounter();

  static int builds = 0;

  @override
  State<_BuildCounter> createState() => _BuildCounterState();
}

class _BuildCounterState extends State<_BuildCounter> {
  @override
  Widget build(BuildContext context) {
    _BuildCounter.builds++;
    return const Text('child', textDirection: TextDirection.ltr);
  }
}

Widget _host(Widget child, {bool reduce = false}) {
  return MaterialApp(
    home: MotionScope(
      reduce: reduce,
      child: Scaffold(body: Center(child: child)),
    ),
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('令牌与三态解析', () {
    test('三态存储值往返，非法值回退跟随系统', () {
      expect(ReduceMotionModeX.fromStorage(null), ReduceMotionMode.system);
      expect(ReduceMotionModeX.fromStorage('bogus'), ReduceMotionMode.system);
      expect(ReduceMotionModeX.fromStorage('system'), ReduceMotionMode.system);
      expect(ReduceMotionModeX.fromStorage('always'), ReduceMotionMode.always);
      expect(ReduceMotionModeX.fromStorage('off'), ReduceMotionMode.off);
      for (final mode in ReduceMotionMode.values) {
        expect(ReduceMotionModeX.fromStorage(mode.storageValue), mode);
      }
    });

    test('三态与系统开关的合成结果', () {
      expect(
        resolveReduceMotion(
            mode: ReduceMotionMode.system, systemDisableAnimations: true),
        isTrue,
      );
      expect(
        resolveReduceMotion(
            mode: ReduceMotionMode.system, systemDisableAnimations: false),
        isFalse,
      );
      expect(
        resolveReduceMotion(
            mode: ReduceMotionMode.always, systemDisableAnimations: false),
        isTrue,
      );
      expect(
        resolveReduceMotion(
            mode: ReduceMotionMode.off, systemDisableAnimations: true),
        isFalse,
      );
    });

    test('令牌映射：层级时长、曲线上限与减少动效为 0', () {
      expect(MotionTokens.forLevel(MotionLevel.micro), MotionTokens.micro);
      expect(MotionTokens.forLevel(MotionLevel.component),
          MotionTokens.component);
      expect(MotionTokens.forLevel(MotionLevel.scene), MotionTokens.scene);
      expect(MotionTokens.microMs, lessThanOrEqualTo(150));
      expect(MotionTokens.sceneMs, lessThanOrEqualTo(400));
      expect(MotionTokens.pressMs, 90);
      expect(MotionTokens.progressMs, 180);
      expect(MotionTokens.staggerStep.inMilliseconds, inInclusiveRange(16, 24));
      expect(MotionTokens.reduced, Duration.zero);
      expect(MotionTokens.pressScale, 0.97);
    });
  });

  group('MotionScope', () {
    testWidgets('减少动效：时长与错峰都为 0', (tester) async {
      late bool reduce;
      late Duration micro;
      late Duration stagger;
      await tester.pumpWidget(MaterialApp(
        home: MotionScope(
          reduce: true,
          child: Builder(builder: (context) {
            reduce = MotionScope.reduceOf(context);
            micro = MotionScope.duration(context, MotionLevel.micro);
            stagger = MotionScope.staggerDelay(context, 3);
            return const SizedBox.shrink();
          }),
        ),
      ));
      expect(reduce, isTrue);
      expect(micro, Duration.zero);
      expect(stagger, Duration.zero);
    });

    testWidgets('正常动效：按层级取时长，错峰有上限', (tester) async {
      late Duration micro;
      late Duration stagger3;
      late Duration staggerOver;
      await tester.pumpWidget(MaterialApp(
        home: MotionScope(
          reduce: false,
          child: Builder(builder: (context) {
            micro = MotionScope.duration(context, MotionLevel.micro);
            stagger3 = MotionScope.staggerDelay(context, 3);
            staggerOver = MotionScope.staggerDelay(context, 99);
            return const SizedBox.shrink();
          }),
        ),
      ));
      expect(micro, MotionTokens.micro);
      expect(stagger3, MotionTokens.staggerStep * 3);
      expect(staggerOver, MotionTokens.staggerStep * MotionTokens.staggerMaxItems);
    });

    testWidgets('没有 MotionScope 时回退系统 disableAnimations', (tester) async {
      late bool reduce;
      await tester.pumpWidget(MediaQuery(
        data: const MediaQueryData(disableAnimations: true),
        child: Builder(builder: (context) {
          reduce = MotionScope.reduceOf(context);
          return const SizedBox.shrink();
        }),
      ));
      expect(reduce, isTrue);
    });
  });

  group('MotionPressable', () {
    testWidgets('按下缩放 0.97，松手恢复并触发点击', (tester) async {
      var taps = 0;
      await tester.pumpWidget(_host(MotionPressable(
        onTap: () => taps++,
        child: const SizedBox(key: ValueKey<String>('p'), width: 100, height: 40),
      )));
      final gesture = await tester
          .startGesture(tester.getCenter(find.byKey(const ValueKey<String>('p'))));
      await tester.pump();
      expect(
        tester.widget<AnimatedScale>(find.byType(AnimatedScale)).scale,
        MotionTokens.pressScale,
      );
      await tester.pump(const Duration(milliseconds: 100));
      await gesture.up();
      await tester.pump(const Duration(milliseconds: 100));
      expect(tester.widget<AnimatedScale>(find.byType(AnimatedScale)).scale, 1.0);
      expect(taps, 1);
    });

    testWidgets('减少动效：不包动画层，点击仍然生效', (tester) async {
      var taps = 0;
      await tester.pumpWidget(_host(
        MotionPressable(
          onTap: () => taps++,
          child: const SizedBox(
              key: ValueKey<String>('p2'), width: 100, height: 40),
        ),
        reduce: true,
      ));
      expect(find.byType(AnimatedScale), findsNothing);
      await tester.tap(find.byKey(const ValueKey<String>('p2')));
      expect(taps, 1);
    });
  });

  group('StaggeredAppear', () {
    testWidgets('首次出现淡入 + 上移，结束后保持，且不重建子树', (tester) async {
      _BuildCounter.builds = 0;
      await tester.pumpWidget(_host(const StaggeredAppear(child: _BuildCounter())));
      expect(_BuildCounter.builds, 1);
      Opacity opacity() => tester.widget<Opacity>(find.descendant(
          of: find.byType(StaggeredAppear), matching: find.byType(Opacity)));
      expect(opacity().opacity, 0.0);
      await tester.pump(const Duration(milliseconds: 110));
      final mid = opacity().opacity;
      expect(mid, greaterThan(0.0));
      expect(mid, lessThan(1.0));
      expect(_BuildCounter.builds, 1);
      await tester.pumpAndSettle();
      expect(opacity().opacity, 1.0);
      expect(_BuildCounter.builds, 1);
      // 父级重建不重播（同一 State）。
      await tester.pumpWidget(_host(const StaggeredAppear(child: _BuildCounter())));
      expect(opacity().opacity, 1.0);
    });

    testWidgets('错峰：延迟期间保持透明', (tester) async {
      await tester.pumpWidget(_host(
        const StaggeredAppear(index: 2, child: SizedBox(width: 10, height: 10)),
      ));
      Opacity opacity() => tester.widget<Opacity>(find.descendant(
          of: find.byType(StaggeredAppear), matching: find.byType(Opacity)));
      expect(opacity().opacity, 0.0);
      await tester.pump(const Duration(milliseconds: 32));
      expect(opacity().opacity, 0.0);
      await tester.pumpAndSettle();
      expect(opacity().opacity, 1.0);
    });

    testWidgets('减少动效：直接返回子树，无动画层', (tester) async {
      _BuildCounter.builds = 0;
      await tester.pumpWidget(
          _host(const StaggeredAppear(child: _BuildCounter()), reduce: true));
      expect(_BuildCounter.builds, 1);
      expect(
        find.descendant(
            of: find.byType(StaggeredAppear), matching: find.byType(Opacity)),
        findsNothing,
      );
    });
  });

  group('SmoothProgressBuilder', () {
    testWidgets('数值变化时平滑追值', (tester) async {
      double seen = -1;
      Widget build(double v) => _host(SmoothProgressBuilder(
            value: v,
            builder: (context, value, child) {
              seen = value;
              return Text('$value', textDirection: TextDirection.ltr);
            },
          ));
      await tester.pumpWidget(build(0.2));
      expect(seen, closeTo(0.2, 1e-9));
      await tester.pumpWidget(build(0.8));
      await tester.pump(const Duration(milliseconds: 90));
      expect(seen, greaterThan(0.2));
      expect(seen, lessThan(0.8));
      await tester.pumpAndSettle();
      expect(seen, closeTo(0.8, 1e-9));
    });

    testWidgets('减少动效：直接到目标值', (tester) async {
      double seen = -1;
      Widget build(double v) => _host(
            SmoothProgressBuilder(
              value: v,
              builder: (context, value, child) {
                seen = value;
                return Text('$value', textDirection: TextDirection.ltr);
              },
            ),
            reduce: true,
          );
      await tester.pumpWidget(build(0.3));
      expect(seen, closeTo(0.3, 1e-9));
      await tester.pumpWidget(build(0.9));
      await tester.pump();
      expect(seen, closeTo(0.9, 1e-9));
    });
  });

  group('AnimatedValueText', () {
    testWidgets('正常动效使用 AnimatedSwitcher，减少动效直接换字', (tester) async {
      await tester.pumpWidget(_host(const AnimatedValueText('下载中')));
      expect(find.byType(AnimatedSwitcher), findsOneWidget);
      await tester.pumpWidget(_host(const AnimatedValueText('完成')));
      await tester.pumpAndSettle();
      expect(find.text('完成'), findsOneWidget);
      expect(find.text('下载中'), findsNothing);

      await tester.pumpWidget(_host(const AnimatedValueText('下载中'), reduce: true));
      expect(find.byType(AnimatedSwitcher), findsNothing);
      expect(find.text('下载中'), findsOneWidget);
    });
  });

  group('MotionPageRoute', () {
    test('减少动效时进入 / 退出时长都是 0，正常按令牌', () {
      final normal = MotionPageRoute<void>(builder: (_) => const SizedBox());
      expect(normal.transitionDuration, MotionTokens.routeEnter);
      expect(normal.reverseTransitionDuration, MotionTokens.routeExit);
      final reduced = MotionPageRoute<void>(
        builder: (_) => const SizedBox(),
        reduceMotion: true,
      );
      expect(reduced.transitionDuration, Duration.zero);
      expect(reduced.reverseTransitionDuration, Duration.zero);
    });

    testWidgets('MotionTransitions 减少动效时直接返回子树', (tester) async {
      const child = SizedBox(key: ValueKey<String>('x'));
      final reduced = MotionTransitions.build(
        animation: const AlwaysStoppedAnimation<double>(0.5),
        child: child,
        reduce: true,
      );
      expect(identical(reduced, child), isTrue);
      final normal = MotionTransitions.build(
        animation: const AlwaysStoppedAnimation<double>(0.5),
        child: child,
      );
      expect(normal, isA<FadeTransition>());
    });

    testWidgets('MotionPageRoute 可正常 push 与 pop', (tester) async {
      final navKey = GlobalKey<NavigatorState>();
      await tester.pumpWidget(MaterialApp(
        navigatorKey: navKey,
        home: const Text('home', textDirection: TextDirection.ltr),
      ));
      navKey.currentState!.push(MotionPageRoute<void>(
        builder: (_) => const Text('second', textDirection: TextDirection.ltr),
      ));
      await tester.pumpAndSettle();
      expect(find.text('second'), findsOneWidget);
      navKey.currentState!.pop();
      await tester.pumpAndSettle();
      expect(find.text('home'), findsOneWidget);
    });
  });

  group('SettingsState.reduceMotion', () {
    test('默认跟随系统，修改即时通知并持久化，重载保留', () async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      final settings = SettingsState();
      expect(settings.reduceMotion, ReduceMotionMode.system);
      await settings.load();
      expect(settings.reduceMotion, ReduceMotionMode.system);

      var notified = 0;
      settings.addListener(() => notified++);
      await settings.setReduceMotion(ReduceMotionMode.always);
      expect(settings.reduceMotion, ReduceMotionMode.always);
      expect(notified, 1);
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getString('reduce_motion'), 'always');

      await settings.setReduceMotion(ReduceMotionMode.always);
      expect(notified, 1);

      await settings.setReduceMotion(ReduceMotionMode.off);
      expect(notified, 2);
      expect(prefs.getString('reduce_motion'), 'off');

      final reloaded = SettingsState();
      await reloaded.load();
      expect(reloaded.reduceMotion, ReduceMotionMode.off);
    });

    test('非法存储值回退跟随系统', () async {
      SharedPreferences.setMockInitialValues(
          <String, Object>{'reduce_motion': 'bogus'});
      final settings = SettingsState();
      await settings.load();
      expect(settings.reduceMotion, ReduceMotionMode.system);
    });
  });
}
