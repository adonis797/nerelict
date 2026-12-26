import 'dart:async';
import 'dart:isolate';

import 'file_index_cache.dart';
import 'file_kinds.dart';
import 'storage_scanner.dart';

/// 后台扫描的最终结果（0.10.2）
class StorageScanOutcome {
  const StorageScanOutcome({
    required this.result,
    required this.scannedAt,
    required this.usedWorker,
    required this.cancelled,
  });

  final StorageScanResult result;
  final DateTime scannedAt;

  /// true 表示确实由后台 Isolate 完成；false 表示回退到当前 isolate
  final bool usedWorker;
  final bool cancelled;
}

/// 一次后台扫描的句柄
class StorageScanJob {
  StorageScanJob._(this._worker, this._job);

  final StorageScanWorker _worker;
  final _PendingScan _job;

  /// 最终结果；取消后也会以 `cancelled = true` 正常完成
  Future<StorageScanOutcome> get result => _job.completer.future;

  /// 请求取消；worker 会在下一个文件 / 目录枚举点停下
  void cancel() => _worker._cancel(_job);
}

/// 长驻后台扫描 Isolate：流式 chunk、取消、单飞，并在 worker 不可用时回退当前 isolate
class StorageScanWorker {
  StorageScanWorker._();

  static final StorageScanWorker instance = StorageScanWorker._();

  Isolate? _isolate;
  ReceivePort? _events;
  SendPort? _toWorker;
  Completer<SendPort>? _ready;
  final Map<int, _PendingScan> _jobs = <int, _PendingScan>{};
  int _nextId = 0;
  bool _closing = false;

  bool get isRunning => _isolate != null;

  /// 发起一轮扫描；调用方拿 [StorageScanJob.result] 等最终结果
  StorageScanJob scan({
    required String root,
    List<String> extraRoots = const <String>[],
    bool includeNoise = false,
    String? cachePath,
    void Function(List<LocalFile> files, List<LocalFile> dirs)? onChunk,
  }) {
    final id = ++_nextId;
    final job = _PendingScan(
      id,
      _ScanArgs(
        root: root,
        extraRoots: List<String>.of(extraRoots),
        includeNoise: includeNoise,
        cachePath: cachePath,
        onChunk: onChunk,
      ),
    );
    _jobs[id] = job;
    unawaited(_dispatch(job));
    return StorageScanJob._(this, job);
  }

  void _cancel(_PendingScan job) {
    if (job.completed) return;
    job.cancelled = true;
    final to = _toWorker;
    if (to != null && !job.directStarted) {
      to.send(<String, Object?>{'type': 'cancel', 'id': job.id});
    }
  }

  Future<void> _dispatch(_PendingScan job) async {
    try {
      final to = await _ensureWorker();
      if (job.completed || job.directStarted) return;
      to.send(<String, Object?>{
        'type': 'scan',
        'id': job.id,
        'root': job.args.root,
        'extraRoots': job.args.extraRoots,
        'includeNoise': job.args.includeNoise,
        'cachePath': job.args.cachePath,
      });
    } catch (_) {
      if (job.completed || job.directStarted) return;
      _jobs.remove(job.id);
      unawaited(_runDirect(job));
    }
  }

  Future<SendPort> _ensureWorker() async {
    final existing = _toWorker;
    if (existing != null) return existing;
    final pendingReady = _ready;
    if (pendingReady != null) {
      return pendingReady.future.timeout(const Duration(seconds: 10));
    }
    _closing = false;
    final ready = Completer<SendPort>();
    _ready = ready;
    final events = ReceivePort('nerelict-scan-events');
    _events = events;
    events.listen(_onEvent);
    try {
      final isolate = await Isolate.spawn<SendPort>(
        _storageScanWorkerEntry,
        events.sendPort,
        errorsAreFatal: false,
        debugName: 'nerelict-storage-scan',
        onExit: events.sendPort,
        onError: events.sendPort,
      );
      _isolate = isolate;
      final port = await ready.future.timeout(const Duration(seconds: 10));
      _toWorker = port;
      return port;
    } catch (e, st) {
      _cleanupWorker('worker start failed: $e', error: e, stack: st);
      rethrow;
    }
  }

