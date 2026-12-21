import 'package:flutter/material.dart';

/// 底部面板（`showModalBottomSheet`）当前开着几层（0.9.0）。
///
/// 播放器层在 Navigator **之上**，所以底部面板弹出来时，迷你小窗仍然盖在屏幕上——
/// 默认位置是右下角，正好压住面板自己的按钮（文件管理的“多选”与每行的操作键
/// 实测完全点不到）。播放器层拿不到“有没有面板”这件事，只能由一个全局信号告诉它。
///
/// 用“层数”而不是布尔：面板上还能再叠面板，弹一层关一层时布尔会在第一次 pop 就翻错。
final ValueNotifier<int> bottomSheetDepth = ValueNotifier<int>(0);

/// 挂在 `MaterialApp.navigatorObservers` 上，只数底部面板这一种路由。
class BottomSheetObserver extends NavigatorObserver {
  static bool _isSheet(Route<dynamic>? route) => route is ModalBottomSheetRoute;

  void _bump(int delta) {
    final next = bottomSheetDepth.value + delta;
    bottomSheetDepth.value = next < 0 ? 0 : next;
  }

  @override
  void didPush(Route<dynamic> route, Route<dynamic>? previousRoute) {
    if (_isSheet(route)) _bump(1);
  }

  @override
  void didPop(Route<dynamic> route, Route<dynamic>? previousRoute) {
    if (_isSheet(route)) _bump(-1);
  }

  @override
  void didRemove(Route<dynamic> route, Route<dynamic>? previousRoute) {
    if (_isSheet(route)) _bump(-1);
  }

  @override
  void didReplace({Route<dynamic>? newRoute, Route<dynamic>? oldRoute}) {
    final was = _isSheet(oldRoute);
    final now = _isSheet(newRoute);
    if (was && !now) _bump(-1);
    if (!was && now) _bump(1);
  }
}
