// 0.10.3 回归：目录管理完整版 + 按站点自动接管例外。
// 纯 Dart，可 `dart run tool/verify_v1003.dart`。
import 'dart:convert';
import 'dart:io';

import 'package:nerelict/models/media_format_hint.dart';
import 'package:nerelict/services/app_paths.dart';
import 'package:nerelict/services/file_browser.dart';
import 'package:nerelict/services/file_index.dart';
import 'package:nerelict/services/file_kinds.dart';
import 'package:nerelict/services/file_trash.dart';
import 'package:nerelict/services/folder_manager.dart';
import 'package:nerelict/services/storage_scan_worker.dart';
import 'package:nerelict/services/takeover_arbiter.dart';
import 'package:nerelict/services/takeover_exceptions.dart';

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
  _testTakeoverExceptions();
  await _testFolderManager();
  await _testJournalRecovery();
  await _testTrashDirectories();
  await _testIndexFolderOps();
  _testArbiterExceptions();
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

void _testTakeoverExceptions() {
  stdout.writeln('=== 1. 自动接管例外规则 ===');
  check(TakeoverExceptions.normalizeRule('HTTPS://Example.COM/') == 'example.com',
      '去 scheme / 大小写 / 尾部斜杠');
  check(TakeoverExceptions.normalizeRule('*.Example.com') == 'example.com',
      '前导 *. 归一化为域名后缀规则');
  check(
      TakeoverExceptions.normalizeRule('https://example.com/videos/?a=1#b') ==
          'example.com/videos',
      '路径规则去 query / fragment / 尾部斜杠');
  check(
      TakeoverExceptions.normalizeRule('') == null &&
          TakeoverExceptions.normalizeRule('bad domain') == null &&
          TakeoverExceptions.normalizeRule('https://') == null,
      '空 / 含空白 / 空 host 判非法');
  final any = <String>['example.com'];
  check(
      TakeoverExceptions.matchesPage('https://example.com/watch', any) &&
          TakeoverExceptions.matchesPage('https://sub.example.com/a', any) &&
          !TakeoverExceptions.matchesPage('https://notexample.com/a', any) &&
          !TakeoverExceptions.matchesPage('https://example.com.evil.test/a', any),
      '域名精确或子域名匹配，不被前缀兄弟域误伤');
  final path = <String>['example.com/videos'];
  check(
      TakeoverExceptions.matchesPage('https://example.com/videos', path) &&
          TakeoverExceptions.matchesPage('https://m.example.com/videos/123', path) &&
          !TakeoverExceptions.matchesPage('https://example.com/videos2', path) &&
          !TakeoverExceptions.matchesPage('https://example.com/other', path),
      '路径按目录边界匹配');
  check(
      TakeoverExceptions.matchesPage(
            'https://example.com:8443/a',
            <String>['example.com:8443'],
          ) &&
          !TakeoverExceptions.matchesPage(
            'https://example.com/a',
            <String>['example.com:8443'],
          ),
      '带端口规则同时校验端口');
}