  void _onEvent(dynamic msg) {
    if (msg is SendPort) {
      _toWorker = msg;
      final ready = _ready;
      if (ready != null && !ready.isCompleted) ready.complete(msg);
      return;
    }
    if (msg is Map) {
      _handleWorkerMessage(msg);
      return;
    }
    if (msg is List && msg.length >= 2) {
      _handleWorkerDown('worker error: ${msg[0]}');
      return;
    }
    if (msg == null) {
      if (!_closing) _handleWorkerDown('worker exited');
    }
  }

  void _handleWorkerMessage(Map msg) {
    final id = (msg['id'] as num?)?.toInt();
    if (id == null) return;
    final job = _jobs[id];
    if (job == null || job.completed) return;
    switch (msg['type']) {
      case 'chunk':
        if (job.cancelled) return;
        final files = (msg['files'] as List).cast<LocalFile>();
        final dirs = (msg['dirs'] as List).cast<LocalFile>();
        job.args.onChunk?.call(files, dirs);
        return;
      case 'result':
        final result = msg['result'] as StorageScanResult;
        final scannedAt = DateTime.fromMillisecondsSinceEpoch(
          (msg['scannedAtMs'] as num).toInt(),
        );
        _finish(
          job,
          StorageScanOutcome(
            result: result,
            scannedAt: scannedAt,
            usedWorker: true,
            cancelled: msg['cancelled'] == true || job.cancelled,
          ),
        );
        return;
      case 'error':
        _jobs.remove(job.id);
        if (!job.completed && !job.directStarted) {
          unawaited(_runDirect(job));
        }
        return;
    }
  }

  void _handleWorkerDown(String reason) {
    if (_closing) return;
    final pending = _jobs.values.toList();
    _jobs.clear();
    _cleanupWorker(reason);
    for (final job in pending) {
      if (!job.completed && !job.directStarted) {
        unawaited(_runDirect(job));
      }
    }
  }

  void _cleanupWorker(
    String reason, {
    Object? error,
    StackTrace? stack,
  }) {
    final iso = _isolate;
    _isolate = null;
    final events = _events;
    _events = null;
    events?.close();
    _toWorker = null;
    final ready = _ready;
    _ready = null;
    if (ready != null && !ready.isCompleted) {
      ready.completeError(
        StateError(reason),
        error == null ? null : StackTrace.current,
      );
    }
    if (iso != null) {
      iso.kill(priority: Isolate.immediate);
    }
  }

  Future<void> _runDirect(_PendingScan job) async {
    if (job.completed || job.directStarted) return;
    job.directStarted = true;
    try {
      final a = job.args;
      final result = await scanAllStorage(
        root: a.root,
        extraRoots: a.extraRoots,
        includeNoise: a.includeNoise,
        cancel: () => job.cancelled,
        onChunk: a.onChunk == null
            ? null
            : (files, dirs) {
                if (!job.cancelled) a.onChunk!(files, dirs);
              },
      );
      final scannedAt = DateTime.now();
      final cancelled = job.cancelled;
      if (!cancelled && result.complete && a.cachePath != null) {
        try {
          await FileIndexCache.write(
            a.cachePath!,
            CachedFileIndex(
              root: a.root,
              extraRoots: a.extraRoots,
              scannedAt: scannedAt,
              truncated: result.truncated,
              incomplete: !result.complete,
              errors: result.errors,
              files: result.files,
              dirs: result.dirs,
            ),
          );
        } catch (_) {}
      }
      _finish(
        job,
        StorageScanOutcome(
          result: result,
          scannedAt: scannedAt,
          usedWorker: false,
          cancelled: cancelled,
        ),
      );
    } catch (e, st) {
      if (!job.completed) {
        job.completed = true;
        _jobs.remove(job.id);
        job.completer.completeError(e, st);
      }
    }
  }

  void _finish(_PendingScan job, StorageScanOutcome outcome) {
    if (job.completed) return;
    job.completed = true;
    _jobs.remove(job.id);
    job.completer.complete(outcome);
  }

