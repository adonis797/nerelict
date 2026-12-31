import 'package:flutter/widgets.dart';

import 'motion_scope.dart';
import 'motion_tokens.dart';

/// 按钮 / 卡片按压反馈：按下缩放到 0.97（90ms），松手回到 1.0；减少动效时不动。
///
/// 只包裹视觉层，不参与手势竞争：给 `onTap` 时自己接管点击，不给时只监听
/// 指针按下 / 抬起（适合包住已有 `onTap` 的 `ListTile`、`InkWell`）。
class MotionPressable extends StatefulWidget {
  const MotionPressable({
    super.key,
    required this.child,
    this.onTap,
    this.enabled = true,
    this.scale = MotionTokens.pressScale,
  });

  final Widget child;
  final VoidCallback? onTap;
  final bool enabled;
  final double scale;

  @override
  State<MotionPressable> createState() => _MotionPressableState();
}

class _MotionPressableState extends State<MotionPressable> {
  bool _pressed = false;

  void _setPressed(bool value) {
    if (!mounted || !widget.enabled || _pressed == value) return;
    setState(() => _pressed = value);
  }

  @override
  void didUpdateWidget(covariant MotionPressable oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!widget.enabled && _pressed) _pressed = false;
  }

  @override
  Widget build(BuildContext context) {
    final reduce = MotionScope.reduceOf(context);
    final pressing = widget.enabled && _pressed && !reduce;
    Widget child = widget.child;
    if (widget.onTap != null) {
      child = GestureDetector(
        behavior: HitTestBehavior.translucent,
        onTap: widget.enabled ? widget.onTap : null,
        child: child,
      );
    }
    if (reduce) return child;
    // 必须用 translucent：子级 GestureDetector 常是 translucent（命中但返回
    // false），deferToChild 的父 Listener 会因此收不到指针事件。
    return Listener(
      behavior: HitTestBehavior.translucent,
      onPointerDown: widget.enabled ? (_) => _setPressed(true) : null,
      onPointerUp: (_) => _setPressed(false),
      onPointerCancel: (_) => _setPressed(false),
      child: AnimatedScale(
        scale: pressing ? widget.scale : 1.0,
        duration: MotionTokens.press,
        curve: Curves.easeOut,
        child: child,
      ),
    );
  }
}

/// 首次出现：延迟 `index × 16ms`（最多 8 档）后淡入，同时上移 6px；只播一次。
///
/// 只在外层做 `Opacity` + `Transform.translate`，子树通过 `child` 传入，
/// 动画帧不会重建子树（WebView / 播放器表面不受影响）。
class StaggeredAppear extends StatefulWidget {
  const StaggeredAppear({
    super.key,
    required this.child,
    this.index = 0,
    this.offsetY = MotionTokens.entranceOffsetY,
    this.duration = MotionTokens.component,
  });

  final Widget child;
  final int index;
  final double offsetY;
  final Duration duration;

  @override
  State<StaggeredAppear> createState() => _StaggeredAppearState();
}

class _StaggeredAppearState extends State<StaggeredAppear>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller;
  bool _started = false;
  Curve _curve = Curves.linear;

  @override
  void initState() {
    super.initState();
    _controller = AnimationController(vsync: this, duration: widget.duration);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final reduce = MotionScope.reduceOf(context);
    if (_started) {
      if (reduce && _controller.value != 1.0) _controller.value = 1.0;
      return;
    }
    _started = true;
    if (reduce) {
      _controller.value = 1.0;
      return;
    }
    final delay = MotionScope.staggerDelay(context, widget.index);
    final total = delay + widget.duration;
    if (total <= Duration.zero) {
      _controller.value = 1.0;
      return;
    }
    _controller.duration = total;
    final startFraction = delay.inMicroseconds / total.inMicroseconds;
    _curve = Interval(
      startFraction.clamp(0.0, 1.0),
      1.0,
      curve: MotionTokens.enterCurve,
    );
    _controller.forward();
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (MotionScope.reduceOf(context)) return widget.child;
    return AnimatedBuilder(
      animation: _controller,
      child: widget.child,
      builder: (context, child) {
        final t = _curve.transform(_controller.value).clamp(0.0, 1.0);
        return Opacity(
          opacity: t,
          child: Transform.translate(
            offset: Offset(0, widget.offsetY * (1 - t)),
            child: child,
          ),
        );
      },
    );
  }
}