Future<void> _testFolderManager() async {
  stdout.writeln('=== 2. 新建 / 重命名 / 移动 / 冲突与边界 ===');
  final tmp = await Directory.systemTemp.createTemp('nerelict_folder_');
  try {
    final root = joinPath(tmp.path, 'store');
    final download = joinPath(root, 'Download');
    await Directory(download).create(recursive: true);
    final fm = FolderManager(journalDir: joinPath(tmp.path, 'journal'));

    check(FolderManager.normalizeName('  .Bad:Name?  ') == 'Bad_Name_',
        '文件夹名清理非法字符、前导点与空白');
    final created = await fm.createFolder(
      parent: download,
      name: 'New Folder',
      root: root,
    );
    check(await Directory(created).exists(), 'createFolder 实际创建目录');
    try {
      await fm.createFolder(parent: download, name: 'New Folder', root: root);
      check(false, '同名新建应拒绝');
    } on FolderConflictException catch (e) {
      check(e.suggestedName == 'New Folder_2', '同名新建冲突给出 _2 建议名');
    }

    var deep = root;
    for (var i = 1; i <= 6; i++) {
      deep = joinPath(deep, 'L$i');
      await Directory(deep).create();
    }
    final atLimit =
        await fm.createFolder(parent: deep, name: 'AtLimit', root: root);
    check(await Directory(atLimit).exists(), '第 8 层目录仍可新建');
    try {
      await fm.createFolder(parent: atLimit, name: 'TooDeep', root: root);
      check(false, '超过扫描深度上限应拒绝');
    } on FolderManagerException {
      check(true, '超过扫描深度上限拒绝新建');
    }

    final album = joinPath(download, 'Album');
    await Directory(joinPath(album, 'sub')).create(recursive: true);
    await File(joinPath(joinPath(album, 'sub'), 'clip.mp4'))
        .writeAsBytes(<int>[1, 2, 3]);
    await File(joinPath(album, 'note.txt')).writeAsString('hello');
    final renamed =
        await fm.renameFolder(source: album, newName: 'Album2', root: root);
    check(
        renamed == joinPath(download, 'Album2') &&
            !await Directory(album).exists() &&
            await File(renamePath(renamed, 'sub/clip.mp4')).exists() &&
            await File(joinPath(renamed, 'note.txt')).exists(),
        'renameFolder 整树改名并保留子目录与文件');
    final target = joinPath(download, 'Target');
    await Directory(target).create();
    try {
      await fm.renameFolder(source: renamed, newName: 'Target', root: root);
      check(false, '重命名到同名目录应拒绝');
    } on FolderConflictException {
      check(true, '重命名冲突拒绝覆盖');
    }

    final source = joinPath(download, 'Source');
    await Directory(joinPath(source, 'sub/deep')).create(recursive: true);
    await File(joinPath(source, 'a.txt')).writeAsString('source');
    await fm.moveFolder(source: source, targetParent: root, root: root);
    final moved = joinPath(root, 'Source');
    check(
        !await Directory(source).exists() &&
            await File(joinPath(moved, 'a.txt')).exists() &&
            await Directory(joinPath(moved, 'sub/deep')).exists(),
        'moveFolder 移动父目录且保留空子目录');
    try {
      await fm.moveFolder(
        source: moved,
        targetParent: joinPath(moved, 'sub'),
        root: root,
      );
      check(false, '移动到自身子孙应拒绝');
    } on FolderManagerException {
      check(true, '禁止把文件夹移动到自身或子目录');
    }
    final dest = joinPath(root, 'Dest');
    final occupied = joinPath(dest, 'Source');
    await Directory(occupied).create(recursive: true);
    await File(joinPath(occupied, 'keep.txt')).writeAsString('keep');
    String? suggested;
    try {
      await fm.moveFolder(source: moved, targetParent: dest, root: root);
    } on FolderConflictException catch (e) {
      suggested = e.suggestedName;
      check(e.suggestedName == 'Source_2', '移动冲突建议自动改名');
    }
    check(suggested != null && await File(joinPath(occupied, 'keep.txt')).exists(),
        '冲突时目标原内容未受影响');
    final moved2 = await fm.moveFolder(
      source: moved,
      targetParent: dest,
      root: root,
      desiredName: suggested,
    );
    check(
        moved2.path == joinPath(dest, 'Source_2') &&
            await File(joinPath(occupied, 'keep.txt')).exists() &&
            await File(joinPath(moved2.path, 'a.txt')).exists(),
        '按建议名移动，不覆盖已有同名目录');
    final stats = await FolderManager.measureFolder(moved2.path);
    check(stats.files == 1 && stats.bytes == 6 && stats.dirs >= 3,
        'measureFolder 统计文件数 / 字节 / 目录');
  } finally {
    await tmp.delete(recursive: true);
  }
}

String renamePath(String dir, String rel) =>
    joinPath(dir, rel.replaceAll('/', Platform.pathSeparator));

