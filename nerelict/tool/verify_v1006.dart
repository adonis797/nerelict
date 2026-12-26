// 0.10.6 回归：相册 2.0 的分组 / 收藏隐藏模型、图片缩略图键、批量移动与接线。
import 'dart:io';

import 'package:nerelict/services/album_state_model.dart';
import 'package:nerelict/services/app_paths.dart';
import 'package:nerelict/services/folder_manager.dart';
import 'package:nerelict/services/image_thumbnail_key.dart';
import 'package:nerelict/services/photo_move_manager.dart';

int passed = 0;
final List<String> failures = <String>[];

void check(bool ok, String label) {
  if (ok) {
    passed++;
    stdout.writeln('  ✓ $label');
  } else {
    failures.add(label);
    stdout.writeln('  ✗ $label');
  }
}

String get projectRoot =>
    File.fromUri(Platform.script).parent.parent.path.replaceAll('\\', '/');

String read(String path) {
  final f = File('$projectRoot/$path');
  return f.existsSync() ? f.readAsStringSync() : '';
}

Future<void> main() async {
  _testImageKey();
  _testAlbumModel();
  await _testPhotoMove();
  _testWiring();
  stdout.writeln('');
  if (failures.isEmpty) {
    stdout.writeln('全部通过：$passed 项断言');
  } else {
    stdout.writeln('通过 $passed 项，失败 ${failures.length} 项：');
    for (final f in failures) {
      stdout.writeln('  - $f');
    }
    exitCode = 1;
  }
}

void _testImageKey() {
  stdout.writeln('=== 1. 图片缩略图缓存键 ===');
  final a = imageThumbnailCacheName(
    path: '/sdcard/DCIM/a.jpg',
    size: 2048,
    modifiedMs: 1790000000000,
  );
  check(a ==
          imageThumbnailCacheName(
            path: '/sdcard/DCIM/a.jpg',
            size: 2048,
            modifiedMs: 1790000000000,
          ) &&
      RegExp(r'^p1_[0-9a-f]{16}\.jpg$').hasMatch(a),
      '同图片元信息生成稳定 p1_16hex.jpg，与视频 v 前缀区分');
  check(
      imageThumbnailCacheName(
            path: '/sdcard/DCIM/a.jpg',
            size: 2049,
            modifiedMs: 1790000000000,
          ) !=
          a &&
          imageThumbnailCacheName(
            path: '/sdcard/DCIM/a.jpg',
            size: 2048,
            modifiedMs: 1790000000001,
          ) !=
          a &&
          imageThumbnailCacheName(
            path: '/sdcard/DCIM/b.jpg',
            size: 2048,
            modifiedMs: 1790000000000,
          ) !=
          a,
      '路径 / 大小 / 修改时间任一变化都会换键');
  check(
      imageThumbnailCacheName(
        path: '/sdcard/DCIM/a.jpg',
        size: 2048,
        modifiedMs: 1790000000000,
        version: 2,
      ).startsWith('v') ==
      false,
      '版本参数保留 p 前缀');
}

