import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../services/file_index.dart';
import '../services/file_kinds.dart';
import '../services/share_policy.dart' show shareSizeText;
import '../services/storage_overview.dart';
import '../state/app_state.dart';
import 'app_theme.dart';

/// 存储概览：总占用、按类型聚合、体积 Top 20。
///
/// **数据全部来自 [FileIndex] 的常驻结果**，这一页不会发起任何扫描：
/// 全盘遍历要几秒、几千次 stat，为了看一眼「空间都被什么占了」把用户
/// 拖回转圈状态没有道理。索引还没结果时只给一句提示，让他回文件页扫一次。
class StorageOverviewPage extends StatefulWidget {
  const StorageOverviewPage({
    super.key,
    required this.onOpenFile,
    required this.onFilter,
  });

  /// 点 Top N 里的某一条：交给文件页按类型播放 / 看图 / 装机。
  final void Function(LocalFile file) onOpenFile;

  /// 点某个类型桶：回到文件页并落到对应筛选。
  final void Function(LocalFileKind kind) onFilter;

  @override
  State<StorageOverviewPage> createState() => _StorageOverviewPageState();
}

class _StorageOverviewPageState extends State<StorageOverviewPage> {
  final FileIndex _index = FileIndex.instance;

  @override
  void initState() {
    super.initState();
    _index.addListener(_onIndexChanged);
  }

  @override
  void dispose() {
    _index.removeListener(_onIndexChanged);
    super.dispose();
  }

  void _onIndexChanged() {
    if (mounted) setState(() {});
  }

  Future<void> _delete(LocalFile file) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('删除文件？', style: TextStyle(fontSize: 16)),
        content: Text(
          '${file.name}\n${shareSizeText(file.size)} 将移入回收站，保留 7 天，'
          '期间可以撤销。',
          style: const TextStyle(fontSize: 12.5),
        ),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(true),
            style: FilledButton.styleFrom(backgroundColor: kDanger),
            child: const Text('删除'),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    // 删除走统一的回收站路径：`FileTrash` 内部对跨挂载点的 rename 失败
    // 保留了「复制 + 删源」退路，这里不要自己调 File.delete。
    final trashed = await context.read<AppState>().deleteDownloadedFile(file.path);
    _index.applyMove(file.path, null);
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(trashed.isEmpty ? '删除失败，文件可能已被占用' : '已移入回收站'),
        action: trashed.isEmpty
            ? null
            : SnackBarAction(
                label: '撤销',
                onPressed: () async {
                  await context.read<AppState>().restoreFromTrash(trashed);
                  _index.markDirty();
                },
              ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final p = paletteOf(context);
    final overview = StorageOverview.fromFiles(_index.files);
    final hasResult = _index.hasResult;

    return Scaffold(
      // 从文件页 push 出来，上层没有可露的 Scaffold，必须自带底色。
      backgroundColor: p.bg,
      appBar: AppBar(
        title: const Text('存储概览', style: TextStyle(fontSize: 17)),
      ),
      body: !hasResult
          ? _EmptyHint(
              p: p,
              text: _index.scanning
                  ? '正在读取已扫描的结果…'
                  : '还没有扫描结果，回文件页扫一次后即可查看',
            )
          : overview.fileCount == 0
              ? _EmptyHint(p: p, text: '扫描结果里还没有文件')
              : ListView(
                  padding: const EdgeInsets.fromLTRB(12, 10, 12, 24),
                  children: <Widget>[
                    _TotalCard(overview: overview, p: p),
                    const SizedBox(height: 14),
                    _SectionTitle(
                      '按类型',
                      hint: _index.scanning ? '扫描中，数字会继续增长' : null,
                      p: p,
                    ),
                    _Card(
                      p: p,
                      child: Column(
                        children: <Widget>[
                          for (var i = 0; i < overview.buckets.length; i++) ...[
                            if (i > 0) Divider(height: 1, color: p.border),
                            _BucketRow(
                              bucket: overview.buckets[i],
                              ratio: overview.shareOf(overview.buckets[i]),
                              p: p,
                              onTap: () {
                                Navigator.of(context).pop();
                                widget.onFilter(
                                    overview.buckets[i].kind.filter);
                              },
                            ),
                          ],
                        ],
                      ),
                    ),
                    const SizedBox(height: 14),
                    _SectionTitle(
                      '最大的文件',
                      hint: overview.topFiles.isEmpty
                          ? null
                          : 'Top ${overview.topFiles.length}',
                      p: p,
                    ),
                    if (overview.topFiles.isEmpty)
                      _Card(
                        p: p,
                        child: Padding(
                          padding: const EdgeInsets.all(16),
                          child: Text('没有可统计的文件',
                              style:
                                  TextStyle(fontSize: 12, color: p.textFaint)),
                        ),
                      )
                    else
                      _Card(
                        p: p,
                        child: Column(
                          children: <Widget>[
                            for (var i = 0; i < overview.topFiles.length; i++) ...[
                              if (i > 0) Divider(height: 1, color: p.border),
                              _TopFileRow(
                                file: overview.topFiles[i],
                                rank: i + 1,
                                total: overview.totalBytes,
                                p: p,
                                onTap: () {
                                  Navigator.of(context).pop();
                                  widget.onOpenFile(overview.topFiles[i]);
                                },
                                onDelete: () => _delete(overview.topFiles[i]),
                              ),
                            ],
                          ],
                        ),
                      ),
                    const SizedBox(height: 10),
                    Text(
                      '统计来自文件页已扫描的结果，不含目录、隐藏项与下载半成品；'
                      '删除会先进回收站。',
                      style: TextStyle(fontSize: 11, color: p.textFaint),
                    ),
                  ],
                ),
    );
  }
}