Future<void> _testJournalRecovery() async {
  stdout.writeln('=== 3. 跨挂载点复制回退 / 操作日志 / 恢复 ===');
  final tmp = await Directory.systemTemp.createTemp('nerelict_journal_');
  try {
    final root = await Directory(joinPath(tmp.path, 'root')).create();
    final jd = joinPath(tmp.path, 'journal');
    final src = Directory(joinPath(root.path, 'Cross/Source'));
    await Directory(joinPath(src.path, 'sub/empty')).create(recursive: true);
    await File(joinPath(src.path, 'sub/a.bin')).writeAsBytes(<int>[1, 2, 3, 4]);
    await Directory(joinPath(root.path, 'CrossDest')).create();
    final fm = FolderManager(
      journalDir: jd,
      moveRenameHook: (from, to) async =>
          throw FileSystemException('EXDEV simulated', from),
    );
    final out = await fm.moveFolder(
      source: src.path,
      targetParent: joinPath(root.path, 'CrossDest'),
      root: root.path,
    );
    final target = out.path;
    check(
        !out.cleanupPending &&
            out.warning == null &&
            !await Directory(src.path).exists() &&
            await File(renamePath(target, 'sub/a.bin')).exists() &&
            await Directory(renamePath(target, 'sub/empty')).exists(),
        '强制 rename 失败走复制校验 + rename + 删源，空子目录保留');
    check(
        !await Directory(jd).exists() ||
            (await Directory(jd).list().toList()).isEmpty,
        '成功后清理操作日志');

    Future<void> writeJournal(String id, Map<String, Object?> j) async {
      await Directory(jd).create(recursive: true);
      await File(joinPath(jd, '$id.json')).writeAsString(jsonEncode(j));
    }

    // A：已提交目标、待清理源 → 恢复只删源
    final aSrc = joinPath(root.path, 'RecoverSrc/Keep');
    final aTgt = joinPath(root.path, 'RecoverTgt/Keep');
    await Directory(joinPath(aSrc, 'empty')).create(recursive: true);
    await File(joinPath(aSrc, 'x.bin')).writeAsBytes(<int>[9, 8, 7, 6]);
    await Directory(joinPath(aTgt, 'empty')).create(recursive: true);
    await File(joinPath(aTgt, 'x.bin')).writeAsBytes(<int>[9, 8, 7, 6]);
    await writeJournal('a', <String, Object?>{
      'version': 1,
      'id': 'a',
      'root': root.path,
      'source': aSrc,
      'target': aTgt,
      'staging': joinPath(root.path, 'RecoverTgt/.nerelict_move_a'),
      'phase': 'cleanup',
      'dirs': <String>['', 'empty'],
      'files': <List<Object>>[
        <Object>['x.bin', 4],
      ],
    });
    final fmRecover = FolderManager(journalDir: jd);
    check(await fmRecover.recoverPending() >= 1, 'recoverPending 处理 cleanup 日志');
    check(
        !await Directory(aSrc).exists() &&
            await File(joinPath(aTgt, 'x.bin')).exists() &&
            !await File(joinPath(jd, 'a.json')).exists(),
        '目标校验完整时才清理源并删除日志');

    // B：复制中断，staging 未提交 → 清 staging，源保留
    final bSrc = joinPath(root.path, 'CopySrc/Folder');
    await Directory(bSrc).create(recursive: true);
    await File(joinPath(bSrc, 'orig.txt')).writeAsString('orig');
    final bStaging = joinPath(root.path, 'CopyDst/.nerelict_move_b');
    await Directory(bStaging).create(recursive: true);
    await File(joinPath(bStaging, 'orig.txt')).writeAsString('half');
    await writeJournal('b', <String, Object?>{
      'version': 1,
      'id': 'b',
      'root': root.path,
      'source': bSrc,
      'target': joinPath(root.path, 'CopyDst/Folder'),
      'staging': bStaging,
      'phase': 'copying',
      'dirs': <String>[''],
      'files': <List<Object>>[
        <Object>['orig.txt', 4],
      ],
    });
    await fmRecover.recoverPending();
    check(
        !await Directory(bStaging).exists() &&
            await File(joinPath(bSrc, 'orig.txt')).exists() &&
            !await Directory(joinPath(root.path, 'CopyDst/Folder')).exists() &&
            !await File(joinPath(jd, 'b.json')).exists(),
        '未提交 staging 被清理，源文件完整保留');

    // C：目标校验不通过 → 绝不删源、不删日志
    final cSrc = joinPath(root.path, 'BadSrc/Keep');
    final cTgt = joinPath(root.path, 'BadTgt/Keep');
    await Directory(cSrc).create(recursive: true);
    await File(joinPath(cSrc, 'c.bin')).writeAsBytes(<int>[1, 2, 3, 4]);
    await Directory(cTgt).create(recursive: true);
    await File(joinPath(cTgt, 'c.bin')).writeAsBytes(<int>[1, 2]);
    await writeJournal('c', <String, Object?>{
      'version': 1,
      'id': 'c',
      'root': root.path,
      'source': cSrc,
      'target': cTgt,
      'staging': joinPath(root.path, 'BadTgt/.nerelict_move_c'),
      'phase': 'cleanup',
      'dirs': <String>[''],
      'files': <List<Object>>[
        <Object>['c.bin', 4],
      ],
    });
    await fmRecover.recoverPending();
    check(
        await Directory(cSrc).exists() &&
            await File(joinPath(cSrc, 'c.bin')).exists() &&
            await File(joinPath(jd, 'c.json')).exists(),
        '目标不完整时不删源、不清日志');
  } finally {
    await tmp.delete(recursive: true);
  }
}

