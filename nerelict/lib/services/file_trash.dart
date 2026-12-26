import 'dart:io';

import 'app_paths.dart';
import 'folder_manager.dart';

/// 回收站里的一条（0.10.0 回收站页用）。
class TrashEntry {
  const TrashEntry({
    required this.trashPath,
    required this.name,
    required this.size,
    required this.modifiedAt,
    this.originPath,
    this.isDir = false,
    this.itemCount = 1,
  });

  /// `.trash/` 里的实际路径
  final String trashPath;

  /// 进回收站前的原名（去掉 `<时间戳>_` 前缀）
  final String name;
  final int size;

  /// 进回收站的时间（= 文件 mtime）
  final DateTime modifiedAt;

  /// `.origin` 旁注记下的原路径（全盘删除才有）；没有为 null
  final String? originPath;

  /// 是否是整个文件夹进回收站（0.10.3）
  final bool isDir;

  /// 文件固定 1；文件夹为子树里的文件数量
  final int itemCount;
}

/// 删除先落进回收站，而不是直接 `delete()`。
///
/// 起因是一次真实的误删：在文件页上误触删除后，成品视频直接从设备上消失了，
/// 没有任何挽回余地。对“下载目录”这种用户自己攒出来的内容，
/// 删除应该是可撤销的，而不是不可逆的。
///
/// 规则刻意简单：
/// - 移到 `<下载目录>/.trash/`，文件名前加时间戳避免重名；
/// - 旁边写一个 `<回收站路径>.origin` 记下原路径——全盘浏览里删掉的文件本来
///   不在下载目录，撤销时必须回到它原来的目录，否则等于“恢复到一个陌生位置”；
/// - 保留 7 天，之后的在扫描时顺手清掉；
/// - 回收站目录以 `.` 开头，扫描会跳过它，不会出现在列表里。
class FileTrash {
  const FileTrash._();

  /// 保留时长：够用户发现误删并撤回，又不至于长期占地方。
  static const Duration keepFor = Duration(days: 7);

  static const String dirName = '.trash';

  /// 原路径旁注的后缀。
  static const String originSuffix = '.origin';

  /// 回归脚本可注入临时下载根；应用运行时不设置
  static Future<Directory> Function()? debugDownloadDirOverride;

  /// 应用启动时由 AppState 注入真实下载目录解析器，避免本文件依赖 Flutter 插件
  static Future<Directory> Function()? baseDirResolver;

  static Future<Directory> _baseDir() {
    final resolver = debugDownloadDirOverride ?? baseDirResolver;
    if (resolver == null) {
      throw StateError('FileTrash download directory resolver is not configured');
    }
    return resolver();
  }

  /// 把文件移进回收站，返回回收站里的路径；失败返回 null（调用方决定是否硬删）。
  static Future<String?> moveToTrash(String path) async {
    try {
      final source = trimTrailingSep(path);
      final type =
          await FileSystemEntity.type(source, followLinks: false);
      if (type != FileSystemEntityType.file &&
          type != FileSystemEntityType.directory) {
        return null;
      }
      final base = await _baseDir();
      final trash = Directory(joinPath(base.path, dirName));
      if (!await trash.exists()) await trash.create(recursive: true);
      final name = source.split(Platform.pathSeparator).last;
      final stamp = DateTime.now().millisecondsSinceEpoch;
      final target = joinPath(trash.path, '${stamp}_$name');
      if (!await _moveEntity(source, target)) return null;
      // 旁注写在搬完之后：搬失败就不该留下一条指向用户的假记录
      try {
        await File('$target$originSuffix').writeAsString(source, flush: true);
      } catch (_) {}
      return target;
    } catch (_) {
      return null;
    }
  }

  /// 搬运一个文件：先试 `rename`，失败再“复制 + 删源”。
  ///
  /// Android 11+ 上应用私有目录（`Android/data/<pkg>`）与公共目录（`Download`、
  /// `DCIM` …）常常不在同一个挂载点，`rename` 会抛 `EXDEV`。全盘浏览里的文件
  /// 都在公共目录，所以这里必须留一条跨挂载点的退路——宁可多一次 IO，
  /// 也不能让“删除可撤销”在真机上直接失效。
  static String trimTrailingSep(String path) {
    var s = path;
    while (s.length > 1 && s.endsWith(Platform.pathSeparator)) {
      s = s.substring(0, s.length - 1);
    }
    return s;
  }

