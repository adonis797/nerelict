import 'dart:io';

import 'package:nerelict/services/file_kinds.dart';
import 'package:nerelict/services/share_policy.dart';
import 'package:nerelict/services/storage_overview.dart';

/// 分享路径与存储概览的纯逻辑断言（`dart run tool/verify_share.dart`）。
///
/// 两件事在真机上没法逐条点：
/// 1. 文件到底落在 FileProvider 的声明目录内还是外（决定直传还是复制）；
/// 2. 概览的聚合口径与 Top N 排序（体积、条数、并列时的顺序）。
int _pass = 0;
int _fail = 0;

void check(bool ok, String label) {
  if (ok) {
    _pass++;
    stdout.writeln('  ✓ $label');
  } else {
    _fail++;
    stdout.writeln('  ✗ $label');
  }
}

LocalFile file(
  String name,
  int size, {
  String dir = '/storage/emulated/0/Download',
  LocalFileKind? kind,
}) =>
    LocalFile(
      path: '$dir/$name',
      name: name,
      size: size,
      modifiedAt: DateTime(2026, 12, 3),
      kind: kind ?? LocalFile.kindOf(name),
    );

void main() {
  const cacheShared = '/data/user/0/com.nerelict.nerelict/cache/shared';
  const downloads =
      '/storage/emulated/0/Android/data/com.nerelict.nerelict/files/Nerelict';
  const roots = <String>[cacheShared, downloads];

  stdout.writeln('=== 1. 声明目录判定 ===');
  check(isUnderDeclaredRoot('$downloads/movie.mp4', downloads), '下载目录内的文件命中');
  check(isUnderDeclaredRoot('$downloads/a/b/c.mp4', downloads), '子目录同样命中');
  check(isUnderDeclaredRoot(downloads, downloads), '目录自身算命中（边界）');
  check(!isUnderDeclaredRoot('${downloads}2/movie.mp4', downloads),
      '前缀相同但不是一个目录（Nerelict2）不命中');
  check(!isUnderDeclaredRoot('/storage/emulated/0/Download/movie.mp4', downloads),
      '公共 Download 目录不在声明范围');
  check(!isUnderDeclaredRoot('/storage/emulated/0/DCIM/a.jpg', cacheShared),
      '缓存目录之外的路径不误判');
  check(isUnderDeclaredRoot('/DATA/user/0/com.nerelict.nerelict/cache/shared/x',
          cacheShared),
      '大小写不同仍然命中（Android 路径不保证大小写）');
  check(!isUnderDeclaredRoot('', cacheShared), '空路径一律不命中');
  check(!isUnderDeclaredRoot('/storage/emulated/0/x', ''),
      '空根不能被当成「全部命中」');

  stdout.writeln('=== 2. 分享路由 ===');
  check(
      shareRouteFor(path: '$downloads/movie.mp4', declaredRoots: roots) ==
          ShareRoute.direct,
      '默认下载目录内的成品直接分享');
  check(
      shareRouteFor(path: '$cacheShared/share_1_a.mp4', declaredRoots: roots) ==
          ShareRoute.direct,
      '自己复制到 cache/shared 的副本直接分享');
  check(
      shareRouteFor(
              path: '/storage/emulated/0/Download/movie.mp4',
              declaredRoots: roots) ==
          ShareRoute.copy,
      '用户自选下载位置走复制');
  check(
      shareRouteFor(path: '/storage/emulated/0/Movies/a.mkv', declaredRoots: const <String>[]) ==
          ShareRoute.copy,
      '一个声明根都没有时一律复制');

  stdout.writeln('=== 3. 体积确认门槛 ===');
  check(
      !shareNeedsSizeConfirm(
          bytes: 1024, route: ShareRoute.direct),
      '声明目录内的小文件不提示');
  check(
      !shareNeedsSizeConfirm(
          bytes: 4 * 1024 * 1024 * 1024, route: ShareRoute.direct),
      '声明目录内的大文件也不提示（零拷贝直传）');
  check(
      !shareNeedsSizeConfirm(
          bytes: kShareCopyConfirmBytes - 1, route: ShareRoute.copy),
      '复制路径下 300MB 以下不提示');
  check(
      shareNeedsSizeConfirm(
          bytes: kShareCopyConfirmBytes, route: ShareRoute.copy),
      '复制路径下达到 300MB 提示体积');
  check(
      shareNeedsSizeConfirm(
          bytes: 5 * 1024 * 1024 * 1024, route: ShareRoute.copy),
      '复制路径下数 GB 一定提示');

  stdout.writeln('=== 4. 副本命名与 MIME ===');
  final copy = shareCopyName('movie.mp4', millis: 1700000000000);
  check(copy.startsWith('share_1700000000000_'), '副本名前缀带时间戳，便于清理');
  check(copy.endsWith('movie.mp4'), '副本保留原名');
  check(!shareCopyName('a/b.mp4', millis: 1).contains('/'),
      '名字里的分隔符被拍平，不会写出目录');
  check(shareMimeFor('x.mp4') == 'video/mp4', 'MP4 给 video/mp4');
  check(shareMimeFor('x.TS') == 'video/mp2t', 'TS 大写扩展名也认');
  check(shareMimeFor('x.apk') == 'application/vnd.android.package-archive',
      'APK 给安装包类型');
  check(shareMimeFor('x.unknownext') == 'application/octet-stream',
      '认不出的扩展名退回二进制流');

  stdout.writeln('=== 5. 概览聚合 ===');
  final overview = StorageOverview.fromFiles(<LocalFile>[
    file('a.mp4', 3000 * 1024 * 1024),
    file('b.mp4', 500 * 1024 * 1024),
    file('c.jpg', 2 * 1024 * 1024),
    file('d.mp3', 8 * 1024 * 1024),
    file('e.apk', 40 * 1024 * 1024),
    file('f.pdf', 100 * 1024),
    file('g.epub', 2 * 1024 * 1024),
    file('h.zip', 64 * 1024 * 1024),
    file('i.xyz', 1024),
    // 目录与 0 字节项不参与统计
    LocalFile(
      path: '/storage/emulated/0/Download/folder',
      name: 'folder',
      size: 0,
      modifiedAt: _epoch,
      kind: LocalFileKind.other,
      isDir: true,
    ),
    file('empty.tmp', 0),
  ]);

  check(overview.fileCount == 9, '目录与 0 字节文件不计入文件数');
  final videoBucket =
      overview.buckets.firstWhere((b) => b.kind == OverviewKind.video);
  check(videoBucket.count == 2, '视频一条桶里是 2 条');
  check(videoBucket.bytes == 3500 * 1024 * 1024, '视频体积累加正确');
  final docBucket =
      overview.buckets.firstWhere((b) => b.kind == OverviewKind.document);
  check(docBucket.count == 2 && docBucket.bytes == 100 * 1024 + 2 * 1024 * 1024,
      '电子书并进文档桶');
  final otherBucket =
      overview.buckets.firstWhere((b) => b.kind == OverviewKind.other);
  check(otherBucket.count == 2, '压缩包与未知类型并进其它桶');
  check(overview.buckets.map((b) => b.kind).toList().join(',') ==
          kOverviewKinds.map((k) => k).toList().join(','),
      '六类固定顺序，没有文件的桶也占位');
  check(overview.totalBytes ==
          (3000 + 500 + 2 + 8 + 40 + 2 + 64) * 1024 * 1024 + 100 * 1024 + 1024,
      '总量等于明细之和');
  check((overview.shareOf(videoBucket) - videoBucket.bytes / overview.totalBytes)
          .abs() <
      1e-9, '占比按总量计算');

  stdout.writeln('=== 6. Top N 排序 ===');
  check(overview.topFiles.first.name == 'a.mp4', '最大的排第一');
  check(overview.topFiles[1].name == 'b.mp4', '其次按体积倒序');
  var descending = true;
  for (var i = 1; i < overview.topFiles.length; i++) {
    if (overview.topFiles[i - 1].size < overview.topFiles[i].size) {
      descending = false;
    }
  }
  check(descending, 'Top 列表整体严格不倒增');
  final limited = StorageOverview.fromFiles(<LocalFile>[
    for (var i = 0; i < 30; i++) file('f$i.mp4', 1024 * (i + 1)),
  ], topN: 20);
  check(limited.topFiles.length == 20, 'topN 截断到 20');
  check(limited.topFiles.first.name == 'f29.mp4', '截断的是尾巴不是头部');
  check(limited.fileCount == 30, '截断不影响总数统计');

  final tie = StorageOverview.fromFiles(<LocalFile>[
    file('b.mp4', 1024),
    file('a.mp4', 1024),
  ], topN: 2);
  check(tie.topFiles.first.name == 'a.mp4', '同体积按名字稳定排序，不来回抖');

  stdout.writeln('');
  if (_fail == 0) {
    stdout.writeln('全部通过：$_pass 项断言');
  } else {
    stdout.writeln('失败 $_fail 项 / 共 ${_pass + _fail} 项');
    exitCode = 1;
  }
}

final DateTime _epoch = DateTime(2026, 12, 3);
