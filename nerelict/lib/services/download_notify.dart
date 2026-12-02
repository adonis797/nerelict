import 'package:flutter/services.dart';

/// 下载完成通知的 Dart 侧封装。
///
/// 原生侧是一个独立渠道（`nerelict_downloads`）：与播放器的媒体通知分开，
/// 用户可以在系统设置里单独关掉「下载完成」而不影响通知栏播放控制。
///
/// 这里只做三件事：权限、发一条汇总通知、把「用户点了通知」转回界面。
/// 文案里**不出现路径与地址**——通知会出现在锁屏上。
class DownloadNotify {
  DownloadNotify._() {
    _channel.setMethodCallHandler(_onCall);
  }

  static final DownloadNotify instance = DownloadNotify._();

  /// 与 `MainActivity.NOTIFY_CHANNEL` 同名，两端必须一起改。
  static const MethodChannel _channel = MethodChannel('com.nerelict/notify');

  /// 点击通知要落到下载页：由 `HomeScreen` 挂进来（它持有 Navigator）。
  VoidCallback? onOpenDownloads;

  /// 本次进程里是否已经请求过权限：用户拒绝后不再反复弹，
  /// 每一次下载都弹一次权限框比不发通知更烦人。
  bool _asked = false;

  Future<bool> hasPermission() async {
    try {
      return await _channel.invokeMethod<bool>('permission') ?? false;
    } catch (_) {
      return false;
    }
  }

  /// Android 13+ 首次发通知前申请 `POST_NOTIFICATIONS`。
  ///
  /// 返回值是**申请后**的状态：系统对话框是异步的，这一轮常常还是 false，
  /// 调用方不要把 false 当成「功能坏了」。
  Future<bool> ensurePermission() async {
    if (!_asked) {
      _asked = true;
      try {
        await _channel.invokeMethod<bool>('requestPermission');
      } catch (_) {}
    }
    return hasPermission();
  }

  /// 发一条汇总通知。
  ///
  /// [done] / [failed] 是一批里完成与失败的任务数：多个任务同时结束由
  /// `AppState` 合并成一次调用，通知栏不会被逐条刷。
  Future<void> notifyBatch({required int done, required int failed}) async {
    if (done <= 0 && failed <= 0) return;
    try {
      await _channel.invokeMethod<void>('notify', <String, int>{
        'done': done,
        'failed': failed,
      });
    } catch (_) {
      // 没有通知权限 / 渠道被关：静默降级，不影响下载本身
    }
  }

  Future<void> cancel() async {
    try {
      await _channel.invokeMethod<void>('cancel');
    } catch (_) {}
  }

  Future<dynamic> _onCall(MethodCall call) async {
    if (call.method == 'openDownloads') {
      onOpenDownloads?.call();
    }
    return null;
  }
}
