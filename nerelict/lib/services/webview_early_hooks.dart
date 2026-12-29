import 'dart:async';

import 'package:flutter/services.dart';

import 'app_log.dart';
import 'sniffer_js.dart';

/// 文档开始注入（Android `WebViewCompat.addDocumentStartJavaScript`）。
///
/// 为什么必须这么早：hls.js 在页面加载早期就会取 m3u8，并把每次请求的
/// 动态签名（如 `x-cdn-auth`）放在请求头里；等 `onPageFinished` 再注入
/// fetch / XHR 包装时，最早那次 m3u8 请求已经结束，只能捕到后续分片的头，
/// 回放时就成了“旧 m3u8 配别的请求的头”。原生侧把 [kSniffJs] 注册到
/// 视图树里所有 WebView 的 document-start 阶段，包装先于页面脚本运行。
///
/// 注意：只对**注册之后的新文档加载**生效；已经加载完的页面需要刷新一次。
class WebViewEarlyHooks {
  const WebViewEarlyHooks._();

  static const MethodChannel _channel =
      MethodChannel('com.nerelict/webview_hooks');

  static bool _loggedUnsupported = false;

  /// 把嗅探脚本注册到当前所有 WebView；WebView 可能还没挂进视图树，
  /// 找不到时短暂重试几次。失败 / 不支持的 ROM 静默降级为原有注入方式。
  static Future<void> install() async {
    for (var attempt = 0; attempt < 4; attempt++) {
      Map<Object?, Object?>? raw;
      try {
        raw = await _channel.invokeMethod<Map<Object?, Object?>>(
          'installDocumentStart',
          <String, dynamic>{'script': kSniffJs},
        );
      } on MissingPluginException {
        return;
      } catch (error) {
        logD('EarlyHook', 'documentStart 调用失败：$error');
        return;
      }
      if (raw == null) return;
      final supported = raw['supported'] == true;
      if (!supported) {
        if (!_loggedUnsupported) {
          _loggedUnsupported = true;
          logD('EarlyHook', '系统 WebView 不支持 document-start 注入，沿用页面加载后注入');
        }
        return;
      }
      final found = (raw['found'] as num?)?.toInt() ?? 0;
      final installed = (raw['installed'] as num?)?.toInt() ?? 0;
      if (found > 0) {
        logD(
          'EarlyHook',
          'documentStart ok found=$found newlyInstalled=$installed'
              '${installed == 0 ? "（已注册过）" : ""}',
        );
        return;
      }
      // WebView 还没挂进视图树（首个平台视图尚未创建），稍后重试。
      await Future<void>.delayed(const Duration(milliseconds: 250));
    }
  }
}
