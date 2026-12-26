import 'dart:io';

import 'package:flutter/material.dart';

import '../services/file_browser.dart';
import '../services/file_index_snapshot.dart';
import '../services/file_kinds.dart';
import 'app_theme.dart';

/// 文件夹移动目标选择器（0.10.3）：基于快照邻接表逐层选择，不现扫磁盘
Future<String?> showFolderMoveSheet(
  BuildContext context, {
  required FileIndexSnapshot snapshot,
  required String root,
  required String sourcePath,
}) {
  return showModalBottomSheet<String>(
    context: context,
    isScrollControlled: true,
    backgroundColor: Colors.transparent,
    builder: (_) => FractionallySizedBox(
      heightFactor: 0.78,
      child: _FolderMoveSheet(
        snapshot: snapshot,
        root: root,
        sourcePath: trimDirPath(sourcePath),
      ),
    ),
  );
}

class _FolderMoveSheet extends StatefulWidget {
  const _FolderMoveSheet({
    required this.snapshot,
    required this.root,
    required this.sourcePath,
  });

  final FileIndexSnapshot snapshot;
  final String root;
  final String sourcePath;

  @override
  State<_FolderMoveSheet> createState() => _FolderMoveSheetState();
}

class _FolderMoveSheetState extends State<_FolderMoveSheet> {
  late String _targetDir;

  @override
  void initState() {
    super.initState();
    _targetDir = parentDirOf(widget.sourcePath) ?? widget.root;
    if (!_allowed(_targetDir)) _targetDir = widget.root;
  }

  bool _allowed(String path) =>
      sameDirPath(path, widget.root) || isUnderDir(path, widget.root);

  bool get _canMoveHere =>
      !sameDirPath(_targetDir, parentDirOf(widget.sourcePath) ?? widget.root);

  String _label(String path) {
    final root = trimDirPath(widget.root);
    final p = trimDirPath(path);
    if (sameDirPath(p, root)) return kStorageRootLabel;
    if (!isUnderDir(p, root)) return baseNameOfPath(p);
    final rel = p.substring(root.length + 1);
    return '$kStorageRootLabel › ${rel.split(Platform.pathSeparator).join(' › ')}';
  }

  List<LocalFile> get _children {
    final src = widget.sourcePath;
    final list = widget.snapshot
        .directDirsOf(_targetDir)
        .where((d) =>
            !isUnderDir(trimDirPath(d.path), src) &&
            !sameDirPath(d.path, src))
        .toList();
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
                          '移动 ${baseNameOfPath(widget.sourcePath)} 到…',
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
                        '这里没有可选的子文件夹',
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
                            color: p.accent,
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
                  onPressed: _canMoveHere
                      ? () => Navigator.of(context).pop(_targetDir)
                      : null,
                  icon: const Icon(Icons.drive_file_move_outline, size: 18),
                  label: Text(_canMoveHere ? '移动到这里' : '已经在这个位置'),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
