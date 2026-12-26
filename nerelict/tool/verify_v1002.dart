// 0.10.2 回归：文件索引 2.0 —— 目录树快照 / 版本化缓存 / 后台 Isolate。
// 纯 Dart，可 `dart run tool/verify_v1002.dart`，不依赖 Flutter 引擎 / 网络 / 设备。
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:nerelict/services/file_browser.dart';
import 'package:nerelict/services/file_index.dart';
import 'package:nerelict/services/file_index_cache.dart';
import 'package:nerelict/services/file_index_snapshot.dart';
import 'package:nerelict/services/file_kinds.dart';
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
final String base = sep == '\\' ? 'C:${sep}index' : '/index';

String at(String parent, String name, [String? third]) {
  final first = joinDirPath(parent, name);
  return third == null ? first : joinDirPath(first, third);
}

LocalFile file(String path, {int size = 16}) => LocalFile(
      path: path,
      name: baseNameOfPath(path),
      size: size,
      modifiedAt: DateTime(2026, 12, 26, 14),
      kind: kindOfName(baseNameOfPath(path)),
    );

LocalFile dir(String path) => LocalFile(
      path: path,
      name: baseNameOfPath(path),
      size: 0,
      modifiedAt: DateTime(2026, 12, 26, 14),
      kind: LocalFileKind.other,
      isDir: true,
    );

