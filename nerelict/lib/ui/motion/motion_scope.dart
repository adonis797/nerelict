import 'package:flutter/widgets.dart';

import '../../models/reduce_motion.dart';
import 'motion_tokens.dart';

/// 把“是否减少动效”沿组件树传下去：唯一入口，组件不再各自读 MediaQuery。
class MotionScope extends InheritedWidget {
  const MotionScope({super.key, required this.reduce, required super.child});

  /// 当前是否减少动效（由 `main.dart` 按设置与系统开关解析后传入）。
  final bool reduce;

  /// 按设置三态与系统 `disableAnimations` 解析最终结果。
  static bool resolve(BuildContext context, ReduceMotionMode mode) {
    final system = MediaQuery.maybeDisableAnimationsOf(context) ?? false;
    return resolveReduceMotion(mode: mode, systemDisableAnimations: system);
  }

  static MotionScope? maybeOf(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<MotionScope>();

  /// 没有 [MotionScope] 时退回系统开关，保证独立使用的组件也有正确行为。
  static bool reduceOf(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<MotionScope>()?.reduce ??
      (MediaQuery.maybeDisableAnimationsOf(context) ?? false);

  /// 不注册依赖的即时读取（`didUpdateWidget` 等非 build 场景用）。
  static bool reduceNow(BuildContext context) =>
      context.getInheritedWidgetOfExactType<MotionScope>()?.reduce ?? false;

  /// 按层级取时长；减少动效时返回 [Duration.zero]。
  static Duration duration(BuildContext context, MotionLevel level) =>
      reduceOf(context) ? Duration.zero : MotionTokens.forLevel(level);

  /// 列表错峰的延迟；减少动效时为 0。
  static Duration staggerDelay(BuildContext context, int index) {
    if (reduceOf(context)) return Duration.zero;
    final clamped = index.clamp(0, MotionTokens.staggerMaxItems);
    return MotionTokens.staggerStep * clamped;
  }

  @override
  bool updateShouldNotify(MotionScope oldWidget) => oldWidget.reduce != reduce;
}
