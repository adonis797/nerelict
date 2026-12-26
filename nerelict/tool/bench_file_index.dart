// 0.10.2 可复现基准：旧平表 vs 新目录树快照 / 缓存编解码 / 后台 Isolate。
// 运行：dart run tool/bench_file_index.dart
import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:nerelict/services/app_paths.dart';
import 'package:nerelict/services/file_browser.dart';
import 'package:nerelict/services/file_index.dart';
import 'package:nerelict/services/file_index_cache.dart';
import 'package:nerelict/services/file_index_snapshot.dart';
import 'package:nerelict/services/file_kinds.dart';
import 'package:nerelict/services/storage_scan_worker.dart';
import 'package:nerelict/services/storage_scanner.dart';

double _ms(int micros) => micros / 1000.0;

double _median(List<double> xs) {
  xs.sort();
  return xs[xs.length ~/ 2];
}

bool _oldMatch(LocalFile f, String q) =>
    f.name.toLowerCase().contains(q) ||
    f.path.toLowerCase().contains(q) ||
    f.typeLabel.toLowerCase().contains(q) ||
    f.kind.label.contains(q) ||
    f.extension.contains(q);

class _Fixture {
  _Fixture(this.root, this.dirs, this.files, this.topDir);
  final String root;
  final List<LocalFile> dirs;
  final List<LocalFile> files;
  final String topDir;
}

_Fixture _fixture(int n) {
  final sep = Platform.pathSeparator;
  final root = '${sep == r'\' ? r'C:\bench' : '/bench'}${sep}store';
  final dirs = <LocalFile>[];
  final files = <LocalFile>[];
  final dirPaths = <String>[];
  for (var i = 0; i < 40; i++) {
    final top = joinDirPath(root, 'Folder$i');
    dirs.add(LocalFile(
      path: top,
      name: 'Folder$i',
      size: 0,
      modifiedAt: DateTime(2026, 12, 26),
      kind: LocalFileKind.other,
      isDir: true,
    ));
    dirPaths.add(top);
    for (var j = 0; j < 5; j++) {
      final sub = joinDirPath(top, 'Sub$j');
      dirs.add(LocalFile(
        path: sub,
        name: 'Sub$j',
        size: 0,
        modifiedAt: DateTime(2026, 12, 26),
        kind: LocalFileKind.other,
        isDir: true,
      ));
      dirPaths.add(sub);
    }
  }
  const exts = <String>['mp4', 'jpg', 'txt', 'mp3', 'zip', 'pdf', 'png'];
  for (var k = 0; k < n; k++) {
    final parent = k % 10 == 0 ? root : dirPaths[k % dirPaths.length];
    final ext = exts[k % exts.length];
    final name = 'file_$k.$ext';
    final path = joinDirPath(parent, name);
    files.add(LocalFile(
      path: path,
      name: name,
      size: 1000 + k,
      modifiedAt: DateTime(2026, 12, 26, 12, 0, k % 60),
      kind: kindOfName(name),
    ));
  }
  return _Fixture(root, dirs, files, joinDirPath(root, 'Folder1'));
}

void _compareSort(List<LocalFile> list, _SortBy sortBy) {
  int compare(LocalFile a, LocalFile b) {
    final r = switch (sortBy) {
      _SortBy.modified => a.modifiedAt.compareTo(b.modifiedAt),
      _SortBy.size => a.size.compareTo(b.size),
    };
    return -r;
  }

  list.sort((a, b) {
    if (a.isDir != b.isDir) return a.isDir ? -1 : 1;
    final r = compare(a, b);
    if (r != 0) return r;
    return a.name.toLowerCase().compareTo(b.name.toLowerCase());
  });
}

enum _SortBy { modified, size }

