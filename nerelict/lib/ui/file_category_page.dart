import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../services/album_store.dart';
import '../services/file_browser.dart';
import '../services/file_index.dart';
import '../services/file_kinds.dart';
import '../services/image_thumbnail_service.dart';
import '../services/photo_move_manager.dart';
import '../services/video_category_model.dart';
import '../services/video_category_store.dart';
import '../services/video_thumbnail_service.dart';
import '../state/app_state.dart';
import 'app_theme.dart';
import 'motion/motion.dart';
import 'image_viewer_page.dart';
import 'photo_move_sheet.dart';

/// 类型页需要的文件动作（由文件页提供，保持任务 / 索引 / 回收站同一套语义）
class FileCategoryActions {
  const FileCategoryActions({
    required this.openVideo,
    required this.installApk,
    required this.manageFiles,
    required this.deleteFiles,
    required this.shareFile,
  });

  final void Function(LocalFile file) openVideo;
  final void Function(LocalFile file) installApk;
  final void Function(List<String> paths) manageFiles;
  final Future<bool> Function(List<LocalFile> files) deleteFiles;
  final Future<void> Function(LocalFile file) shareFile;
}

/// 分类宫格点击后的独立类型页面（0.10.4）
///
/// 视频：用户自建分类 + 归类 / 多选归类；图片：相册网格 + 大图预览；
/// 音频 / 文档 / 电子书 / 压缩包 / 安装包 / 其他各自使用贴合内容的卡片布局
class FileCategoryPage extends StatefulWidget {
  const FileCategoryPage({
    super.key,
    required this.kind,
    required this.root,
    required this.scopeDir,
    required this.extraRoots,
    required this.scopeLabel,
    required this.actions,
    this.downloadsOnly = false,
  });

  final LocalFileKind kind;
  final String root;
  final String scopeDir;
  final List<String> extraRoots;
  final String scopeLabel;
  final FileCategoryActions actions;
  final bool downloadsOnly;

  @override
  State<FileCategoryPage> createState() => _FileCategoryPageState();
}

class _FileCategoryPageState extends State<FileCategoryPage> {
  final FileIndex _index = FileIndex.instance;
  AppState? _app;
  int _lastDlRev = -1;

  @override
  void initState() {
    super.initState();
    if (widget.downloadsOnly) {
      _app = context.read<AppState>();
      _lastDlRev = _app!.filesRevision;
      _app!.addListener(_onApp);
    } else {
      _index.addListener(_onIndex);
    }
  }

  @override
  void dispose() {
    _app?.removeListener(_onApp);
    if (!widget.downloadsOnly) _index.removeListener(_onIndex);
    super.dispose();
  }

  void _onIndex() {
    if (mounted) setState(() {});
  }

  void _onApp() {
    final rev = _app?.filesRevision ?? -1;
    if (rev == _lastDlRev || !mounted) return;
    _lastDlRev = rev;
    setState(() {});
  }

  List<LocalFile> _scopedFiles() {
    final List<LocalFile> all;
    if (widget.downloadsOnly) {
      all = _app?.localFiles ?? const <LocalFile>[];
    } else {
      all = _index.snapshot.scopeFilesOf(widget.scopeDir);
    }
    final list = all
        .where((f) => !f.isDir && f.kind == widget.kind)
        .toList(growable: false);
    final sorted = List<LocalFile>.of(list)
      ..sort((a, b) {
        final r = b.modifiedAt.compareTo(a.modifiedAt);
        if (r != 0) return r;
        return a.name.toLowerCase().compareTo(b.name.toLowerCase());
      });
    return sorted;
  }

  String _folderLabel(LocalFile file) {
    if (widget.downloadsOnly) return '';
    return relativeDirOf(
      file.path,
      widget.root,
      extraRoots: widget.extraRoots,
    );
  }

  @override
  Widget build(BuildContext context) {
    final files = _scopedFiles();
    final p = paletteOf(context);
    switch (widget.kind) {
      case LocalFileKind.video:
        return _VideoCategoryView(
          files: files,
          scopeLabel: widget.scopeLabel,
          actions: widget.actions,
          folderLabel: _folderLabel,
          p: p,
        );
      case LocalFileKind.image:
        return _ImageGalleryView(
          files: files,
          root: widget.root,
          initialDir: widget.downloadsOnly ? widget.root : widget.scopeDir,
          scopeLabel: widget.scopeLabel,
          actions: widget.actions,
          folderLabel: _folderLabel,
          p: p,
        );
      default:
        return _SimpleKindView(
          kind: widget.kind,
          files: files,
          scopeLabel: widget.scopeLabel,
          actions: widget.actions,
          folderLabel: _folderLabel,
          p: p,
        );
    }
  }
}

String _kindTitle(LocalFileKind kind) => switch (kind) {
      LocalFileKind.video => '视频',
      LocalFileKind.image => '图片',
      LocalFileKind.audio => '音频',
      LocalFileKind.document => '文档',
      LocalFileKind.ebook => '电子书',
      LocalFileKind.archive => '压缩包',
      LocalFileKind.apk => '安装包',
      LocalFileKind.other => '其他文件',
    };

IconData _kindIcon(LocalFileKind kind) => switch (kind) {
      LocalFileKind.video => Icons.play_circle_fill_rounded,
      LocalFileKind.image => Icons.photo_library_outlined,
      LocalFileKind.audio => Icons.graphic_eq_rounded,
      LocalFileKind.document => Icons.description_outlined,
      LocalFileKind.ebook => Icons.menu_book_outlined,
      LocalFileKind.archive => Icons.folder_zip_outlined,
      LocalFileKind.apk => Icons.android_rounded,
      LocalFileKind.other => Icons.insert_drive_file_outlined,
    };

Color _kindTint(LocalFileKind kind) => switch (kind) {
      LocalFileKind.video => const Color(0xFF4F8CFF),
      LocalFileKind.image => const Color(0xFFFFA726),
      LocalFileKind.audio => const Color(0xFF2BC48A),
      LocalFileKind.document => const Color(0xFFEF6C6C),
      LocalFileKind.ebook => const Color(0xFFA56BFF),
      LocalFileKind.archive => const Color(0xFFF2B84B),
      LocalFileKind.apk => const Color(0xFF35C7B4),
      LocalFileKind.other => const Color(0xFF8B98AE),
    };

String _kindEmptyTitle(LocalFileKind kind) => switch (kind) {
      LocalFileKind.video => '这个范围里还没有视频',
      LocalFileKind.image => '这个范围里还没有图片',
      LocalFileKind.audio => '这个范围里还没有音频',
      LocalFileKind.document => '这个范围里还没有文档',
      LocalFileKind.ebook => '这个范围里还没有电子书',
      LocalFileKind.archive => '这个范围里还没有压缩包',
      LocalFileKind.apk => '这个范围里还没有安装包',
      LocalFileKind.other => '这个范围里还没有其他文件',
    };

String _kindHint(LocalFileKind kind) => switch (kind) {
      LocalFileKind.video => '点视频直接播放 · 长按或右上角可多选归类',
      LocalFileKind.image => '按时间倒序 · 点图片进入预览，左右滑动与双指缩放',
      LocalFileKind.audio => '音频文件 · 点击行打开文件信息与分享',
      LocalFileKind.document => '文档按最近修改排序 · 点击行管理文件',
      LocalFileKind.ebook => '电子书 · 点击行管理文件或分享',
      LocalFileKind.archive => '压缩包 · 显示格式与体积，点击行管理',
      LocalFileKind.apk => '安装包 · 点卡片直接进入安装确认',
      LocalFileKind.other => '未归类文件仍按原样保留，可查看信息或分享',
    };

String _shortDate(DateTime t) =>
    '${t.year}-${t.month.toString().padLeft(2, '0')}-${t.day.toString().padLeft(2, '0')}';

