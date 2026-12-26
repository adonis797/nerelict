import 'dart:io';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../services/file_browser.dart';
import '../services/file_index_snapshot.dart';
import '../state/settings_state.dart';
import 'app_theme.dart';

/// 常用与最近目录面板（0.10.3）
Future<String?> showDirShortcutsSheet(
  BuildContext context, {
  required String root,
  required FileIndexSnapshot snapshot,
}) {
  return showModalBottomSheet<String>(
    context: context,
    showDragHandle: true,
    builder: (_) => _DirShortcutsSheet(root: root, snapshot: snapshot),
  );
}

class _DirShortcutsSheet extends StatelessWidget {
  const _DirShortcutsSheet({required this.root, required this.snapshot});

  final String root;
  final FileIndexSnapshot snapshot;

  bool _valid(String path) {
    final p = trimDirPath(path);
    if (sameDirPath(p, root)) return true;
    return isUnderDir(p, root) && snapshot.hasDir(p);
  }

  String _label(String path) {
    final r = trimDirPath(root);
    final p = trimDirPath(path);
    if (sameDirPath(p, r)) return kStorageRootLabel;
    if (!isUnderDir(p, r)) return p;
    return '$kStorageRootLabel › '
        '${p.substring(r.length + 1).split(Platform.pathSeparator).join(' › ')}';
  }

  @override
  Widget build(BuildContext context) {
    final p = paletteOf(context);
    final settings = context.watch<SettingsState>();
    final pinned = settings.pinnedDirs.where(_valid).toList();
    final recent = settings.recentDirs
        .where((e) => _valid(e) && !pinned.any((x) => sameDirPath(x, e)))
        .toList();

    Widget row(String path, {required bool isPinned}) {
      return ListTile(
        dense: true,
        leading: Icon(
          isPinned ? Icons.push_pin_outlined : Icons.history,
          size: 19,
          color: isPinned ? p.accent : p.textSub,
        ),
        title: Text(
          _label(path),
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(fontSize: 13, color: p.text),
        ),
        trailing: IconButton(
          tooltip: isPinned ? '取消常用' : '固定到常用',
          icon: Icon(
            isPinned ? Icons.push_pin : Icons.push_pin_outlined,
            size: 18,
            color: isPinned ? p.accent : p.textFaint,
          ),
          onPressed: () => settings.togglePinnedDirectory(path),
        ),
        onTap: () => Navigator.of(context).pop(path),
      );
    }

    return SafeArea(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 4),
            child: Text(
              '常用与最近目录',
              style: TextStyle(
                fontSize: 16,
                fontWeight: FontWeight.w600,
                color: p.text,
              ),
            ),
          ),
          if (pinned.isEmpty && recent.isEmpty)
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 16, 16, 28),
              child: Text(
                '进入过的目录会出现在这里；固定后会一直置顶',
                style: TextStyle(fontSize: 12.5, color: p.textFaint),
              ),
            ),
          if (pinned.isNotEmpty) ...<Widget>[
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 2),
              child: Text(
                '常用',
                style: TextStyle(fontSize: 11.5, color: p.textFaint),
              ),
            ),
            for (final path in pinned)
              row(path, isPinned: true),
          ],
          if (recent.isNotEmpty) ...<Widget>[
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 2),
              child: Text(
                '最近',
                style: TextStyle(fontSize: 11.5, color: p.textFaint),
              ),
            ),
            for (final path in recent)
              row(path, isPinned: false),
          ],
          const SizedBox(height: 12),
        ],
      ),
    );
  }
}
