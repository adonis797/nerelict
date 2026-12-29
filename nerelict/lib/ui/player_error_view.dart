import 'package:flutter/material.dart';

class PlayerErrorCard extends StatelessWidget {
  const PlayerErrorCard({
    super.key,
    required this.message,
    this.onRetry,
    this.onRelayRetry,
    this.compact = false,
  });

  static const int maxMessageChars = 220;

  final String message;
  final Future<void> Function()? onRetry;

  /// 第二动作：经来源页活 WebView 再试一次（WAF / 跨域 / 一次性地址兜底）。
  final Future<void> Function()? onRelayRetry;
  final bool compact;

  String get _visibleMessage => message.length > maxMessageChars
      ? '${message.substring(0, maxMessageChars - 1)}…'
      : message;

  @override
  Widget build(BuildContext context) {
    Widget action(String label, Future<void> Function() tap) => OutlinedButton(
          onPressed: () => tap(),
          style: OutlinedButton.styleFrom(
            minimumSize: const Size(76, 44),
            side: const BorderSide(color: Colors.white24),
            foregroundColor: Colors.white,
            padding: const EdgeInsets.symmetric(horizontal: 12),
          ),
          child: Text(label, style: const TextStyle(fontSize: 11.5)),
        );
    final actions = <Widget>[
      if (onRetry != null) action('重试', onRetry!),
      if (onRelayRetry != null)
        action(compact ? '网页重试' : '用网页方式重试', onRelayRetry!),
    ];
    if (compact) {
      return Padding(
        padding: const EdgeInsets.fromLTRB(8, 4, 8, 6),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Text(
              _visibleMessage,
              textAlign: TextAlign.center,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(color: Colors.white70, fontSize: 9.5),
            ),
            if (actions.isNotEmpty) ...[
              const SizedBox(height: 3),
              Wrap(
                spacing: 6,
                runSpacing: 2,
                alignment: WrapAlignment.center,
                children: <Widget>[
                  for (final button in actions)
                    SizedBox(height: 44, child: button),
                ],
              ),
            ],
          ],
        ),
      );
    }
    return Padding(
      padding: const EdgeInsets.all(10),
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          const Icon(Icons.error_outline, color: Colors.orangeAccent, size: 28),
          const SizedBox(height: 6),
          const Text(
            'Nerelict 无法直接播放该内容',
            style: TextStyle(color: Colors.white, fontSize: 12.5),
          ),
          const SizedBox(height: 4),
          Text(
            _visibleMessage,
            textAlign: TextAlign.center,
            maxLines: 3,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(color: Colors.white60, fontSize: 10),
          ),
          if (actions.isNotEmpty) ...[
            const SizedBox(height: 6),
            Wrap(
              spacing: 8,
              runSpacing: 4,
              alignment: WrapAlignment.center,
              children: <Widget>[
                for (final button in actions)
                  SizedBox(height: 44, child: button),
              ],
            ),
          ],
        ],
      ),
    );
  }
}