AppBar _categoryAppBar({
  required BuildContext context,
  required AppPalette p,
  required LocalFileKind kind,
  required String scopeLabel,
  required int count,
  bool selecting = false,
  int selectedCount = 0,
  VoidCallback? onCloseSelection,
  VoidCallback? onSelectAll,
  List<Widget>? selectionActions,
  List<Widget>? extraActions,
}) {
  if (selecting) {
    return AppBar(
      backgroundColor: p.bg,
      surfaceTintColor: Colors.transparent,
      leading: IconButton(
        tooltip: '退出多选',
        icon: const Icon(Icons.close, size: 20),
        onPressed: onCloseSelection,
      ),
      title: Text('已选 $selectedCount 项', style: const TextStyle(fontSize: 16)),
      actions: <Widget>[
        if (selectionActions != null) ...selectionActions,
        if (onSelectAll != null)
          IconButton(
            tooltip: '全选当前列表',
            icon: const Icon(Icons.select_all, size: 21),
            onPressed: onSelectAll,
          ),
      ],
    );
  }
  return AppBar(
    backgroundColor: p.bg,
    surfaceTintColor: Colors.transparent,
    title: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        Text(_kindTitle(kind), style: const TextStyle(fontSize: 17)),
        const SizedBox(height: 1),
        Text(
          '$scopeLabel · $count 项',
          style: TextStyle(fontSize: 10.5, color: p.textFaint),
        ),
      ],
    ),
    actions: extraActions,
  );
}

Future<void> _showCommonFileMenu(
  BuildContext context, {
  required LocalFile file,
  required FileCategoryActions actions,
  required String folderLabel,
}) async {
  final p = paletteOf(context);
  await showModalBottomSheet<void>(
    context: context,
    backgroundColor: p.surface,
    showDragHandle: true,
    builder: (ctx) => SafeArea(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          ListTile(
            leading: Icon(Icons.insert_drive_file_outlined, color: p.accent),
            title: Text(
              file.title,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(fontSize: 13.5),
            ),
            subtitle: Text(
              '${file.typeLabel} · ${file.sizeText}'
              '${folderLabel.isEmpty ? '' : ' · $folderLabel'}',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(fontSize: 11),
            ),
          ),
          Divider(height: 1, color: p.border),
          ListTile(
            leading: const Icon(Icons.info_outline, size: 20),
            title: const Text('文件信息与管理', style: TextStyle(fontSize: 13.5)),
            onTap: () {
              Navigator.of(ctx).pop();
              actions.manageFiles(<String>[file.path]);
            },
          ),
          ListTile(
            leading: const Icon(Icons.share_outlined, size: 20),
            title: const Text('分享', style: TextStyle(fontSize: 13.5)),
            onTap: () {
              Navigator.of(ctx).pop();
              actions.shareFile(file);
            },
          ),
          const SizedBox(height: 4),
        ],
      ),
    ),
  );
}

class _CategoryEmpty extends StatelessWidget {
  const _CategoryEmpty({
    required this.kind,
    required this.title,
    required this.hint,
    required this.p,
  });

  final LocalFileKind kind;
  final String title;
  final String hint;
  final AppPalette p;

  @override
  Widget build(BuildContext context) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 28),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            Container(
              width: 58,
              height: 58,
              decoration: BoxDecoration(
                color: _kindTint(kind).withValues(alpha: 0.14),
                shape: BoxShape.circle,
              ),
              child: Icon(_kindIcon(kind), color: _kindTint(kind), size: 28),
            ),
            const SizedBox(height: 12),
            Text(title,
                textAlign: TextAlign.center,
                style: TextStyle(fontSize: 13.5, color: p.text)),
            const SizedBox(height: 4),
            Text(hint,
                textAlign: TextAlign.center,
                style: TextStyle(fontSize: 11.5, color: p.textFaint)),
          ],
        ),
      ),
    );
  }
}

class _CategoryHintBar extends StatelessWidget {
  const _CategoryHintBar({required this.text, required this.p});

  final String text;
  final AppPalette p;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(14, 2, 14, 8),
      child: Row(
        children: <Widget>[
          Icon(Icons.auto_awesome_outlined, size: 13, color: p.textDisabled),
          const SizedBox(width: 6),
          Expanded(
            child: Text(
              text,
              style: TextStyle(fontSize: 11, color: p.textFaint),
            ),
          ),
        ],
      ),
    );
  }
}

class _SelectionActionBar extends StatelessWidget {
  const _SelectionActionBar({
    required this.p,
    required this.count,
    required this.onShare,
    required this.onDelete,
    required this.onCancel,
    this.onExtra,
    this.extraLabel,
    this.extraIcon,
  });

  final AppPalette p;
  final int count;
  final VoidCallback? onShare;
  final VoidCallback onDelete;
  final VoidCallback onCancel;
  final VoidCallback? onExtra;
  final String? extraLabel;
  final IconData? extraIcon;