class _TotalCard extends StatelessWidget {
  const _TotalCard({required this.overview, required this.p});

  final StorageOverview overview;
  final AppPalette p;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.fromLTRB(14, 14, 14, 14),
      decoration: BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: <Color>[
            p.accent.withValues(alpha: p.isCyber ? 0.22 : 0.12),
            p.surface,
          ],
        ),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: p.border),
      ),
      child: Row(
        children: <Widget>[
          Container(
            width: 40,
            height: 40,
            decoration: BoxDecoration(
              color: p.accent.withValues(alpha: 0.18),
              borderRadius: BorderRadius.circular(10),
            ),
            child: Icon(Icons.insights, size: 20, color: p.accent),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Text(
                  shareSizeText(overview.totalBytes),
                  style: TextStyle(
                    fontSize: 22,
                    fontWeight: FontWeight.w700,
                    color: p.text,
                    fontFeatures: const <FontFeature>[
                      FontFeature.tabularFigures()
                    ],
                  ),
                ),
                const SizedBox(height: 2),
                Text(
                  '${overview.fileCount} 个文件 · 已扫描结果',
                  style: TextStyle(fontSize: 11.5, color: p.textSub),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _BucketRow extends StatelessWidget {
  const _BucketRow({
    required this.bucket,
    required this.ratio,
    required this.p,
    required this.onTap,
  });

  final OverviewBucket bucket;
  final double ratio;
  final AppPalette p;
  final VoidCallback onTap;

  Color get _tint => switch (bucket.kind) {
        OverviewKind.video => const Color(0xFF4C8DFF),
        OverviewKind.image => const Color(0xFFF0B24A),
        OverviewKind.audio => const Color(0xFF34D399),
        OverviewKind.apk => const Color(0xFF38BDF8),
        OverviewKind.document => const Color(0xFFF87171),
        OverviewKind.other => const Color(0xFF94A3B8),
      };

  IconData get _icon => switch (bucket.kind) {
        OverviewKind.video => Icons.movie_outlined,
        OverviewKind.image => Icons.image_outlined,
        OverviewKind.audio => Icons.audiotrack_outlined,
        OverviewKind.apk => Icons.android,
        OverviewKind.document => Icons.description_outlined,
        OverviewKind.other => Icons.insert_drive_file_outlined,
      };

  @override
  Widget build(BuildContext context) {
    return InkWell(
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(14, 10, 10, 10),
        child: Row(
          children: <Widget>[
            Icon(_icon, size: 18, color: _tint),
            const SizedBox(width: 10),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Row(
                    children: <Widget>[
                      Text(bucket.kind.label,
                          style: TextStyle(fontSize: 12.5, color: p.text)),
                      const SizedBox(width: 6),
                      Text('${bucket.count} 个',
                          style:
                              TextStyle(fontSize: 11, color: p.textFaint)),
                      const Spacer(),
                      Text(shareSizeText(bucket.bytes),
                          style: TextStyle(fontSize: 11.5, color: p.textSub)),
                    ],
                  ),
                  const SizedBox(height: 5),
                  ClipRRect(
                    borderRadius: BorderRadius.circular(2),
                    child: LinearProgressIndicator(
                      value: ratio.clamp(0.0, 1.0),
                      minHeight: 3,
                      backgroundColor: p.border,
                      color: _tint,
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(width: 6),
            Icon(Icons.chevron_right, size: 17, color: p.textFaint),
            // 44dp 的热区交给 InkWell 的父层，视觉上只留一个箭头
            const SizedBox(width: 2),
          ],
        ),
      ),
    );
  }
}

class _TopFileRow extends StatelessWidget {
  const _TopFileRow({
    required this.file,
    required this.rank,
    required this.total,
    required this.p,
    required this.onTap,
    required this.onDelete,
  });

  final LocalFile file;
  final int rank;
  final int total;
  final AppPalette p;
  final VoidCallback onTap;
  final VoidCallback onDelete;

  @override
  Widget build(BuildContext context) {
    final percent = total <= 0 ? 0 : (file.size / total * 100);
    return InkWell(
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(12, 8, 2, 8),
        child: Row(
          children: <Widget>[
            SizedBox(
              width: 24,
              child: Text(
                '$rank',
                textAlign: TextAlign.center,
                style: TextStyle(
                  fontSize: 11,
                  color: p.textDisabled,
                  fontFeatures: const <FontFeature>[
                    FontFeature.tabularFigures()
                  ],
                ),
              ),
            ),
            const SizedBox(width: 6),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Text(
                    file.name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: 12.5, color: p.text),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    '${file.typeLabel} · ${shareSizeText(file.size)} · '
                    '${percent.toStringAsFixed(percent >= 10 ? 0 : 1)}%',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: 11, color: p.textFaint),
                  ),
                ],
              ),
            ),
            IconButton(
              tooltip: '删除',
              iconSize: 18,
              padding: EdgeInsets.zero,
              constraints:
                  const BoxConstraints(minWidth: 40, minHeight: 40),
              onPressed: onDelete,
              icon: Icon(Icons.delete_outline, size: 18, color: p.textFaint),
            ),
          ],
        ),
      ),
    );
  }
}

