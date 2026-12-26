// 0.10.4 回归：分类独立页面 + 视频用户分类模型与接线。
import 'dart:io';

import 'package:nerelict/services/video_category_model.dart';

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

void main() {
  stdout.writeln('=== 1. 分类模型：编码 / 解码 / 容错 ===');
  var items = <VideoCategory>[
    const VideoCategory(
      id: 'c1',
      name: '稍后看',
      paths: <String>['/sdcard/Movies/a.mp4', '/sdcard/Movies/b.mp4'],
    ),
    const VideoCategory(
      id: 'c2',
      name: '课程',
      paths: <String>['/sdcard/Movies/a.mp4'],
    ),
  ];
  final raw = encodeVideoCategories(items);
  final decoded = decodeVideoCategories(raw);
  check(
      decoded.length == 2 &&
          decoded[0].id == 'c1' &&
          decoded[0].name == '稍后看' &&
          decoded[0].paths.length == 2 &&
          decoded[1].paths.single.endsWith('a.mp4'),
      '编码 / 解码保留顺序、名称与路径');
  check(decodeVideoCategories(null).isEmpty && decodeVideoCategories('not json').isEmpty,
      '空值 / 损坏 JSON 回退空列表');
  check(decodeVideoCategories('{"version":99,"categories":[]}').isEmpty,
      '不认识的 schema 版本忽略');
  check(
      decodeVideoCategories(
        '{"version":1,"categories":[{"id":"x","name":"A","paths":["p","p",""]},{"id":"x","name":"B","paths":[]}]}',
      ).length ==
      1,
      '重复分类 id 与重复路径在解码时去重');
  check(normalizeVideoCategoryName('  稍后   看  ') == '稍后 看' &&
          normalizeVideoCategoryName('  ') == null &&
          normalizeVideoCategoryName('a' * 30)!.length == 24,
      '名称压缩空白、空名校验、最多 24 字');

  stdout.writeln('=== 2. 分类增删改与成员操作 ===');
  items = addVideoCategory(items, id: 'c3', name: '动画');
  check(items.length == 3 && items.last.name == '动画' && items.last.paths.isEmpty,
      '新建分类初始为空');
  check(identical(addVideoCategory(items, id: 'c4', name: '动画'), items),
      '重名分类拒绝新增');
  check(identical(renameVideoCategory(items, 'c1', '课程'), items),
      '重命名到已有名称被拒绝');
  final renamed = renameVideoCategory(items, 'c1', '以后看');
  check(renamed.first.name == '以后看' && renamed.first.paths.length == 2,
      '重命名保留成员');
  items = renamed;
  items = setVideoCategoryMembers(items, 'c3', <String>['v1.mp4', 'v2.mp4', 'v1.mp4'], true);
  check(items.last.paths.length == 2 && items[1].paths.length == 1,
      '批量加入去重且不影响其它分类');
  items = setVideoCategoryMembers(items, 'c3', <String>['v1.mp4'], false);
  check(items.last.paths.length == 1 && items.last.paths.single == 'v2.mp4',
      '移出指定视频保留其余成员');
  items = deleteVideoCategory(items, 'c2');
  check(items.length == 2 && items.every((c) => c.id != 'c2'),
      '删除分类只移除分类本身');

  stdout.writeln('=== 3. 路径迁移与失效清理 ===');
  var moved = retargetVideoCategoryFile(items, 'v2.mp4', '/sdcard/Download/v2-new.mp4');
  check(moved.last.paths.single == '/sdcard/Download/v2-new.mp4',
      '单文件重命名只替换精确命中的路径');
  moved = retargetVideoCategoryFolder(items, '/sdcard/Movies', '/sdcard/Download/电影');
  check(
      moved.first.paths.contains('/sdcard/Download/电影/a.mp4') &&
          moved.first.paths.contains('/sdcard/Download/电影/b.mp4'),
      '目录改名 / 移动前缀替换整树成员路径');
  final removed = removeVideoCategoryFolder(items, '/sdcard/Movies');
  check(removed.first.paths.isEmpty && removed.last.paths.single == 'v2.mp4',
      '目录删除只清理子树成员，其它路径保留');
  final fileGone = retargetVideoCategoryFile(
    items,
    '/sdcard/Movies/a.mp4',
    null,
  );
  check(
          fileGone.first.paths.length == 1 &&
          fileGone.first.paths.single.endsWith('b.mp4') &&
          fileGone.last.paths.single == 'v2.mp4',
      '单文件删除从所有分类移除，其它视频保留');

  stdout.writeln('=== 4. 独立类型页面与接线 ===');
  final page = read('lib/ui/file_category_page.dart');
  check(
      page.contains('class FileCategoryPage') &&
          page.contains('class _VideoCategoryView') &&
          page.contains('class _ImageGalleryView') &&
          page.contains('class _SimpleKindView') &&
          page.contains('_showAssignSheet') &&
          page.contains('_manageCategories'),
      '类型路由页含视频分类 / 图片相册 / 其它类型各自视图');
  check(
      page.contains('Image.file(') &&
          page.contains('cacheWidth: 360') &&
          page.contains('ImageViewerPage(') &&
          page.contains('SliverGridDelegateWithFixedCrossAxisCount'),
      '图片页为相册网格 + 缓存缩略图 + 全屏看图');
  check(
      page.contains('CheckboxListTile(') &&
          page.contains('tristate: true') &&
          page.contains('_store.setMembers') &&
          page.contains('Icons.android') &&
          page.contains('actions.installApk'),
      '视频多选归类支持半选，安装包有直接安装入口');
  final filesTab = read('lib/ui/files_tab.dart');
  check(
      filesTab.contains('void _openCategory(LocalFileKind kind)') &&
          filesTab.contains('FileCategoryPage(') &&
          filesTab.contains('onSelect: _openCategory') &&
          filesTab.contains('downloadsOnly: !isStorage') &&
          filesTab.contains('_openCategory(kind);'),
      '宫格与存储概览改为跳转独立类型路由，下载视图独立取数');
  check(
      filesTab.contains('openVideo:') &&
          filesTab.contains('installApk:') &&
          filesTab.contains('manageFiles: _manageFiles') &&
          filesTab.contains('deleteFiles: _deleteFiles') &&
          filesTab.contains('shareFile: _shareFile') &&
          filesTab.contains('Future<bool> _deleteFiles'),
      '类型页复用文件页播放 / 安装 / 管理 / 分享 / 回收站动作');
  final store = read('lib/services/video_category_store.dart');
  final app = read('lib/state/app_state.dart');
  check(
      store.contains('class VideoCategoryStore extends ChangeNotifier') &&
          store.contains('nerelict_video_classification_v1') &&
          store.contains('Future<void> retargetFile') &&
          store.contains('Future<void> retargetFolder') &&
          store.contains('Future<void> removeFolder') &&
          app.contains('VideoCategoryStore.instance.retargetFile(oldPath, nextPath)') &&
          app.contains('VideoCategoryStore.instance.retargetFolder(from, to)') &&
          app.contains('VideoCategoryStore.instance.removeFolder(from)'),
      '分类持久化懒加载，并在文件 / 目录改名、移动、删除时同步');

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