  static Future<bool> _moveEntity(String from, String target) async {
    final type = await FileSystemEntity.type(from, followLinks: false);
    if (type != FileSystemEntityType.file &&
        type != FileSystemEntityType.directory) {
      return false;
    }
    try {
      if (type == FileSystemEntityType.directory) {
        await Directory(from).rename(target);
      } else {
        await File(from).rename(target);
      }
      return true;
    } catch (_) {
      // 落到复制路径
    }
    try {
      await _copyEntity(from, target, type);
    } catch (_) {
      await _deleteEntity(target);
      return false;
    }
    try {
      await _deleteEntity(from);
    } catch (_) {
      // 源没删掉就等于没删成功：清掉副本，让调用方走原来的失败分支
      await _deleteEntity(target);
      return false;
    }
    return true;
  }

  static Future<void> _copyEntity(
    String from,
    String target,
    FileSystemEntityType type,
  ) async {
    if (type == FileSystemEntityType.file) {
      await File(from).copy(target);
      return;
    }
    if (type != FileSystemEntityType.directory) {
      throw FileSystemException('不支持的文件类型', from);
    }
    final dst = Directory(target);
    await dst.create(recursive: true);
    await for (final e in Directory(from).list(followLinks: false)) {
      final name = e.path.split(Platform.pathSeparator).last;
      await _copyEntity(e.path, joinPath(target, name), e is Directory
          ? FileSystemEntityType.directory
          : e is File
              ? FileSystemEntityType.file
              : FileSystemEntityType.link);
    }
  }

  static Future<void> _deleteEntity(String path) async {
    try {
      final type = await FileSystemEntity.type(path, followLinks: false);
      if (type == FileSystemEntityType.directory) {
        await Directory(path).delete(recursive: true);
      } else if (type == FileSystemEntityType.file) {
        await File(path).delete();
      }
    } catch (_) {}
  }

  /// 从回收站还原，返回还原后的路径。
  ///
  /// 回收站文件名格式是 `<时间戳>_<原名>`，还原时去掉前缀。
  /// 有 `.origin` 旁注就回原目录（全盘删除的文件靠它回到原处），
  /// 没有则退回下载目录——旧版回收站里的条目仍能按原行为恢复。
  /// 已经不存在的条目返回 null，调用方据此提示“撤销失败”。
  static Future<String?> restore(String trashPath) async {
    try {
      final type = await FileSystemEntity.type(trashPath, followLinks: false);
      if (type != FileSystemEntityType.file &&
          type != FileSystemEntityType.directory) {
        return null;
      }
      final name = trashPath.split(Platform.pathSeparator).last;
      final cut = name.indexOf('_');
      final original = cut > 0 ? name.substring(cut + 1) : name;

      final originDir = await _readOrigin(trashPath);
      final base = originDir != null && originDir.isNotEmpty
          ? Directory(originDir)
          : await _baseDir();
      if (!await base.exists()) await base.create(recursive: true);

      var target = joinPath(base.path, original);
      final targetType = await FileSystemEntity.type(target, followLinks: false);
      if (targetType != FileSystemEntityType.notFound) {
        // 同名文件已经回来了：加个后缀，绝不覆盖
        final dot = original.lastIndexOf('.');
        final stem = dot > 0 ? original.substring(0, dot) : original;
        final ext = dot > 0 ? original.substring(dot) : '';
        target = joinPath(
            base.path, '${stem}_恢复_${DateTime.now().millisecondsSinceEpoch}$ext');
      }
      // 还原同样可能跨挂载点，走与删除一样的搬运逻辑
      if (!await _moveEntity(trashPath, target)) return null;
      await _clearOrigin(trashPath);
      return target;
    } catch (_) {
      return null;
    }
  }