  @override
  Widget build(BuildContext context) {
    return SafeArea(
      top: false,
      child: Container(
        padding: const EdgeInsets.fromLTRB(10, 6, 10, 8),
        decoration: BoxDecoration(
          color: p.surface,
          border: Border(top: BorderSide(color: p.border)),
        ),
        child: Row(
          children: <Widget>[
            Text('$count 项',
                style: TextStyle(fontSize: 12, color: p.textSub)),
            const Spacer(),
            if (extraLabel != null && onExtra != null)
              TextButton.icon(
                onPressed: onExtra,
                icon: Icon(extraIcon ?? Icons.label_outline, size: 17),
                label: Text(extraLabel!, style: const TextStyle(fontSize: 12.5)),
              ),
            TextButton.icon(
              onPressed: onShare,
              icon: const Icon(Icons.share_outlined, size: 17),
              label: const Text('分享', style: TextStyle(fontSize: 12.5)),
            ),
            TextButton.icon(
              onPressed: onDelete,
              style: TextButton.styleFrom(foregroundColor: kDanger),
              icon: const Icon(Icons.delete_outline, size: 17),
              label: const Text('删除', style: TextStyle(fontSize: 12.5)),
            ),
            IconButton(
              tooltip: '退出多选',
              icon: Icon(Icons.close, size: 19, color: p.textSub),
              onPressed: onCancel,
            ),
          ],
        ),
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// 视频：用户自建分类 + 多选归类
// ---------------------------------------------------------------------------

class _VideoCategoryView extends StatefulWidget {
  const _VideoCategoryView({
    required this.files,
    required this.scopeLabel,
    required this.actions,
    required this.folderLabel,
    required this.p,
  });

  final List<LocalFile> files;
  final String scopeLabel;
  final FileCategoryActions actions;
  final String Function(LocalFile) folderLabel;
  final AppPalette p;

  @override
  State<_VideoCategoryView> createState() => _VideoCategoryViewState();
}

class _VideoCategoryViewState extends State<_VideoCategoryView> {
  final VideoCategoryStore _store = VideoCategoryStore.instance;
  String? _categoryId;
  bool _selecting = false;
  final Set<String> _selected = <String>{};

  @override
  void initState() {
    super.initState();
    _store.addListener(_onStore);
    unawaited(_store.ensureLoaded());
  }

  @override
  void dispose() {
    _store.removeListener(_onStore);
    super.dispose();
  }

  @override
  void didUpdateWidget(covariant _VideoCategoryView oldWidget) {
    super.didUpdateWidget(oldWidget);
    _pruneSelection();
  }

  void _onStore() {
    if (!mounted) return;
    setState(() {
      if (_categoryId != null &&
          !_store.categories.any((c) => c.id == _categoryId)) {
        _categoryId = null;
      }
      _pruneSelection();
    });
  }

  void _pruneSelection() {
    // 当前视频视图不再包含的视频（移出当前分类）也退出选择
    final paths = _visible.map((e) => e.path).toSet();
    _selected.removeWhere((p) => !paths.contains(p));
    if (_selected.isEmpty) _selecting = false;
  }

  VideoCategory? get _current {
    final id = _categoryId;
    if (id == null) return null;
    for (final c in _store.categories) {
      if (c.id == id) return c;
    }
    return null;
  }

  List<LocalFile> get _visible {
    final c = _current;
    if (c == null) return widget.files;
    final set = c.paths.toSet();
    return widget.files.where((f) => set.contains(f.path)).toList();
  }

  Map<String, List<String>> _categoriesForPaths() {
    final map = <String, List<String>>{};
    for (final c in _store.categories) {
      for (final p in c.paths) {
        (map[p] ??= <String>[]).add(c.name);
      }
    }
    return map;
  }

  void _toggleSelected(String path) {
    setState(() {
      _selecting = true;
      if (!_selected.add(path)) _selected.remove(path);
      if (_selected.isEmpty) _selecting = false;
    });
  }

  void _closeSelection() {
    setState(() {
      _selecting = false;
      _selected.clear();
    });
  }

  Future<void> _shareOne(LocalFile file) => widget.actions.shareFile(file);

  Future<void> _deleteSelected(List<LocalFile> files) async {
    if (files.isEmpty) return;
    final ok = await widget.actions.deleteFiles(files);
    if (!mounted || !ok) return;
    setState(() {
      _selected.clear();
      _selecting = false;
    });
  }

  Future<void> _showVideoMenu(LocalFile file) async {
    final p = widget.p;
    final current = _current;
    await showModalBottomSheet<void>(
      context: context,
      backgroundColor: p.surface,
      showDragHandle: true,
      builder: (ctx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            ListTile(
              leading: Icon(Icons.play_circle_fill_rounded,
                  color: _kindTint(LocalFileKind.video)),
              title: Text(
                file.title,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(fontSize: 13.5, fontWeight: FontWeight.w600),
              ),
              subtitle: Text(
                '${file.typeLabel} · ${file.sizeText}',
                style: const TextStyle(fontSize: 11),
              ),
            ),
            Divider(height: 1, color: p.border),
            ListTile(
              leading: const Icon(Icons.play_arrow_rounded, size: 21),
              title: const Text('播放', style: TextStyle(fontSize: 13.5)),
              onTap: () {
                Navigator.of(ctx).pop();
                widget.actions.openVideo(file);
              },
            ),
            ListTile(
              leading: const Icon(Icons.label_outline, size: 20),
              title: const Text('加入视频分类…', style: TextStyle(fontSize: 13.5)),
              onTap: () {
                Navigator.of(ctx).pop();
                _showAssignSheet(<String>[file.path]);
              },
            ),
            if (current != null)
              ListTile(
                leading: const Icon(Icons.label_off_outlined, size: 20),
                title: Text('从“${current.name}”移出',
                    style: const TextStyle(fontSize: 13.5)),
                onTap: () {
                  Navigator.of(ctx).pop();
                  unawaited(_store.setMember(current.id, file.path, false));
                },
              ),
            Divider(height: 1, color: p.border),
            ListTile(
              leading: const Icon(Icons.info_outline, size: 20),
              title: const Text('文件信息与管理', style: TextStyle(fontSize: 13.5)),
              onTap: () {
                Navigator.of(ctx).pop();
                widget.actions.manageFiles(<String>[file.path]);
              },
            ),
            ListTile(
              leading: const Icon(Icons.share_outlined, size: 20),
              title: const Text('分享', style: TextStyle(fontSize: 13.5)),
              onTap: () {
                Navigator.of(ctx).pop();
                _shareOne(file);
              },
            ),
            const SizedBox(height: 4),
          ],
        ),
      ),
    );
  }

  Future<void> _showAssignSheet(List<String> paths) async {
    if (paths.isEmpty) return;
    final p = widget.p;
    await showModalBottomSheet<void>(
      context: context,
      backgroundColor: p.surface,
      showDragHandle: true,
      isScrollControlled: true,
      builder: (ctx) => SafeArea(
        child: ListenableBuilder(
          listenable: _store,
          builder: (ctx, _) {
            final cats = _store.categories;
            return Padding(
              padding: const EdgeInsets.fromLTRB(0, 0, 0, 10),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Padding(
                    padding: const EdgeInsets.fromLTRB(18, 0, 18, 6),
                    child: Text(
                      paths.length == 1
                          ? '把《${baseNameOfPath(paths.single)}》加入分类'
                          : '将 ${paths.length} 个视频加入分类',
                      style: TextStyle(
                        fontSize: 15,
                        fontWeight: FontWeight.w600,
                        color: p.text,
                      ),
                    ),
                  ),
                  if (cats.isEmpty)
                    Padding(
                      padding: const EdgeInsets.fromLTRB(18, 10, 18, 10),
                      child: Text(
                        '还没有分类，先新建一个分类再勾选',
                        style: TextStyle(fontSize: 12.5, color: p.textFaint),
                      ),
                    )
                  else
                    ConstrainedBox(
                      constraints: const BoxConstraints(maxHeight: 320),
                      child: ListView(
                        shrinkWrap: true,
                        children: <Widget>[
                          for (final c in cats)
                            Builder(builder: (ctx) {
                              final allIn = paths.every(c.paths.contains);
                              final someIn = paths.any(c.paths.contains);
                              return CheckboxListTile(
                                value: allIn ? true : (someIn ? null : false),
                                tristate: true,
                                onChanged: (_) =>
                                    _store.setMembers(c.id, paths, !allIn),
                                title: Text(c.name,
                                    style: const TextStyle(fontSize: 13.5)),
                                subtitle: Text('${c.paths.length} 个视频',
                                    style: const TextStyle(fontSize: 11)),
                                secondary: Icon(Icons.label_outline,
                                    size: 19, color: p.accent),
                                dense: true,
                              );
                            }),
                        ],
                      ),
                    ),
                  Divider(height: 1, color: p.border),
                  ListTile(
                    leading: Icon(Icons.add_circle_outline,
                        size: 20, color: p.accent),
                    title: const Text('新建分类', style: TextStyle(fontSize: 13.5)),
                    onTap: _createCategory,
                  ),
                ],
              ),
            );
          },
        ),
      ),
    );
  }

  Future<void> _createCategory() async {
    final name = await _askCategoryName(title: '新建视频分类');
    if (name == null) return;
    final err = await _store.createCategory(name);
    if (err != null && mounted) _toast(err);
  }

  Future<void> _renameCategory(VideoCategory c) async {
    final name = await _askCategoryName(title: '重命名分类', initial: c.name);
    if (name == null) return;
    final err = await _store.renameCategory(c.id, name);
    if (err != null && mounted) _toast(err);
  }

