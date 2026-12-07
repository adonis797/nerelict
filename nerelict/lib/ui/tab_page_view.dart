/// 一个标签的页面视图（0.8.0 抽出）。
///
/// 0.7.x 之前主界面（`browser_tab.dart`）与标签页（`browser_windows_page.dart`）
/// 各写了一份「WebView + 首页 + 错误页 + 浮标」，两边能力还不一样：
/// 主界面的错误卡片有「改用 HTTP」与地址显示，标签页的没有；浮标文案两套。
/// 这一份取两边能力更全的那份统一，两处共用后不会再各改各的。
///
/// 刻意**不含**顶栏与底栏：那两处仍然由调用方按「首页形态 / 网页形态」决定，
/// 这里只负责内容区——顶栏样式在两边差别大（主界面地址栏带返回框、标签页带底部条），
/// 一起抽进来会让这个组件的参数膨胀到难以维护。
library;

import 'package:flutter/material.dart';
import 'package:webview_flutter/webview_flutter.dart';

import '../services/home_actions.dart';
import 'app_theme.dart';
import 'browser_home_view.dart';
import 'neon_progress_bar.dart';

/// 页面内容区：首页 / WebView / 错误卡片 / 视频浮标 / 加载进度。
///
/// [hasPage] 为 false 时画首页（由 UI 层画，不加载远端首页）；
/// 为 true 时画 WebView。错误卡片盖在 WebView 上面。
class TabPageView extends StatelessWidget {
  const TabPageView({
    super.key,
    required this.hasPage,
    required this.controller,
    required this.onOpen,
    this.onAction,
    this.onAddSite,
    this.error,
    this.errorUrl = '',
    this.onRetry,
    this.onRetryHttp,
    this.onHome,
    this.floatEntry,
    this.loading = false,
    this.progress = 1,
    this.repaintKey,
    this.placeholder,
  });

  /// 是否已经打开过网址。false 时画首页。
  final bool hasPage;

  /// 这个标签的 WebView 控制器。
  final WebViewController controller;

  /// 首页搜索框 / 联想候选提交：打开一个地址或搜索词。
  final void Function(String) onOpen;

  /// 首页「常用功能」宫格的动作。
  final void Function(HomeActionId id)? onAction;

  /// 首页「常用站点」的空状态入口。
  final VoidCallback? onAddSite;

  /// 主框架加载失败的提示；为 null 时不盖错误卡片。
  final String? error;

  /// 失败的那个地址（显示在卡片上，也用来判断能不能「改用 HTTP」）。
  final String errorUrl;

  final VoidCallback? onRetry;
  final VoidCallback? onRetryHttp;
  final VoidCallback? onHome;

  /// 长按 `<video>` 后出现的浮标；为 null 时不显示。
  final Widget? floatEntry;

  /// 是否正在加载（决定进度条可见性）。
  final bool loading;
  final double progress;

  /// 缩略图截图用的重绘边界（标签页总览要，根路由不需要）。
  final GlobalKey? repaintKey;

  /// `hasPage` 为 true 且还没有 WebView 时垫在下面的内容。
  final Widget? placeholder;

  @override
  Widget build(BuildContext context) {
    final p = paletteOf(context);
    Widget content;
    if (!hasPage) {
      content = BrowserHomeView(
        onOpen: onOpen,
        onAction: onAction,
        onAddSite: onAddSite,
      );
    } else {
      content = Stack(
        children: <Widget>[
          WebViewWidget(controller: controller),
          if (placeholder != null) placeholder!,
          if (floatEntry != null)
            Positioned(
              right: 14,
              bottom: 18,
              child: floatEntry!,
            ),
          // 加载失败：用应用自己的错误卡片盖住 WebView 的错误页。
          // WebView 的错误页只有一行 `net::ERR_*`，没有重试入口，
          // 用户只能手动点地址栏——这正是「网页打不开」的体感来源。
          if (error != null)
            Positioned.fill(
              child: TabLoadErrorCard(
                palette: p,
                url: errorUrl,
                message: error!,
                onRetry: onRetry,
                onRetryHttp: onRetryHttp,
                onHome: onHome,
              ),
            ),
        ],
      );
    }

    final stacked = Stack(
      children: <Widget>[
        content,
        // 赛博朋克霓虹加载进度：浮在内容顶部，不占布局高度
        Positioned(
          top: -2,
          left: 0,
          right: 0,
          child: IgnorePointer(
            child: NeonProgressBar(
              value: loading ? (progress <= 0 ? null : progress) : 1,
              visible: loading,
            ),
          ),
        ),
      ],
    );

    final key = repaintKey;
    if (key == null) return stacked;
    return RepaintBoundary(key: key, child: stacked);
  }
}