class _SectionTitle extends StatelessWidget {
  const _SectionTitle(this.text, {required this.p, this.hint});

  final String text;
  final AppPalette p;
  final String? hint;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(4, 0, 4, 6),
      child: Row(
        children: <Widget>[
          Text(
            text,
            style: TextStyle(
              fontSize: 12.5,
              fontWeight: FontWeight.w600,
              color: p.textSub,
            ),
          ),
          const Spacer(),
          if (hint != null)
            Text(hint!, style: TextStyle(fontSize: 11, color: p.textFaint)),
        ],
      ),
    );
  }
}

class _Card extends StatelessWidget {
  const _Card({required this.p, required this.child});

  final AppPalette p;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    return Container(
      decoration: BoxDecoration(
        color: p.surface,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: p.border),
      ),
      clipBehavior: Clip.antiAlias,
      child: child,
    );
  }
}

class _EmptyHint extends StatelessWidget {
  const _EmptyHint({required this.p, required this.text});

  final AppPalette p;
  final String text;

  @override
  Widget build(BuildContext context) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            Icon(Icons.pie_chart_outline, size: 42, color: p.textDisabled),
            const SizedBox(height: 10),
            Text(text,
                textAlign: TextAlign.center,
                style: TextStyle(fontSize: 12.5, color: p.textFaint)),
          ],
        ),
      ),
    );
  }
}