typedef SmoothProgressWidgetBuilder = Widget Function(
  BuildContext context,
  double value,
  Widget? child,
);

/// 进度数值平滑追值（默认 180ms）：数据层仍保持 120ms 节流，这里只做视觉。
///
/// 减少动效时直接跳到目标值；首帧从目标值开始，不做入场动画。
class SmoothProgressBuilder extends StatelessWidget {
  const SmoothProgressBuilder({
    super.key,
    required this.value,
    required this.builder,
    this.child,
    this.duration = MotionTokens.progress,
    this.curve = Curves.easeOut,
  });

  final double value;
  final SmoothProgressWidgetBuilder builder;
  final Widget? child;
  final Duration duration;
  final Curve curve;

  @override
  Widget build(BuildContext context) {
    final reduce = MotionScope.reduceOf(context);
    return TweenAnimationBuilder<double>(
      tween: Tween<double>(end: value),
      duration: reduce ? Duration.zero : duration,
      curve: curve,
      builder: builder,
      child: child,
    );
  }
}

/// 标签切换：活动标签变化时让整层（通常包住 `IndexedStack`）淡入并从切换
/// 方向一侧 12~16px 滑入。子树（WebView / 播放器）不重建、不卸载，只动外层
/// `Opacity` / `Transform`；减少动效时直接返回子树。
class MotionTabSwitcher extends StatefulWidget {
  const MotionTabSwitcher({
    super.key,
    required this.index,
    required this.child,
    this.duration = MotionTokens.component,
  });

  /// 当前活动标签在 `IndexedStack` 里的下标，用于判断切换方向。
  final int index;
  final Widget child;
  final Duration duration;

  @override
  State<MotionTabSwitcher> createState() => _MotionTabSwitcherState();
}

class _MotionTabSwitcherState extends State<MotionTabSwitcher>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller;
  double _direction = 1.0;
  int? _lastIndex;

  @override
  void initState() {
    super.initState();
    _controller = AnimationController(
      vsync: this,
      duration: widget.duration,
      value: 1.0,
    );
    _lastIndex = widget.index;
  }

  @override
  void didUpdateWidget(covariant MotionTabSwitcher oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.index == _lastIndex) return;
    final forward = widget.index > (_lastIndex ?? widget.index);
    _lastIndex = widget.index;
    if (MotionScope.reduceNow(context)) {
      _controller.value = 1.0;
      return;
    }
    _direction = forward ? 1.0 : -1.0;
    _controller.duration = widget.duration;
    _controller.forward(from: 0.0);
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (MotionScope.reduceOf(context)) return widget.child;
    return AnimatedBuilder(
      animation: _controller,
      child: widget.child,
      builder: (context, child) {
        final t =
            MotionTokens.enterCurve.transform(_controller.value).clamp(0.0, 1.0);
        return Opacity(
          opacity: t,
          child: Transform.translate(
            offset: Offset(
              _direction * MotionTokens.tabShiftX * (1 - t),
              0,
            ),
            child: child,
          ),
        );
      },
    );
  }
}

/// 状态文案交叉淡入（如「等待 → 下载 → 合并 → 完成」）；减少动效时直接换字。
class AnimatedValueText extends StatelessWidget {
  const AnimatedValueText(
    this.text, {
    super.key,
    this.style,
    this.textAlign,
    this.maxLines,
    this.overflow,
  });

  final String text;
  final TextStyle? style;
  final TextAlign? textAlign;
  final int? maxLines;
  final TextOverflow? overflow;

  @override
  Widget build(BuildContext context) {
    final reduce = MotionScope.reduceOf(context);
    final child = Text(
      text,
      key: ValueKey<String>(text),
      style: style,
      textAlign: textAlign,
      maxLines: maxLines,
      overflow: overflow,
    );
    if (reduce) return child;
    return AnimatedSwitcher(
      duration: MotionTokens.micro,
      switchInCurve: MotionTokens.enterCurve,
      switchOutCurve: MotionTokens.exitCurve,
      layoutBuilder: (currentChild, previousChildren) => Stack(
        alignment: Alignment.centerLeft,
        children: <Widget>[...previousChildren, if (currentChild != null) currentChild],
      ),
      child: child,
    );
  }
}