Future<void> _testTrashDirectories() async {
  stdout.writeln('=== 4. 回收站目录条目 / 整目录还原 / 清理 ===');
  final tmp = await Directory.systemTemp.createTemp('nerelict_trashdir_');
  final appBase = Directory(joinPath(tmp.path, 'appbase'));
  FileTrash.debugDownloadDirOverride = () async => appBase;
  try {
    final publicRoot = joinPath(tmp.path, 'sdcard/Download');
    final folder = joinPath(publicRoot, 'FolderA');
    await Directory(joinPath(folder, 'sub')).create(recursive: true);
    await Directory(joinPath(folder, 'zero')).create(recursive: true);
    await File(joinPath(folder, 'sub/a.txt')).writeAsString('hello');
    final trashed = await FileTrash.moveToTrash(folder);
    check(
        trashed != null &&
            !await Directory(folder).exists() &&
            await Directory(trashed).exists() &&
            await File('$trashed${FileTrash.originSuffix}').exists(),
        'moveToTrash 可整体搬目录并写 .origin');
    final listed = await FileTrash.list();
    final entry = listed.where((e) => e.trashPath == trashed).singleOrNull;
    check(
        entry != null &&
            entry.isDir &&
            entry.name == 'FolderA' &&
            entry.itemCount == 1 &&
            entry.size == 5 &&
            entry.originPath == folder,
        'list 返回目录条目（项数 / 大小 / 原位置）');
    final restored = await FileTrash.restore(trashed!);
    check(
        restored == folder &&
            await File(joinPath(folder, 'sub/a.txt')).exists() &&
            await Directory(joinPath(folder, 'zero')).exists() &&
            !await Directory(trashed).exists(),
        'restore 把整目录与空子目录还原到原路径');

    final trashed2 = await FileTrash.moveToTrash(folder);
    await Directory(folder).create(recursive: true);
    await File(joinPath(folder, 'existing.txt')).writeAsString('keep');
    final restoredConflict = await FileTrash.restore(trashed2!);
    check(
        restoredConflict != null &&
            restoredConflict != folder &&
            await File(joinPath(folder, 'existing.txt')).exists() &&
            await File(joinPath(restoredConflict, 'sub/a.txt')).exists(),
        '同名目标冲突时目录还原追加后缀，不覆盖现有目录');

    final trashDir = joinPath(appBase.path, FileTrash.dirName);
    final expiredSrc = joinPath(publicRoot, 'Expired');
    await Directory(expiredSrc).create(recursive: true);
    await File(joinPath(expiredSrc, 'old.bin')).writeAsBytes(<int>[1, 2, 3]);
    final expiredTrash = await FileTrash.moveToTrash(expiredSrc);
    await Future<void>.delayed(const Duration(milliseconds: 5));
    await FileTrash.purgeExpired(keep: Duration.zero);
    final afterExpire = await FileTrash.list();
    check(
        FileTrash.keepFor == const Duration(days: 7) &&
            !await Directory(expiredTrash!).exists() &&
            !await File('$expiredTrash${FileTrash.originSuffix}').exists() &&
            afterExpire.every((e) => e.trashPath != expiredTrash),
        '过期清理递归删除目录条目及旁注，默认保留 7 天');

    final junk = joinPath(publicRoot, 'Junk');
    await Directory(junk).create();
    final junkTrash = await FileTrash.moveToTrash(junk);
    check(await FileTrash.purgeOne(junkTrash!), 'purgeOne 可递归彻底删除目录条目');
    check(
        !await Directory(junkTrash).exists() &&
            !await File('$junkTrash${FileTrash.originSuffix}').exists(),
        '彻底删除同时清掉目录与 .origin');

    // 清空：2 目录 + 1 文件，旁注不计入条目数
    for (final name in <String>['P1', 'P2']) {
      final d = joinPath(publicRoot, name);
      await Directory(d).create(recursive: true);
      await File(joinPath(d, 'x.txt')).writeAsString('x');
      await FileTrash.moveToTrash(d);
    }
    final oneFile = joinPath(publicRoot, 'one.txt');
    await File(oneFile).writeAsString('one');
    await FileTrash.moveToTrash(oneFile);
    final beforePurge = (await FileTrash.list()).where((e) => !e.isDir).length;
    final n = await FileTrash.purgeAll();
    check(
        n == 3 &&
            beforePurge == 1 &&
            (await Directory(trashDir).list().toList()).isEmpty,
        'purgeAll 递归清空目录与文件并跳过 .origin 计数');
  } finally {
    FileTrash.debugDownloadDirOverride = null;
    await tmp.delete(recursive: true);
  }
}