Future<void> _benchMemory(int n, int runs) async {
  final fx = _fixture(n);
  final buildMs = <double>[];
  final countsOld = <double>[];
  final countsNew = <double>[];
  final rootSearchOld = <double>[];
  final rootSearchNew = <double>[];
  final subFilterOld = <double>[];
  final subFilterNew = <double>[];
  final directOld = <double>[];
  final directNew = <double>[];
  FileIndexSnapshot? snap;
  for (var r = 0; r < runs; r++) {
    var sw = Stopwatch()..start();
    snap = FileIndexSnapshot.build(
      files: fx.files,
      dirs: fx.dirs,
      root: fx.root,
      extraRoots: const <String>[],
    );
    buildMs.add(_ms(sw.elapsedMicroseconds));

    sw = Stopwatch()..start();
    final plain = fx.files.where((f) => !f.isDir).toList();
    final all = scopeFilesOf(plain, dir: fx.root, root: fx.root).toList();
    final counts = <LocalFileKind, int>{};
    for (final f in all) {
      counts[f.kind] = (counts[f.kind] ?? 0) + 1;
    }
    countsOld.add(_ms(sw.elapsedMicroseconds));
    if (counts.isEmpty) stderr.writeln('empty');

    sw = Stopwatch()..start();
    final vector = snap.countsFor(fx.root);
    var total = 0;
    for (final v in vector) {
      total += v;
    }
    countsNew.add(_ms(sw.elapsedMicroseconds));
    if (total < 0) stderr.writeln('unreachable');

    sw = Stopwatch()..start();
    final outOld = <LocalFile>[];
    for (final d in scopeDirsOf(fx.dirs, dir: fx.root, root: fx.root)) {
      if (d.name.toLowerCase().contains('file_299')) outOld.add(d);
    }
    for (final f in all) {
      if (_oldMatch(f, 'file_299')) outOld.add(f);
    }
    _compareSort(outOld, _SortBy.modified);
    rootSearchOld.add(_ms(sw.elapsedMicroseconds));

    sw = Stopwatch()..start();
    final outNew = <LocalFile>[];
    for (final d in snap.scopeDirsOf(fx.root)) {
      if (snap.dirMatchesName(d, 'file_299')) outNew.add(d);
    }
    for (final f in snap.scopeFilesOf(fx.root)) {
      if (snap.matchesQuery(f, 'file_299')) outNew.add(f);
    }
    _compareSort(outNew, _SortBy.modified);
    rootSearchNew.add(_ms(sw.elapsedMicroseconds));
    if (outOld.length != outNew.length) {
      stderr.writeln('mismatch root ${outOld.length} != ${outNew.length}');
    }

    sw = Stopwatch()..start();
    final plain2 = fx.files.where((f) => !f.isDir).toList();
    final subOld =
        scopeFilesOf(plain2, dir: fx.topDir, root: fx.root).toList();
    final outSubOld = <LocalFile>[];
    for (final d in scopeDirsOf(fx.dirs, dir: fx.topDir, root: fx.root)) {
      if (d.name.toLowerCase().contains('sub')) outSubOld.add(d);
    }
    for (final f in subOld) {
      if (_oldMatch(f, 'png')) outSubOld.add(f);
    }
    _compareSort(outSubOld, _SortBy.size);
    subFilterOld.add(_ms(sw.elapsedMicroseconds));

    sw = Stopwatch()..start();
    final outSubNew = <LocalFile>[];
    for (final d in snap.scopeDirsOf(fx.topDir)) {
      if (snap.dirMatchesName(d, 'sub')) outSubNew.add(d);
    }
    for (final f in snap.scopeFilesOf(fx.topDir)) {
      if (snap.matchesQuery(f, 'png')) outSubNew.add(f);
    }
    _compareSort(outSubNew, _SortBy.size);
    subFilterNew.add(_ms(sw.elapsedMicroseconds));
    if (outSubOld.length != outSubNew.length) {
      stderr.writeln(
          'mismatch sub ${outSubOld.length} != ${outSubNew.length}');
    }

    sw = Stopwatch()..start();
    final plain3 = fx.files.where((f) => !f.isDir).toList();
    final listOld = <LocalFile>[
      ...childDirsOf(fx.dirs, fx.root),
      ...childFilesOf(plain3, fx.root),
    ];
    _compareSort(listOld, _SortBy.modified);
    directOld.add(_ms(sw.elapsedMicroseconds));

    sw = Stopwatch()..start();
    final listNew = <LocalFile>[
      ...snap.directDirsOf(fx.root),
      ...snap.directFilesOf(fx.root),
    ];
    _compareSort(listNew, _SortBy.modified);
    directNew.add(_ms(sw.elapsedMicroseconds));
    if (listOld.length != listNew.length) {
      stderr.writeln('mismatch direct ${listOld.length} != ${listNew.length}');
    }
  }

  final snapshot = snap!;
  final cacheData = CachedFileIndex(
    root: fx.root,
    extraRoots: const <String>[],
    scannedAt: DateTime(2026, 12, 26, 14),
    truncated: false,
    incomplete: false,
    errors: 0,
    files: snapshot.files,
    dirs: snapshot.dirs,
  );
  final encMs = <double>[];
  final decMs = <double>[];
  Uint8List encoded = Uint8List(0);
  for (var r = 0; r < (n >= 30000 ? 3 : 5); r++) {
    var sw = Stopwatch()..start();
    encoded = FileIndexCache.encode(cacheData);
    encMs.add(_ms(sw.elapsedMicroseconds));
    sw = Stopwatch()..start();
    final back = FileIndexCache.decode(encoded);
    decMs.add(_ms(sw.elapsedMicroseconds));
    if (back == null || back.files.length != n) {
      stderr.writeln('cache roundtrip mismatch');
    }
  }

  String f(double x) => x.toStringAsFixed(2);
  stdout.writeln(
    'N=$n snapshot_build=${f(_median(buildMs))}ms '
    'counts=${f(_median(countsOld))}->${f(_median(countsNew))}ms '
    'rootSearch=${f(_median(rootSearchOld))}->${f(_median(rootSearchNew))}ms '
    'subFilter=${f(_median(subFilterOld))}->${f(_median(subFilterNew))}ms '
    'directOpen=${f(_median(directOld))}->${f(_median(directNew))}ms',
  );
  stdout.writeln(
    '    cache: bytes=${encoded.length} '
    'encode=${f(_median(encMs))}ms decode=${f(_median(decMs))}ms '
    'rss=${(ProcessInfo.currentRss / 1024 / 1024).toStringAsFixed(1)}MB',
  );
}