  /// 关闭后台 worker 并释放端口（主要给回归脚本收尾；应用进程内保持常驻）
  Future<void> close() async {
    _closing = true;
    final iso = _isolate;
    final to = _toWorker;
    final pending = _jobs.values.toList();
    _jobs.clear();
    if (to != null) {
      try {
        to.send(<String, Object?>{'type': 'shutdown'});
      } catch (_) {}
    }
    _cleanupWorker('worker closed');
    if (iso != null) {
      try {
        iso.kill(priority: Isolate.beforeNextEvent);
      } catch (_) {}
    }
    for (final job in pending) {
      if (!job.completed) {
        job.completed = true;
        job.completer.completeError(StateError('worker closed'));
      }
    }
    _closing = false;
  }
}

class _PendingScan {
  _PendingScan(this.id, this.args);

  final int id;
  final _ScanArgs args;
  final Completer<StorageScanOutcome> completer = Completer<StorageScanOutcome>();
  bool cancelled = false;
  bool directStarted = false;
  bool completed = false;
}

class _ScanArgs {
  const _ScanArgs({
    required this.root,
    required this.extraRoots,
    required this.includeNoise,
    required this.cachePath,
    required this.onChunk,
  });

  final String root;
  final List<String> extraRoots;
  final bool includeNoise;
  final String? cachePath;
  final void Function(List<LocalFile> files, List<LocalFile> dirs)? onChunk;
}

@pragma('vm:entry-point')
void _storageScanWorkerEntry(SendPort mainSend) {
  final commands = ReceivePort('nerelict-scan-commands');
  mainSend.send(commands.sendPort);
  final cancelled = <int>{};
  var chain = Future<void>.value();

  Future<void> serve(Map msg, SendPort reply) async {
    final id = (msg['id'] as num).toInt();
    final String root = msg['root'] as String? ?? '';
    final extraRoots = <String>[
      for (final e in (msg['extraRoots'] as List? ?? const <Object?>[]))
        if (e is String) e,
    ];
    final includeNoise = msg['includeNoise'] == true;
    final cachePath = msg['cachePath'] as String?;

    if (cancelled.remove(id)) {
      final now = DateTime.now();
      reply.send(<String, Object?>{
        'type': 'result',
        'id': id,
        'result': const StorageScanResult(
          files: <LocalFile>[],
          dirs: <LocalFile>[],
          complete: false,
          truncated: false,
        ),
        'scannedAtMs': now.millisecondsSinceEpoch,
        'cancelled': true,
      });
      return;
    }

    try {
      final result = await scanAllStorage(
        root: root,
        extraRoots: extraRoots,
        includeNoise: includeNoise,
        cancel: () => cancelled.contains(id),
        onChunk: (files, dirs) {
          if (cancelled.contains(id)) return;
          reply.send(<String, Object?>{
            'type': 'chunk',
            'id': id,
            'files': files,
            'dirs': dirs,
          });
        },
      );
      final wasCancelled = cancelled.remove(id);
      final scannedAt = DateTime.now();
      if (!wasCancelled && result.complete && cachePath != null) {
        try {
          await FileIndexCache.write(
            cachePath,
            CachedFileIndex(
              root: root,
              extraRoots: extraRoots,
              scannedAt: scannedAt,
              truncated: result.truncated,
              incomplete: !result.complete,
              errors: result.errors,
              files: result.files,
              dirs: result.dirs,
            ),
          );
        } catch (_) {
          // 缓存写失败不影响扫描结果
        }
      }
      reply.send(<String, Object?>{
        'type': 'result',
        'id': id,
        'result': result,
        'scannedAtMs': scannedAt.millisecondsSinceEpoch,
        'cancelled': wasCancelled,
      });
    } catch (e, st) {
      cancelled.remove(id);
      reply.send(<String, Object?>{
        'type': 'error',
        'id': id,
        'error': '$e',
        'stack': '$st',
      });
    }
  }

  commands.listen((msg) {
    if (msg is! Map) return;
    final type = msg['type'];
    if (type == 'cancel') {
      final id = (msg['id'] as num?)?.toInt();
      if (id != null) cancelled.add(id);
      return;
    }
    if (type == 'scan') {
      final copy = Map<String, Object?>.of(msg.cast<String, Object?>());
      chain = chain.then((_) => serve(copy, mainSend));
      return;
    }
    if (type == 'shutdown') {
      chain.whenComplete(() {
        commands.close();
        Isolate.exit();
      });
    }
  });
}
