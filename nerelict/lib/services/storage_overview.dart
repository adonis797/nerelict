/// 存储概览的聚合逻辑（纯 Dart，可用 `dart run` 直接断言）。
///
/// 数据源只有一处：`FileIndex.instance.files` 的常驻结果。
/// **绝不再起一轮扫描**——真机上全盘遍历要几秒、几千次 stat，
/// 打开一个「概览」把用户拖回转圈状态是最没道理的。
library;

import 'file_kinds.dart';

/// 概览里的聚合口径：把文件页八个细分类型收成六类。
///
/// 电子书并进「文档」、压缩包并进「其它」：这里回答的是
/// 「空间都被什么占了」，分到八类反而看不出结论。
enum OverviewKind {
  video,
  image,
  audio,
  apk,
  document,
  other,
}

extension OverviewKindX on OverviewKind {
  String get label => switch (this) {
        OverviewKind.video => '视频',
        OverviewKind.image => '图片',
        OverviewKind.audio => '音频',
        OverviewKind.apk => '安装包',
        OverviewKind.document => '文档',
        OverviewKind.other => '其它',
      };

  /// 点这一桶时，文件页该落到的筛选。
  LocalFileKind get filter => switch (this) {
        OverviewKind.video => LocalFileKind.video,
        OverviewKind.image => LocalFileKind.image,
        OverviewKind.audio => LocalFileKind.audio,
        OverviewKind.apk => LocalFileKind.apk,
        OverviewKind.document => LocalFileKind.document,
        OverviewKind.other => LocalFileKind.other,
      };
}

/// 固定展示顺序：先媒体后资料，最后兜底。
const List<OverviewKind> kOverviewKinds = <OverviewKind>[
  OverviewKind.video,
  OverviewKind.image,
  OverviewKind.audio,
  OverviewKind.apk,
  OverviewKind.document,
  OverviewKind.other,
];

OverviewKind overviewKindOf(LocalFileKind kind) => switch (kind) {
      LocalFileKind.video => OverviewKind.video,
      LocalFileKind.image => OverviewKind.image,
      LocalFileKind.audio => OverviewKind.audio,
      LocalFileKind.apk => OverviewKind.apk,
      LocalFileKind.document || LocalFileKind.ebook => OverviewKind.document,
      LocalFileKind.archive || LocalFileKind.other => OverviewKind.other,
    };

/// 一个类型桶的条数与体积。
class OverviewBucket {
  const OverviewBucket({
    required this.kind,
    required this.count,
    required this.bytes,
  });

  final OverviewKind kind;
  final int count;
  final int bytes;
}

/// 一次聚合的结果。不可变，界面直接持有。
class StorageOverview {
  const StorageOverview({
    required this.totalBytes,
    required this.fileCount,
    required this.buckets,
    required this.topFiles,
  });

  /// 全部文件体积之和
  final int totalBytes;

  /// 参与统计的文件数（不含目录）
  final int fileCount;

  /// 六类固定顺序，没有文件的桶也在列表里（条数 0），界面不必补位
  final List<OverviewBucket> buckets;

  /// 体积倒序的前 N 个大文件
  final List<LocalFile> topFiles;

  /// 从索引结果里聚合。目录与 0 字节项不计入（目录没有体积，
  /// 0 字节多半是失败留下的壳）。
  static StorageOverview fromFiles(
    Iterable<LocalFile> files, {
    int topN = 20,
  }) {
    var total = 0;
    var count = 0;
    final counts = <OverviewKind, int>{};
    final sizes = <OverviewKind, int>{};
    final ranked = <LocalFile>[];

    for (final file in files) {
      if (file.isDir) continue;
      if (file.size <= 0) continue;
      final kind = overviewKindOf(file.kind);
      total += file.size;
      count++;
      counts[kind] = (counts[kind] ?? 0) + 1;
      sizes[kind] = (sizes[kind] ?? 0) + file.size;
      ranked.add(file);
    }

    ranked.sort((a, b) {
      final bySize = b.size.compareTo(a.size);
      // 同体积按名字排，避免每次打开顺序抖动
      return bySize != 0 ? bySize : a.name.compareTo(b.name);
    });

    return StorageOverview(
      totalBytes: total,
      fileCount: count,
      buckets: <OverviewBucket>[
        for (final kind in kOverviewKinds)
          OverviewBucket(
            kind: kind,
            count: counts[kind] ?? 0,
            bytes: sizes[kind] ?? 0,
          ),
      ],
      topFiles: ranked.take(topN < 0 ? 0 : topN).toList(growable: false),
    );
  }

  /// 某一类占总体积的比例（0~1）；总量为 0 时返回 0。
  double shareOf(OverviewBucket bucket) =>
      totalBytes <= 0 ? 0 : bucket.bytes / totalBytes;
}
