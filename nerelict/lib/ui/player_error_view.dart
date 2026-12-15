import 'package:flutter/material.dart';

class PlayerErrorCard extends StatelessWidget {
  const PlayerErrorCard({
    super.key,
    required this.message,
    this.onRetry,
    this.compact = false,
  });

  static const int maxMessageChars = 220;

  final String message;
  final Future<void> Function()? onRetry;
  final bool compact;

  String get _visibleMessage => message.length > maxMessageChars
      ? '${message.substring(0, maxMessageChars - 1)}…'
      : message;

  @override
  Widget build(BuildContext context) {
    final retry = onRetry == null
        ? null
        : OutlinedButton(
            onPressed: () => onRetry!(),
            style: OutlinedButton.styleFrom(
              minimumSize: const Size(76, 44),
              side: const BorderSide(color: Colors.white24),
              foregroundColor: Colors.white,
              padding: const EdgeInsets.symmetric(horizontal: 16),
            ),
            child: const Text('重试', style: TextStyle(fontSize: 11.5)),
          );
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
            if (retry != null) ...[
              const SizedBox(height: 3),
              SizedBox(height: 44, child: retry),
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
          if (retry != null) ...[
            const SizedBox(height: 6),
            SizedBox(height: 44, child: retry),
          ],
        ],
      ),
    );
  }
}