Future<void> _testIndexFolderOps() async {
  stdout.writeln('=== 5. FileIndex 目录级就地回写 ===');
  final tmp = await Directory.systemTemp.createTemp('nerelict_idxdir_');
  try {
    final root = Directory(joinPath(tmp.path, 'store'));
    await Directory(joinPath(root.path, 'A/sub')).create(recursive: true);
    await File(joinPath(root.path, 'A/sub/clip.mp4'))
        .writeAsBytes(<int>[0, 0, 0, 24, 0x66, 0x74, 0x79, 0x70]);
    await Directory(joinPath(root.path, 'B')).create();
    await File(joinPath(root.path, 'B/keep.txt')).writeAsString('k');
    final idx = FileIndex.createForTest();
    await idx.ensureFresh(root: root.path);
    final newDir = LocalFile(
      path: joinPath(root.path, 'New'),
      name: 'New',
      size: 0,
      modifiedAt: DateTime.now(),
      kind: LocalFileKind.other,
      isDir: true,
    );
    idx.applyFolderAdded(newDir);
    check(
        idx.snapshot.directDirsOf(root.path).any((d) => d.name == 'New') &&
            idx.snapshot.totalInScope(newDir.path) == 0,
        'applyFolderAdded 让新空目录立即可见且计数为 0');
    final oldA = joinPath(root.path, 'A');
    final newA = joinPath(root.path, 'A2');
    idx.applyFolderPathChange(oldA, newA);
    check(
        idx.files.any((f) => f.path == renamePath(newA, 'sub/clip.mp4')) &&
            idx.files.every((f) => !isUnderDir(f.path, oldA)) &&
            idx.dirs.any((d) => d.path == joinPath(newA, 'sub')) &&
            idx.dirs.every((d) => !isUnderDir(d.path, oldA)),
        'applyFolderPathChange 整树改写文件 / 目录，旧前缀清空');
    idx.applyFolderRemoved(newA);
    check(
        idx.files.every((f) => !isUnderDir(f.path, newA)) &&
            idx.dirs.every((d) => !isUnderDir(d.path, newA)) &&
            idx.files.any((f) => f.name == 'keep.txt'),
        'applyFolderRemoved 移除子树，兄弟目录保留');
    idx.applyFolderRemoved(newDir.path);
    check(idx.dirs.every((d) => d.name != 'New'), '空文件夹可被目录删除回写移除');
  } finally {
    await StorageScanWorker.instance.close();
    await tmp.delete(recursive: true);
  }
}