class _GapStats {
  _GapStats(this.elapsedMs, this.maxGapMs, this.p95GapMs, this.ticks);
  final double elapsedMs;
  final double maxGapMs;
  final double p95GapMs;
  final int ticks;
}

Future<_GapStats> _measureEventLoop(Future<void> Function() action) async {
  final gaps = <double>[];
  var last = DateTime.now().microsecondsSinceEpoch;
  final timer = Timer.periodic(const Duration(milliseconds: 4), (_) {
    final now = DateTime.now().microsecondsSinceEpoch;
    gaps.add((now - last) / 1000.0);
    last = now;
  });
  final sw = Stopwatch()..start();
  await action();
  sw.stop();
  timer.cancel();
  final endGap = (DateTime.now().microsecondsSinceEpoch - last) / 1000.0;
  gaps.add(endGap);
  gaps.sort();
  final p95 = gaps.isEmpty ? 0.0 : gaps[(gaps.length * 0.95).floor().clamp(0, gaps.length - 1)];
  final max = gaps.isEmpty ? 0.0 : gaps.last;
  return _GapStats(sw.elapsedMicroseconds / 1000.0, max, p95, gaps.length);
}

Future<void> _benchRealScan() async {
  try {
    for (final n in <int>[5000, 30000]) {
      await _benchRealScanOne(n);
    }
  } finally {
    await StorageScanWorker.instance.close();
  }
}

