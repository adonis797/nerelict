import 'package:flutter/material.dart';

import 'motion_scope.dart';
import 'motion_tokens.dart';

/// 统一的页面转场：淡入 + 轻微上移（进入 320ms，退出 240ms）。
/// 减少动效时不包任何动画层，瞬时切换。
class MotionTransitions {
  MotionTransitions._();

  static Widget build({
    required Animation<double> animation,
    required Widget child,
    bool reduce = false,
  }) {
    if (reduce) return child;
    final curved = CurvedAnimation(
      parent: animation,
      curve: MotionTokens.enterCurve,
      reverseCurve: MotionTokens.exitCurve,
    );
    final slide = Tween<Offset>(
      begin: const Offset(0, 0.02),
      end: Offset.zero,
    ).animate(curved);
    return FadeTransition(
      opacity: curved,
      child: SlideTransition(position: slide, child: child),
    );
  }
}

/// 页内路由：与 `MotionPageRoute` 对应的统一转场。
///
/// 减少动效在构造时按当前 `MotionScope` 解析：进入 / 退出时长都是 0，
/// 不再等待 300ms 的默认路由时长。
class MotionPageRoute<T> extends PageRouteBuilder<T> {
  MotionPageRoute({
    required WidgetBuilder builder,
    super.settings,
    bool reduceMotion = false,
  }) : super(
          transitionDuration:
              reduceMotion ? Duration.zero : MotionTokens.routeEnter,
          reverseTransitionDuration:
              reduceMotion ? Duration.zero : MotionTokens.routeExit,
          pageBuilder: (context, animation, secondaryAnimation) =>
              builder(context),
          transitionsBuilder: (context, animation, secondaryAnimation, child) =>
              MotionTransitions.build(
            animation: animation,
            child: child,
            reduce: reduceMotion,
          ),
        );
}

/// 以当前 [MotionScope] 解析的“减少动效”标记创建页内路由。
MotionPageRoute<T> motionPageRoute<T>(
  BuildContext context,
  WidgetBuilder builder, {
  RouteSettings? settings,
}) {
  return MotionPageRoute<T>(
    builder: builder,
    settings: settings,
    reduceMotion: MotionScope.reduceOf(context),
  );
}

/// 给 `ThemeData.pageTransitionsTheme` 用的转场：所有 `MaterialPageRoute`
/// 自动走同一套节奏；减少动效时直接返回页面。
class MotionPageTransitionsBuilder extends PageTransitionsBuilder {
  const MotionPageTransitionsBuilder();

  @override
  Widget buildTransitions<T>(
    PageRoute<T> route,
    BuildContext context,
    Animation<double> animation,
    Animation<double> secondaryAnimation,
    Widget child,
  ) {
    final reduce = MotionScope.reduceOf(context);
    return MotionTransitions.build(
      animation: animation,
      child: child,
      reduce: reduce,
    );
  }
}

/// 三套平台共用同一实现，避免 Android / iOS 节奏不一致。
const PageTransitionsTheme kMotionPageTransitionsTheme = PageTransitionsTheme(
  builders: <TargetPlatform, PageTransitionsBuilder>{
    TargetPlatform.android: MotionPageTransitionsBuilder(),
    TargetPlatform.iOS: MotionPageTransitionsBuilder(),
    TargetPlatform.fuchsia: MotionPageTransitionsBuilder(),
    TargetPlatform.linux: MotionPageTransitionsBuilder(),
    TargetPlatform.macOS: MotionPageTransitionsBuilder(),
    TargetPlatform.windows: MotionPageTransitionsBuilder(),
  },
);