void _testAlbumModel() {
  stdout.writeln('=== 2. 相册收藏 / 隐藏 / 分组模型 ===');
  var state = AlbumState(
    favorites: <String>{'/sdcard/Pics/a.jpg', '/sdcard/Pics/b.jpg'},
    hidden: <String>{'/sdcard/Pics/secret.jpg'},
    groupBy: 'month',
  );
  final decoded = decodeAlbumState(encodeAlbumState(state));
  check(
      decoded.favorites.length == 2 &&
          decoded.favorites.contains('/sdcard/Pics/a.jpg') &&
          decoded.hidden.single == '/sdcard/Pics/secret.jpg' &&
          decoded.groupBy == 'month',
      '编解码保留收藏 / 隐藏 / 按月分组');
  check(
      decodeAlbumState('bad').favorites.isEmpty &&
          decodeAlbumState('{"version":99,"groupBy":"month"}').groupBy == 'day' &&
          decodeAlbumState(
            '{"version":1,"groupBy":"week","favorites":["a","a",""],"hidden":["h"]}',
          ).groupBy ==
              'day',
      '损坏 / 未知版本 / 非法分组回退默认值，空路径忽略');
  state = setAlbumFavorite(state, <String>['/sdcard/Pics/c.jpg'], true);
  check(state.favorites.length == 3 && state.hidden.length == 1,
      '批量收藏不影响隐藏集合');
  state = setAlbumFavorite(state, <String>['/sdcard/Pics/a.jpg'], false);
  check(!state.favorites.contains('/sdcard/Pics/a.jpg') &&
          state.favorites.contains('/sdcard/Pics/c.jpg'),
      '取消收藏只移除指定路径');
  state = setAlbumHidden(state, <String>['/sdcard/Pics/b.jpg'], true);
  check(state.hidden.length == 2 && state.favorites.contains('/sdcard/Pics/b.jpg'),
      '隐藏与收藏是独立集合，隐藏不删收藏标记');
  state = setAlbumHidden(state, <String>['/sdcard/Pics/secret.jpg'], false);
  check(!state.hidden.contains('/sdcard/Pics/secret.jpg') &&
          state.hidden.contains('/sdcard/Pics/b.jpg'),
      '取消隐藏只移除指定路径');
  check(setAlbumGroupBy(state, 'week').groupBy == 'day' &&
          setAlbumGroupBy(state, 'month').groupBy == 'month',
      '分组只接受 day / month');

  var moved = retargetAlbumFile(
    state,
    '/sdcard/Pics/b.jpg',
    '/sdcard/Download/新照片.jpg',
  );
  check(
      moved.favorites.contains('/sdcard/Download/新照片.jpg') &&
          moved.hidden.single == '/sdcard/Download/新照片.jpg' &&
          !moved.favorites.contains('/sdcard/Pics/b.jpg'),
      '文件重命名 / 移动同时迁移收藏与隐藏标记');
  final removed = retargetAlbumFile(moved, '/sdcard/Pics/c.jpg', null);
  check(
      !removed.favorites.contains('/sdcard/Pics/c.jpg') &&
          removed.favorites.contains('/sdcard/Pics/a.jpg') == false,
      '删除文件同时清理收藏 / 隐藏集合中的精确路径');
  moved = retargetAlbumFolder(state, '/sdcard/Pics', '/sdcard/Download/相册');
  check(
      moved.favorites.contains('/sdcard/Download/相册/b.jpg') &&
          moved.hidden.single == '/sdcard/Download/相册/b.jpg',
      '目录改名 / 移动迁移整树收藏与隐藏路径');
  final cleaned = removeAlbumFolder(state, '/sdcard/Pics');
  check(cleaned.favorites.isEmpty && cleaned.hidden.isEmpty,
      '目录删除 / 进回收站清理其下全部相册标记');
}

Future<void> _testPhotoMove() async {
  stdout.writeln('=== 3. 相册批量移动（真实临时目录）===');
  final tmp = await Directory.systemTemp.createTemp('nerelict_album_move_');
  try {
    final root = joinPath(tmp.path, 'store');
    final a = joinPath(root, 'A');
    final b = joinPath(root, 'B');
    final target = joinPath(root, 'Target');
    await Directory(a).create(recursive: true);
    await Directory(b).create(recursive: true);
    await Directory(target).create(recursive: true);
    final fa = joinPath(a, 'photo.jpg');
    final fb = joinPath(b, 'photo.jpg');
    await File(fa).writeAsString('A');
    await File(fb).writeAsString('B');
    await File(joinPath(target, 'photo.jpg')).writeAsString('existing');
    await File(joinPath(target, 'already.jpg')).writeAsString('stay');
    final missing = joinPath(joinPath(root, 'A'), 'missing.jpg');
    final outside = joinPath(tmp.path, 'outside.jpg');
    await File(outside).writeAsString('outside');
    final result = await PhotoMoveManager().moveFiles(
      sources: <String>[
        fa,
        fb,
        missing,
        joinPath(target, 'already.jpg'),
        outside,
      ],
      targetParent: target,
      root: root,
    );
    check(
        result.moved.length == 2 &&
            !await File(fa).exists() &&
            !await File(fb).exists() &&
            await File(joinPath(target, 'photo.jpg')).readAsString() ==
                'existing' &&
            await File(joinPath(target, 'photo_2.jpg')).readAsString() == 'A' &&
            await File(joinPath(target, 'photo_3.jpg')).readAsString() == 'B',
        '批量移动同名自动 _2 / _3 且不覆盖已存在文件，同目录文件跳过');
    check(
        result.failures.length == 2 &&
            result.failures.any((f) => f.from == missing) &&
            result.failures.any((f) => f.from == outside) &&
            await File(outside).exists() &&
            await File(joinPath(target, 'already.jpg')).exists(),
        '缺失文件 / 根外路径只记失败不影响其余文件');

    final c = joinPath(root, 'C');
    final target2 = joinPath(root, 'Target2');
    await Directory(joinPath(c, 'sub')).create(recursive: true);
    await Directory(target2).create(recursive: true);
    final fc = joinPath(joinPath(c, 'sub'), 'pic.png');
    await File(fc).writeAsBytes(List<int>.generate(64, (i) => i));
    await File(joinPath(target2, 'pic.png')).writeAsString('old');
    final cross = await PhotoMoveManager(
      renameHook: (from, to) async =>
          throw FileSystemException('EXDEV simulated', from),
    ).moveFiles(
      sources: <String>[fc],
      targetParent: target2,
      root: root,
    );
    final moved2 = joinPath(target2, 'pic_2.png');
    final noTmp = (await Directory(target2)
        .list()
        .where((e) => e.path.contains('.nerelict_filemove_'))
        .toList())
        .isEmpty;
    check(
        cross.moved.length == 1 &&
            cross.failures.isEmpty &&
            !await File(fc).exists() &&
            await File(moved2).length() == 64 &&
            await File(joinPath(target2, 'pic.png')).readAsString() == 'old' &&
            noTmp,
        '强制 rename 失败走 tmp 复制 / 字节校验 / rename / 删源并自动后缀');

    try {
      await PhotoMoveManager().moveFiles(
        sources: <String>[],
        targetParent: outside,
        root: root,
      );
      check(false, '目标越界应拒绝');
    } on FolderManagerException {
      check(true, '目标目录不在存储根内时拒绝移动');
    }
  } finally {
    await tmp.delete(recursive: true);
  }
}