Future<void> _benchRealScanOne(int totalFiles) async {
  final tmp = await Directory.systemTemp.createTemp('nerelict_bench_io_');
  final cachePath = joinPath(tmp.path, 'index.cache');
  try {
    const totalDirs = 50;
    const subs = 4;
    for (var d = 0; d < totalDirs; d++) {
      for (var s = 0; s < subs; s++) {
        final dir = Directory(
          joinPath(joinPath(tmp.path, 'D$d'), 'S$s'),
        );
        await dir.create(recursive: true);
      }
    }
    const exts = <String>['mp4', 'jpg', 'txt', 'mp3', 'png'];
    for (var i = 0; i < totalFiles; i++) {
      final d = i % totalDirs;
      final s = (i ~/ totalDirs) % subs;
      final f = File(
        joinPath(joinPath(joinPath(tmp.path, 'D$d'), 'S$s'),
            'f_$i.${exts[i % exts.length]}'),
      );
      await f.writeAsBytes(<int>[1, 2, 3, i & 0xff]);
    }

    final oldMain = await _measureEventLoop(() async {
      final r = await scanAllStorage(root: tmp.path);
      if (r.files.length != totalFiles) {
        stderr.writeln('old scan count ${r.files.length}');
      }
    });
    stdout.writeln(
      'REAL_IO files=$totalFiles main_scan: elapsed=${oldMain.elapsedMs.toStringAsFixed(1)}ms '
      'max_gap=${oldMain.maxGapMs.toStringAsFixed(1)}ms p95_gap=${oldMain.p95GapMs.toStringAsFixed(1)}ms ticks=${oldMain.ticks}',
    );

    // 预热 worker，避免把首次 Isolate.spawn 计进扫描热点
    final warm = StorageScanWorker.instance.scan(root: joinPath(tmp.path, 'D0'));
    await warm.result.timeout(const Duration(seconds: 15));

    final idx = FileIndex.createForTest();
    final newWorker = await _measureEventLoop(() async {
      await idx.ensureFresh(root: tmp.path, cachePath: cachePath);
    });
    stdout.writeln(
      'REAL_IO files=$totalFiles worker_index: elapsed=${newWorker.elapsedMs.toStringAsFixed(1)}ms '
      'max_gap=${newWorker.maxGapMs.toStringAsFixed(1)}ms p95_gap=${newWorker.p95GapMs.toStringAsFixed(1)}ms '
      'ticks=${newWorker.ticks} used_worker=${idx.lastScanUsedWorker}',
    );
    final cacheFile = File(cachePath);
    final cachedBytes = await cacheFile.exists() ? await cacheFile.length() : 0;
    stdout.writeln('REAL_IO cache_file_bytes=$cachedBytes');

    final idx2 = FileIndex.createForTest();
    late bool hit;
    final restoreStats = await _measureEventLoop(() async {
      hit = await idx2.restoreCached(root: tmp.path, cachePath: cachePath);
    });
    stdout.writeln(
      'REAL_IO restore_cached hit=$hit files=${idx2.files.length} '
      'elapsed=${restoreStats.elapsedMs.toStringAsFixed(1)}ms '
      'max_gap=${restoreStats.maxGapMs.toStringAsFixed(1)}ms '
      'needs_scan=${idx2.needsScan}',
    );
  } finally {
    try {
      await tmp.delete(recursive: true);
    } catch (_) {}
  }
}

Future<void> main() async {
  stdout.writeln('=== 0.10.2 host benchmark (in-memory fixed datasets) ===');
  for (final n in <int>[5000, 12000, 30000]) {
    await _benchMemory(n, n >= 30000 ? 5 : 8);
  }
  stdout.writeln('=== 0.10.2 real-disk worker responsiveness ===');
  await _benchRealScan();
}