class _FakeClock implements TakeoverTimerScheduler {
  Duration current = Duration.zero;
  final List<_FakeTimer> _timers = <_FakeTimer>[];
  int _seq = 0;
  @override
  Object schedule(Duration delay, void Function() callback) {
    final t = _FakeTimer(
      ++_seq,
      current + (delay.isNegative ? Duration.zero : delay),
      callback,
    );
    _timers.add(t);
    return t;
  }

  @override
  void cancel(Object handle) {
    if (handle is _FakeTimer) handle.cancelled = true;
    _timers.remove(handle);
  }

  void advance(Duration delta) {
    final target = current + delta;
    while (true) {
      _FakeTimer? next;
      for (final t in _timers) {
        if (t.cancelled || t.due > target) continue;
        if (next == null || t.due < next.due || (t.due == next.due && t.id < next.id)) {
          next = t;
        }
      }
      if (next == null) break;
      _timers.remove(next);
      current = next.due;
      next.callback();
    }
    current = target;
  }
}

class _FakeTimer {
  _FakeTimer(this.id, this.due, this.callback);
  final int id;
  final Duration due;
  final void Function() callback;
  bool cancelled = false;
}

void _testArbiterExceptions() {
  stdout.writeln('=== 6. 仲裁器：命中例外不自动打开，仍可手动 ===');
  final clock = _FakeClock();
  final effects = <TakeoverEffect>[];
  final arbiter = TakeoverArbiter(
    windowId: 'main',
    now: () => clock.current,
    timers: clock,
    onEffect: effects.add,
  );
  void runClick(String page, {required int sid}) {
    arbiter.beginDocument(page);
    arbiter.setTakeoverExceptions(<String>['preview.test', 'example.com/videos']);
    arbiter.pointerDown(TakeoverPointerDown(
      sessionId: sid,
      x: 10,
      y: 10,
      pageUrl: page,
      title: '预览页',
      trusted: true,
      generation: arbiter.pageGeneration,
    ));
    clock.advance(const Duration(milliseconds: 80));
    arbiter.pointerUp(TakeoverPointerUp(
      sessionId: sid,
      x: 10,
      y: 10,
      trusted: true,
      generation: arbiter.pageGeneration,
    ));
    arbiter.observeCandidate(TakeoverCandidate(
      url: 'https://cdn.test/v$sid.mp4',
      sessionId: sid,
      formatHint: MediaFormatHint.progressive,
      activePlayback: true,
      overlay: true,
      overlayScore: 80,
      visible: true,
      generation: arbiter.pageGeneration,
    ));
    clock.advance(const Duration(milliseconds: 700));
  }

  runClick('https://preview.test/list', sid: 1);
  check(
      effects.whereType<StopSoundEffect>().isEmpty &&
          effects.whereType<OpenPlayerEffect>().isEmpty &&
          effects.whereType<ManualFloatEffect>().isNotEmpty,
      '命中域名例外：不生成停声 / 打开，只出手动浮标');

  runClick('https://example.com/videos/123', sid: 2);
  check(effects.whereType<OpenPlayerEffect>().isEmpty, '命中路径例外同样不自动打开');

  runClick('https://example.com/other', sid: 3);
  final stop = effects.whereType<StopSoundEffect>().isNotEmpty;
  check(stop, '未命中例外的页面仍进入自动接管停声步骤');
  final lastStop = effects.whereType<StopSoundEffect>().last;
  arbiter.completeStopSound(lastStop.token, success: true);
  check(
      effects.whereType<OpenPlayerEffect>().isNotEmpty &&
          effects.whereType<OpenPlayerEffect>().last.decision.session.sessionId == 3,
      '未命中例外：停声成功后正常打开播放器');

  runClick('https://example.com/other', sid: 4);
  final opensBefore = effects.whereType<OpenPlayerEffect>().length;
  arbiter.setTakeoverExceptions(<String>[]);
  arbiter.observeCandidate(TakeoverCandidate(
    url: 'https://cdn.test/late4.mp4',
    sessionId: 4,
    formatHint: MediaFormatHint.progressive,
    activePlayback: true,
    visible: true,
    generation: arbiter.pageGeneration,
  ));
  clock.advance(const Duration(seconds: 2));
  check(effects.whereType<OpenPlayerEffect>().length == opensBefore,
      '规则变化取消待决自动接管，不迟到打开');
  arbiter.dispose();
}