  Future<void> _deleteCategory(VideoCategory c) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('删除分类？', style: TextStyle(fontSize: 16)),
        content: Text(
          '“${c.name}”将被删除；里面的视频文件不会被删除。',
          style: const TextStyle(fontSize: 13),
        ),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(true),
            style: FilledButton.styleFrom(backgroundColor: kDanger),
            child: const Text('删除分类'),
          ),
        ],
      ),
    );
    if (ok == true) await _store.deleteCategory(c.id);
  }

  Future<String?> _askCategoryName({
    required String title,
    String initial = '',
  }) async {
    final ctrl = TextEditingController(text: initial);
    final value = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(title, style: const TextStyle(fontSize: 16)),
        content: TextField(
          controller: ctrl,
          autofocus: true,
          maxLength: 24,
          decoration: const InputDecoration(hintText: '分类名称'),
          onSubmitted: (v) => Navigator.of(ctx).pop(v),
        ),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(ctrl.text),
            child: const Text('确定'),
          ),
        ],
      ),
    );
    ctrl.dispose();
    if (value == null || value.trim().isEmpty) return null;
    return value;
  }

  void _toast(String text) {
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(text)));
  }

  Future<void> _manageCategories() async {
    final p = widget.p;
    await showModalBottomSheet<void>(
      context: context,
      backgroundColor: p.surface,
      showDragHandle: true,
      isScrollControlled: true,
      builder: (ctx) => SafeArea(
        child: ListenableBuilder(
          listenable: _store,
          builder: (ctx, _) {
            final cats = _store.categories;
            return Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Padding(
                  padding: const EdgeInsets.fromLTRB(18, 0, 18, 6),
                  child: Text(
                    '管理视频分类',
                    style: TextStyle(
                      fontSize: 15.5,
                      fontWeight: FontWeight.w600,
                      color: p.text,
                    ),
                  ),
                ),
                if (cats.isEmpty)
                  Padding(
                    padding: const EdgeInsets.fromLTRB(18, 8, 18, 12),
                    child: Text(
                      '还没有分类。可以按“课程 / 稍后看 / 收藏”等自己的习惯分组。',
                      style: TextStyle(fontSize: 12.5, color: p.textFaint),
                    ),
                  )
                else
                  ConstrainedBox(
                    constraints: const BoxConstraints(maxHeight: 340),
                    child: ListView(
                      shrinkWrap: true,
                      children: <Widget>[
                        for (final c in cats)
                          ListTile(
                            dense: true,
                            leading: Icon(Icons.label_outline,
                                size: 19, color: p.accent),
                            title: Text(c.name,
                                style: const TextStyle(fontSize: 13.5)),
                            subtitle: Text('${c.paths.length} 个视频',
                                style: const TextStyle(fontSize: 11)),
                            trailing: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: <Widget>[
                                IconButton(
                                  tooltip: '重命名分类',
                                  icon: const Icon(Icons.edit_outlined, size: 18),
                                  onPressed: () => _renameCategory(c),
                                ),
                                IconButton(
                                  tooltip: '删除分类',
                                  icon: const Icon(Icons.delete_outline, size: 18),
                                  onPressed: () => _deleteCategory(c),
                                ),
                              ],
                            ),
                          ),
                      ],
                    ),
                  ),
                Divider(height: 1, color: p.border),
                ListTile(
                  leading: Icon(Icons.add_circle_outline,
                      size: 20, color: p.accent),
                  title: const Text('新建分类', style: TextStyle(fontSize: 13.5)),
                  onTap: _createCategory,
                ),
              ],
            );
          },
        ),
      ),
    );
  }

  Widget _categoryChip({
    required String label,
    required int count,
    required bool selected,
    required VoidCallback onTap,
    required AppPalette p,
  }) {
    return Padding(
      padding: const EdgeInsets.only(right: 8),
      child: Material(
        color: selected ? p.accent.withValues(alpha: 0.18) : p.surface,
        shape: StadiumBorder(
          side: BorderSide(color: selected ? p.accent : p.border),
        ),
        child: InkWell(
          customBorder: const StadiumBorder(),
          onTap: onTap,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                Text(
                  label,
                  style: TextStyle(
                    fontSize: 12.5,
                    color: selected ? p.accent : p.text,
                    fontWeight: selected ? FontWeight.w600 : FontWeight.w400,
                  ),
                ),
                const SizedBox(width: 5),
                Text(
                  '$count',
                  style: TextStyle(
                    fontSize: 10.5,
                    color: selected ? p.accent : p.textFaint,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final p = widget.p;
    final all = widget.files;
    final visible = _visible;
    final cats = _store.categories;
    final catNames = _categoriesForPaths();
    final selectedFiles =
        all.where((f) => _selected.contains(f.path)).toList(growable: false);

    return Scaffold(
      backgroundColor: p.bg,
      appBar: _categoryAppBar(
        context: context,
        p: p,
        kind: LocalFileKind.video,
        scopeLabel: widget.scopeLabel,
        count: visible.length,
        selecting: _selecting,
        selectedCount: selectedFiles.length,
        onCloseSelection: _closeSelection,
        onSelectAll: () => setState(() {
          _selected
            ..clear()
            ..addAll(visible.map((f) => f.path));
        }),
        extraActions: _selecting
            ? null
            : <Widget>[
                IconButton(
                  tooltip: '选择视频',
                  icon: const Icon(Icons.checklist, size: 21),
                  onPressed: () => setState(() => _selecting = true),
                ),
                IconButton(
                  tooltip: '管理视频分类',
                  icon: const Icon(Icons.category_outlined, size: 21),
                  onPressed: _manageCategories,
                ),
              ],
      ),
      body: Column(
        children: <Widget>[
          SizedBox(
            height: 44,
            child: ListView(
              scrollDirection: Axis.horizontal,
              padding: const EdgeInsets.fromLTRB(12, 5, 12, 4),
              children: <Widget>[
                _categoryChip(
                  label: '全部',
                  count: all.length,
                  selected: _categoryId == null,
                  onTap: () => setState(() => _categoryId = null),
                  p: p,
                ),
                for (final c in cats)
                  _categoryChip(
                    label: c.name,
                    count: all.where((f) => c.paths.contains(f.path)).length,
                    selected: _categoryId == c.id,
                    onTap: () => setState(() => _categoryId = c.id),
                    p: p,
                  ),
              ],
            ),
          ),
          _CategoryHintBar(
            text: _store.loaded ? _kindHint(LocalFileKind.video) : '正在读取视频分类…',
            p: p,
          ),
          Expanded(
            child: all.isEmpty
                ? _CategoryEmpty(
                    kind: LocalFileKind.video,
                    title: _kindEmptyTitle(LocalFileKind.video),
                    hint: _kindHint(LocalFileKind.video),
                    p: p,
                  )
                : visible.isEmpty && _current != null
                    ? _CategoryEmpty(
                        kind: LocalFileKind.video,
                        title: '“${_current!.name}”里还没有当前范围的视频',
                        hint: '切回“全部”，点视频右侧菜单或长按多选后加入分类',
                        p: p,
                      )
                    : ListView.builder(
                        padding: const EdgeInsets.fromLTRB(8, 0, 8, 20),
                        itemCount: visible.length,
                        itemBuilder: (_, i) {
                          final f = visible[i];
                          final selected = _selected.contains(f.path);
                          final folder = widget.folderLabel(f);
                          final labels = catNames[f.path] ?? const <String>[];
                          return Padding(
                            padding: const EdgeInsets.only(bottom: 8),
                            child: Material(
                              color: selected
                                  ? p.accent.withValues(alpha: 0.12)
                                  : p.surface,
                              borderRadius: BorderRadius.circular(13),
                              child: InkWell(
                                borderRadius: BorderRadius.circular(13),
                                onTap: () => _selecting
                                    ? _toggleSelected(f.path)
                                    : widget.actions.openVideo(f),
                                onLongPress: () => _toggleSelected(f.path),
                                child: Container(
                                  decoration: BoxDecoration(
                                    borderRadius: BorderRadius.circular(13),
                                    border: Border.all(
                                      color: selected ? p.accent : p.border,
                                    ),
                                  ),
                                  padding: const EdgeInsets.all(9),
                                  child: Row(
                                    children: <Widget>[
                                      if (_selecting)
                                        Padding(
                                          padding: const EdgeInsets.only(
                                              right: 7, left: 1),
                                          child: Icon(
                                            selected
                                                ? Icons.check_circle
                                                : Icons.radio_button_unchecked,
                                            size: 21,
                                            color: selected
                                                ? p.accent
                                                : p.textDisabled,
                                          ),
                                        ),
                                      _VideoThumbnail(file: f, p: p),
                                      const SizedBox(width: 10),
                                      Expanded(
                                        child: Column(
                                          crossAxisAlignment:
                                              CrossAxisAlignment.start,
                                          children: <Widget>[
                                            Text(
                                              f.title,
                                              maxLines: 1,
                                              overflow: TextOverflow.ellipsis,
                                              style: TextStyle(
                                                fontSize: 13.5,
                                                fontWeight: FontWeight.w600,
                                                color: p.text,
                                              ),
                                            ),
                                            const SizedBox(height: 3),
                                            Text(
                                              '${f.typeLabel} · ${f.sizeText} · ${_shortDate(f.modifiedAt)}',
                                              maxLines: 1,
                                              overflow: TextOverflow.ellipsis,
                                              style: TextStyle(
                                                  fontSize: 10.5,
                                                  color: p.textFaint),
                                            ),
                                            if (folder.isNotEmpty) ...<Widget>[
                                              const SizedBox(height: 2),
                                              Row(
                                                children: <Widget>[
                                                  Icon(Icons.folder_outlined,
                                                      size: 11,
                                                      color: p.textSub),
                                                  const SizedBox(width: 3),
                                                  Expanded(
                                                    child: Text(
                                                      folder,
                                                      maxLines: 1,
                                                      overflow:
                                                          TextOverflow.ellipsis,
                                                      style: TextStyle(
                                                          fontSize: 10.5,
                                                          color: p.textSub),
                                                    ),
                                                  ),
                                                ],
                                              ),
                                            ],
                                            if (labels.isNotEmpty) ...<Widget>[
                                              const SizedBox(height: 4),
                                              Wrap(
                                                spacing: 5,
                                                runSpacing: 3,
                                                children: <Widget>[
                                                  for (final name in labels)
                                                    Container(
                                                      padding:
                                                          const EdgeInsets.symmetric(
                                                              horizontal: 6,
                                                              vertical: 2),
                                                      decoration: BoxDecoration(
                                                        color: p.accent
                                                            .withValues(
                                                                alpha: 0.12),
                                                        borderRadius:
                                                            BorderRadius.circular(5),
                                                      ),
                                                      child: Text(
                                                        name,
                                                        style: TextStyle(
                                                          fontSize: 9.5,
                                                          color: p.accent,
                                                        ),
                                                      ),
                                                    ),
                                                ],
                                              ),
                                            ],
                                          ],
                                        ),
                                      ),
                                      if (!_selecting)
                                        IconButton(
                                          tooltip: '视频操作',
                                          icon: Icon(Icons.more_vert,
                                              size: 18, color: p.textSub),
                                          onPressed: () => _showVideoMenu(f),
                                        ),
                                    ],
                                  ),
                                ),
                              ),
                            ),
                          );
                        },
                      ),
          ),
        ],
      ),
      bottomNavigationBar: _selecting
          ? _SelectionActionBar(
              p: p,
              count: selectedFiles.length,
              extraLabel: '加入分类',
              extraIcon: Icons.label_outline,
              onExtra: selectedFiles.isEmpty
                  ? null
                  : () async {
                      await _showAssignSheet(
                          selectedFiles.map((e) => e.path).toList());
                      if (mounted) _closeSelection();
                    },
              onShare: selectedFiles.length == 1
                  ? () => _shareOne(selectedFiles.single)
                  : null,
              onDelete: selectedFiles.isEmpty
                  ? () {}
                  : () => _deleteSelected(selectedFiles),
              onCancel: _closeSelection,
            )
          : null,
    );
  }
}

// ---------------------------------------------------------------------------
// 视频封面：原生抽帧缓存 + 加载占位 / 失败回退
// ---------------------------------------------------------------------------

class _VideoThumbnail extends StatefulWidget {
  const _VideoThumbnail({required this.file, required this.p});

  final LocalFile file;
  final AppPalette p;

  @override
  State<_VideoThumbnail> createState() => _VideoThumbnailState();
}

class _VideoThumbnailState extends State<_VideoThumbnail> {
  String? _path;

  String get _identity =>
      '${widget.file.path}|${widget.file.size}|'
      '${widget.file.modifiedAt.millisecondsSinceEpoch}';

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void didUpdateWidget(covariant _VideoThumbnail oldWidget) {
    super.didUpdateWidget(oldWidget);
    final oldId = '${oldWidget.file.path}|${oldWidget.file.size}|'
        '${oldWidget.file.modifiedAt.millisecondsSinceEpoch}';
    if (oldId != _identity) {
      _path = null;
      _load();
    }
  }

  Future<void> _load() async {
    final id = _identity;
    final path = await VideoThumbnailService.instance.thumbnail(widget.file);
    if (!mounted || id != _identity) return;
    if (path != null && File(path).existsSync()) {
      setState(() => _path = path);
    }
  }

  Widget _placeholder() {
    final tint = _kindTint(LocalFileKind.video);
    return Container(
      color: tint.withValues(alpha: 0.16),
      alignment: Alignment.center,
      child: Icon(Icons.play_circle_fill_rounded, color: tint, size: 30),
    );
  }

  @override
  Widget build(BuildContext context) {
    final path = _path;
    return Container(
      width: 104,
      height: 68,
      clipBehavior: Clip.antiAlias,
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: widget.p.border),
      ),
      child: Stack(
        fit: StackFit.expand,
        children: <Widget>[
          if (path != null)
            Image.file(
              File(path),
              fit: BoxFit.cover,
              cacheWidth: 320,
              filterQuality: FilterQuality.low,
              errorBuilder: (_, __, ___) => _placeholder(),
            )
          else
            _placeholder(),
          if (path != null)
            Center(
              child: Container(
                width: 28,
                height: 28,
                decoration: BoxDecoration(
                  color: Colors.black.withValues(alpha: 0.46),
                  shape: BoxShape.circle,
                ),
                child: const Icon(
                  Icons.play_arrow_rounded,
                  color: Colors.white,
                  size: 19,
                ),
              ),
            ),
        ],
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// 图片：相册网格 + 快速预览 / 多选
// ---------------------------------------------------------------------------

class _ImageGalleryView extends StatefulWidget {
  const _ImageGalleryView({
    required this.files,
    required this.root,
    required this.initialDir,
    required this.scopeLabel,
    required this.actions,
    required this.folderLabel,
    required this.p,
  });

  final List<LocalFile> files;
  final String root;
  final String initialDir;
  final String scopeLabel;
  final FileCategoryActions actions;
  final String Function(LocalFile) folderLabel;
  final AppPalette p;

  @override
  State<_ImageGalleryView> createState() => _ImageGalleryViewState();
}

enum _AlbumFilter { all, favorites, hidden }

class _PhotoGroup {
  _PhotoGroup(this.key, this.title);
  final String key;
  final String title;
  final List<LocalFile> files = <LocalFile>[];
}

String _albumWeekday(int weekday) =>
    const <String>['一', '二', '三', '四', '五', '六', '日'][weekday - 1];

String _albumDayTitle(DateTime d, DateTime now) {
  final today = DateTime(now.year, now.month, now.day);
  final day = DateTime(d.year, d.month, d.day);
  final diff = today.difference(day).inDays;
  if (diff == 0) return '今天 · ${d.month}月${d.day}日';
  if (diff == 1) return '昨天 · ${d.month}月${d.day}日';
  if (d.year == now.year) {
    return '${d.month}月${d.day}日 周${_albumWeekday(day.weekday)}';
  }
  return '${d.year}年${d.month}月${d.day}日 周${_albumWeekday(day.weekday)}';
}

class _ImageGalleryViewState extends State<_ImageGalleryView> {
  final AlbumStore _album = AlbumStore.instance;
  _AlbumFilter _filter = _AlbumFilter.all;
  bool _selecting = false;
  final Set<String> _selected = <String>{};

  @override
  void initState() {
    super.initState();
    _album.addListener(_onAlbum);
    unawaited(_album.ensureLoaded());
  }

  @override
  void dispose() {
    _album.removeListener(_onAlbum);
    super.dispose();
  }

  @override
  void didUpdateWidget(covariant _ImageGalleryView oldWidget) {
    super.didUpdateWidget(oldWidget);
    _pruneSelection();
  }

  void _onAlbum() {
    if (!mounted) return;
    setState(_pruneSelection);
  }

  void _pruneSelection() {
    // 当前相册视图不再包含的照片（取消收藏 / 取消隐藏）也要退出选择
    final paths = _visible.map((e) => e.path).toSet();
    _selected.removeWhere((p) => !paths.contains(p));
    if (_selected.isEmpty) _selecting = false;
  }

  List<LocalFile> get _visible {
    final hidden = _album.hidden;
    final favorites = _album.favorites;
    switch (_filter) {
      case _AlbumFilter.all:
        return widget.files.where((f) => !hidden.contains(f.path)).toList();
      case _AlbumFilter.favorites:
        return widget.files
            .where((f) => favorites.contains(f.path) && !hidden.contains(f.path))
            .toList();
      case _AlbumFilter.hidden:
        return widget.files.where((f) => hidden.contains(f.path)).toList();
    }
  }

  List<_PhotoGroup> _groups(List<LocalFile> visible, String mode) {
    final now = DateTime.now();
    final map = <String, _PhotoGroup>{};
    for (final f in visible) {
      final d = f.modifiedAt.toLocal();
      final String key;
      final String title;
      if (mode == 'month') {
        key = '${d.year}-${d.month}';
        title = '${d.year}年${d.month}月';
      } else {
        key = '${d.year}-${d.month}-${d.day}';
        title = _albumDayTitle(d, now);
      }
      final group = map[key] ??= _PhotoGroup(key, title);
      group.files.add(f);
    }
    return map.values.toList(growable: false);
  }

  void _toast(String text) {
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(text)));
  }

  void _open(List<LocalFile> visible, int index) {
    Navigator.of(context).push(
      motionPageRoute<void>(
        context,
        (_) => ImageViewerPage(
          files: visible,
          initialIndex: index,
        ),
      ),
    );
  }

  void _toggle(String path) {
    setState(() {
      _selecting = true;
      if (!_selected.add(path)) _selected.remove(path);
      if (_selected.isEmpty) _selecting = false;
    });
  }

  void _close() {
    setState(() {
      _selecting = false;
      _selected.clear();
    });
  }

  void _setFilter(_AlbumFilter filter) {
    if (_filter == filter) return;
    setState(() {
      _filter = filter;
      _selecting = false;
      _selected.clear();
    });
  }

  Future<void> _shareSelected(List<LocalFile> selected) async {
    if (selected.length != 1) return;
    await widget.actions.shareFile(selected.single);
  }

  Future<void> _deleteSelected(List<LocalFile> selected) async {
    if (selected.isEmpty) return;
    final ok = await widget.actions.deleteFiles(selected);
    if (!mounted || !ok) return;
    _close();
  }

  Future<void> _toggleFavoriteSelected(List<LocalFile> selected) async {
    if (selected.isEmpty) return;
    await _album.toggleFavorites(selected.map((e) => e.path));
  }

  Future<void> _toggleHiddenSelected(List<LocalFile> selected) async {
    if (selected.isEmpty) return;
    await _album.toggleHidden(selected.map((e) => e.path));
    if (mounted) _close();
  }

  Future<void> _moveSelected(List<LocalFile> selected) async {
    if (selected.isEmpty) return;
    if (widget.root.isEmpty) {
      _toast('未授权内部存储，无法移动照片');
      return;
    }
    final target = await showPhotoMoveSheet(
      context,
      snapshot: FileIndex.instance.snapshot,
      root: widget.root,
      initialDir: widget.initialDir,
      movingCount: selected.length,
    );
    if (target == null || !mounted) return;
    final index = FileIndex.instance;
    try {
      final result = await PhotoMoveManager().moveFiles(
        sources: selected.map((e) => e.path),
        targetParent: target,
        root: widget.root,
      );
      for (final pair in result.moved) {
        index.applyMove(pair.from, pair.to);
      }
      if (result.moved.isNotEmpty) {
        if (!mounted) return;
        await context.read<AppState>().noteFilesMoved(result.moved);
        index.markDirty();
      }
      if (!mounted) return;
      if (result.moved.isNotEmpty) _close();
      final where =
          sameDirPath(target, widget.root) ? kStorageRootLabel : baseNameOfPath(target);
      if (result.failures.isEmpty) {
        _toast(result.moved.isEmpty
            ? '所选照片已经在目标文件夹'
            : '已移动 ${result.moved.length} 张照片到 $where');
      } else {
        _toast(
          '已移动 ${result.moved.length} 张，${result.failures.length} 张失败：'
          '${result.failures.first.error}',
        );
      }
    } catch (e) {
      if (mounted) _toast(e.toString());
    }
  }

  Widget _albumChip({
    required String label,
    required int count,
    required bool selected,
    required VoidCallback onTap,
    IconData? icon,
  }) {
    final p = widget.p;
    return Padding(
      padding: const EdgeInsets.only(right: 8),
      child: Material(
        color: selected ? p.accent.withValues(alpha: 0.18) : p.surface,
        shape: StadiumBorder(
          side: BorderSide(color: selected ? p.accent : p.border),
        ),
        child: InkWell(
          customBorder: const StadiumBorder(),
          onTap: onTap,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                if (icon != null) ...<Widget>[
                  Icon(icon,
                      size: 14, color: selected ? p.accent : p.textSub),
                  const SizedBox(width: 4),
                ],
                Text(
                  label,
                  style: TextStyle(
                    fontSize: 12.5,
                    color: selected ? p.accent : p.text,
                    fontWeight: selected ? FontWeight.w600 : FontWeight.w400,
                  ),
                ),
                const SizedBox(width: 5),
                Text(
                  '$count',
                  style: TextStyle(
                    fontSize: 10.5,
                    color: selected ? p.accent : p.textFaint,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final p = widget.p;
    final files = widget.files;
    final visible = _visible;
    final selected =
        files.where((f) => _selected.contains(f.path)).toList(growable: false);
    final allFav = selected.isNotEmpty &&
        selected.every((f) => _album.favorites.contains(f.path));
    final allHidden =
        selected.isNotEmpty && selected.every((f) => _album.hidden.contains(f.path));
    final hiddenCount = files.where((f) => _album.hidden.contains(f.path)).length;
    final favoriteCount = files
        .where((f) =>
            _album.favorites.contains(f.path) && !_album.hidden.contains(f.path))
        .length;
    final allCount = files.length - hiddenCount;
    final groupBy = _album.groupBy;
    final groups = _groups(visible, groupBy);
    final indexOf = <String, int>{
      for (var i = 0; i < visible.length; i++) visible[i].path: i,
    };

    final String emptyTitle;
    final String emptyHint;
    if (_filter == _AlbumFilter.favorites) {
      emptyTitle = '还没有收藏的照片';
      emptyHint = '在全部照片里长按或进入多选，点“收藏”就会出现在这里';
    } else if (_filter == _AlbumFilter.hidden) {
      emptyTitle = '隐藏相册是空的';
      emptyHint = '多选照片后点“隐藏”会移到这里；隐藏只作用于相册，文件页仍可见';
    } else {
      emptyTitle = _kindEmptyTitle(LocalFileKind.image);
      emptyHint = _kindHint(LocalFileKind.image);
    }

    return Scaffold(
      backgroundColor: p.bg,
      appBar: _categoryAppBar(
        context: context,
        p: p,
        kind: LocalFileKind.image,
        scopeLabel: widget.scopeLabel,
        count: visible.length,
        selecting: _selecting,
        selectedCount: selected.length,
        onCloseSelection: _close,
        onSelectAll: visible.isEmpty
            ? null
            : () => setState(() {
                  _selecting = true;
                  _selected
                    ..clear()
                    ..addAll(visible.map((f) => f.path));
                }),
        selectionActions: _selecting && selected.length == 1
            ? <Widget>[
                IconButton(
                  tooltip: '分享所选',
                  icon: const Icon(Icons.share_outlined, size: 20),
                  onPressed: () => _shareSelected(selected),
                ),
              ]
            : null,
        extraActions: _selecting
            ? null
            : <Widget>[
                IconButton(
                  tooltip: '选择图片',
                  icon: const Icon(Icons.checklist, size: 21),
                  onPressed: () => setState(() => _selecting = true),
                ),
                PopupMenuButton<String>(
                  tooltip: '相册分组',
                  icon: const Icon(Icons.tune, size: 21),
                  onSelected: (v) => _album.setGroupBy(v),
                  itemBuilder: (_) => <PopupMenuEntry<String>>[
                    PopupMenuItem<String>(
                      value: 'day',
                      child: Row(
                        children: <Widget>[
                          Icon(Icons.check,
                              size: 16,
                              color: groupBy == 'day'
                                  ? p.accent
                                  : Colors.transparent),
                          const SizedBox(width: 7),
                          const Text('按天分组', style: TextStyle(fontSize: 13)),
                        ],
                      ),
                    ),
                    PopupMenuItem<String>(
                      value: 'month',
                      child: Row(
                        children: <Widget>[
                          Icon(Icons.check,
                              size: 16,
                              color: groupBy == 'month'
                                  ? p.accent
                                  : Colors.transparent),
                          const SizedBox(width: 7),
                          const Text('按月分组', style: TextStyle(fontSize: 13)),
                        ],
                      ),
                    ),
                  ],
                ),
              ],
      ),
      body: Column(
        children: <Widget>[
          SizedBox(
            height: 44,
            child: ListView(
              scrollDirection: Axis.horizontal,
              padding: const EdgeInsets.fromLTRB(12, 5, 12, 4),
              children: <Widget>[
                _albumChip(
                  label: '全部',
                  count: allCount,
                  selected: _filter == _AlbumFilter.all,
                  onTap: () => _setFilter(_AlbumFilter.all),
                ),
                _albumChip(
                  label: '收藏',
                  icon: Icons.favorite_outline,
                  count: favoriteCount,
                  selected: _filter == _AlbumFilter.favorites,
                  onTap: () => _setFilter(_AlbumFilter.favorites),
                ),
                _albumChip(
                  label: '已隐藏',
                  icon: Icons.visibility_off_outlined,
                  count: hiddenCount,
                  selected: _filter == _AlbumFilter.hidden,
                  onTap: () => _setFilter(_AlbumFilter.hidden),
                ),
              ],
            ),
          ),
          _CategoryHintBar(
            text: _album.loaded
                ? '${groupBy == 'month' ? '按月' : '按天'}分组 · '
                    '点开预览，长按多选可收藏 / 移动 / 隐藏'
                : '正在读取相册…',
            p: p,
          ),
          Expanded(
            child: visible.isEmpty
                ? _CategoryEmpty(
                    kind: LocalFileKind.image,
                    title: emptyTitle,
                    hint: emptyHint,
                    p: p,
                  )
                : LayoutBuilder(
                    builder: (_, constraints) {
                      final w = constraints.maxWidth;
                      final cols = w >= 900
                          ? 7
                          : w >= 720
                              ? 6
                              : w >= 560
                                  ? 5
                                  : w >= 430
                                      ? 4
                                      : 3;
                      return CustomScrollView(
                        slivers: <Widget>[
                          for (var gi = 0; gi < groups.length; gi++) ...<Widget>[
                            SliverPadding(
                              padding: EdgeInsets.fromLTRB(
                                  14, gi == 0 ? 2 : 12, 14, 6),
                              sliver: SliverToBoxAdapter(
                                child: Row(
                                  crossAxisAlignment: CrossAxisAlignment.baseline,
                                  textBaseline: TextBaseline.alphabetic,
                                  children: <Widget>[
                                    Text(
                                      groups[gi].title,
                                      style: TextStyle(
                                        fontSize: 13.5,
                                        fontWeight: FontWeight.w600,
                                        color: p.text,
                                      ),
                                    ),
                                    const SizedBox(width: 7),
                                    Text(
                                      '${groups[gi].files.length} 张',
                                      style: TextStyle(
                                        fontSize: 10.5,
                                        color: p.textFaint,
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            ),
                            SliverPadding(
                              padding: const EdgeInsets.symmetric(horizontal: 4),
                              sliver: SliverGrid(
                                delegate: SliverChildBuilderDelegate(
                                  (context, i) {
                                    final f = groups[gi].files[i];
                                    final isSelected = _selected.contains(f.path);
                                    final isHidden =
                                        _album.hidden.contains(f.path);
                                    final isFavorite =
                                        _album.favorites.contains(f.path);
                                    return _AlbumPhotoTile(
                                      file: f,
                                      p: p,
                                      selecting: _selecting,
                                      selected: isSelected,
                                      favorite: isFavorite,
                                      hidden: isHidden,
                                      onTap: () => _selecting
                                          ? _toggle(f.path)
                                          : _open(visible, indexOf[f.path] ?? 0),
                                      onLongPress: () => _toggle(f.path),
                                    );
                                  },
                                  childCount: groups[gi].files.length,
                                ),
                                gridDelegate:
                                    SliverGridDelegateWithFixedCrossAxisCount(
                                  crossAxisCount: cols,
                                  crossAxisSpacing: 3,
                                  mainAxisSpacing: 3,
                                ),
                              ),
                            ),
                          ],
                          const SliverToBoxAdapter(child: SizedBox(height: 20)),
                        ],
                      );
                    },
                  ),
          ),
        ],
      ),
      bottomNavigationBar: _selecting
          ? _ImageSelectionBar(
              p: p,
              favorite: allFav,
              hidden: allHidden,
              onFavorite: selected.isEmpty
                  ? null
                  : () => _toggleFavoriteSelected(selected),
              onMove: selected.isEmpty ? null : () => _moveSelected(selected),
              onHidden: selected.isEmpty
                  ? null
                  : () => _toggleHiddenSelected(selected),
              onDelete: selected.isEmpty
                  ? null
                  : () => _deleteSelected(selected),
            )
          : null,
    );
  }
}

class _AlbumPhotoTile extends StatelessWidget {
  const _AlbumPhotoTile({
    required this.file,
    required this.p,
    required this.selecting,
    required this.selected,
    required this.favorite,
    required this.hidden,
    required this.onTap,
    required this.onLongPress,
  });

  final LocalFile file;
  final AppPalette p;
  final bool selecting;
  final bool selected;
  final bool favorite;
  final bool hidden;
  final VoidCallback onTap;
  final VoidCallback onLongPress;

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: onTap,
      onLongPress: onLongPress,
      child: ClipRRect(
        borderRadius: BorderRadius.circular(7),
        child: Stack(
          fit: StackFit.expand,
          children: <Widget>[
            _PhotoThumbnail(file: file, p: p),
            IgnorePointer(
              child: DecoratedBox(
                decoration: BoxDecoration(
                  gradient: LinearGradient(
                    begin: Alignment.topCenter,
                    end: Alignment.bottomCenter,
                    colors: <Color>[
                      Colors.transparent,
                      Colors.transparent,
                      Colors.black.withValues(alpha: 0.45),
                    ],
                    stops: const <double>[0, 0.72, 1],
                  ),
                ),
              ),
            ),
            if (!selecting)
              Positioned(
                left: 5,
                bottom: 4,
                child: Text(
                  _shortDate(file.modifiedAt),
                  maxLines: 1,
                  style: const TextStyle(fontSize: 8.5, color: Colors.white70),
                ),
              ),
            if (!selecting && favorite)
              Positioned(
                left: 4,
                top: 4,
                child: Container(
                  width: 20,
                  height: 20,
                  decoration: BoxDecoration(
                    color: Colors.black.withValues(alpha: 0.42),
                    shape: BoxShape.circle,
                  ),
                  child: const Icon(Icons.favorite,
                      size: 12, color: Color(0xFFFF6B81)),
                ),
              ),
            if (!selecting && hidden)
              Positioned(
                left: 4,
                top: 4,
                child: Container(
                  width: 20,
                  height: 20,
                  decoration: BoxDecoration(
                    color: Colors.black.withValues(alpha: 0.42),
                    shape: BoxShape.circle,
                  ),
                  child: const Icon(Icons.visibility_off_outlined,
                      size: 12, color: Colors.white70),
                ),
              ),
            if (selected)
              DecoratedBox(
                decoration: BoxDecoration(
                  color: p.accent.withValues(alpha: 0.24),
                  border: Border.all(color: p.accent, width: 2),
                  borderRadius: BorderRadius.circular(7),
                ),
              ),
            if (selecting)
              Positioned(
                top: 5,
                right: 5,
                child: Icon(
                  selected ? Icons.check_circle : Icons.radio_button_unchecked,
                  size: 20,
                  color: selected ? p.accent : Colors.white70,
                ),
              ),
          ],
        ),
      ),
    );
  }
}

class _PhotoThumbnail extends StatefulWidget {
  const _PhotoThumbnail({required this.file, required this.p});

  final LocalFile file;
  final AppPalette p;

  @override
  State<_PhotoThumbnail> createState() => _PhotoThumbnailState();
}

class _PhotoThumbnailState extends State<_PhotoThumbnail> {
  String? _thumbPath;
  bool _nativeFailed = false;

  String get _identity =>
      '${widget.file.path}|${widget.file.size}|'
      '${widget.file.modifiedAt.millisecondsSinceEpoch}';

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void didUpdateWidget(covariant _PhotoThumbnail oldWidget) {
    super.didUpdateWidget(oldWidget);
    final oldId = '${oldWidget.file.path}|${oldWidget.file.size}|'
        '${oldWidget.file.modifiedAt.millisecondsSinceEpoch}';
    if (oldId != _identity) {
      _thumbPath = null;
      _nativeFailed = false;
      _load();
    }
  }

  Future<void> _load() async {
    final id = _identity;
    final path = await ImageThumbnailService.instance.thumbnail(widget.file);
    if (!mounted || id != _identity) return;
    if (path != null && File(path).existsSync()) {
      setState(() {
        _thumbPath = path;
        _nativeFailed = false;
      });
    } else {
      setState(() => _nativeFailed = true);
    }
  }

  Widget _placeholder() {
    final tint = _kindTint(LocalFileKind.image);
    return Container(
      color: tint.withValues(alpha: 0.16),
      alignment: Alignment.center,
      child: Icon(Icons.image_outlined, color: tint, size: 28),
    );
  }

  @override
  Widget build(BuildContext context) {
    final path = _thumbPath;
    if (path != null) {
      return Image.file(
        File(path),
        fit: BoxFit.cover,
        cacheWidth: 360,
        filterQuality: FilterQuality.low,
        errorBuilder: (_, __, ___) => _fallbackOriginal(),
      );
    }
    if (_nativeFailed) return _fallbackOriginal();
    return _placeholder();
  }

  Widget _fallbackOriginal() {
    return Image.file(
      File(widget.file.path),
      fit: BoxFit.cover,
      cacheWidth: 360,
      filterQuality: FilterQuality.low,
      errorBuilder: (_, __, ___) => _placeholder(),
    );
  }
}

class _ImageSelectionBar extends StatelessWidget {
  const _ImageSelectionBar({
    required this.p,
    required this.favorite,
    required this.hidden,
    required this.onFavorite,
    required this.onMove,
    required this.onHidden,
    required this.onDelete,
  });

  final AppPalette p;
  final bool favorite;
  final bool hidden;
  final VoidCallback? onFavorite;
  final VoidCallback? onMove;
  final VoidCallback? onHidden;
  final VoidCallback? onDelete;

  Widget _action({
    required IconData icon,
    required String label,
    required VoidCallback? onTap,
    Color? color,
  }) {
    final c = onTap == null ? p.textDisabled : (color ?? p.text);
    return Expanded(
      child: InkWell(
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 8),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              Icon(icon, size: 20, color: c),
              const SizedBox(height: 2),
              Text(label, style: TextStyle(fontSize: 10.5, color: c)),
            ],
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return SafeArea(
      top: false,
      child: Container(
        padding: const EdgeInsets.fromLTRB(6, 3, 6, 4),
        decoration: BoxDecoration(
          color: p.surface,
          border: Border(top: BorderSide(color: p.border)),
        ),
        child: Row(
          children: <Widget>[
            _action(
              icon: favorite ? Icons.favorite : Icons.favorite_border,
              label: favorite ? '取消收藏' : '收藏',
              color: favorite ? const Color(0xFFFF6B81) : p.text,
              onTap: onFavorite,
            ),
            _action(
              icon: Icons.drive_file_move_outline,
              label: '移动到…',
              onTap: onMove,
            ),
            _action(
              icon: hidden ? Icons.visibility : Icons.visibility_off_outlined,
              label: hidden ? '取消隐藏' : '隐藏',
              onTap: onHidden,
            ),
            _action(
              icon: Icons.delete_outline,
              label: '删除',
              color: kDanger,
              onTap: onDelete,
            ),
          ],
        ),
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// 音频 / 文档 / 电子书 / 压缩包 / 安装包 / 其他：各自的卡片语义
// ---------------------------------------------------------------------------

class _SimpleKindView extends StatelessWidget {
  const _SimpleKindView({
    required this.kind,
    required this.files,
    required this.scopeLabel,
    required this.actions,
    required this.folderLabel,
    required this.p,
  });

  final LocalFileKind kind;
  final List<LocalFile> files;
  final String scopeLabel;
  final FileCategoryActions actions;
  final String Function(LocalFile) folderLabel;
  final AppPalette p;

  @override
  Widget build(BuildContext context) {
    final tint = _kindTint(kind);
    return Scaffold(
      backgroundColor: p.bg,
      appBar: _categoryAppBar(
        context: context,
        p: p,
        kind: kind,
        scopeLabel: scopeLabel,
        count: files.length,
      ),
      body: files.isEmpty
          ? _CategoryEmpty(
              kind: kind,
              title: _kindEmptyTitle(kind),
              hint: _kindHint(kind),
              p: p,
            )
          : Column(
              children: <Widget>[
                _CategoryHintBar(text: _kindHint(kind), p: p),
                Expanded(
                  child: ListView.builder(
                    padding: const EdgeInsets.fromLTRB(10, 0, 10, 20),
                    itemCount: files.length,
                    itemBuilder: (_, i) {
                      final f = files[i];
                      final folder = folderLabel(f);
                      final isApk = kind == LocalFileKind.apk;
                      return Padding(
                        padding: const EdgeInsets.only(bottom: 8),
                        child: Material(
                          color: p.surface,
                          borderRadius: BorderRadius.circular(13),
                          child: InkWell(
                            borderRadius: BorderRadius.circular(13),
                            onTap: () {
                              if (isApk) {
                                actions.installApk(f);
                              } else {
                                actions.manageFiles(<String>[f.path]);
                              }
                            },
                            child: Container(
                              decoration: BoxDecoration(
                                borderRadius: BorderRadius.circular(13),
                                border: Border.all(color: p.border),
                              ),
                              padding: const EdgeInsets.all(10),
                              child: Row(
                                children: <Widget>[
                                  Container(
                                    width: 46,
                                    height: 46,
                                    decoration: BoxDecoration(
                                      color: tint.withValues(alpha: 0.15),
                                      borderRadius: BorderRadius.circular(11),
                                    ),
                                    child: Icon(_kindIcon(kind),
                                        color: tint, size: 24),
                                  ),
                                  const SizedBox(width: 10),
                                  Expanded(
                                    child: Column(
                                      crossAxisAlignment:
                                          CrossAxisAlignment.start,
                                      children: <Widget>[
                                        Text(
                                          f.title,
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: TextStyle(
                                            fontSize: 13.5,
                                            fontWeight: FontWeight.w600,
                                            color: p.text,
                                          ),
                                        ),
                                        const SizedBox(height: 3),
                                        Text(
                                          '${f.typeLabel} · ${f.sizeText}'
                                          '${isApk ? ' · 点击安装' : ''}',
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: TextStyle(
                                              fontSize: 10.5, color: p.textFaint),
                                        ),
                                        if (folder.isNotEmpty) ...<Widget>[
                                          const SizedBox(height: 2),
                                          Row(
                                            children: <Widget>[
                                              Icon(Icons.folder_outlined,
                                                  size: 11, color: p.textSub),
                                              const SizedBox(width: 3),
                                              Expanded(
                                                child: Text(
                                                  folder,
                                                  maxLines: 1,
                                                  overflow:
                                                      TextOverflow.ellipsis,
                                                  style: TextStyle(
                                                      fontSize: 10.5,
                                                      color: p.textSub),
                                                ),
                                              ),
                                            ],
                                          ),
                                        ],
                                      ],
                                    ),
                                  ),
                                  if (isApk)
                                    Padding(
                                      padding: const EdgeInsets.only(left: 6),
                                      child: FilledButton.tonalIcon(
                                        onPressed: () => actions.installApk(f),
                                        icon: const Icon(Icons.android, size: 16),
                                        label: const Text('安装',
                                            style: TextStyle(fontSize: 12)),
                                      ),
                                    )
                                  else
                                    IconButton(
                                      tooltip: '文件操作',
                                      icon: Icon(Icons.more_vert,
                                          size: 19, color: p.textSub),
                                      onPressed: () => _showCommonFileMenu(
                                        context,
                                        file: f,
                                        actions: actions,
                                        folderLabel: folder,
                                      ),
                                    ),
                                ],
                              ),
                            ),
                          ),
                        ),
                      );
                    },
                  ),
                ),
              ],
            ),
    );
  }
}