/// 加载失败的卡片：重试 / 改用 HTTP / 回到首页。
///
/// 合并自主界面的 `_LoadErrorCard`（能力更全：显示地址、支持改用 HTTP）
/// 与标签页的 `_WindowErrorView`（只有重试与换地址）。
class TabLoadErrorCard extends StatelessWidget {
  const TabLoadErrorCard({
    super.key,
    required this.palette,
    required this.message,
    required this.url,
    this.onRetry,
    this.onRetryHttp,
    this.onHome,
  });

  final AppPalette palette;
  final String message;
  final String url;

  final VoidCallback? onRetry;

  /// 仅在 https 地址时提供：部分站点 / 网络下 https 握手被掐，http 反而能开。
  final VoidCallback? onRetryHttp;
  final VoidCallback? onHome;

  @override
  Widget build(BuildContext context) {
    final p = palette;
    return ColoredBox(
      color: p.bg,
      child: Center(
        child: SingleChildScrollView(
          padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 16),
          child: Container(
            padding: const EdgeInsets.fromLTRB(20, 22, 20, 12),
            decoration: BoxDecoration(
              color: p.surface,
              borderRadius: BorderRadius.circular(p.isCyber ? 4 : 16),
              border: Border.all(
                color: p.isCyber ? p.accent.withValues(alpha: 0.45) : p.border,
              ),
            ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                Icon(Icons.wifi_off, size: 30, color: p.textFaint),
                const SizedBox(height: 12),
                Text(
                  '网页打不开',
                  style: TextStyle(
                    fontSize: 15,
                    fontWeight: FontWeight.w600,
                    color: p.text,
                  ),
                ),
                if (url.isNotEmpty) ...<Widget>[
                  const SizedBox(height: 6),
                  Text(
                    url,
                    maxLines: 2,
                    textAlign: TextAlign.center,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: 11, color: p.textFaint),
                  ),
                ],
                const SizedBox(height: 10),
                Text(
                  message,
                  textAlign: TextAlign.center,
                  style: TextStyle(fontSize: 12.5, height: 1.45, color: p.textSub),
                ),
                const SizedBox(height: 18),
                Row(
                  mainAxisSize: MainAxisSize.min,
                  children: <Widget>[
                    if (onRetry != null)
                      FilledButton(
                        onPressed: onRetry,
                        child: const Text('重试'),
                      ),
                    if (onRetryHttp != null) ...<Widget>[
                      const SizedBox(width: 10),
                      OutlinedButton(
                        onPressed: onRetryHttp,
                        child: const Text('改用 HTTP'),
                      ),
                    ],
                  ],
                ),
                if (onHome != null) ...<Widget>[
                  const SizedBox(height: 4),
                  TextButton(
                    onPressed: onHome,
                    child: Text(
                      '回到首页',
                      style: TextStyle(fontSize: 12, color: p.textFaint),
                    ),
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// 长按网页视频后出现的浮标：只提供一个明确的手动接管入口。
///
/// [overlay] 为 true 时表示这条来自「点击后浮层播放」的捕获，
/// 文案换成「浮层视频已捕获」，让用户明白这次不是长按触发的。
class VideoFloatEntry extends StatelessWidget {
  const VideoFloatEntry({
    super.key,
    required this.overlay,
    required this.onOpen,
    required this.onDismiss,
  });

  final bool overlay;
  final VoidCallback onOpen;
  final VoidCallback onDismiss;

  @override
  Widget build(BuildContext context) {
    final p = paletteOf(context);
    return Material(
      color: Colors.transparent,
      elevation: 6,
      borderRadius: BorderRadius.circular(24),
      child: Container(
        decoration: BoxDecoration(
          color: p.isCyber ? p.surfaceAlt : const Color(0xFF172033),
          borderRadius: BorderRadius.circular(24),
          border: Border.all(color: p.accent.withValues(alpha: 0.5)),
        ),
        padding: const EdgeInsets.fromLTRB(12, 7, 6, 7),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            Icon(
              overlay
                  ? Icons.picture_in_picture_alt
                  : Icons.smart_display_outlined,
              size: 17,
              color: p.accent,
            ),
            const SizedBox(width: 7),
            GestureDetector(
              onTap: onOpen,
              child: Text(
                overlay ? '浮层视频已捕获' : '用 Nerelict 打开',
                style: const TextStyle(
                  fontSize: 12,
                  color: Colors.white,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
            const SizedBox(width: 4),
            InkWell(
              customBorder: const CircleBorder(),
              onTap: onDismiss,
              child: const Padding(
                padding: EdgeInsets.all(5),
                child: Icon(Icons.close, size: 14, color: Colors.white54),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