void _testSourceWiring() {
  stdout.writeln('=== 7. 源码接线 ===');
  final ft = read('lib/ui/files_tab.dart');
  check(
      ft.contains('_showNewFolderDialog') &&
          ft.contains('_showFolderMenu') &&
          ft.contains('_renameFolder') &&
          ft.contains('_moveFolder') &&
          ft.contains('_deleteFolder') &&
          ft.contains('_openDirShortcuts') &&
          ft.contains('showFolderMoveSheet') &&
          ft.contains('FileTrash.moveToTrash(old)') &&
          ft.contains('applyFolderPathChange') &&
          ft.contains('noteFolderMoved') &&
          ft.contains('noteFolderTrashed'),
      '文件页接入新建 / 重命名 / 移动 / 递归删除 / 最近常用与状态同步');
  final fi = read('lib/services/file_index.dart');
  check(
      fi.contains('void applyFolderAdded') &&
          fi.contains('void applyFolderPathChange') &&
          fi.contains('void applyFolderRemoved'),
      'FileIndex 目录级 apply* 就位');
  final ss = read('lib/state/settings_state.dart');
  check(
      ss.contains("_kRecentDirs = 'recent_dirs'") &&
          ss.contains("_kPinnedDirs = 'pinned_dirs'") &&
          ss.contains("_kTakeoverExceptions = 'takeover_exceptions'") &&
          ss.contains('noteRecentDirectory') &&
          ss.contains('togglePinnedDirectory') &&
          ss.contains('retargetDirectoryPaths') &&
          ss.contains('removeDirectoryPath') &&
          ss.contains('addTakeoverException'),
      'SettingsState 持久化最近 / 常用 / 接管例外并支持目录路径迁移');
  final st = read('lib/ui/settings_tab.dart');
  check(
      st.contains('自动接管例外站点') &&
          st.contains('_showTakeoverExceptions') &&
          st.contains('example.com 或 example.com/videos'),
      '设置页提供例外站点管理');
  check(
      read('lib/services/takeover_arbiter.dart').contains('setTakeoverExceptions') &&
          read('lib/services/takeover_arbiter.dart').contains('_autoFor(') &&
          read('lib/services/browser_session.dart').contains('setTakeoverExceptions') &&
          read('lib/ui/browser_windows_page.dart')
              .contains('setTakeoverExceptions(_settings.takeoverExceptions)'),
      '会话 / 宿主把站点例外同步到仲裁器');
  check(
      read('lib/services/file_trash.dart').contains('final bool isDir') &&
          read('lib/services/file_trash.dart').contains('measureFolder') &&
          read('lib/ui/trash_page.dart').contains("entry.isDir ? '文件夹"),
      '回收站支持目录条目展示与递归清理');
}