  static Future<String?> _readOrigin(String trashPath) async {
    try {
      final note = File('$trashPath$originSuffix');
      if (!await note.exists()) return null;
      final text = (await note.readAsString()).trim();
      if (text.isEmpty) return null;
      final i = text.lastIndexOf(Platform.pathSeparator);
      return i > 0 ? text.substring(0, i) : null;
    } catch (_) {
      return null;
    }
  }

  static Future<void> _clearOrigin(String trashPath) async {
    try {
      final note = File('$trashPath$originSuffix');
      if (await note.exists()) await note.delete();
    } catch (_) {}
  }

  /// 清掉超过保留时长的条目；顺便删掉空目录。
  static Future<int> purgeExpired({Duration? keep}) async {
    final limit = keep ?? keepFor;
    var removed = 0;
    try {
      final base = await _baseDir();
      final trash = Directory(joinPath(base.path, dirName));
      if (!await trash.exists()) return 0;
      final now = DateTime.now();
      await for (final entity in trash.list(followLinks: false)) {
        if (entity is! File && entity is! Directory) continue;
        try {
          final stat = await entity.stat();
          if (now.difference(stat.modified) > limit) {
            if (entity is Directory) {
              await entity.delete(recursive: true);
            } else {
              await entity.delete();
            }
            await _clearOrigin(entity.path);
            removed++;
          }
        } catch (_) {
          // 单个条目删不掉就留着，下次再说
        }
      }
    } catch (_) {}
    return removed;
  }

  /// 列出回收站里的条目（0.10.0 回收站页）。跳过 `.origin` 旁注；按 mtime 倒序。
  static Future<List<TrashEntry>> list() async {
    final out = <TrashEntry>[];
    try {
      // 过期条目不再展示；启动时的后台清理尚未结束时这里也能立即收敛
      await purgeExpired();
      final base = await _baseDir();
      final trash = Directory(joinPath(base.path, dirName));
      if (!await trash.exists()) return out;
      await for (final entity in trash.list(followLinks: false)) {
        if (entity is! File && entity is! Directory) continue;
        if (entity.path.endsWith(originSuffix)) continue;
        try {
          final stat = await entity.stat();
          final raw = entity.path.split(Platform.pathSeparator).last;
          final cut = raw.indexOf('_');
          final name = cut > 0 ? raw.substring(cut + 1) : raw;
          final isDir = entity is Directory;
          var size = isDir ? 0 : stat.size;
          var itemCount = isDir ? 0 : 1;
          if (isDir) {
            final m = await FolderManager.measureFolder(entity.path);
            size = m.bytes;
            itemCount = m.files;
          }
          String? origin;
          try {
            final note = File('${entity.path}$originSuffix');
            if (await note.exists()) {
              final t = (await note.readAsString()).trim();
              if (t.isNotEmpty) origin = t;
            }
          } catch (_) {}
          out.add(TrashEntry(
            trashPath: entity.path,
            name: name,
            size: size,
            modifiedAt: stat.modified,
            originPath: origin,
            isDir: isDir,
            itemCount: itemCount,
          ));
        } catch (_) {}
      }
    } catch (_) {}
    out.sort((a, b) => b.modifiedAt.compareTo(a.modifiedAt));
    return out;
  }

  /// 彻底删除一条回收站条目（连同 `.origin` 旁注）。
  static Future<bool> purgeOne(String trashPath) async {
    try {
      await _deleteEntity(trashPath);
      await _clearOrigin(trashPath);
      return true;
    } catch (_) {
      return false;
    }
  }

  /// 清空回收站：删掉全部条目与旁注，返回删掉的数量。
  static Future<int> purgeAll() async {
    var n = 0;
    try {
      final base = await _baseDir();
      final trash = Directory(joinPath(base.path, dirName));
      if (!await trash.exists()) return 0;
      await for (final entity in trash.list(followLinks: false)) {
        if (entity is! File && entity is! Directory) continue;
        try {
          if (entity is Directory) {
            await entity.delete(recursive: true);
          } else {
            await entity.delete();
          }
          if (!entity.path.endsWith(originSuffix)) n++;
        } catch (_) {}
      }
    } catch (_) {}
    return n;
  }
}
