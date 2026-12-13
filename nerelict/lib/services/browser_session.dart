import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:webview_flutter/webview_flutter.dart';

import 'click_sniff.dart';
import 'click_sniff_js.dart';
import 'long_press.dart';
import 'long_press_js.dart';
import 'player_probe_js.dart';
import 'pull_refresh_js.dart';
import 'sniffer_js.dart';
import 'sniff_store.dart';
import 'video_float_js.dart';

/// 一个浏览器窗口的「能力包」：controller + 嗅探状态 + 四个 JS 通道 + 注入。
///
/// 0.5.3 之前这些只有主界面 `browser_tab` 有，多窗口拿到的是一个只会渲染的
/// WebView（没有嗅探、没有浮层播放、没有下载、没有广告拦截）。这一版把它们
/// 抽成每窗口一份：
///
/// - 主界面：`id = 'main'`，`store` 用 `AppState` 里那份（对外行为不变）；
/// - 多窗口：`id = 'w1' / 'w2' …`，每个窗口自己的 [SniffStore]，互不可见。
///
/// 导航、加载状态、历史这些「页面自己的事」仍留在 UI 层：主界面与多窗口的
/// 加载失败处理本来就不同，硬合并会两边都不好用。
class BrowserSession {
  BrowserSession._({
    required this.id,
    required this.controller,
    required this.store,
    required this.handlers,
  });

  final String id;
  final WebViewController controller;
  final SniffStore store;
  final SessionHandlers handlers;

  bool _disposed = false;
  bool _attached = false;

  bool get disposed => _disposed;

  /// 把四个通道挂到一个已经建好的 controller 上。
  ///
  /// [controller] 必须已经设置好 JavaScript 模式与导航委托——这里只管通道与注入，
  /// 不接管导航，避免主界面已经跑通的加载兜底被重写一遍。
  static BrowserSession attach({
    required String id,
    required WebViewController controller,
    required SniffStore store,
    required SessionHandlers handlers,
  }) {
    final session = BrowserSession._(
      id: id,
      controller: controller,
      store: store,
      handlers: handlers,
    );
    session._wire();
    return session;
  }

  void _wire() {
    if (_attached) return;
    _attached = true;
    controller
      ..addJavaScriptChannel(
        'SniffChannel',
        onMessageReceived: (msg) {
          if (_disposed) return;
          if (store.acceptRaw(msg.message)) handlers.onChanged?.call();
        },
      )
      ..addJavaScriptChannel(
        'PlayerChannel',
        onMessageReceived: (msg) {
          if (_disposed) return;
          handlers.onPlayerMessage?.call(msg.message);
        },
      )
      ..addJavaScriptChannel(
        'FloatChannel',
        onMessageReceived: (msg) {
          if (_disposed) return;
          handlers.onFloatMessage?.call(msg.message);
        },
      )
      ..addJavaScriptChannel(
        'ClickChannel',
        onMessageReceived: (msg) => _onClickRaw(msg.message),
      )
      // 0.8.7：下拉刷新。单独一条通道——塞进 ClickChannel 会污染点击归因的状态机
      ..addJavaScriptChannel(
        'PullChannel',
        onMessageReceived: (msg) {
          if (_disposed) return;
          if (msg.message.trim() == 'pull') handlers.onPullRefresh?.call();
        },
      );
  }

  /// 点击通道的分流：`blank` / `attach` 与媒体无关，直接交给宿主，
  /// 不进嗅探列表（也就不会污染「本页资源」）。
  void _onClickRaw(String raw) {
    if (_disposed) return;
    final event = ClickSniffEvent.parse(raw);
    if (event != null) {
      switch (event.type) {
        case ClickEventType.blank:
          handlers.onBlank?.call(event.url);
          return;
        case ClickEventType.attach:
          handlers.onAttach?.call(event.url, event.title);
          return;
        case ClickEventType.longpress:
          // 解析放在纯 Dart 的 long_press.dart：脏消息在这里就被丢掉，
          // 不会进嗅探状态机（也就不会污染「本页资源」或弹出空菜单）
          final press = parseLongPress(raw);
          if (press != null) handlers.onLongPress?.call(press);
          return;
        default:
          break;
      }
    }
    final accepted = store.acceptClick(raw);
    if (accepted != null) handlers.onClickEvent?.call(accepted);
    // 只有 hit / iframe 可能改列表或候选；click / overlay / mse / shield 只是提示，
    // 每点一下都让宿主重建整页（多窗口是整页 setState）没有必要。
    if (accepted != null &&
        (accepted.type == ClickEventType.hit ||
            accepted.type == ClickEventType.iframe)) {
      handlers.onChanged?.call();
    }
  }

  /// 注入嗅探 / 播放守卫 / 浮标脚本；点击捕获只在开关打开时注入。
  Future<void> inject({
    required bool clickCapture,
    bool longPress = true,
  }) async {
    if (_disposed) return;
    // 每支脚本各自包一层 try：某一支在怪页面上抛错，不能把后面的探测 / 浮标 /
    // 点击捕获一起带走（0.5.3 的 `_buildInjectedScript` 就是这么做的，
    // 抽 session 时漏掉了，属于回归）。
    final script = <String>[
      kSniffJs,
      kPlayerProbeJs,
      kVideoFloatJs,
      // 0.8.7：下拉刷新（幂等注入，重复加载只补一次扫描）
      kPullRefreshJs,
      if (clickCapture) kClickSniffJs,
      // 0.7.10：设置里关掉「长按菜单」时**不注入**，长按回到原生行为
      if (longPress) kLongPressJs,
    ].map((s) => 'try{\n$s\n}catch(e){}\n').join();
    try {
      await controller.runJavaScript(script);
    } catch (_) {
      // 页面还没就绪或已经被卸载：下一次 onPageFinished 会再注入一次
    }
  }

  /// 单跑某支脚本（手动嗅探、清遮挡层、回扫等）。
  Future<void> run(String js) async {
    if (_disposed) return;
    try {
      await controller.runJavaScript(js);
    } catch (_) {}
  }

  /// 窗口关闭 / 页面销毁：丢掉本窗口的嗅探状态，通道自然随 controller 释放。
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    store.resetPage();
  }
}

/// 宿主侧要接住的消息。多窗口只接前四个，主界面把点击事件接过去继续处理。
class SessionHandlers {
  const SessionHandlers({
    this.onChanged,
    this.onPlayerMessage,
    this.onFloatMessage,
    this.onClickEvent,
    this.onBlank,
    this.onAttach,
    this.onLongPress,
    this.onPullRefresh,
  });

  /// 嗅探列表变了（新增 / 清空）。主界面靠它触发 `notifyListeners`。
  final VoidCallback? onChanged;

  /// `PlayerChannel`：网页里可播放视频的探测与接管。
  final void Function(String raw)? onPlayerMessage;

  /// `FloatChannel`：网页 `<video>` 长按浮标。
  final void Function(String raw)? onFloatMessage;

  /// 媒体类点击事件（hit / overlay / mse / shield / iframe / click）。
  final void Function(ClickSniffEvent event)? onClickEvent;

  /// `target=_blank` / `window.open`：去开新窗口。
  final void Function(String url)? onBlank;

  /// 附件直链：去下载。
  final void Function(String url, String title)? onAttach;

  /// 长按链接 / 图片（0.7.10）：去弹菜单。
  final void Function(LongPressEvent event)? onLongPress;

  /// `PullChannel`：页面顶部下拉松手，要求刷新（0.8.7）。
  final VoidCallback? onPullRefresh;
}
