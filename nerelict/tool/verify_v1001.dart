// 0.10.1 回归：目录浏览——点文件夹进入 + 面包屑。
// 纯 Dart，可 `dart run tool/verify_v1001.dart`，不依赖 Flutter 引擎 / 网络 / 设备。
//
// 覆盖：
//   1. file_browser.dart 的路径判定、直接子项、子树取数、面包屑、最近的仍存在上级；
//   2. 真实临时目录：scanAllStorage 只把「子孙里有可显示文件」的目录列为目录项；
//   3. 源码层面：文件页真的接上了目录项 / 面包屑 / 返回退上级 / 作用域筛选与搜索。
import 'dart:io';

import 'package:nerelict/services/file_browser.dart';
import 'package:nerelict/services/file_index.dart';
import 'package:nerelict/services/file_kinds.dart';
import 'package:nerelict/services/storage_scanner.dart';
import 'package:nerelict/services/storage_scan_worker.dart';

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

final String sep = Platform.pathSeparator;

String at(String base, [String? a, String? b, String? c]) {
  var out = base;
  for (final part in <String?>[a, b, c]) {
    if (part == null) continue;
    out = joinDirPath(out, part);
  }
  return out;
}

String under(String base, List<String> parts) {
  var out = base;
  for (final part in parts) {
    out = joinDirPath(out, part);
  }
  return out;
}

LocalFile entry(String path, {bool dir = false}) => LocalFile(
      path: path,
      name: baseNameOfPath(path),
      size: dir ? 0 : 16,
      modifiedAt: DateTime(2026, 12, 26, 12),
      kind: dir ? LocalFileKind.other : kindOfName(baseNameOfPath(path)),
      isDir: dir,
    );

