import 'dart:async';

import 'package:flutter/services.dart';

/// 原生回源在响应头到达前失败。
///
/// 调用方收到它时还可以回退 `dart:io`。正文开始之后的错误会进入返回的流，
/// 不能用“再发一次请求”掩盖已经写出半截的响应。
class NativeHttpException implements Exception {
  const NativeHttpException(this.code, [this.message = '']);

  final String code;
  final String message;

  @override
  String toString() => 'NativeHttpException($code, $message)';
}

typedef _NativeHeaders = ({
  int status,
  String url,
  Map<String, String> headers,
});

class _NativeStreamRequest {
  _NativeStreamRequest(this.id, this.body) {
    headers.future.then<void>((_) {}, onError: (Object _) {});
  }

  final int id;
  final Completer<_NativeHeaders> headers = Completer<_NativeHeaders>();
  final StreamController<List<int>> body;
}

/// 用 Android 自带 HTTP 栈取字节。
///
/// 动机（实测）：有些站点按 **TLS / HTTP 栈**而不是请求头来识别客户端。
/// 同一个地址、同样只剩 `User-Agent` + `Referer`：
///
/// - ExoPlayer 直连 → 能拿到；
/// - Dart 的 `dart:io`（播放代理、Dio 下载）→ 403。
///
/// 用户侧的观察正好印证：关掉「边下边播缓存」时 HLS 直连能播，开启后改走
/// Dart 代理就播不了。所以下载也改走这条**已经证明能通**的栈。
///
/// 只做最小转发：调用方给什么头就发什么头，不补 Cookie、不补浏览器特征头。
///
/// 0.9.8：播放代理回源也改走这里。`fetchStream` 每个请求只建一条连接：
/// 先回状态与响应头，再边读边发正文；多个请求经同一 EventChannel 用请求号
/// 关联，取消其中一个不会影响其它请求。
class NativeHttp {
  const NativeHttp._();

  static const MethodChannel _channel =
      MethodChannel('com.nerelict/nativehttp');
  static const EventChannel _streamChannel =
      EventChannel('com.nerelict/nativehttp_stream');
  static const Duration _defaultTimeout = Duration(seconds: 40);
  static const int _maxRequestId = 0x7fffffff;

  static final Map<int, _NativeStreamRequest> _requests =
      <int, _NativeStreamRequest>{};
  static StreamSubscription<dynamic>? _streamEvents;
  static int _lastRequestId = 0;

  /// 发一次 GET。返回 `null` 表示通道不可用或请求异常（调用方自行回退）。
  static Future<({int status, Uint8List bytes, String url})?> fetch(
    String url,
    Map<String, String> headers, {
    String? range,
  }) async {
    try {
      final raw = await _channel.invokeMethod<Map<Object?, Object?>>(
        'fetch',
        <String, dynamic>{
          'url': url,
          'headers': headers,
          if (range != null) 'range': range,
        },
      );
      if (raw == null) return null;
      final status = (raw['status'] as num?)?.toInt() ?? 0;
      final body = raw['bytes'];
      final bytes = body is Uint8List
          ? body
          : (body is List<int> ? Uint8List.fromList(body) : Uint8List(0));
      return (
        status: status,
        bytes: bytes,
        url: (raw['url'] as String?) ?? url,
      );
    } on MissingPluginException {
      // 主机端验证脚本没有这个通道
      return null;
    } catch (_) {
      return null;
    }
  }

  /// 单次原生 GET / HEAD，响应体边读边发。
  ///
  /// 返回 `null` 表示通道不可用或响应头到达前失败，调用方应回退 `dart:io`。
  /// 返回记录后正文流若报错，会以 [NativeHttpException] 抛出，调用方不得
  /// 把已开始的响应悄悄重做一遍。
  static Future<
      ({
        int status,
        String url,
        Map<String, String> headers,
        Stream<List<int>> body,
      })?> fetchStream(
    String url,
    Map<String, String> headers, {
    String method = 'GET',
    String? range,
    Duration timeout = _defaultTimeout,
  }) async {
    final normalizedMethod = method.toUpperCase();
    if (normalizedMethod != 'GET' && normalizedMethod != 'HEAD') return null;
    final limit =
        timeout <= Duration.zero ? const Duration(milliseconds: 1) : timeout;
    final requestId = _nextRequestId();
    final body = StreamController<List<int>>(
      onCancel: () => _cancelRequest(requestId, closeBody: false),
    );
    final request = _NativeStreamRequest(requestId, body);
    _requests[requestId] = request;
    _ensureStreamSubscription();
    final elapsed = Stopwatch()..start();
    final timeoutMs = limit.inMilliseconds.clamp(100, 120000).toInt();

    try {
      final started = await _channel.invokeMethod<bool>(
        'startStream',
        <String, dynamic>{
          'id': requestId,
          'url': url,
          'method': normalizedMethod,
          'headers': headers,
          'connectTimeoutMs': timeoutMs,
          'readTimeoutMs': timeoutMs,
          if (range != null) 'range': range,
        },
      ).timeout(_remaining(limit, elapsed));
      if (started != true) {
        await _cancelRequest(requestId);
        return null;
      }
      final responseHeaders = await request.headers.future.timeout(
        _remaining(limit, elapsed),
      );
      return (
        status: responseHeaders.status,
        url: responseHeaders.url.isEmpty ? url : responseHeaders.url,
        headers: responseHeaders.headers,
        body: request.body.stream,
      );
    } on TimeoutException {
      await _cancelRequest(requestId);
      return null;
    } on MissingPluginException {
      await _cancelRequest(requestId);
      return null;
    } catch (_) {
      await _cancelRequest(requestId);
      return null;
    }
  }

