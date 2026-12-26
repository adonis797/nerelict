import 'dart:io';

import 'package:flutter/material.dart';

import '../services/file_browser.dart';
import '../services/file_index_snapshot.dart';
import '../services/file_kinds.dart';
import 'app_theme.dart';

/// 相册批量移动目标选择器（0.10.6）：读 FileIndex 快照邻接表，不现扫磁盘。
Future<String?> showPhotoMoveSheet(
  BuildContext context, {
  required FileIndexSnapshot snapshot,
  required String root,
  required String initialDir,
  required int movingCount,
}) {
  return showModalBottomSheet<String>(
    context: context,
    isScrollControlled: true,
    backgroundColor: Colors.transparent,
    builder: (_) => FractionallySizedBox(
      heightFactor: 0.78,
      child: _PhotoMoveSheet(
        snapshot: snapshot,
        root: root,
        initialDir: initialDir,
        movingCount: movingCount,
      ),
    ),
  );
}

class _PhotoMoveSheet extends StatefulWidget {
  const _PhotoMoveSheet({
    required this.snapshot,
    required this.root,
    required this.initialDir,
    required this.movingCount,
  });

  final FileIndexSnapshot snapshot;
  final String root;
  final String initialDir;
  final int movingCount;

  @override
  State<_PhotoMoveSheet> createState() => _PhotoMoveSheetState();
}

class _PhotoMoveSheetState extends State<_PhotoMoveSheet> {
  late String _targetDir;

  @override
  void initState() {
    super.initState();
    final root = trimDirPath(widget.root);
    final initial = trimDirPath(widget.initialDir);
    _targetDir = (sameDirPath(initial, root) ||
            (isUnderDir(initial, root) && widget.snapshot.hasDir(initial)))
        ? initial
        : root;
  }

  bool _allowed(String path) =>
      sameDirPath(path, widget.root) || isUnderDir(path, widget.root);

  String _label(String path) {
    final root = trimDirPath(widget.root);
    final p = trimDirPath(path);
    if (sameDirPath(p, root)) return kStorageRootLabel;
    if (!isUnderDir(p, root)) return baseNameOfPath(p);
    final rel = p.substring(root.length + 1);
    return '$kStorageRootLabel › ${rel.split(Platform.pathSeparator).join(' › ')}';
  }

  List<LocalFile> get _children {
    final list = widget.snapshot.directDirsOf(_targetDir).toList();
    list.sort((a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()));
    return list;
  }

  @override
  Widget build(BuildContext context) {
    final p = paletteOf(context);
    final atRoot = sameDirPath(_targetDir, widget.root);
    final children = _children;
    return Material(
      color: p.surface,
      borderRadius: const BorderRadius.vertical(top: Radius.circular(18)),
      child: SafeArea(
        top: false,
        child: Column(
          children: <Widget>[
            const SizedBox(height: 8),
            Container(
              width: 34,
              height: 4,
              decoration: BoxDecoration(
                color: p.border,
                borderRadius: BorderRadius.circular(2),
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(8, 10, 12, 6),
              child: Row(
                children: <Widget>[
                  IconButton(
                    tooltip: '上一级',
                    icon: Icon(
                      Icons.arrow_upward,
                      size: 19,
                      color: atRoot ? p.textDisabled : p.text,
                    ),
                    onPressed: atRoot
                        ? null
                        : () {
                            final up = parentDirOf(_targetDir);
                            if (up != null && _allowed(up)) {
                              setState(() => _targetDir = up);
                            }
                          },
                  ),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: <Widget>[
                        Text(
                          '移动 ${widget.movingCount} 张照片到…',
                          style: TextStyle(
                            fontSize: 14.5,
                            fontWeight: FontWeight.w600,
                            color: p.text,
                          ),
                        ),
                        const SizedBox(height: 2),
                        Text(
                          _label(_targetDir),
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(fontSize: 11, color: p.textFaint),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
            Divider(height: 1, color: p.border),
            Expanded(
              child: children.isEmpty
                  ? Center(
                      child: Text(
                        '这里没有可进入的子文件夹',
                        style: TextStyle(fontSize: 12.5, color: p.textFaint),
                      ),
                    )
                  : ListView.builder(
                      padding: const EdgeInsets.symmetric(vertical: 4),
                      itemCount: children.length,
                      itemBuilder: (_, i) {
                        final d = children[i];
                        return ListTile(
                          dense: true,
                          leading: Icon(
                            Icons.folder_outlined,
                            size: 21,
                            color: const Color(0xFFFFA726),
                          ),
                          title: Text(
                            d.name,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(fontSize: 13.5, color: p.text),
                          ),
                          trailing: Icon(
                            Icons.chevron_right,
                            size: 18,
                            color: p.textFaint,
                          ),
                          onTap: () =>
                              setState(() => _targetDir = trimDirPath(d.path)),
                        );
                      },
                    ),
            ),
            Divider(height: 1, color: p.border),
            Padding(
              padding: const EdgeInsets.fromLTRB(14, 10, 14, 12),
              child: SizedBox(
                width: double.infinity,
                child: FilledButton.icon(
                  onPressed: () => Navigator.of(context).pop(_targetDir),
                  icon: const Icon(Icons.drive_file_move_outline, size: 18),
                  label: const Text('移动到这里'),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
