import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';

import 'app_paths.dart';
import 'file_kinds.dart';
import 'image_thumbnail_key.dart';

/// 相册缩略图磁盘缓存（0.10.6）。
///
/// 原生 BitmapFactory 按 inSampleSize 降采样并处理 EXIF 方向，写 384 边长 JPEG；
/// Dart 侧同键去重、最多 2 个并发生成、失败会话记忆，超过 800 张淘汰最旧。
class ImageThumbnailService {
  ImageThumbnailService._();

  static final ImageThumbnailService instance = ImageThumbnailService._();
  static const MethodChannel _channel = MethodChannel('com.nerelict/media');
  static const int maxConcurrent = 2;
  static const int maxDimension = 384;
  static const int maxCachedFiles = 800;

  final Map<String, Future<String?>> _inflight = <String, Future<String?>>{};
  final Set<String> _failed = <String>{};
  final List<_ImageThumbTask> _queue = <_ImageThumbTask>[];
  int _running = 0;
  Future<String?>? _dirFuture;
  bool _pruned = false;

  Future<String?> thumbnail(LocalFile file) {
    if (file.kind != LocalFileKind.image || file.isDir) {
      return Future<String?>.value();
    }
    final name = imageThumbnailCacheName(
      path: file.path,
      size: file.size,
      modifiedMs: file.modifiedAt.millisecondsSinceEpoch,
    );
    if (_failed.contains(name)) return Future<String?>.value();
    final pending = _inflight[name];
    if (pending != null) return pending;
    final future = _load(file, name);
    _inflight[name] = future;
    future.whenComplete(() => _inflight.remove(name));
    return future;
  }

  Future<String?> _load(LocalFile file, String name) async {
    final dir = await _ensureDir();
    if (dir == null) {
      _failed.add(name);
      return null;
    }
    final outPath = joinPath(dir, name);
    try {
      final existing = File(outPath);
      if (await existing.exists() && await existing.length() > 0) {
        return outPath;
      }
    } catch (_) {}
    final result = await _schedule(file.path, outPath);
    if (result == null) {
      _failed.add(name);
      return null;
    }
    try {
      if (await File(result).length() <= 0) {
        _failed.add(name);
        return null;
      }
    } catch (_) {
      _failed.add(name);
      return null;
    }
    return result;
  }

  Future<String?> _ensureDir() {
    final pending = _dirFuture;
    if (pending != null) return pending;
    final future = _initDir();
    _dirFuture = future;
    return future;
  }

  Future<String?> _initDir() async {
    try {
      final base = await getApplicationSupportDirectory();
      final dir = Directory(joinPath(base.path, 'thumbnails${Platform.pathSeparator}image'));
      await dir.create(recursive: true);
      if (!_pruned) {
        _pruned = true;
        unawaited(_prune(dir));
      }
      return dir.path;
    } catch (_) {
      _dirFuture = null;
      return null;
    }
  }

  Future<void> _prune(Directory dir) async {
    try {
      final files = <File>[];
      await for (final e in dir.list(followLinks: false)) {
        if (e is File && e.path.endsWith('.jpg')) files.add(e);
      }
      if (files.length <= maxCachedFiles) return;
      final entries = <({File file, DateTime mtime})>[];
      for (final f in files) {
        try {
          entries.add((file: f, mtime: await f.lastModified()));
        } catch (_) {}
      }
      entries.sort((a, b) => a.mtime.compareTo(b.mtime));
      final removeCount = entries.length - maxCachedFiles;
      for (var i = 0; i < removeCount; i++) {
        try {
          await entries[i].file.delete();
        } catch (_) {}
      }
    } catch (_) {}
  }

  Future<String?> _schedule(String path, String outPath) {
    final completer = Completer<String?>();
    _queue.add(_ImageThumbTask(path, outPath, completer));
    _pump();
    return completer.future;
  }

  void _pump() {
    while (_running < maxConcurrent && _queue.isNotEmpty) {
      final task = _queue.removeAt(0);
      _running++;
      unawaited(_invokeNative(task.path, task.outPath).then((value) {
        if (!task.completer.isCompleted) task.completer.complete(value);
      }).whenComplete(() {
        _running--;
        _pump();
      }));
    }
  }

  Future<String?> _invokeNative(String path, String outPath) async {
    try {
      return await _channel.invokeMethod<String>(
        'imageThumbnail',
        <String, dynamic>{
          'path': path,
          'outPath': outPath,
          'maxDimension': maxDimension,
        },
      ).timeout(const Duration(seconds: 15));
    } catch (_) {
      return null;
    }
  }
}

class _ImageThumbTask {
  _ImageThumbTask(this.path, this.outPath, this.completer);
  final String path;
  final String outPath;
  final Completer<String?> completer;
}