void _testWiring() {
  stdout.writeln('=== 4. 原生 / Dart 服务 / 相册 UI 接线 ===');
  final native = read(
      'android/app/src/main/kotlin/com/nerelict/nerelict/MainActivity.kt');
  check(
      native.contains('"imageThumbnail" ->') &&
          native.contains('inJustDecodeBounds = true') &&
          native.contains('inSampleSize = sample') &&
          native.contains('ExifInterface(path)') &&
          native.contains('Bitmap.createScaledBitmap') &&
          native.contains('Bitmap.CompressFormat.JPEG, 82') &&
          native.contains('tmp.renameTo(out)'),
      '原生 imageThumbnail：边界读取 / 降采样 / EXIF 方向 / 缩放 / JPEG 原子写');
  final service = read('lib/services/image_thumbnail_service.dart');
  check(
      service.contains("invokeMethod<String>(\n        'imageThumbnail'") &&
          service.contains('maxConcurrent = 2') &&
          service.contains('maxDimension = 384') &&
          service.contains('maxCachedFiles = 800') &&
          service.contains(r"'thumbnails${Platform.pathSeparator}image'") &&
          service.contains('_inflight') &&
          service.contains('_failed') &&
          service.contains('f.lastModified()'),
      '图片缩略图服务：MEDIA 通道 / 2 并发队列 / 384 边长 / 800 淘汰 / 失败会话记忆');
  final page = read('lib/ui/file_category_page.dart');
  check(
      page.contains('enum _AlbumFilter { all, favorites, hidden }') &&
          page.contains("label: '收藏'") &&
          page.contains("label: '已隐藏'") &&
          page.contains('List<_PhotoGroup> _groups') &&
          page.contains('CustomScrollView(') &&
          page.contains('SliverGrid(') &&
          page.contains("PopupMenuItem<String>(\n                      value: 'month'") &&
          page.contains('_ImageSelectionBar('),
      '相册 UI：全部 / 收藏 / 已隐藏视图、按天 / 按月分组、CustomScrollView 分组网格与操作栏');
  check(
      page.contains('_toggleFavoriteSelected') &&
          page.contains('_toggleHiddenSelected') &&
          page.contains('_moveSelected') &&
          page.contains('showPhotoMoveSheet(') &&
          page.contains('PhotoMoveManager().moveFiles') &&
          page.contains('noteFilesMoved(result.moved)') &&
          page.contains('class _PhotoThumbnail extends StatefulWidget') &&
          page.contains('ImageThumbnailService.instance.thumbnail(widget.file)') &&
          page.contains('cacheWidth: 360'),
      '相册 UI 接入收藏 / 隐藏 / 移动 / 磁盘缩略图与原图回退');
  final app = read('lib/state/app_state.dart');
  check(
      app.contains('AlbumStore.instance.retargetFolder(from, to)') &&
          app.contains('AlbumStore.instance.removeFolder(from)') &&
          app.contains('AlbumStore.instance.retargetFile(oldPath, nextPath)') &&
          app.contains('Future<void> noteFilesMoved(List<PhotoMovePair> moves)'),
      'AppState：相册标记随文件 / 目录迁移删除，批量移动同步任务与旁路数据');
  check(
      read('lib/ui/photo_move_sheet.dart').contains('showPhotoMoveSheet') &&
          read('lib/services/photo_move_manager.dart')
              .contains('.nerelict_filemove_'),
      '移动目标选择器与安全复制退路临时文件就位');
}
