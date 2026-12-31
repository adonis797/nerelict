import 'package:flutter/animation.dart';

/// 动效层级：反馈先于动画到达，任何单个动画不超过 400ms。
enum MotionLevel { micro, component, scene }

/// 0.11.1 Motion 基础层令牌：三套主题共用同一套节奏。
///
/// 只动画 `transform` / `opacity` / 颜色 / 圆角；时长与曲线不散落在页面里。
class MotionTokens {
  MotionTokens._();

  // 时长（毫秒）
  static const int microMs = 120;
  static const int componentMs = 220;
  static const int sceneMs = 320;
  static const int pressMs = 90;
  static const int progressMs = 180;

  static const Duration micro = Duration(milliseconds: microMs);
  static const Duration component = Duration(milliseconds: componentMs);
  static const Duration scene = Duration(milliseconds: sceneMs);
  static const Duration press = Duration(milliseconds: pressMs);
  static const Duration progress = Duration(milliseconds: progressMs);

  /// 减少动效：瞬时切换。
  static const Duration reduced = Duration.zero;

  /// 错峰与位移
  static const Duration staggerStep = Duration(milliseconds: 16);
  static const int staggerMaxItems = 8;
  static const double entranceOffsetY = 6;
  static const double tabShiftX = 14;
  static const double pressScale = 0.97;

  /// 页面路由的进入 / 退出时长：退出比进入快。
  static const Duration routeEnter = scene;
  static const Duration routeExit = Duration(milliseconds: 240);

  // 曲线
  static const Curve enterCurve = Cubic(0.2, 0, 0, 1);
  static const Curve exitCurve = Cubic(0.4, 0, 1, 1);

  static Duration forLevel(MotionLevel level) => switch (level) {
        MotionLevel.micro => micro,
        MotionLevel.component => component,
        MotionLevel.scene => scene,
      };
}