Future<void> main() async {
  _testPathHelpers();
  _testBreadcrumb();
  _testScopedLists();
  _testNearestExisting();
  await _testRealScan();
  _testSourceWiring();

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

void _testPathHelpers() {
  stdout.writeln('=== 1. 路径判定（纯函数）===');
  final base = sep == '\\' ? 'C:${sep}store' : '/storage/emulated/0';
  check(trimDirPath('$base$sep') == base, '去末尾分隔符');
  check(trimDirPath('/') == '/', 'POSIX 根保持原样');
  check(joinDirPath(base, 'Download') == '$base${sep}Download',
      'joinDirPath 拼一级');
  check(joinDirPath('$base$sep', 'Download') == '$base${sep}Download',
      '父目录末尾已有分隔符时不重复');
  final deep = at(base, 'Download', 'x');
  check(parentDirOf(deep) == at(base, 'Download'), 'parentDirOf 取上一级');
  check(parentDirOf(base) == parentDirOf(base), 'parentDirOf 对任意路径不抛错');
  check(baseNameOfPath(deep) == 'x', 'baseNameOfPath 取末段');
  check(baseNameOfPath(at(base, 'Download', 'x.mp4')) == 'x.mp4', '文件名末段保留扩展名');
  check(sameDirPath('$base$sep', base), 'sameDirPath 忽略末尾分隔符');
  check(!sameDirPath(base, at(base, 'Download')), '不同目录不相等');
  check(isUnderDir(at(base, 'Download', 'x.mp4'), base), '根之下的文件在子树里');
  check(isUnderDir(at(base, 'Download', 'x.mp4'), at(base, 'Download')),
      '直接子文件也在该目录子树里');
  check(!isUnderDir(at(base, 'Download2', 'x'), at(base, 'Download')),
      '同前缀的兄弟目录不算在子树里（Download2 ≠ Download）');
  check(!isUnderDir(base, base), '目录不严格位于自身之下');
  check(isDirectChildOf(at(base, 'Download'), base), '一级目录是根的直接子项');
  check(!isDirectChildOf(at(base, 'Download', 'x.mp4'), base), '孙级条目不是根的直接子项');
  check(!isDirectChildOf(base, base), '根不是自身的直接子项');
}

void _testBreadcrumb() {
  stdout.writeln('=== 2. 面包屑 ===');
  final base = sep == '\\' ? 'C:${sep}store' : '/storage/emulated/0';
  final extra = under(
      base, <String>['Android', 'data', 'com.nerelict', 'files', 'Nerelict']);
  final rootOnly = breadcrumbOf(null, root: base);
  check(rootOnly.length == 1 && rootOnly.single.label == kStorageRootLabel,
      '根级只有「内部存储」一段');
  check(rootOnly.single.path == base, '根段点击路径是存储根');
  final sub = at(base, 'Download', 'xxx');
  final chain = breadcrumbOf(sub, root: base);
  check(chain.map((c) => c.label).join(' › ') == '内部存储 › Download › xxx',
      '子目录链条：内部存储 › Download › xxx');
  check(
      chain[0].path == base &&
          chain[1].path == at(base, 'Download') &&
          chain[2].path == sub,
      '每一段都带可直接跳转的绝对路径');
  check(breadcrumbOf('$base$sep', root: base).length == 1, '根路径等同于根级');
  final extraChain =
      breadcrumbOf(at(extra, 'sub'), root: base, extraRoots: <String>[extra]);
  check(
      extraChain.map((c) => c.label).join(' › ') == '下载目录 › sub' &&
          extraChain.first.path == extra,
      '额外根之下从「下载目录」起算（先于主根前缀匹配）');
  final unknown = at(base, 'Ghost');
  final ghost = breadcrumbOf(unknown, root: base, extraRoots: <String>[extra]);
  check(
      ghost.length == 2 &&
          ghost.last.label == 'Ghost' &&
          ghost.last.path == unknown,
      '不在任何已知根下的目录：内部存储 › 末段，仍可看出在哪');
  check(breadcrumbOf(sub, root: '').isEmpty, '空 root 返回空链');
}

void _testScopedLists() {
  stdout.writeln('=== 3. 直接子项 / 子树取数 ===');
  final base = sep == '\\' ? 'C:${sep}store' : '/storage/emulated/0';
  final download = at(base, 'Download');
  final sub = at(download, 'sub');
  final dcim = at(base, 'DCIM');
  final extra = under(
      base, <String>['Android', 'data', 'com.nerelict', 'files', 'Nerelict']);

  final files = <LocalFile>[
    entry(at(base, 'a.mp4')),
    entry(at(download, 'b.mp4')),
    entry(at(sub, 'c.mp4')),
    entry(at(sub, 'd.jpg')),
    entry(at(dcim, 'e.jpg')),
    entry(at(extra, 'f.mp4')),
  ];
  final dirs = <LocalFile>[
    entry(download, dir: true),
    entry(sub, dir: true),
    entry(dcim, dir: true),
  ];

  check(
      childDirsOf(dirs, base).map((d) => d.name).toList().join(',') ==
          'Download,DCIM',
      'childDirsOf 只返回直接子目录（不含孙目录 sub）');
  check(childFilesOf(files, base).map((f) => f.name).join(',') == 'a.mp4',
      'childFilesOf 只返回直接文件（根级只有 a.mp4）');
  check(childFilesOf(files, download).map((f) => f.name).join(',') == 'b.mp4',
      '进入 Download 后只列它的直接文件');
  check(
      childDirsOf(dirs, download).single.name == 'sub', 'Download 下直接子目录是 sub');
  check(childFilesOf(files, sub).length == 2 && childDirsOf(dirs, sub).isEmpty,
      'sub 下直接文件 c.mp4 / d.jpg，没有子目录');

  final rootScope = scopeFilesOf(files, dir: base, root: base);
  check(rootScope.length == 6, '根级作用域 = 全盘文件（含额外下载目录里的 f.mp4）');
  final dlScope = scopeFilesOf(files, dir: download, root: base);
  check(dlScope.map((f) => f.name).join(',') == 'b.mp4,c.mp4,d.jpg',
      'Download 子树作用域 = 它自己与 sub 里的文件，不含兄弟目录');
  check(scopeFilesOf(files, dir: dcim, root: base).single.name == 'e.jpg',
      'DCIM 子树只有自己的文件');
  check(scopeFilesOf(files, dir: at(base, 'Nope'), root: base).isEmpty,
      '不存在的目录作用域为空');

  final allDirs = scopeDirsOf(dirs, dir: base, root: base);
  check(allDirs.length == 3, '根级搜索目录范围 = 全部目录项');
  final dlDirs = scopeDirsOf(dirs, dir: download, root: base);
  check(dlDirs.length == 1 && dlDirs.single.path == sub,
      'Download 下搜索只含子孙目录 sub');
  check(scopeDirsOf(dirs, dir: sub, root: base).isEmpty, 'sub 下没有可搜索的子孙目录');
}

void _testNearestExisting() {
  stdout.writeln('=== 4. 重扫后目录消失：退到最近仍存在的上级 ===');
  final base = sep == '\\' ? 'C:${sep}store' : '/storage/emulated/0';
  final download = at(base, 'Download');
  final sub = at(download, 'sub');
  final dirs = <LocalFile>[entry(download, dir: true), entry(sub, dir: true)];
  check(nearestExistingDir(sub, root: base, dirs: dirs) == sub, '目录还在：留在原处');
  check(nearestExistingDir('$sub$sep', root: base, dirs: dirs) == sub,
      '带尾分隔符的路径规范化为同一目录');
  check(nearestExistingDir(at(sub, 'gone'), root: base, dirs: dirs) == sub,
      '当前目录没了 → 退到仍存在的父目录 sub');
  check(
      nearestExistingDir(at(download, 'gone', 'deep'),
              root: base, dirs: dirs) ==
          download,
      '当前与父都不在 → 退到仍存在的祖先 Download');
  check(
      nearestExistingDir(at(base, 'Ghost', 'deep'), root: base, dirs: dirs) ==
          null,
      '没有仍存在的上级 → 回根（null）');
  check(nearestExistingDir(base, root: base, dirs: dirs) == null, '根仍是根');
  check(
      nearestExistingDir(null, root: base, dirs: dirs) == null, 'null 仍是 null');
  check(nearestExistingDir(sub, root: base, dirs: const <LocalFile>[]) == null,
      '索引里一个目录都没有 → 回根');
  final extra = under(
      base, <String>['Android', 'data', 'com.nerelict', 'files', 'Nerelict']);
  check(
      nearestExistingDir(at(extra, 'x'),
              root: base, dirs: dirs, extraRoots: <String>[extra]) ==
          extra,
      '额外根子树不产目录项：退到额外根本身');
}

Future<void> _testRealScan() async {
  stdout.writeln('=== 5. 真实目录扫描：目录项只为有可显示文件的目录产出 ===');
  final root = await Directory.systemTemp.createTemp('nerelict_nav_');
  try {
    Future<void> write(String rel, List<int> bytes) async {
      final f = File(at(root.path, rel));
      await f.parent.create(recursive: true);
      await f.writeAsBytes(bytes);
    }

    final mp4 = <int>[
      0x00,
      0x00,
      0x00,
      0x18,
      0x66,
      0x74,
      0x79,
      0x70,
      0x69,
      0x73,
      0x6F,
      0x6D
    ];
    await write(at('Movies', '2026', 'clip.mp4'), mp4);
    await write(at('Pics', 'p.jpg'), <int>[0xFF, 0xD8, 0xFF, 0xE0]);
    await write(at('Mixed', 'note.txt'), 'hello'.codeUnits);
    await Directory(at(root.path, 'Empty')).create(recursive: true);
    await Directory(at(root.path, 'Empty', 'Nested')).create(recursive: true);
    for (var i = 0; i < 3; i++) {
      await write(at('OnlySegments', '$i.ts'), <int>[0x47, 0, 1, 2]);
    }
    await write(at('Junk', 'seg_${'a' * 32}.bin'), <int>[1, 2, 3]);
    await write('root.mp4', mp4);

    final result = await scanAllStorage(root: root.path);
    final dirRels = result.dirs
        .map(
            (d) => d.path.substring(root.path.length + 1).replaceAll('\\', '/'))
        .toSet();
    check(
        dirRels.containsAll(<String>['Movies', 'Movies/2026', 'Pics', 'Mixed']),
        '有可显示文件的目录与它的祖先都产出目录项（Movies / Movies/2026 / Pics / Mixed）');
    check(!dirRels.contains('Empty') && !dirRels.contains('Empty/Nested'),
        '空目录与其空子目录不出现');
    check(!dirRels.contains('OnlySegments'), '只剩 HLS 分片的目录不出现');
    check(!dirRels.contains('Junk'), '只剩下载半成品的目录不出现');
    check(result.files.every((f) => !f.isDir), '结果 files 里没有目录');
    check(result.dirs.every((d) => d.isDir && d.size == 0), '目录项 isDir、无大小');
    check(!result.dirs.any((d) => d.path == root.path), '根自身不在目录项里');

    final topDirs =
        childDirsOf(result.dirs, root.path).map((d) => d.name).toSet();
    check(
        topDirs.containsAll(<String>['Movies', 'Pics', 'Mixed']) &&
            topDirs.length == 3,
        '根级直接子目录只有 Movies / Pics / Mixed');
    final topFiles =
        childFilesOf(result.files, root.path).map((f) => f.name).toList();
    check(topFiles.length == 1 && topFiles.single == 'root.mp4',
        '根级直接文件只有 root.mp4');
    final children = childDirsOf(result.dirs, at(root.path, 'Movies'));
    check(children.length == 1 && children.single.name == '2026',
        '点 Movies 进去看到子目录 2026');
    final movies = scopeFilesOf(result.files,
        dir: at(root.path, 'Movies'), root: root.path);
    check(movies.length == 1 && movies.single.name == 'clip.mp4',
        'Movies 子树里只有 clip.mp4（下拉两层）');
    final chain =
        breadcrumbOf(at(root.path, 'Movies', '2026'), root: root.path);
    check(
        chain.map((c) => c.label).join(' › ') == '内部存储 › Movies › 2026' &&
            chain[1].path == at(root.path, 'Movies'),
        '真实路径的面包屑可逐段跳转');

    // FileIndex：目录与文件同步落地，reset 后一起清掉
    final index = FileIndex.instance;
    index.reset();
    await index.ensureFresh(root: root.path);
    check(
        index.dirs.length == result.dirs.length, 'FileIndex.dirs 与扫描结果的目录数一致');
    check(index.files.every((f) => !f.isDir), 'FileIndex.files 仍只含文件');
    index.reset();
    check(index.dirs.isEmpty, 'FileIndex.reset 清空目录');
  } finally {
    try {
      await root.delete(recursive: true);
    } catch (_) {}
    await StorageScanWorker.instance.close();
  }
}

void _testSourceWiring() {
  stdout.writeln('=== 6. 源码接线：文件页的目录浏览 ===');
  final ft = read('lib/ui/files_tab.dart');
  check(ft.contains("import '../services/file_browser.dart';"),
      'files_tab 引入目录导航纯函数');
  check(ft.contains('String? _browseDir;'), '有当前浏览目录状态 _browseDir');
  check(ft.contains('bool get _inFolder'), '有面向返回键 / 标题的 _inFolder');
  check(
      ft.contains('void _enterDir(LocalFile dir)') &&
          ft.contains('_enterDir(file);'),
      '点文件夹进入 _enterDir');
  check(
      ft.contains('void _jumpToDir(String path)') &&
          ft.contains('onTap: _jumpToDir'),
      '面包屑点击走 _jumpToDir');
  check(
      ft.contains('class _Breadcrumb') && ft.contains('crumbs: breadcrumbOf('),
      '有 _Breadcrumb 组件并接上 breadcrumbOf');
  check(ft.contains('class _Breadcrumb') && ft.contains('Icons.chevron_right'),
      '面包屑分隔与目录行都有 › 提示');
  check(
      ft.contains('_scroll.jumpTo(end)') &&
          ft.contains('ScrollController()') &&
          !ft.contains('reverse: true'),
      '面包屑左对齐，超宽时自动滚到当前层末尾');
  check(
      ft.contains('snap.directDirsOf(current)') &&
          ft.contains('snap.directFilesOf(current)'),
      '未筛选清单 = 直接子目录 + 直接文件');
  check(
      ft.contains('snap.scopeFilesOf(current)') &&
          ft.contains('snap.scopeDirsOf(current)'),
      '筛选 / 搜索以当前目录子树为范围');
  check(ft.contains('_index.snapshot.countsFor(_scopeDir)'),
      '宫格计数按子树作用域从快照 O(1) 取数');
  check(ft.contains('_dirLabelFor') && ft.contains('relativeDirOf('),
      '递归结果仍逐行标相对目录');
  check(ft.contains('String get _scopeDir'), '子目录作用域 getter 存在');
  check(
      ft.contains('void _goUpDir()') &&
          ft.contains('if (_inFolder) _goUpDir();'),
      '返回在筛选之后退上一级目录');
  check(ft.contains('!_inFolder'), '_inFolder 参与 _canLeaveFiles');
  check(
      ft.contains('if (file.isDir) {') &&
          ft.contains('if (_selecting) return;') &&
          ft.contains('_enterDir(file);'),
      '_openFile 先处理文件夹：进入；多选态下不可选');
  check(
      ft.contains('onLongPress: file.isDir ? null :') &&
          ft.contains('onMenu: file.isDir ? null :'),
      '文件夹不接长按多选与行尾 ⋮ 菜单');
  check(ft.contains('if (widget.selecting && !file.isDir)'), '多选框不给文件夹');
  check(ft.contains('if (widget.file.isDir) return;'), '文件夹不发起媒体元数据探测');
  check(ft.contains('file.isDir ? file.name : file.title'), '文件夹名不按扩展名截断');
  check(
      ft.contains('_selectionAppBar(List<LocalFile> visible)'), '多选标题栏接收可见清单');
  check(ft.contains("visible.where((f) => !f.isDir).map((f) => f.path)"),
      '全选当前列表只选文件');
  check(ft.contains('class _FolderEmpty') && ft.contains('这个文件夹里没有可显示的内容'),
      '空文件夹有单独空态');
  check(ft.contains('nearestExistingDir('), '重扫后目录消失会自动退上级');
  check(ft.contains("_browseDir = null;"), '切回整个存储 / 从概览按类型回来都回根');
  check(ft.contains('_buildListArea('), '列表区分支抽到 _buildListArea');

  final scanner = read('lib/services/storage_scanner.dart');
  check(scanner.contains('final List<LocalFile> dirs;'),
      'StorageScanResult 有 dirs');
  check(scanner.contains('dirCandidates') && scanner.contains('emittedDirs'),
      '扫描器登记目录候选、文件收录时吐祖先');
  check(
      scanner.contains('ctx.emit(out, dirsOut)') &&
          scanner.contains('List<LocalFile> dirs)? onChunk'),
      '增量回调同时带文件与目录快照');
  final index = read('lib/services/file_index.dart');
  check(
      index.contains('List<LocalFile> get dirs => _snapshot.dirs;') &&
          index.contains('files: partialFiles') &&
          index.contains('dirs: partialDirs') &&
          index.contains('dirs: result.dirs'),
      'FileIndex 快照同步保存目录（getter / 增量 / 落地）');
}
