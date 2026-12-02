import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart' show AppLifecycleListener;
import 'package:path_provider/path_provider.dart';

import 'app_paths.dart';
import 'local_media_scanner.dart' show appDownloadDir;
import 'share_policy.dart';

/// 一次分享的准备工作：判定走直传还是复制。
class FileSharePlan {
  const FileSharePlan({
    required this.sourcePath,
    required this.name,
    required this.bytes,
    required this.route,
  });

  final String sourcePath;
  final String name;
  final int bytes;
  final ShareRoute route;

  /// 需要用户先确认体积（只有走复制且超过 300 MB 时才为真）。
  bool get needsConfirm => shareNeedsSizeConfirm(bytes: bytes, route: route);
}

/// 分享结果，文案直接给界面用。
class FileShareResult {
  const FileShareResult(this.ok, this.message);

  final bool ok;
  final String message;
}

/// 把本地文件交给系统的分享面板（`ACTION_SEND`）。
///
/// 文件身份用 `FileProvider` 的 `content://`，**不暴露 file:// 路径**；
/// 声明目录之外的文件先复制到 `cache/shared` 再分享，副本在用户回到应用后清理
/// （立即删会把还在读取的接收方打断）。没有新依赖，也不额外申请权限。
class FileShare {
  const FileShare._();

  /// 与 `MainActivity.configureExternalChannel` 同名，两端必须一起改。
  static const MethodChannel _channel = MethodChannel('com.nerelict/external');

  /// 与 `file_paths.xml` 的 `cache-path name="shared"` 一致。
  static const String sharedDirName = 'shared';

  /// 临时副本前缀：清理只碰自己造的文件。
  static const String copyPrefix = 'share_';

  /// 已经发出去、等用户回来再删的副本。
  static final List<String> _pendingCopies = <String>[];

  static AppLifecycleListener? _lifecycle;

  /// 判定路径与体积，不做任何写操作。
  static Future<FileSharePlan?> plan(String path, {int? size}) async {
    try {
      final file = File(path);
      if (!await file.exists()) return null;
      final bytes = size ?? await file.length();
      final name = path.split(RegExp(r'[/\\]')).last;
      final route = shareRouteFor(
        path: path,
        declaredRoots: await declaredRoots(),
      );
      return FileSharePlan(
        sourcePath: path,
        name: name,
        bytes: bytes,
        route: route,
      );
    } catch (_) {
      return null;
    }
  }

  /// FileProvider 能直接吐 `content://` 的目录。
  ///
  /// 两处：`cache/shared`（自己复制的临时副本）与默认下载目录
  /// （`external-files-path` 的 `Nerelict/`）。用户的「下载位置」是 SAF URI，
  /// 不在其中，会走复制分支。
  static Future<List<String>> declaredRoots() async {
    final roots = <String>[];
    try {
      final tmp = await getTemporaryDirectory();
      roots.add(joinPath(tmp.path, sharedDirName));
    } catch (_) {}
    try {
      roots.add((await appDownloadDir()).path);
    } catch (_) {}
    return roots;
  }

  /// 执行分享。[plan] 由 [plan] 得到。
  static Future<FileShareResult> share(FileSharePlan plan) async {
    if (plan.route == ShareRoute.direct) {
      final ok = await _send(plan.sourcePath, plan.name);
      if (ok) return const FileShareResult(true, '已打开分享面板');
      // 声明目录算错（例如下载目录回退到 documents）时 FileProvider 会拒绝，
      // 这时退回复制一次，别让「分享」点了没反应
    }
    final copy = await _copyToShared(plan.sourcePath, plan.name);
    if (copy == null) {
      return const FileShareResult(false, '分享失败：无法准备临时文件');
    }
    final ok = await _send(copy, plan.name);
    if (!ok) {
      await _deleteQuietly(copy);
      return const FileShareResult(false, '分享失败：没有可用的分享目标');
    }
    _pendingCopies.add(copy);
    _attachLifecycle();
    return const FileShareResult(true, '已打开分享面板，临时副本稍后自动清理');
  }

  /// 启动时清掉上次没来得及删的副本（进程被杀时 `_pendingCopies` 会丢）。
  static Future<int> cleanupStale({
    Duration keep = const Duration(hours: 12),
  }) async {
    var removed = 0;
    try {
      final dir = await _sharedDir();
      if (!await dir.exists()) return 0;
      final now = DateTime.now();
      await for (final entity in dir.list(followLinks: false)) {
        if (entity is! File) continue;
        final name = entity.path.split(RegExp(r'[/\\]')).last;
        if (!name.startsWith(copyPrefix)) continue;
        try {
          final stat = await entity.stat();
          if (now.difference(stat.modified) > keep) {
            await entity.delete();
            removed++;
          }
        } catch (_) {
          // 单个删不掉就留着，下次再说
        }
      }
    } catch (_) {}
    return removed;
  }

  static Future<bool> _send(String path, String name) async {
    try {
      final ok = await _channel.invokeMethod<bool>('share', <String, dynamic>{
        'path': path,
        'name': name,
        'mime': shareMimeFor(name),
      });
      return ok ?? false;
    } catch (_) {
      return false;
    }
  }

  static Future<Directory> _sharedDir() async {
    final tmp = await getTemporaryDirectory();
    return Directory(joinPath(tmp.path, sharedDirName));
  }

  static Future<String?> _copyToShared(String source, String name) async {
    try {
      final dir = await _sharedDir();
      if (!await dir.exists()) await dir.create(recursive: true);
      final target = File(
        joinPath(
          dir.path,
          shareCopyName(name, millis: DateTime.now().millisecondsSinceEpoch),
        ),
      );
      await File(source).copy(target.path);
      return target.path;
    } catch (_) {
      return null;
    }
  }

  static Future<void> _deleteQuietly(String path) async {
    try {
      final file = File(path);
      if (await file.exists()) await file.delete();
    } catch (_) {}
  }

  /// 用户从别的应用回来时清副本：那一刻接收方已经读完，
  /// 再留着只是白占缓存空间。
  static void _attachLifecycle() {
    if (_lifecycle != null) return;
    _lifecycle = AppLifecycleListener(
      onResume: () => unawaited(_flushPending()),
    );
  }

  static Future<void> _flushPending() async {
    if (_pendingCopies.isEmpty) return;
    final paths = List<String>.of(_pendingCopies);
    _pendingCopies.clear();
    for (final path in paths) {
      await _deleteQuietly(path);
    }
  }
}