  static int _nextRequestId() {
    do {
      _lastRequestId = _lastRequestId >= _maxRequestId ? 1 : _lastRequestId + 1;
    } while (_requests.containsKey(_lastRequestId));
    return _lastRequestId;
  }

  static Duration _remaining(Duration total, Stopwatch elapsed) {
    final left = total - elapsed.elapsed;
    return left.isNegative ? Duration.zero : left;
  }

  static void _ensureStreamSubscription() {
    if (_streamEvents != null) return;
    _streamEvents = _streamChannel.receiveBroadcastStream().listen(
          _onStreamEvent,
          onError: _onStreamError,
          onDone: _onStreamDone,
          cancelOnError: false,
        );
  }

  static void _onStreamEvent(dynamic event) {
    if (event is! Map) return;
    final rawId = event['id'];
    if (rawId is! int) return;
    final request = _requests[rawId];
    if (request == null) return;
    switch (event['type']) {
      case 'headers':
        if (request.headers.isCompleted) return;
        final parsed = <String, String>{};
        final rawHeaders = event['headers'];
        if (rawHeaders is Map) {
          for (final entry in rawHeaders.entries) {
            final key = entry.key?.toString().trim().toLowerCase();
            final value = entry.value?.toString();
            if (key != null && key.isNotEmpty && value != null) {
              parsed[key] = value;
            }
          }
        }
        request.headers.complete((
          status: (event['status'] as num?)?.toInt() ?? 0,
          url: event['url']?.toString() ?? '',
          headers: parsed,
        ));
        return;
      case 'data':
        if (request.body.isClosed) return;
        final rawBytes = event['bytes'];
        if (rawBytes is Uint8List) {
          request.body.add(rawBytes);
        } else if (rawBytes is List<int>) {
          request.body.add(Uint8List.fromList(rawBytes));
        }
        return;
      case 'end':
        _requests.remove(rawId);
        if (!request.headers.isCompleted) {
          request.headers.completeError(
            const NativeHttpException('ended_early'),
          );
        }
        if (!request.body.isClosed) unawaited(request.body.close());
        return;
      case 'error':
        _requests.remove(rawId);
        final failure = NativeHttpException(
          event['code']?.toString() ?? 'io',
          event['message']?.toString() ?? '',
        );
        if (!request.headers.isCompleted) {
          request.headers.completeError(failure);
        } else if (!request.body.isClosed) {
          request.body.addError(failure);
        }
        if (!request.body.isClosed) unawaited(request.body.close());
        return;
    }
  }

  static void _onStreamError(Object error, StackTrace stackTrace) {
    _failAllRequests(const NativeHttpException('channel_error'));
  }

  static void _onStreamDone() {
    _streamEvents = null;
    _failAllRequests(const NativeHttpException('channel_closed'));
  }

  static void _failAllRequests(NativeHttpException failure) {
    final pending = _requests.values.toList(growable: false);
    _requests.clear();
    for (final request in pending) {
      if (!request.headers.isCompleted) {
        request.headers.completeError(failure);
      } else if (!request.body.isClosed) {
        request.body.addError(failure);
      }
      if (!request.body.isClosed) unawaited(request.body.close());
    }
  }

  static Future<void> _cancelRequest(
    int requestId, {
    bool closeBody = true,
  }) async {
    final request = _requests.remove(requestId);
    if (request == null) return;
    if (!request.headers.isCompleted) {
      request.headers.completeError(const NativeHttpException('cancelled'));
    }
    if (closeBody && !request.body.isClosed) {
      unawaited(request.body.close());
    }
    try {
      await _channel.invokeMethod<void>(
        'cancelStream',
        <String, dynamic>{'id': requestId},
      );
    } on MissingPluginException {
      // 主机端验证脚本没有这个通道
    } catch (_) {
      // 通道已断开时原生侧也会随引擎销毁一起释放连接
    }
  }
}