Future<void> main() async {
  _testSnapshot();
  await _testCacheCodec();
  await _testWorker();
  await _testFileIndexRestore();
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

void _testSnapshot() {
  stdout.writeln('=== 1. 不可变目录树快照 ===');
  final a = at(base, 'a.mp4');
  final download = at(base, 'Download');
  final b = at(download, 'b.mp4');
  final sub = at(download, 'sub');
  final c = at(sub, 'c.jpg');
  final d = at(sub, 'd.txt');
  final download2 = at(base, 'Download2');
  final g = at(download2, 'g.mp4');
  final dcim = at(base, 'DCIM');
  final e = at(dcim, 'e.jpg');
  final extra = at(at(at(base, 'Android'), 'data'), 'files');
  final f = at(extra, 'f.mp4');
  final files = <LocalFile>[
    file(a),
    file(b),
    file(c),
    file(d),
    file(g),
    file(e),
    file(f),
  ];
  final dirs = <LocalFile>[
    dir(download),
    dir(sub),
    dir(download2),
    dir(dcim),
  ];
  final snap = FileIndexSnapshot.build(
    files: files,
    dirs: dirs,
    root: base,
    extraRoots: <String>[extra],
  );
  check(
      snap.directDirsOf(base).map((x) => x.name).join(',') ==
          'Download,Download2,DCIM',
      '根级直接子目录按输入顺序取数');
  check(
      snap.directFilesOf(base).map((x) => x.name).join(',') == 'a.mp4',
      '根级直接文件不含子目录与额外根');
  check(
      snap.directDirsOf(download).single.name == 'sub' &&
          snap.directFilesOf(download).single.name == 'b.mp4',
      'Download 直接子目录 sub + 直接文件 b.mp4');
  final rc = snap.countsFor(base);
  check(
      rc[LocalFileKind.video.index] == 4 &&
          rc[LocalFileKind.image.index] == 2 &&
          rc[LocalFileKind.document.index] == 1 &&
          snap.totalInScope(base) == 7,
      '根级计数 = 全盘口径（含额外下载目录 f.mp4）');
  final dc = snap.countsFor(download);
  check(
      dc[LocalFileKind.video.index] == 1 &&
          dc[LocalFileKind.image.index] == 1 &&
          dc[LocalFileKind.document.index] == 1 &&
          snap.totalInScope(download) == 3,
      'Download 子树计数只含 b.mp4 / c.jpg / d.txt');
  check(
      snap.countsFor(sub)[LocalFileKind.image.index] == 1 &&
          snap.totalInScope(sub) == 2 &&
          snap.totalInScope(download2) == 1,
      '深层目录与兄弟目录计数各自独立');
  check(
      snap.scopeFilesOf(download).map((x) => x.name).toSet().join(',') ==
          'b.mp4,c.jpg,d.txt',
      'scopeFilesOf(Download) 递归含 sub，不含 Download2 与额外根');
  check(
      snap.scopeFilesOf(base).length == 7 &&
          snap.scopeFilesOf(base).any((x) => x.path == f),
      'scopeFilesOf(root) 返回全量文件含额外根');
  final subDirs = snap.scopeDirsOf(download).map((x) => x.path).toSet();
  check(
      subDirs.length == 1 && subDirs.contains(sub),
      'scopeDirsOf(Download) 只含子孙目录 sub，不含自身');
  check(snap.scopeDirsOf(sub).isEmpty, 'scopeDirsOf(sub) 为空');
  check(
      snap.dirMatchesName(dir(sub), 'su') &&
          snap.matchesQuery(file(b), 'download') &&
          snap.matchesQuery(file(c), '图片') &&
          snap.matchesQuery(file(d), 'txt') &&
          snap.matchesQuery(file(d), '文档'),
      '目录按名称匹配，文件命中预计算小写键（名称 / 路径 / 类型 / 类型词 / 扩展名）');
  check(
      snap.filePaths.length == 7 && snap.filePaths.contains(f) &&
          snap.hasDir(download) && !snap.hasDir(at(base, 'Missing')),
      'filePaths / hasDir 诊断口径');
  final withoutSub = FileIndexSnapshot.build(
    files: files,
    dirs: <LocalFile>[dir(download), dir(download2), dir(dcim)],
    root: base,
    extraRoots: <String>[extra],
  );
  check(
      withoutSub.nearestExistingDir(at(sub, 'deep')) == download &&
          withoutSub.nearestExistingDir(at(base, 'Ghost')) == null &&
          withoutSub.nearestExistingDir(base) == null,
      'nearestExistingDir 用快照字典退到仍存在上级');
  check(
      snap.nearestExistingDir(at(extra, 'x')) == extra,
      '额外根子树失效退到额外根本身');
  var immutable = false;
  try {
    snap.files.add(file(at(base, 'z.txt')));
  } catch (_) {
    immutable = true;
  }
  check(immutable, '快照列表不可变');
}

Uint8List _withPayload(Map<String, dynamic> payload) {
  final bytes = utf8.encode(jsonEncode(payload));
  final checksum = FileIndexCache.checksum32(bytes);
  final header = ByteData(4)..setUint32(0, checksum, Endian.big);
  return (BytesBuilder(copy: false)
        ..add(ascii.encode(FileIndexCache.magicText))
        ..add(header.buffer.asUint8List())
        ..add(bytes))
      .takeBytes();
}

Future<void> _testCacheCodec() async {
  stdout.writeln('=== 2. 版本化缓存编解码 / 校验和 / 原子写入 ===');
  final tmp = await Directory.systemTemp.createTemp('nerelict_cache_');
  try {
    final root = at(tmp.path, 'store');
    final f1 = file(at(at(root, 'Download'), 'a.mp4'), size: 128);
    final f2 = file(at(at(root, 'DCIM'), 'b.jpg'), size: 64);
    final dirs = <LocalFile>[dir(at(root, 'Download')), dir(at(root, 'DCIM'))];
    final data = CachedFileIndex(
      root: root,
      extraRoots: <String>[at(root, 'extra')],
      scannedAt: DateTime(2026, 12, 26, 14, 30),
      truncated: true,
      incomplete: false,
      errors: 2,
      files: <LocalFile>[f1, f2],
      dirs: dirs,
    );
    final bytes = FileIndexCache.encode(data);
    check(
        bytes.length > 12 &&
            ascii.decode(bytes.sublist(0, 8)) == FileIndexCache.magicText,
        '缓存头部以 NERIDX01 魔数开头');
    final back = FileIndexCache.decode(bytes);
    check(
        back != null &&
            back.root == root &&
            back.extraRoots.single == at(root, 'extra') &&
            back.scannedAt.millisecondsSinceEpoch ==
                data.scannedAt.millisecondsSinceEpoch &&
            back.truncated &&
            !back.incomplete &&
            back.errors == 2 &&
            back.files.length == 2 &&
            back.files[0].size == 128 &&
            back.files[0].kind == LocalFileKind.video &&
            back.files[1].kind == LocalFileKind.image &&
            back.dirs.length == 2 &&
            back.dirs.every((d) => d.isDir),
        'encode → decode 往返保持字段、类型与 flags');

    final payload =
        jsonDecode(utf8.decode(bytes.sublist(12))) as Map<String, dynamic>;
    final badChecksum = Uint8List.fromList(bytes);
    badChecksum[badChecksum.length - 1] ^= 0x01;
    check(FileIndexCache.decode(badChecksum) == null, '负载改动触发校验失败');
    final badMagic = Uint8List.fromList(bytes);
    badMagic[0] = 0;
    check(FileIndexCache.decode(badMagic) == null, '魔数不符返回 null');
    check(
        FileIndexCache.decode(Uint8List.fromList(bytes.sublist(0, 8))) == null,
        '短文件返回 null');
    final badSchema = Map<String, dynamic>.of(payload)..['schema'] = 999;
    check(FileIndexCache.decode(_withPayload(badSchema)) == null,
        'schema 版本不符返回 null');
    final badKind = jsonDecode(jsonEncode(payload)) as Map<String, dynamic>;
    ((badKind['files'] as List)[0] as List)[4] = 999;
    check(FileIndexCache.decode(_withPayload(badKind)) == null,
        '非法文件类型索引返回 null');

    final cachePath = at(tmp.path, 'idx', 'nerelict_file_index.cache');
    await FileIndexCache.write(cachePath, data);
    final loaded = await FileIndexCache.read(cachePath);
    check(loaded != null && loaded.files.length == 2, '原子写入后 read 命中');
    final data2 = CachedFileIndex(
      root: root,
      extraRoots: const <String>[],
      scannedAt: DateTime(2026, 12, 26, 14, 31),
      truncated: false,
      incomplete: false,
      errors: 0,
      files: <LocalFile>[f2],
      dirs: <LocalFile>[dirs[1]],
    );
    await FileIndexCache.write(cachePath, data2);
    final loaded2 = await FileIndexCache.read(cachePath);
    check(
        loaded2 != null &&
            loaded2.files.length == 1 &&
            loaded2.files.single.name == 'b.jpg' &&
            loaded2.scannedAt.millisecondsSinceEpoch ==
                data2.scannedAt.millisecondsSinceEpoch,
        '重复写入原子替换旧缓存');
    final leftovers = Directory(at(tmp.path, 'idx'))
        .listSync()
        .where((e) => e.path.contains('.tmp.'))
        .length;
    check(leftovers == 0, '写入完成不遗留临时文件');
    check(await FileIndexCache.read(at(tmp.path, 'missing.cache')) == null,
        '缓存缺失返回 null');
    final largeFiles = <LocalFile>[
      for (var i = 0; i < 3000; i++)
        file(at(at(at(root, 'Many'), 'nested'), 'f_${i.toString().padLeft(4, '0')}.txt')),
    ];
    final largePath = at(tmp.path, 'large.cache');
    await FileIndexCache.write(
      largePath,
      CachedFileIndex(
        root: root,
        extraRoots: const <String>[],
        scannedAt: DateTime(2026, 12, 26, 14, 32),
        truncated: false,
        incomplete: false,
        errors: 0,
        files: largeFiles,
        dirs: const <LocalFile>[],
      ),
    );
    final largeLen = await File(largePath).length();
    final largeBack = await FileIndexCache.read(largePath);
    check(
        largeLen >= FileIndexCache.offloadThreshold &&
            largeBack != null &&
            largeBack.files.length == 3000 &&
            largeBack.files.last.name == 'f_2999.txt',
        '大缓存（≥128KB）后台 Isolate 解码往返一致');
    await File(at(tmp.path, 'bad.cache')).writeAsString('broken');
    check(await FileIndexCache.read(at(tmp.path, 'bad.cache')) == null,
        '缓存损坏返回 null');
  } finally {
    await tmp.delete(recursive: true);
  }
}

Future<void> _testWorker() async {
  stdout.writeln('=== 3. 后台扫描 Isolate：chunk / 结果 / 取消 ===');
  final tmp = await Directory.systemTemp.createTemp('nerelict_worker_');
  try {
    final sub = Directory(at(tmp.path, 'Movies${sep}2026'));
    await sub.create(recursive: true);
    await File(at(sub.path, 'clip.mp4')).writeAsBytes(<int>[0, 0, 0, 24, 0x66, 0x74, 0x79, 0x70, 0x69, 0x73, 0x6F, 0x6D]);
    await File(at(tmp.path, 'note.txt')).writeAsString('hello');
    await Directory(at(tmp.path, 'Empty')).create();
    var chunks = 0;
    final job = StorageScanWorker.instance.scan(
      root: tmp.path,
      onChunk: (files, dirs) {
        chunks++;
      },
    );
    final out = await job.result.timeout(const Duration(seconds: 15));
    check(out.usedWorker, '真实由后台 Isolate 完成（usedWorker = true）');
    check(
        out.result.complete &&
            out.result.files.length == 2 &&
            out.result.dirs.length == 3 &&
            out.result.dirs.any((d) => d.name == 'Movies') &&
            out.result.dirs.any((d) => d.name == '2026') &&
            out.result.dirs.any((d) => d.name == 'Empty'),
        'worker 结果含两个文件、有文件支撑的两级目录与真正空目录');
    check(chunks >= 1, '扫描过程中收到流式 chunk');
    check(!out.cancelled, '正常完成标记 cancelled = false');

    final big = await Directory.systemTemp.createTemp('nerelict_cancel_');
    try {
      for (var d = 0; d < 16; d++) {
        final dir = Directory(at(big.path, 'D$d'));
        await dir.create();
        for (var i = 0; i < 40; i++) {
          await File(at(dir.path, 'f$i.txt')).writeAsString('x');
        }
      }
      late StorageScanJob cancelJob;
      var seenChunks = 0;
      cancelJob = StorageScanWorker.instance.scan(
        root: big.path,
        onChunk: (files, dirs) {
          seenChunks++;
          if (seenChunks == 1) cancelJob.cancel();
        },
      );
      final cancelled =
          await cancelJob.result.timeout(const Duration(seconds: 20));
      check(
          cancelled.cancelled &&
              (cancelled.result.files.length < 640 ||
                  !cancelled.result.complete),
          '取消后返回 cancelled 且不跑完全部 640 个文件');
    } finally {
      await big.delete(recursive: true);
    }
  } finally {
    await StorageScanWorker.instance.close();
    await tmp.delete(recursive: true);
  }
}

Future<void> _testFileIndexRestore() async {
  stdout.writeln('=== 4. FileIndex 冷启动恢复 → 后台校验 → 写回缓存 ===');
  final tmp = await Directory.systemTemp.createTemp('nerelict_restore_');
  try {
    final root = Directory(at(tmp.path, 'store'));
    final dl = Directory(at(root.path, 'Download${sep}sub'));
    await dl.create(recursive: true);
    await File(at(dl.path, 'movie.mp4')).writeAsBytes(<int>[0, 0, 0, 24, 0x66, 0x74, 0x79, 0x70, 0x69, 0x73, 0x6F, 0x6D]);
    await File(at(root.path, 'readme.txt')).writeAsString('hello');
    final cachePath = at(tmp.path, 'cache', 'nerelict_file_index.cache');

    final idx1 = FileIndex.createForTest();
    await idx1.ensureFresh(root: root.path, cachePath: cachePath);
    check(
        idx1.hasResult &&
            idx1.files.length == 2 &&
            idx1.dirs.length == 2 &&
            idx1.snapshot.scopeDirsOf(at(root.path, 'Download')).length == 1,
        '首次扫描落地快照（文件 / 目录 / 子树）');
    check(idx1.lastScanUsedWorker == true, 'FileIndex 首扫走后台 worker');
    final cached = await FileIndexCache.read(cachePath);
    check(
        cached != null &&
            cached.root == root.path &&
            cached.files.length == 2 &&
            cached.dirs.length == 2,
        '完整扫描结束后 worker 原子写回缓存');

    final idx2 = FileIndex.createForTest();
    final restored =
        await idx2.restoreCached(root: root.path, cachePath: cachePath);
    check(
        restored &&
            idx2.hasResult &&
            idx2.files.length == 2 &&
            !idx2.scanning &&
            idx2.needsScan,
        '冷启动恢复同 key 缓存立即可读，并标记 needsScan');
    final beforeRev = idx2.revision;
    final refresh = idx2.ensureFresh(root: root.path, cachePath: cachePath);
    check(idx2.scanning, '恢复后 ensureFresh 立即启动后台校验，缓存列表保持可读');
    await refresh;
    check(
        !idx2.scanning &&
            !idx2.needsScan &&
            idx2.revision == beforeRev + 1 &&
            idx2.files.length == 2 &&
            idx2.lastScanUsedWorker == true,
        '后台校验完成覆盖结果并清脏');

    final idx3 = FileIndex.createForTest();
    check(
        !await idx3.restoreCached(
          root: root.path,
          cachePath: cachePath,
          now: DateTime.now().add(const Duration(days: 8)),
        ),
        '超过 7 天缓存不恢复');
    check(
        !await idx3.restoreCached(
          root: root.path,
          extraRoots: <String>[at(root.path, 'other')],
          cachePath: cachePath,
        ),
        'extraRoots 不一致缓存不恢复');
    check(
        !await idx3.restoreCached(
          root: at(tmp.path, 'other-root'),
          cachePath: cachePath,
        ),
        'root 不一致缓存不恢复');

    await File(cachePath).writeAsString('corrupted');
    final idx4 = FileIndex.createForTest();
    await idx4.ensureFresh(root: root.path, cachePath: cachePath);
    final rewritten = await FileIndexCache.read(cachePath);
    check(
        idx4.files.length == 2 && rewritten != null && rewritten.files.length == 2,
        '损坏缓存不影响扫描，完成后重写有效缓存');
  } finally {
    await StorageScanWorker.instance.close();
    await tmp.delete(recursive: true);
  }
}

void _testSourceWiring() {
  stdout.writeln('=== 5. 源码接线 ===');
  final ft = read('lib/ui/files_tab.dart');
  final fi = read('lib/services/file_index.dart');
  check(
      ft.contains("import '../services/file_index_cache_path.dart';") &&
          ft.contains('defaultFileIndexCachePath()') &&
          ft.contains('cachePath: cachePath'),
      '文件页解析应用私有缓存路径并传入 FileIndex');
  check(
      ft.contains('_onSearchChanged') &&
          ft.contains('Duration(milliseconds: 90)') &&
          ft.contains('_searchDebounce = Timer(') &&
          ft.contains('_searchCtrl.text.isEmpty'),
      '搜索 90ms 防抖，待应用输入也算子状态');
  check(
      ft.contains('_viewCacheToken == token') &&
          ft.contains('List<LocalFile>.unmodifiable(list)') &&
          ft.contains('_index.snapshot.countsFor(_scopeDir)') &&
          ft.contains('_index.snapshot.filePaths'),
      '文件页按快照 counts / filePaths 取数并缓存同 key 视图结果');
  check(
      fi.contains('StorageScanWorker.instance.scan(') &&
          fi.contains('FileIndexSnapshot.build(') &&
          fi.contains('restoreCached(') &&
          fi.contains('FileIndexCache.maxAge'),
      'FileIndex 接入快照 / worker / 缓存恢复与过期判定');
  check(
          read('lib/services/file_index_snapshot.dart').contains('countsFor(') &&
          read('lib/services/storage_scan_worker.dart')
              .contains("onExit: events.sendPort") &&
          read('lib/services/storage_scan_worker.dart')
              .contains('usedWorker: false'),
      '快照计数与 worker 异常回退路径就位');
}
