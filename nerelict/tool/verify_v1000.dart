// 0.10.0 回归：文件管理体验——路径可见 + 排序记忆 + 回收站。
// 纯 Dart，可 `dart run tool/verify_v1000.dart`，不依赖 Flutter 引擎 / 网络 / 设备。
import 'dart:io';

import 'package:nerelict/services/file_kinds.dart';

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
  stdout.writeln('=== 1. relativeDirOf（全盘列表的相对目录）===');
  {
    const root = '/storage/emulated/0';
    check(relativeDirOf('/storage/emulated/0/DCIM/a.jpg', root) == 'DCIM',
        '根下一层 → 目录名');
    check(
        relativeDirOf('/storage/emulated/0/Download/x/y.mp4', root) ==
            'Download/x',
        '深层 → 相对目录');
    check(relativeDirOf('/storage/emulated/0/a.jpg', root) == '内部存储',
        '就在 root 根目录 → 内部存储');
    check(relativeDirOf('/storage/emulated/1/a.jpg', root) == '…',
        '不在 root 下 → …');
    check(
        relativeDirOf('/storage/emulated/0/Android/data/com.nerelict/files/Nerelict/a.mp4', root,
                extraRoots: <String>['/storage/emulated/0/Android/data/com.nerelict/files/Nerelict']) ==
            '下载目录',
        'extraRoot 的直接文件 → 下载目录');
    check(relativeDirOf('/x/y.mp4', '') == '…', '空 root 安全');
  }

  stdout.writeln('=== 2. 源码层面：文件页接上了相对目录 / 路径搜索 ===');
  final ft = read('lib/ui/files_tab.dart');
  check(ft.contains('relativeDirOf('), 'files_tab 用 relativeDirOf 算目录');
  check(ft.contains('dirLabel'), '_FileRow 多了 dirLabel');
  check(ft.contains('f.path.toLowerCase().contains(q)'), '搜索也匹配 path');
  check(ft.contains('_restoreSort'), 'initState 恢复排序');
  check(ft.contains('setFilesSort'), '排序变化写 SettingsState');
  check(ft.contains("value: 'trash'") && ft.contains('TrashPage'),
      '⋮ 菜单有回收站入口 → TrashPage');

  stdout.writeln('=== 3. 排序持久化：SettingsState 两个键 ===');
  final ss = read('lib/state/settings_state.dart');
  check(ss.contains("_kFilesSortBy = 'files_sort_by'"), '键 files_sort_by');
  check(ss.contains("_kFilesSortDesc = 'files_sort_desc'"), '键 files_sort_desc');
  check(ss.contains('String get filesSortBy'), 'filesSortBy getter');
  check(ss.contains('bool get filesSortDesc'), 'filesSortDesc getter');
  check(ss.contains('Future<void> setFilesSort('), 'setFilesSort');
  check(ss.contains("sortBy == 'duration'"), '读回时校验合法值');

  stdout.writeln('=== 4. 回收站：TrashEntry / list / purgeOne / purgeAll ===');
  final tr = read('lib/services/file_trash.dart');
  check(tr.contains('class TrashEntry'), 'TrashEntry 类');
  check(tr.contains('static Future<List<TrashEntry>> list()'), 'FileTrash.list()');
  check(tr.contains('static Future<bool> purgeOne('), 'purgeOne');
  check(tr.contains('static Future<int> purgeAll()'), 'purgeAll');
  check(tr.contains('originPath'), 'TrashEntry.originPath');
  check(tr.contains('await purgeExpired();'), 'list() 先清理过期条目');
  final tp = read('lib/ui/trash_page.dart');
  check(tp.contains('class TrashPage'), 'trash_page.dart 的 TrashPage');
  check(tp.contains('restoreFromTrash'), '还原走 AppState.restoreFromTrash');
  check(tp.contains('全部还原') && tp.contains('清空'), '全部还原 / 清空按钮');
  check(tp.contains('hideCurrentSnackBar') && tp.contains('_showMessage('),
      '回收站收起上一页的撤销条并合并自己的提示');
  check(
      ft.contains('if (_view == _FilesView.storage) _ensureIndex();'),
      '从回收站返回后立即刷新常驻文件索引');

  stdout.writeln('=== 5. FileIndex 暴露 root ===');
  final fi = read('lib/services/file_index.dart');
  check(fi.contains('String? get root => _root'), 'FileIndex.root getter');
  check(fi.contains('List<String> get extraRoots'), 'FileIndex.extraRoots getter');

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
