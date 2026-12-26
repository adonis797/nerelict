import 'dart:io';

import 'app_paths.dart';
import 'file_browser.dart';
import 'folder_manager.dart';

typedef RenameFileHook = Future<void> Function(String from, String to);

class PhotoMovePair {
  const PhotoMovePair(this.from, this.to);
  final String from;
  final String to;
}

class PhotoMoveFailure {
  const PhotoMoveFailure(this.from, this.error);
  final String from;
  final String error;
}

class PhotoMoveResult {
  const PhotoMoveResult(this.moved, this.failures);
  final List<PhotoMovePair> moved;
  final List<PhotoMoveFailure> failures;
}

/// 相册照片批量移动（0.10.6，纯 Dart）。
///
/// - 只移动主存储根下的普通文件；目标目录必须已存在；
/// - 目标同名不覆盖，自动追加 `_2`、`_3`…；
/// - 同挂载点 rename；失败退回“.nerelict_filemove_*.tmp 复制 → 字节校验 → rename → 删源”，
///   删源失败会回滚新副本；单个失败不阻塞其余文件。
class PhotoMoveManager {
  PhotoMoveManager({this.renameHook});

  final RenameFileHook? renameHook;

  static String _norm(String path) =>
      Platform.pathSeparator == '\\' ? path.replaceAll('/', '\\') : path;

  Future<bool> _exists(String path) async {
    try {
      return await FileSystemEntity.type(path, followLinks: false) !=
          FileSystemEntityType.notFound;
    } catch (_) {
      return false;
    }
  }

  Future<String> _uniqueName(String parent, String name) async {
    if (!await _exists(joinPath(parent, name))) return name;
    final dot = name.lastIndexOf('.');
    final hasExt = dot > 0 && dot < name.length - 1;
    final stem = hasExt ? name.substring(0, dot) : name;
    final ext = hasExt ? name.substring(dot) : '';
    var n = 2;
    while (true) {
      final candidate = '${stem}_$n$ext';
      if (!await _exists(joinPath(parent, candidate))) return candidate;
      n++;
      if (n > 9999) throw const FolderManagerException('同名文件过多，无法自动改名');
    }
  }

  Future<PhotoMoveResult> moveFiles({
    required Iterable<String> sources,
    required String targetParent,
    required String root,
  }) async {
    targetParent = _norm(targetParent);
    root = _norm(root);
    final targetOk = sameDirPath(targetParent, root) ||
        isUnderDir(targetParent, root);
    if (!targetOk) throw const FolderManagerException('目标目录不在存储根内');
    if (!await Directory(targetParent).exists()) {
      throw const FolderManagerException('目标目录不存在或已被移除');
    }
    final moved = <PhotoMovePair>[];
    final failures = <PhotoMoveFailure>[];
    var seq = 0;
    for (final raw in sources) {
      final source = _norm(raw);
      if (!isUnderDir(source, root)) {
        failures.add(PhotoMoveFailure(raw, '源文件不在存储根内'));
        continue;
      }
      final file = File(source);
      if (!await file.exists()) {
        failures.add(PhotoMoveFailure(raw, '源文件不存在或已被移除'));
        continue;
      }
      final parent = parentDirOf(source);
      if (parent != null && sameDirPath(parent, targetParent)) {
        // 已经在目标目录，不视为失败也不重复复制
        continue;
      }
      String dest;
      try {
        final name = await _uniqueName(targetParent, baseNameOfPath(source));
        dest = joinPath(targetParent, name);
      } catch (e) {
        failures.add(PhotoMoveFailure(raw, e.toString()));
        continue;
      }
      seq++;
      final hook = renameHook;
      try {
        if (hook != null) {
          await hook(source, dest);
        } else {
          await file.rename(dest);
        }
        moved.add(PhotoMovePair(source, dest));
        continue;
      } catch (_) {
        // 跨挂载点 EXDEV 或 rename 不可用时走复制退路
      }
      final tmp = joinPath(
        targetParent,
        '.nerelict_filemove_${DateTime.now().microsecondsSinceEpoch}_$seq.tmp',
      );
      try {
        await file.copy(tmp);
        final srcLen = await file.length();
        final tmpLen = await File(tmp).length();
        if (srcLen != tmpLen) {
          throw const FolderManagerException('复制校验未通过');
        }
        await File(tmp).rename(dest);
        try {
          await file.delete();
        } catch (_) {
          try {
            await File(dest).delete();
          } catch (_) {}
          throw const FolderManagerException('旧文件清理失败，已回滚新副本');
        }
        moved.add(PhotoMovePair(source, dest));
      } catch (e) {
        try {
          if (await File(tmp).exists()) await File(tmp).delete();
        } catch (_) {}
        try {
          if (await file.exists() && await File(dest).exists()) {
            await File(dest).delete();
          }
        } catch (_) {}
        failures.add(PhotoMoveFailure(
          raw,
          e is FolderManagerException ? e.message : '移动失败：$e',
        ));
      }
    }
    return PhotoMoveResult(moved, failures);
  }
}
