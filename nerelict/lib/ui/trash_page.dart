import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../services/file_trash.dart';
import '../services/share_policy.dart' show shareSizeText;
import '../state/app_state.dart';
import 'app_theme.dart';

/// 回收站（0.10.0）。
///
/// 删除的文件先落 `<下载目录>/.trash/`，保留 7 天——以前只有删除后那一下
/// 「撤销」，过了那一刻就没有入口能把它找回来。这一页把 `.trash` 摊开：
/// 看得到里面有什么、能还原、能彻底删。
class TrashPage extends StatefulWidget {
  const TrashPage({super.key});

  @override
  State<TrashPage> createState() => _TrashPageState();
}

class _TrashPageState extends State<TrashPage> {
  List<TrashEntry>? _entries;
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    // 进入回收站后不再保留上一页的“撤销删除”条，避免与这里的还原入口重复
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) ScaffoldMessenger.of(context).hideCurrentSnackBar();
    });
    _reload();
  }

  void _showMessage(String text) {
    final messenger = ScaffoldMessenger.of(context);
    messenger.hideCurrentSnackBar();
    messenger.showSnackBar(SnackBar(content: Text(text)));
  }

  Future<void> _reload() async {
    final list = await FileTrash.list();
    if (!mounted) return;
    setState(() => _entries = list);
  }

  Future<void> _restore(List<TrashEntry> entries) async {
    if (_busy || entries.isEmpty) return;
    setState(() => _busy = true);
    final app = context.read<AppState>();
    final n = await app.restoreFromTrash(entries.map((e) => e.trashPath));
    if (!mounted) return;
    setState(() => _busy = false);
    await _reload();
    if (!mounted) return;
    _showMessage(n > 0 ? '已还原 $n 项' : '还原失败，条目可能已不存在');
  }

  Future<void> _purgeOne(TrashEntry e) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('彻底删除？', style: TextStyle(fontSize: 16)),
        content: Text(
          '${e.name}\n${e.isDir ? '文件夹 · ${e.itemCount} 项 · ' : ''}'
          '${shareSizeText(e.size)} 将从回收站彻底删除，无法再还原。',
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
            child: const Text('彻底删除'),
          ),
        ],
      ),
    );
    if (ok != true) return;
    await FileTrash.purgeOne(e.trashPath);
    await _reload();
  }

  Future<void> _purgeAll() async {
    if (_busy) return;
    final list = _entries ?? const <TrashEntry>[];
    if (list.isEmpty) return;
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('清空回收站？', style: TextStyle(fontSize: 16)),
        content: Text('将彻底删除回收站里的 ${list.length} 项，无法再还原。',
            style: const TextStyle(fontSize: 12.5)),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(true),
            style: FilledButton.styleFrom(backgroundColor: kDanger),
            child: const Text('清空'),
          ),
        ],
      ),
    );
    if (ok != true) return;
    setState(() => _busy = true);
    final n = await FileTrash.purgeAll();
    if (!mounted) return;
    setState(() => _busy = false);
    await _reload();
    if (!mounted) return;
    _showMessage('已清空回收站（$n 项）');
  }

  @override
  Widget build(BuildContext context) {
    final p = paletteOf(context);
    final entries = _entries;
    return Scaffold(
      backgroundColor: p.bg,
      appBar: AppBar(
        title: const Text('回收站', style: TextStyle(fontSize: 17)),
        actions: <Widget>[
          if (entries != null && entries.isNotEmpty)
            TextButton(
              onPressed: _busy ? null : _purgeAll,
              child: const Text('清空', style: TextStyle(fontSize: 12.5)),
            ),
        ],
      ),
      body: entries == null
          ? const Center(child: CircularProgressIndicator(strokeWidth: 2))
          : entries.isEmpty
              ? Center(
                  child: Text(
                    '回收站是空的\n删除的文件会在这里保留 7 天',
                    textAlign: TextAlign.center,
                    style: TextStyle(fontSize: 12.5, color: p.textFaint),
                  ),
                )
              : Column(
                  children: <Widget>[
                    Padding(
                      padding: const EdgeInsets.fromLTRB(12, 8, 12, 4),
                      child: Row(
                        children: <Widget>[
                          Expanded(
                            child: Text(
                              '共 ${entries.length} 项 · 保留 7 天',
                              style: TextStyle(
                                  fontSize: 11.5, color: p.textFaint),
                            ),
                          ),
                          TextButton(
                            onPressed: _busy
                                ? null
                                : () => _restore(List<TrashEntry>.of(entries)),
                            child: const Text('全部还原',
                                style: TextStyle(fontSize: 12.5)),
                          ),
                        ],
                      ),
                    ),
                    Expanded(
                      child: ListView.builder(
                        padding: const EdgeInsets.fromLTRB(8, 0, 8, 24),
                        itemCount: entries.length,
                        itemBuilder: (context, i) {
                          final e = entries[i];
                          return _TrashRow(
                            entry: e,
                            p: p,
                            onRestore: () => _restore(<TrashEntry>[e]),
                            onPurge: () => _purgeOne(e),
                          );
                        },
                      ),
                    ),
                  ],
                ),
    );
  }
}

class _TrashRow extends StatelessWidget {
  const _TrashRow({
    required this.entry,
    required this.p,
    required this.onRestore,
    required this.onPurge,
  });

  final TrashEntry entry;
  final AppPalette p;
  final VoidCallback onRestore;
  final VoidCallback onPurge;

  String get _originLabel {
    final o = entry.originPath?.trim() ?? '';
    if (o.isEmpty) return '原位置：下载目录';
    final i = o.lastIndexOf('/');
    return '原位置：${i > 0 ? o.substring(0, i) : o}';
  }

  @override
  Widget build(BuildContext context) {
    return Container(
      margin: const EdgeInsets.only(bottom: 8),
      decoration: BoxDecoration(
        color: p.surface,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: p.border),
      ),
      padding: const EdgeInsets.fromLTRB(12, 10, 8, 10),
      child: Row(
        children: <Widget>[
          Icon(
            entry.isDir ? Icons.folder_outlined : Icons.insert_drive_file_outlined,
            size: 22,
            color: p.textSub,
          ),
          const SizedBox(width: 9),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Text(
                  entry.name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: 13, color: p.text),
                ),
                const SizedBox(height: 3),
                Text(
                  '${entry.isDir ? '文件夹 · ${entry.itemCount} 项 · ' : ''}'
                  '${shareSizeText(entry.size)} · $_originLabel',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: 10.5, color: p.textFaint),
                ),
              ],
            ),
          ),
          TextButton(
            onPressed: onRestore,
            child: const Text('还原', style: TextStyle(fontSize: 12.5)),
          ),
          IconButton(
            tooltip: '彻底删除',
            icon: Icon(Icons.delete_outline, size: 18, color: p.textFaint),
            onPressed: onPurge,
          ),
        ],
      ),
    );
  }
}
