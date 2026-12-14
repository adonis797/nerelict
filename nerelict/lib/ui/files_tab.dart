import 'dart:io';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../models/download_task.dart';
import '../services/apk_installer.dart';
import '../services/file_index.dart';
import '../services/file_share.dart';
import '../services/local_media_scanner.dart';
import '../services/media_meta.dart';
import '../services/media_probe.dart';
import '../services/playback_memory.dart';
import '../services/share_policy.dart' show shareSizeText;
import '../services/storage_access.dart';
import '../services/storage_scanner.dart';
import '../state/app_state.dart';
import 'app_theme.dart';
import 'download_tasks_page.dart';
import 'file_manager_sheet.dart';
import 'image_viewer_page.dart';
import 'mp4_convert_sheet.dart';
import 'storage_overview_page.dart';

/// 排序维度。`duration` 只对已探测过元数据的视频有意义，拿不到的排末尾。
enum _SortBy { modified, name, size, duration }

/// 「文件」标签页的当前视图。
enum _FilesView { storage, downloads }

/// 「文件」标签页：默认递归扫描整个内部存储，统一分类管理所有文件；
/// 下载目录的文件管理收进「更多」菜单里。
///
/// 结构对齐系统文件管理器：分类宫格 → 最近播放 → 全部文件。
/// 两条刻意的简化：
///
/// - **视频不做独立页面**：点行直接进 Nerelict 播放器，播放失败由播放器自己报；
/// - **列表行不放操作按钮**：所有管理动作收进行尾 `⋮`，避免一行四个图标。
///
/// 安全边界：只有「下载目录」视图允许重命名 / 删除（那是本应用自己的产物目录）；
/// 全盘视图只做浏览、播放与查看信息，不放写操作——在系统任意目录放开 delete/rename，
/// 一次误触就是别人的照片没了。
class FilesTab extends StatefulWidget {
  const FilesTab({super.key});

  @override
  State<FilesTab> createState() => _FilesTabState();
}

class _FilesTabState extends State<FilesTab> with WidgetsBindingObserver {
  late final AppState _app;
  PlaybackRecord? _resume;

  /// 当前视图：默认全盘扫描，下载目录是菜单里的一个入口
  _FilesView _view = _FilesView.storage;

  /// 当前分类筛选；null 表示「全部」
  LocalFileKind? _filter;

  final TextEditingController _searchCtrl = TextEditingController();
  final FocusNode _searchFocus = FocusNode();
  String _query = '';
  _SortBy _sortBy = _SortBy.modified;
  bool _sortDesc = true;

  /// 列表与分类计数的缓存键：输入没变就不重新过滤 / 排序整个目录。
  /// 文件页挂在 IndexedStack 上，下载进度会频繁触发 AppState 通知；
  /// 以前每次重建都全量 sort，滚动和边下边看时都会发涩。
  Object? _visibleKey;
  List<LocalFile> _visibleCache = <LocalFile>[];
  Object? _countsKey;
  Map<LocalFileKind, int> _countsCache = <LocalFileKind, int>{};

  bool _selecting = false;
  final Set<String> _selected = <String>{};

  // ---- 全盘扫描：结果存在 FileIndex 里，页面切换不重扫 ----
  final FileIndex _index = FileIndex.instance;

  /// 应用下载目录。它在 `Android/data/<包名>/files/` 下，全盘遍历会跳过，
  /// 必须作为额外根补扫——否则「全部文件」里永远看不到自己下载的东西。
  String _downloadDir = '';

  String? _externalRoot;
  bool _allFilesOk = false;

  @override
  void initState() {
    super.initState();
    _app = context.read<AppState>();
    _app.addListener(_onAppNotify);
    _index.addListener(_onIndexChanged);
    WidgetsBinding.instance.addObserver(this);
    _refreshAccess();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _loadResume();
    });
  }

  @override
  void dispose() {
    _app.removeListener(_onAppNotify);
    _index.removeListener(_onIndexChanged);
    WidgetsBinding.instance.removeObserver(this);
    _searchCtrl.dispose();
    _searchFocus.dispose();
    super.dispose();
  }

  void _onIndexChanged() {
    if (mounted) setState(() {});
  }

  /// AppState 的通知很密（下载进度 8Hz），这里只做一次廉价的判断：
  /// 文件页挂在路由上（0.7.0 起不再是底部导航的一个 tab），只在它可见时
  /// 才在索引过期后补一轮扫描。
  void _onAppNotify() {
    if (_view != _FilesView.storage) return;
    if (ModalRoute.of(context)?.isCurrent != true) return;
    if (_externalRoot == null) return;
    if (!_index.needsScan || _index.scanning) return;
    _ensureIndex();
  }

  /// 这一页是否「没有子状态可退」——只有全退完了，返回键才该离开页面。
  ///
  /// 0.8.2：文件页从 0.7.0 起是 push 出来的路由，而全仓只有根路由挂 `PopScope`。
  /// 系统返回只问**栈顶路由**（`Navigator.maybePop` 里的 `lastEntry`），
  /// 所以以前挂在 `AppState` 上的拦截器永远不会被调用——多选 / 搜索中按返回，
  /// 整页会直接关掉。现在由本页自己挂 `PopScope`，`canPop` 就是这个 getter。
  bool get _canLeaveFiles =>
      !_selecting &&
      _query.isEmpty &&
      _view != _FilesView.downloads &&
      _filter == null;

  /// 系统返回的优先级：退多选 → 退搜索 → 退「下载」视图 → 退筛选。
  ///
  /// 都退完了就不再拦：`canPop` 为 true，路由自己 pop 回浏览器。
  /// （以前末尾还有一段 `Navigator.pop`，现在由 `canPop` 表达，不必再手写。）
  void _unwindSubState() {
    if (_selecting) {
      _clearSelection();
      return;
    }
    if (_query.isNotEmpty) {
      _searchCtrl.clear();
      setState(() => _query = '');
      return;
    }
    if (_view == _FilesView.downloads) {
      _switchToStorage();
      return;
    }
    if (_filter != null) {
      setState(() => _filter = null);
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // 用户去系统设置开权限、或从别的应用回来：重新查一次，开好了立刻可用
    if (state == AppLifecycleState.resumed) _refreshAccess();
  }

  Future<void> _refreshAccess() async {
    final ok = await StorageAccess.hasAllFilesAccess();
    final root = ok ? await StorageAccess.externalRoot() : null;
    final downloadDir = (await appDownloadDir()).path;
    if (!mounted) return;
    final changed = ok != _allFilesOk || root != _externalRoot;
    if (changed || downloadDir != _downloadDir) {
      setState(() {
        _allFilesOk = ok;
        _externalRoot = root;
        _downloadDir = downloadDir;
      });
    }
    if (!ok) {
      // 权限被收回：旧结果不再可信，清掉等下次授权
      _index.reset();
      return;
    }
    // 首次进入 / 权限刚拿到 / 索引过期：交给 FileIndex 判断要不要真扫
    if (_view == _FilesView.storage) _ensureIndex();
  }

  Future<void> _requestAccess() async {
    final opened = await StorageAccess.openSettings();
    if (!mounted) return;
    if (!opened) {
      _app.showHint('请在系统设置里找到「所有文件访问权限」并允许');
      return;
    }
    // 设置页回来后由 didChangeAppLifecycleState 重新检查
  }

  /// 触发一次索引刷新。[force] 为 true 时忽略 TTL（菜单里的「重新扫描」）。
  ///
  /// 没权限时退回只扫下载目录：至少自己的产物能看到，不至于整页空白。
  Future<void> _ensureIndex({bool force = false}) async {
    final root = _externalRoot;
    if (root != null && root.isNotEmpty) {
      await _index.ensureFresh(
        root: root,
        extraRoots: _downloadDir.isEmpty ? const <String>[] : <String>[_downloadDir],
        force: force,
      );
      return;
    }
    if (_downloadDir.isNotEmpty) {
      await _index.ensureFresh(
        root: _downloadDir,
        extraRoots: const <String>[],
        force: force,
      );
    }
  }

  /// 切换到全盘视图。已有索引就直接显示，只有过期才在后台补一轮。
  void _switchToStorage() {
    setState(() {
      _view = _FilesView.storage;
      _filter = null;
      _clearSelection();
    });
    _ensureIndex();
  }

  /// 切换到下载目录视图（菜单入口）。
  void _switchToDownloads() {
    setState(() {
      _view = _FilesView.downloads;
      _filter = null;
      _clearSelection();
    });
    _app.refreshLocalFiles();
  }

  Future<void> _loadResume() async {
    final record = await PlaybackMemory().latestResumable();
    if (mounted) setState(() => _resume = record);
  }

  void _onFilesChanged() {
    if (!mounted) return;
    setState(() {});
    _loadResume();
  }

  /// 面板里改名 / 删除后，就地更新索引里的那一条。
  ///
  /// 不重扫整个存储：真机上一次全盘扫描要几秒，改个文件名不该等它；
  /// 更早的条目已经不可信时，菜单里的「重新扫描」随时可以拉一次准确的。
  void _applyMoved(String from, String? to) {
    if (_view != _FilesView.storage) return;
    _index.applyMove(from, to);
  }

  void _clearSelection() {
    setState(() {
      _selecting = false;
      _selected.clear();
    });
  }

  Future<void> _openDownloads() async {
    await Navigator.of(context).push(
      MaterialPageRoute<void>(builder: (_) => const DownloadTasksPage()),
    );
    if (!mounted) return;
    await _app.refreshLocalFiles();
    _loadResume();
  }

  void _openResume() {
    final record = _resume;
    if (record == null) return;
    _app.resumePlayback(
      url: record.url,
      title: record.title,
      referer: record.referer,
      local: record.local,
    );
  }

  /// 点行的默认动作：视频播放、图片看图、安装包装机，其余进文件管理面板。
  ///
  /// 全盘视图与下载目录共用同一套写操作：重命名与删除走 `AppState` 的统一方法，
  /// 删除先落回收站（并记下原目录），误删仍可撤销。
  void _openFile(LocalFile file) {
    if (_selecting) {
      _toggleSelect(file.path);
      return;
    }
    if (file.isPlayable) {
      _app.openPlayer(url: file.path, title: file.title, local: true);
      return;
    }
    switch (file.kind) {
      case LocalFileKind.image:
        _openImage(file);
        return;
      case LocalFileKind.apk:
        _installApk(file);
        return;
      default:
        _manageFiles(<String>[file.path]);
    }
  }

  /// 打开看图页：只把同一批图片传进去，左右滑动就有了上下文。
  void _openImage(LocalFile file) {
    final all = _view == _FilesView.storage ? _index.files : _app.localFiles;
    final images = _visibleFiles(all)
        .where((f) => f.kind == LocalFileKind.image && !f.isDir)
        .toList();
    if (images.isEmpty) {
      _manageFiles(<String>[file.path]);
      return;
    }
    final at = images.indexWhere((f) => f.path == file.path);
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => ImageViewerPage(
          files: images,
          initialIndex: at < 0 ? 0 : at,
        ),
      ),
    );
  }

  /// 点安装包：先确认再装。走原生 `ApkInstaller`——能静默就静默，
  /// 否则复制到 `cache/shared` 用 FileProvider 拉起系统安装器。
  Future<void> _installApk(LocalFile file) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('安装应用？', style: TextStyle(fontSize: 16)),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Text(file.name, style: const TextStyle(fontSize: 13)),
            const SizedBox(height: 6),
            Text(
              '${file.sizeText} · 安装前请确认来源可信',
              style: const TextStyle(fontSize: 12),
            ),
          ],
        ),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text('安装'),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    _app.showToast('正在准备安装包…');
    final result = await ApkInstaller.install(file.path);
    if (!mounted) return;
    if (result.ok) {
      _app.showHint(
        result.silent ? result.message : '已打开系统安装器，请点「安装」确认',
      );
      return;
    }
    await _showInstallFailure(result);
  }

  Future<void> _showInstallFailure(InstallResult result) async {
    final needsGrant = result.mode == 'system' &&
        result.message.contains('授权');
    await showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('安装没有开始', style: TextStyle(fontSize: 16)),
        content: Text(
          result.message.isEmpty ? '系统拒绝了这次安装' : result.message,
          style: const TextStyle(fontSize: 12.5),
        ),
        actions: <Widget>[
          if (needsGrant)
            TextButton(
              onPressed: () {
                Navigator.of(ctx).pop();
                ApkInstaller.openUnknownSourcesSettings();
              },
              child: const Text('去授权'),
            ),
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: const Text('知道了'),
          ),
        ],
      ),
    );
  }

  /// 打开文件管理面板，并把面板里的改名 / 删除回写到当前列表。
  void _manageFiles(List<String> paths) {
    showFileManagerSheet(
      context,
      paths: paths,
      onChanged: _onFilesChanged,
      onMoved: _applyMoved,
    );
  }

  /// 分享单个文件：声明目录内直传，目录外先复制到 `cache/shared` 再分享。
  ///
  /// 复制前按体积确认：一份 4K 长片整份拷一遍要几十秒、还临时占双份空间，
  /// 不提示就直接卡住，用户会以为点空了。
  Future<void> _shareFile(LocalFile file) async {
    final plan = await FileShare.plan(file.path, size: file.size);
    if (!mounted) return;
    if (plan == null) {
      _app.showHint('文件已不存在，无法分享');
      return;
    }
    if (plan.needsConfirm) {
      final ok = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('分享大文件？', style: TextStyle(fontSize: 16)),
          content: Text(
            '${file.name}\n${shareSizeText(plan.bytes)} 不在共享目录内，'
            '需要先复制一份临时副本才能分享，可能要多等一会儿。',
            style: const TextStyle(fontSize: 13),
          ),
          actions: <Widget>[
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(false),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () => Navigator.of(ctx).pop(true),
              child: const Text('继续分享'),
            ),
          ],
        ),
      );
      if (ok != true || !mounted) return;
    }
    final result = await FileShare.share(plan);
    if (!mounted) return;
    _app.showHint(result.message);
  }

  /// 存储概览：整页只读 `FileIndex` 的常驻结果，不再另起扫描。
  void _openOverview() {
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => StorageOverviewPage(
          onOpenFile: _openFile,
          onFilter: (kind) => setState(() {
            _view = _FilesView.storage;
            _filter = kind;
            _clearSelectionSilently();
          }),
        ),
      ),
    );
  }

  /// 概览页回来时可能还停在多选态：直接清掉，避免出现
  /// 「筛选了类型但底部还挂着批量条」的怪状态。
  void _clearSelectionSilently() {
    _selecting = false;
    _selected.clear();
  }

  void _toggleSelect(String path) {
    setState(() {
      _selecting = true;
      if (!_selected.add(path)) _selected.remove(path);
      if (_selected.isEmpty) _selecting = false;
    });
  }

  void _enterSelection(String path) {
    setState(() {
      _selecting = true;
      _selected
        ..clear()
        ..add(path);
    });
  }

  Future<void> _renameFile(LocalFile file) async {
    final controller = TextEditingController(text: file.title);
    final value = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('重命名', style: TextStyle(fontSize: 16)),
        content: TextField(
          controller: controller,
          autofocus: true,
          decoration: const InputDecoration(hintText: '新文件名（不含扩展名）'),
          onSubmitted: (v) => Navigator.of(ctx).pop(v),
        ),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(controller.text),
            child: const Text('确定'),
          ),
        ],
      ),
    );
    if (!mounted || value == null || value.trim().isEmpty) return;
    try {
      final next = await _app.renameDownloadedFile(file.path, value);
      _applyMoved(file.path, next);
      _onFilesChanged();
    } catch (e) {
      if (!mounted) return;
      _app.showHint(e.toString().replaceFirst('Exception: ', ''));
    }
  }

  Future<void> _deleteFiles(List<LocalFile> files) async {
    if (files.isEmpty) return;
    final total = files.fold<int>(0, (sum, f) => sum + f.size);
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(
          files.length == 1 ? '删除文件？' : '删除 ${files.length} 个文件？',
          style: const TextStyle(fontSize: 16),
        ),
        content: Text(
          '${_sizeText(total)} 将移入回收站，保留 7 天，期间可以撤销。',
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
            child: const Text('删除'),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    final trashed = await _app.deleteDownloadedFiles(files.map((f) => f.path));
    for (final f in files) {
      _applyMoved(f.path, null);
    }
    _clearSelection();
    _onFilesChanged();
    if (!mounted) return;
    // 删除先落回收站，给一次反悔的机会；误触的代价从「文件没了」降到「点一下撤销」
    if (trashed.isEmpty) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text('已删除 ${files.length} 项（在回收站保留 7 天）'),
        action: SnackBarAction(
          label: '撤销',
          onPressed: () async {
            final n = await _app.restoreFromTrash(trashed);
            _onFilesChanged();
            if (!mounted) return;
            _app.showHint(n > 0 ? '已恢复 $n 个文件' : '恢复失败，文件可能已被清理');
          },
        ),
      ),
    );
  }

  /// 行菜单首项的图标与文案随类型走：视频播、图片看、安装包装。
  IconData _primaryIcon(LocalFile file) => switch (file.kind) {
        LocalFileKind.video => Icons.play_circle_outline,
        LocalFileKind.image => Icons.image_outlined,
        LocalFileKind.apk => Icons.android,
        _ => Icons.info_outline,
      };

  String _primaryLabel(LocalFile file) => switch (file.kind) {
        LocalFileKind.video => file.isPlaylist ? '文件信息' : '用 Nerelict 播放',
        LocalFileKind.image => '查看图片',
        LocalFileKind.apk => '安装',
        _ => '文件信息',
      };

  /// 行尾 `⋮`：所有管理动作集中在这里，列表本身不摊按钮。
  Future<void> _showRowMenu(LocalFile file) async {
    final p = paletteOf(context);
    final canConvert = file.kind == LocalFileKind.video && !file.isMp4;
    await showModalBottomSheet<void>(
      context: context,
      backgroundColor: p.surface,
      showDragHandle: true,
      builder: (ctx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            ListTile(
              leading: Icon(_primaryIcon(file), size: 20),
              title: Text(
                _primaryLabel(file),
                style: const TextStyle(fontSize: 13.5),
              ),
              onTap: () {
                Navigator.of(ctx).pop();
                _openFile(file);
              },
            ),
            if (canConvert)
              ListTile(
                leading: const Icon(Icons.movie_creation_outlined, size: 20),
                title: const Text('转成 MP4', style: TextStyle(fontSize: 13.5)),
                onTap: () {
                  Navigator.of(ctx).pop();
                  showMp4ConvertSheet(context);
                },
              ),
            if (!file.isDir)
              ListTile(
                leading: const Icon(Icons.share_outlined, size: 20),
                title: const Text('分享', style: TextStyle(fontSize: 13.5)),
                onTap: () {
                  Navigator.of(ctx).pop();
                  _shareFile(file);
                },
              ),
            ListTile(
              leading: const Icon(Icons.drive_file_rename_outline, size: 20),
              title: const Text('重命名', style: TextStyle(fontSize: 13.5)),
              onTap: () {
                Navigator.of(ctx).pop();
                _renameFile(file);
              },
            ),
            ListTile(
              leading: const Icon(Icons.checklist, size: 20),
              title: const Text('选择', style: TextStyle(fontSize: 13.5)),
              onTap: () {
                Navigator.of(ctx).pop();
                _enterSelection(file.path);
              },
            ),
            ListTile(
              leading:
                  const Icon(Icons.delete_outline, size: 20, color: kDanger),
              title: const Text('删除',
                  style: TextStyle(fontSize: 13.5, color: kDanger)),
              onTap: () {
                Navigator.of(ctx).pop();
                _deleteFiles(<LocalFile>[file]);
              },
            ),
          ],
        ),
      ),
    );
  }

  /// 筛选 + 搜索 + 排序后的可见列表。
  List<LocalFile> _visibleFiles(List<LocalFile> all) {
    final q = _query.trim().toLowerCase();
    final list = all.where((f) {
      if (_filter != null && f.kind != _filter) return false;
      if (q.isEmpty) return true;
      // 除了文件名，也匹配类型词与扩展名：输「m3u8」「视频」都能命中
      return f.name.toLowerCase().contains(q) ||
          f.typeLabel.toLowerCase().contains(q) ||
          f.kind.label.contains(q) ||
          f.extension.contains(q);
    }).toList();

    int compare(LocalFile a, LocalFile b) {
      final r = switch (_sortBy) {
        _SortBy.modified => a.modifiedAt.compareTo(b.modifiedAt),
        _SortBy.name => a.name.toLowerCase().compareTo(b.name.toLowerCase()),
        _SortBy.size => a.size.compareTo(b.size),
        _SortBy.duration => _durationKey(a).compareTo(_durationKey(b)),
      };
      return _sortDesc ? -r : r;
    }

    list.sort(compare);
    return list;
  }

  /// 时长排序只读已缓存的元数据：不能为了排序把整个目录解码一遍。
  int _durationKey(LocalFile f) =>
      MediaProbe.instance.peek(f)?.duration?.inMilliseconds ?? -1;

  String get _sortLabel => switch (_sortBy) {
        _SortBy.modified => '最近更新',
        _SortBy.name => '名称',
        _SortBy.size => '大小',
        _SortBy.duration => '时长',
      };

  Future<void> _showSortSheet(AppPalette p) async {
    await showModalBottomSheet<void>(
      context: context,
      backgroundColor: p.surface,
      showDragHandle: true,
      builder: (ctx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            for (final entry in <(_SortBy, String)>[
              (_SortBy.modified, '最近更新'),
              (_SortBy.name, '名称'),
              (_SortBy.size, '大小'),
              (_SortBy.duration, '时长'),
            ])
              ListTile(
                title: Text(entry.$2, style: const TextStyle(fontSize: 13.5)),
                trailing: _sortBy == entry.$1
                    ? Icon(
                        _sortDesc ? Icons.arrow_downward : Icons.arrow_upward,
                        size: 18,
                      )
                    : null,
                onTap: () {
                  setState(() {
                    if (_sortBy == entry.$1) {
                      _sortDesc = !_sortDesc;
                    } else {
                      _sortBy = entry.$1;
                      _sortDesc = entry.$1 == _SortBy.modified;
                    }
                  });
                  Navigator.of(ctx).pop();
                },
              ),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    // 这里**不能**用 context.watch<AppState>()：本页挂在 IndexedStack 上，
    // 即使正停在其他标签页也照样参与重建，而下载进度每秒会通知很多次，
    // 一次重建就要重算几千个文件的分类计数并重排列表——正是「边下边播时
    // 滑动发涩」的来源之一。只订阅真正影响本页结构的几个值（元组按值比较，
    // 进度变化时这几个值不变就不会重建）：文件列表版本号、是否有未完成任务、
    // 上次扫描是否不完整、是否存在任何任务。
    final state = context.read<AppState>();
    final (filesRev, anyActive, lastScanIncomplete, hasTasks) = context
        .select<AppState, (int, bool, bool, bool)>((s) => (
              s.filesRevision,
              s.hasUnfinishedTasks,
              s.lastScanIncomplete,
              s.taskCount > 0,
            ));
    final p = paletteOf(context);
    final isStorage = _view == _FilesView.storage;
    final files = isStorage ? _index.files : state.localFiles;
    final scanning = isStorage && _index.scanning;

    // 只在输入变化时重算。列表对象用身份比较，filesRev 兜住原地更新的情形。
    final visibleKey =
        (files, filesRev, _filter, _query, _sortBy, _sortDesc);
    if (_visibleKey != visibleKey) {
      _visibleKey = visibleKey;
      _visibleCache = _visibleFiles(files);
    }
    final visible = _visibleCache;

    final countsKey = (files, filesRev);
    if (_countsKey != countsKey) {
      _countsKey = countsKey;
      // 缓存只为仍然存在的文件保留，避免删改后越积越多
      MediaProbe.instance.retainOnly(files.map((f) => f.path).toSet());
      final counts = <LocalFileKind, int>{};
      for (final f in files) {
        counts[f.kind] = (counts[f.kind] ?? 0) + 1;
      }
      _countsCache = counts;
    }
    final counts = _countsCache;

    return PopScope<Object?>(
      // 0.8.2：文件页自己挂 `PopScope`。系统返回只问**栈顶路由**
      // （`Navigator.maybePop` 里的 `lastEntry`），根路由那个 `PopScope`
      // 在 push 出来的页面上根本不参与——以前挂在 `AppState` 上的拦截器
      // 是死代码，多选 / 搜索中按返回会直接把整页关掉。
      // 子状态都在时 `canPop` 为 false，返回被这里拦下逐层退；退完自动放行。
      canPop: _canLeaveFiles,
      onPopInvokedWithResult: (bool didPop, Object? _) {
        if (didPop) return;
        _unwindSubState();
      },
      child: Scaffold(
      // 与设置页同一个原因：文件页已是独立路由，透明会露出 Material 底色（黑）。
      backgroundColor: p.bg,
      appBar: _selecting ? _selectionAppBar(files) : _normalAppBar(state, visible),
      body: Column(
        children: <Widget>[
          // 横幅自己订阅进度：只有这一小块按 8Hz 重建，列表不受影响
          if (anyActive) _ActiveDownloadsBanner(p: p, onOpen: _openDownloads),
          // 扫描有缓存结果时只留一条 2px 进度线：列表照常可看可点，
          // 不再整屏转圈——这是「后台扫」的观感来源
          if (scanning && files.isNotEmpty)
            LinearProgressIndicator(
              minHeight: 2,
              backgroundColor: p.border,
              color: p.accent,
            ),
          if (!isStorage && lastScanIncomplete) _ScanIncompleteBanner(p: p),
          if (isStorage && _index.incomplete)
            _StorageIncompleteBanner(p: p, errors: _index.errors),
          if (isStorage && _index.truncated)
            _StorageTruncatedBanner(p: p),
          _SearchField(
            controller: _searchCtrl,
            focusNode: _searchFocus,
            onChanged: (v) => setState(() => _query = v),
            p: p,
          ),
          if (isStorage && !_allFilesOk)
            _AccessCard(p: p, onGrant: _requestAccess)
          else
            _KindGrid(
              counts: counts,
              total: files.length,
              selected: _filter,
              onSelect: (kind) => setState(() {
                _filter = _filter == kind ? null : kind;
              }),
              p: p,
            ),
          if (!_selecting &&
              !isStorage &&
              _filter == null &&
              _query.isEmpty &&
              _resume != null)
            _RecentSection(record: _resume!, p: p, onOpen: _openResume),
          _ListHeader(
            title: isStorage ? '全部文件' : '下载目录',
            count: visible.length,
            sortLabel: _sortLabel,
            onSort: () => _showSortSheet(p),
            // 存储概览的**唯一入口**：筛选行右侧图标。
            // 不再往设置页里放第二处，免得两处数字各说各话。
            onOverview: isStorage && _allFilesOk ? _openOverview : null,
            p: p,
          ),
          Expanded(
            child: scanning && files.isEmpty
                ? Center(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: <Widget>[
                        SizedBox(
                          width: 22,
                          height: 22,
                          child: CircularProgressIndicator(
                              strokeWidth: 2, color: p.accent),
                        ),
                        const SizedBox(height: 10),
                        Text(
                          '正在扫描整个存储…',
                          style:
                              TextStyle(fontSize: 12.5, color: p.textFaint),
                        ),
                      ],
                    ),
                  )
                : isStorage && !_allFilesOk
                    ? Center(
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: <Widget>[
                            Icon(Icons.lock_outline,
                                size: 44, color: p.textDisabled),
                            const SizedBox(height: 10),
                            Text('需要「所有文件访问权限」才能扫描整个存储',
                                style: TextStyle(
                                    fontSize: 12.5, color: p.textFaint)),
                          ],
                        ),
                      )
                    : files.isEmpty
                        ? _EmptyState(
                            p: p,
                            hasTasks: hasTasks,
                            isStorage: isStorage,
                            onBrowse: () => Navigator.of(context).maybePop(),
                            onOpenDownloads: _openDownloads,
                          )
                        : visible.isEmpty
                            ? _FilterEmpty(
                                p: p, kind: _filter, query: _query)
                            : ListView.builder(
                                padding:
                                    const EdgeInsets.fromLTRB(8, 0, 8, 24),
                                itemCount: visible.length,
                                itemBuilder: (context, i) {
                                  final file = visible[i];
                                  return _FileRow(
                                    key: ValueKey(file.path),
                                    file: file,
                                    selecting: _selecting,
                                    selected:
                                        _selected.contains(file.path),
                                    onTap: () => _openFile(file),
                                    onLongPress: () =>
                                        _enterSelection(file.path),
                                    onMenu: () => _showRowMenu(file),
                                  );
                                },
                              ),
          ),
        ],
      ),
      bottomNavigationBar: _selecting
          ? _BatchBar(
              count: _selected.length,
              onDelete: () => _deleteFiles(
                files.where((f) => _selected.contains(f.path)).toList(),
              ),
              onCancel: _clearSelection,
              p: p,
            )
          : null,
      ),
    );
  }

  AppBar _normalAppBar(AppState state, List<LocalFile> visible) {
    final isStorage = _view == _FilesView.storage;
    return AppBar(
      title: Text(
        isStorage ? '文件管理' : '下载目录',
        style: const TextStyle(fontSize: 17),
      ),
      actions: <Widget>[
        IconButton(
          tooltip: '搜索',
          icon: const Icon(Icons.search, size: 20),
          onPressed: () => _searchFocus.requestFocus(),
        ),
        PopupMenuButton<String>(
          tooltip: '更多',
          icon: const Icon(Icons.more_vert, size: 20),
          onSelected: (value) {
            switch (value) {
              case 'sort':
                _showSortSheet(paletteOf(context));
                break;
              case 'select':
                final first = visible.isEmpty ? null : visible.first;
                if (first != null) _enterSelection(first.path);
                break;
              case 'scan':
                if (isStorage) {
                  _ensureIndex(force: true);
                } else {
                  state.refreshLocalFiles();
                  _loadResume();
                }
                break;
              case 'convert':
                showMp4ConvertSheet(context);
                break;
              case 'downloads':
                _openDownloads();
                break;
              case 'view_storage':
                _switchToStorage();
                break;
              case 'view_downloads':
                _switchToDownloads();
                break;
            }
          },
          itemBuilder: (_) => <PopupMenuEntry<String>>[
            const PopupMenuItem<String>(value: 'sort', child: Text('排序方式')),
            const PopupMenuItem<String>(value: 'select', child: Text('批量选择')),
            PopupMenuItem<String>(
              value: 'scan',
              child: Text(isStorage ? '重新扫描整个存储' : '重新扫描下载目录'),
            ),
            const PopupMenuItem<String>(value: 'convert', child: Text('MP4 转换')),
            const PopupMenuItem<String>(value: 'downloads', child: Text('下载管理')),
            if (isStorage)
              const PopupMenuItem<String>(
                value: 'view_downloads',
                child: Text('下载目录'),
              )
            else
              const PopupMenuItem<String>(
                value: 'view_storage',
                child: Text('整个存储'),
              ),
          ],
        ),
      ],
    );
  }

  AppBar _selectionAppBar(List<LocalFile> files) {
    final total = files
        .where((f) => _selected.contains(f.path))
        .fold<int>(0, (sum, f) => sum + f.size);
    return AppBar(
      leading: IconButton(
        icon: const Icon(Icons.close, size: 20),
        onPressed: _clearSelection,
      ),
      title: Text(
        '已选 ${_selected.length} 项 · ${_sizeText(total)}',
        style: const TextStyle(fontSize: 15),
      ),
      actions: <Widget>[
        IconButton(
          tooltip: '全选当前列表',
          icon: const Icon(Icons.select_all, size: 20),
          onPressed: () => setState(() {
            _selected
              ..clear()
              ..addAll(_visibleFiles(files).map((f) => f.path));
          }),
        ),
      ],
    );
  }
}

String _sizeText(int bytes) {
  if (bytes <= 0) return '0 B';
  const units = ['B', 'KB', 'MB', 'GB'];
  var v = bytes.toDouble();
  var i = 0;
  while (v >= 1024 && i < units.length - 1) {
    v /= 1024;
    i++;
  }
  return '${v.toStringAsFixed(v >= 100 || i == 0 ? 0 : 1)} ${units[i]}';
}

/// 相对时间：今天/昨天给到分钟，更早只给日期。
String _relativeDate(DateTime t) {
  final now = DateTime.now();
  final today = DateTime(now.year, now.month, now.day);
  final day = DateTime(t.year, t.month, t.day);
  final diff = today.difference(day).inDays;
  final hm = '${t.hour.toString().padLeft(2, '0')}:'
      '${t.minute.toString().padLeft(2, '0')}';
  if (diff == 0) return '今天 $hm';
  if (diff == 1) return '昨天 $hm';
  if (t.year == now.year) {
    return '${t.month.toString().padLeft(2, '0')}-'
        '${t.day.toString().padLeft(2, '0')} $hm';
  }
  return '${t.year}-${t.month.toString().padLeft(2, '0')}-'
      '${t.day.toString().padLeft(2, '0')}';
}

/// 未授权时的引导卡：说清楚「为什么需要」和「开了能得到什么」，而不是只弹一个按钮。
class _AccessCard extends StatelessWidget {
  const _AccessCard({required this.p, required this.onGrant});

  final AppPalette p;
  final VoidCallback onGrant;

  @override
  Widget build(BuildContext context) {
    return Container(
      margin: const EdgeInsets.fromLTRB(12, 0, 12, 8),
      padding: const EdgeInsets.fromLTRB(12, 10, 10, 10),
      decoration: BoxDecoration(
        color: p.surface,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: p.border),
      ),
      child: Row(
        children: <Widget>[
          Icon(Icons.folder_shared_outlined, size: 18, color: p.accent),
          const SizedBox(width: 9),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Text(
                  '管理整个手机存储',
                  style: TextStyle(fontSize: 12.5, color: p.text),
                ),
                const SizedBox(height: 2),
                Text(
                  '需要「所有文件访问权限」，开启后可自动识别、浏览与播放整个存储里的文件',
                  style: TextStyle(fontSize: 11, color: p.textFaint),
                ),
              ],
            ),
          ),
          const SizedBox(width: 6),
          TextButton(
            onPressed: onGrant,
            style: TextButton.styleFrom(
              visualDensity: VisualDensity.compact,
              padding: const EdgeInsets.symmetric(horizontal: 10),
            ),
            child: const Text('去授权', style: TextStyle(fontSize: 12)),
          ),
        ],
      ),
    );
  }
}

/// 搜索框：常驻但不抢眼，输入即过滤。
class _SearchField extends StatelessWidget {
  const _SearchField({
    required this.controller,
    required this.focusNode,
    required this.onChanged,
    required this.p,
  });

  final TextEditingController controller;
  final FocusNode focusNode;
  final ValueChanged<String> onChanged;
  final AppPalette p;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 6, 12, 8),
      child: SizedBox(
        height: 38,
        child: TextField(
          controller: controller,
          focusNode: focusNode,
          onChanged: onChanged,
          style: TextStyle(fontSize: 12.5, color: p.text),
          decoration: InputDecoration(
            isDense: true,
            hintText: '搜索文件或类型',
            hintStyle: TextStyle(fontSize: 12.5, color: p.textFaint),
            prefixIcon: Icon(Icons.search, size: 17, color: p.textFaint),
            prefixIconConstraints:
                const BoxConstraints(minWidth: 34, minHeight: 34),
            suffixIcon: controller.text.isEmpty
                ? null
                : IconButton(
                    icon: Icon(Icons.close, size: 15, color: p.textFaint),
                    onPressed: () {
                      controller.clear();
                      onChanged('');
                    },
                  ),
            filled: true,
            fillColor: p.surface,
            contentPadding: const EdgeInsets.symmetric(vertical: 9),
            border: OutlineInputBorder(
              borderRadius: BorderRadius.circular(10),
              borderSide: BorderSide(color: p.border),
            ),
            enabledBorder: OutlineInputBorder(
              borderRadius: BorderRadius.circular(10),
              borderSide: BorderSide(color: p.border),
            ),
          ),
        ),
      ),
    );
  }
}

/// 分类宫格：八类，带计数；点一下筛选，再点取消。
class _KindGrid extends StatelessWidget {
  const _KindGrid({
    required this.counts,
    required this.total,
    required this.selected,
    required this.onSelect,
    required this.p,
  });

  final Map<LocalFileKind, int> counts;
  final int total;
  final LocalFileKind? selected;
  final void Function(LocalFileKind kind) onSelect;
  final AppPalette p;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 10),
      child: GridView.count(
        crossAxisCount: 4,
        shrinkWrap: true,
        physics: const NeverScrollableScrollPhysics(),
        childAspectRatio: 0.92,
        mainAxisSpacing: 2,
        crossAxisSpacing: 2,
        children: <Widget>[
          for (final kind in kGridKinds)
            _KindTile(
              kind: kind,
              count: counts[kind] ?? 0,
              active: selected == kind,
              dimmed: selected != null && selected != kind,
              onTap: () => onSelect(kind),
              p: p,
            ),
        ],
      ),
    );
  }
}

class _KindTile extends StatelessWidget {
  const _KindTile({
    required this.kind,
    required this.count,
    required this.active,
    required this.dimmed,
    required this.onTap,
    required this.p,
  });

  final LocalFileKind kind;
  final int count;
  final bool active;
  final bool dimmed;
  final VoidCallback onTap;
  final AppPalette p;

  Color get _tint => switch (kind) {
        LocalFileKind.video => const Color(0xFF4C8DFF),
        LocalFileKind.audio => const Color(0xFF34D399),
        LocalFileKind.image => const Color(0xFFF0B24A),
        LocalFileKind.document => const Color(0xFFF87171),
        LocalFileKind.ebook => const Color(0xFFC084FC),
        LocalFileKind.archive => const Color(0xFFA78BFA),
        LocalFileKind.apk => const Color(0xFF38BDF8),
        LocalFileKind.other => const Color(0xFF94A3B8),
      };

  IconData get _icon => switch (kind) {
        LocalFileKind.video => Icons.play_arrow_rounded,
        LocalFileKind.audio => Icons.graphic_eq,
        LocalFileKind.image => Icons.image_outlined,
        LocalFileKind.document => Icons.description_outlined,
        LocalFileKind.ebook => Icons.menu_book_outlined,
        LocalFileKind.archive => Icons.folder_zip_outlined,
        LocalFileKind.apk => Icons.android,
        LocalFileKind.other => Icons.insert_drive_file_outlined,
      };

  @override
  Widget build(BuildContext context) {
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(10),
      child: Opacity(
        opacity: dimmed ? 0.45 : 1,
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: <Widget>[
            Container(
              width: 42,
              height: 42,
              decoration: BoxDecoration(
                color: _tint.withValues(alpha: active ? 0.28 : 0.14),
                borderRadius: BorderRadius.circular(11),
                border: Border.all(
                  color: active ? _tint : Colors.transparent,
                  width: 1,
                ),
              ),
              child: Icon(_icon, size: 20, color: _tint),
            ),
            const SizedBox(height: 6),
            Text(
              kind.label,
              style: TextStyle(
                fontSize: 11.5,
                color: active ? p.text : p.textSub,
                fontWeight: active ? FontWeight.w600 : FontWeight.w400,
              ),
            ),
            const SizedBox(height: 1),
            Text('$count', style: TextStyle(fontSize: 11, color: p.textFaint)),
          ],
        ),
      ),
    );
  }
}

/// 最近播放：只放一条，来自播放记忆；点开直接续播。
class _RecentSection extends StatelessWidget {
  const _RecentSection({
    required this.record,
    required this.p,
    required this.onOpen,
  });

  final PlaybackRecord record;
  final AppPalette p;
  final VoidCallback onOpen;

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        Padding(
          padding: const EdgeInsets.fromLTRB(14, 4, 14, 2),
          child: Row(
            children: <Widget>[
              Text(
                '最近播放',
                style: TextStyle(
                  fontSize: 12.5,
                  fontWeight: FontWeight.w600,
                  color: p.textSub,
                ),
              ),
              const Spacer(),
              Text(
                record.progressText,
                style: TextStyle(fontSize: 11, color: p.textFaint),
              ),
            ],
          ),
        ),
        InkWell(
          onTap: onOpen,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(14, 6, 14, 8),
            child: Row(
              children: <Widget>[
                Container(
                  width: 34,
                  height: 34,
                  decoration: BoxDecoration(
                    color: p.accent.withValues(alpha: 0.16),
                    borderRadius: BorderRadius.circular(8),
                  ),
                  child: Icon(Icons.play_arrow_rounded,
                      size: 19, color: p.accent),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: <Widget>[
                      Text(
                        record.title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(fontSize: 12.5, color: p.text),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        '上次看到 ${record.progressText}',
                        style: TextStyle(fontSize: 11, color: p.textFaint),
                      ),
                    ],
                  ),
                ),
                Icon(Icons.chevron_right, size: 18, color: p.textFaint),
              ],
            ),
          ),
        ),
        Divider(height: 1, color: p.border),
      ],
    );
  }
}

class _ListHeader extends StatelessWidget {
  const _ListHeader({
    required this.title,
    required this.count,
    required this.sortLabel,
    required this.onSort,
    required this.p,
    this.onOverview,
  });

  final String title;
  final int count;
  final String sortLabel;
  final VoidCallback onSort;
  final AppPalette p;

  /// 存储概览入口；为 null 时（未授权 / 下载目录视图 / 非全盘视图）不显示。
  final VoidCallback? onOverview;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(14, 10, 10, 4),
      child: Row(
        children: <Widget>[
          Text(
            title,
            style: TextStyle(
              fontSize: 12.5,
              fontWeight: FontWeight.w600,
              color: p.textSub,
            ),
          ),
          const SizedBox(width: 6),
          Text('$count', style: TextStyle(fontSize: 11, color: p.textFaint)),
          const Spacer(),
          InkWell(
            onTap: onSort,
            borderRadius: BorderRadius.circular(12),
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 4),
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(12),
                border: Border.all(color: p.border),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: <Widget>[
                  Text(sortLabel,
                      style: TextStyle(fontSize: 11, color: p.textSub)),
                  Icon(Icons.expand_more, size: 14, color: p.textFaint),
                ],
              ),
            ),
          ),
          if (onOverview != null) ...[
            const SizedBox(width: 2),
            SizedBox(
              width: 36,
              height: 36,
              child: IconButton(
                tooltip: '存储概览',
                padding: EdgeInsets.zero,
                iconSize: 18,
                onPressed: onOverview,
                icon: Icon(Icons.pie_chart_outline,
                    size: 18, color: p.textSub),
              ),
            ),
          ],
        ],
      ),
    );
  }
}

/// 单行文件：图标/缩略图 + 名字 + 一行元信息 + `⋮`。
///
/// 元数据懒加载：首帧同步读缓存，没有就异步补一次；补完只重建这一行。
class _FileRow extends StatefulWidget {
  const _FileRow({
    super.key,
    required this.file,
    required this.selecting,
    required this.selected,
    required this.onTap,
    required this.onLongPress,
    required this.onMenu,
  });

  final LocalFile file;
  final bool selecting;
  final bool selected;
  final VoidCallback onTap;
  final VoidCallback onLongPress;
  final VoidCallback onMenu;

  @override
  State<_FileRow> createState() => _FileRowState();
}

class _FileRowState extends State<_FileRow> {
  MediaMeta? _meta;

  @override
  void initState() {
    super.initState();
    _meta = MediaProbe.instance.peek(widget.file);
    if (_meta == null) _deferProbe();
  }

  @override
  void didUpdateWidget(_FileRow oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.file.path != widget.file.path ||
        oldWidget.file.size != widget.file.size) {
      _meta = MediaProbe.instance.peek(widget.file);
      if (_meta == null) _deferProbe();
    }
  }

  /// 探测放到本帧之后：原生 `MediaMetadataRetriever` 在快速滚动时会
  /// 和行构建挤在同一帧里，表现就是列表发涩。晚一帧补上元数据没人会注意。
  void _deferProbe() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _loadMeta();
    });
  }

  Future<void> _loadMeta() async {
    final meta = await MediaProbe.instance.probe(widget.file);
    if (!mounted || meta == null) return;
    setState(() => _meta = meta);
  }

  IconData get _icon => switch (widget.file.kind) {
        LocalFileKind.video => widget.file.isMp4
            ? Icons.video_file_outlined
            : Icons.movie_outlined,
        LocalFileKind.audio => Icons.audiotrack_outlined,
        LocalFileKind.image => Icons.image_outlined,
        LocalFileKind.document => Icons.description_outlined,
        LocalFileKind.ebook => Icons.menu_book_outlined,
        LocalFileKind.archive => Icons.folder_zip_outlined,
        LocalFileKind.apk => Icons.android,
        LocalFileKind.other => Icons.insert_drive_file_outlined,
      };

  @override
  Widget build(BuildContext context) {
    final p = paletteOf(context);
    final file = widget.file;
    final meta = _meta;

    // 元信息压成一行：类型 · 专有信息 · 大小 · 时间，超出直接省略
    final parts = <String>[file.typeLabel];
    final inline = meta?.inlineInfo ?? '';
    if (inline.isNotEmpty) parts.add(inline);
    // 目录没有「大小」，别显示成一个破折号
    if (!file.isDir) parts.add(file.sizeText);
    parts.add(_relativeDate(file.modifiedAt));
    final subtitle = parts.join(' · ');

    final warn = meta?.attention ?? false;
    final isImage = file.kind == LocalFileKind.image;

    // Scaffold 已提供 Material 祖先，不必每行再套一层（少一个 layer / splash factory）。
    return DecoratedBox(
      decoration: BoxDecoration(
        color: widget.selected
            ? p.accent.withValues(alpha: 0.10)
            : Colors.transparent,
        borderRadius: BorderRadius.circular(10),
      ),
      child: InkWell(
        onTap: widget.onTap,
        onLongPress: widget.onLongPress,
        borderRadius: BorderRadius.circular(10),
        child: Container(
          padding: const EdgeInsets.fromLTRB(8, 6, 2, 6),
          decoration: BoxDecoration(
            border: Border(bottom: BorderSide(color: p.border, width: 0.5)),
          ),
          child: Row(
            children: <Widget>[
              if (widget.selecting)
                Padding(
                  padding: const EdgeInsets.only(right: 8, left: 4),
                  child: Icon(
                    widget.selected
                        ? Icons.check_circle
                        : Icons.radio_button_unchecked,
                    size: 20,
                    color: widget.selected ? p.accent : p.textDisabled,
                  ),
                ),
              ClipRRect(
                borderRadius: BorderRadius.circular(8),
                child: SizedBox(
                  width: 38,
                  height: 38,
                  child: isImage
                      ? Image.file(
                          File(file.path),
                          fit: BoxFit.cover,
                          cacheWidth: 96,
                          errorBuilder: (ctx2, err, stack) =>
                              _IconBox(icon: _icon, p: p),
                        )
                      : _IconBox(icon: _icon, p: p, highlight: file.isPlayable),
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Text(
                      file.title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 13, color: p.text),
                    ),
                    const SizedBox(height: 3),
                    Text(
                      subtitle,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 11,
                        color: warn ? kDanger : p.textFaint,
                      ),
                    ),
                  ],
                ),
              ),
              if (widget.selecting)
                const SizedBox(width: 4)
              else
                // 44dp 触控区：图标只有 18dp，热区太小会被整行的点击抢走
                SizedBox(
                  width: 44,
                  height: 44,
                  child: InkWell(
                    onTap: widget.onMenu,
                    borderRadius: BorderRadius.circular(22),
                    child: Center(
                      child: Icon(Icons.more_vert,
                          size: 18, color: p.textFaint),
                    ),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}

class _IconBox extends StatelessWidget {
  const _IconBox({required this.icon, required this.p, this.highlight = false});

  final IconData icon;
  final AppPalette p;
  final bool highlight;

  @override
  Widget build(BuildContext context) {
    return Container(
      color: highlight
          ? p.accent.withValues(alpha: 0.14)
          : p.surface.withValues(alpha: 0.9),
      alignment: Alignment.center,
      child: Icon(icon, size: 19, color: highlight ? p.accent : p.textSub),
    );
  }
}

class _BatchBar extends StatelessWidget {
  const _BatchBar({
    required this.count,
    required this.onDelete,
    required this.onCancel,
    required this.p,
  });

  final int count;
  final VoidCallback onDelete;
  final VoidCallback onCancel;
  final AppPalette p;

  @override
  Widget build(BuildContext context) {
    return SafeArea(
      top: false,
      child: Container(
        padding: const EdgeInsets.fromLTRB(14, 10, 14, 10),
        decoration: BoxDecoration(
          color: p.navBg,
          border: Border(top: BorderSide(color: p.border)),
        ),
        child: Row(
          children: <Widget>[
            Text(
              '已选 $count 项',
              style: TextStyle(fontSize: 12.5, color: p.textSub),
            ),
            const Spacer(),
            TextButton(
              onPressed: onCancel,
              child: const Text('取消', style: TextStyle(fontSize: 12.5)),
            ),
            const SizedBox(width: 4),
            FilledButton.icon(
              onPressed: count == 0 ? null : onDelete,
              icon: const Icon(Icons.delete_outline, size: 17),
              label: const Text('删除', style: TextStyle(fontSize: 12.5)),
              style: FilledButton.styleFrom(
                backgroundColor: kDanger,
                visualDensity: VisualDensity.compact,
                padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _ScanIncompleteBanner extends StatelessWidget {
  const _ScanIncompleteBanner({required this.p});

  final AppPalette p;

  @override
  Widget build(BuildContext context) {
    return Container(
      width: double.infinity,
      margin: const EdgeInsets.fromLTRB(12, 6, 12, 0),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      decoration: BoxDecoration(
        color: const Color(0xFF3A2A12),
        borderRadius: BorderRadius.circular(9),
      ),
      child: Row(
        children: <Widget>[
          const Icon(Icons.warning_amber_outlined,
              size: 15, color: Color(0xFFF0B24A)),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              '部分文件暂时无法读取，已保留上次的列表',
              style: TextStyle(fontSize: 11.5, color: p.textSub),
            ),
          ),
        ],
      ),
    );
  }
}

/// 顶部「有任务在跑」提示：不切页也能看到下载进度，点一下进下载分支。
class _ActiveDownloadsBanner extends StatelessWidget {
  const _ActiveDownloadsBanner({
    required this.p,
    required this.onOpen,
  });

  final AppPalette p;
  final VoidCallback onOpen;

  @override
  Widget build(BuildContext context) {
    // 只有这一小块跟着下载进度刷新，文件列表不参与
    final tasks = context.watch<AppState>().tasks;
    final running = tasks.where((t) => t.status.isActive).toList();
    final paused = tasks.where((t) => t.status == TaskStatus.paused).length;
    final progress = running.isEmpty
        ? 0.0
        : running.map((t) => t.progress).reduce((a, b) => a + b) /
            running.length;

    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 8, 12, 2),
      child: Material(
        color: Colors.transparent,
        child: InkWell(
          onTap: onOpen,
          borderRadius: BorderRadius.circular(10),
          child: Container(
            padding: const EdgeInsets.fromLTRB(12, 9, 10, 9),
            decoration: BoxDecoration(
              color: p.accent.withValues(alpha: p.isCyber ? 0.12 : 0.07),
              borderRadius: BorderRadius.circular(10),
              border: Border.all(color: p.accent.withValues(alpha: 0.35)),
            ),
            child: Row(
              children: <Widget>[
                Icon(Icons.downloading, size: 19, color: p.accent),
                const SizedBox(width: 9),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: <Widget>[
                      Text(
                        running.isNotEmpty
                            ? '${running.length} 个任务下载中'
                            : '$paused 个任务已暂停',
                        style: TextStyle(
                          fontSize: 12.5,
                          fontWeight: FontWeight.w600,
                          color: p.text,
                        ),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        running.isNotEmpty
                            ? '平均进度 ${(progress * 100).round()}% · 点此查看下载队列'
                            : '点此查看下载队列并继续',
                        style: TextStyle(fontSize: 11, color: p.textFaint),
                      ),
                      if (running.isNotEmpty) ...<Widget>[
                        const SizedBox(height: 6),
                        ClipRRect(
                          borderRadius: BorderRadius.circular(3),
                          child: LinearProgressIndicator(
                            value: progress,
                            minHeight: 3,
                            backgroundColor: p.progressTrack,
                            valueColor: AlwaysStoppedAnimation(p.accent),
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
                const SizedBox(width: 8),
                Icon(Icons.chevron_right, size: 18, color: p.textFaint),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _EmptyState extends StatelessWidget {
  const _EmptyState({
    required this.p,
    required this.hasTasks,
    required this.isStorage,
    required this.onBrowse,
    required this.onOpenDownloads,
  });

  final AppPalette p;

  /// 有下载任务但还没产出文件：说明文件会在完成后出现
  final bool hasTasks;

  /// 是否全盘视图：空态文案不同（存储扫不出文件 vs 下载目录还没有文件）
  final bool isStorage;
  final VoidCallback onBrowse;
  final VoidCallback onOpenDownloads;

  @override
  Widget build(BuildContext context) {
    final title = isStorage
        ? '没有扫描到文件'
        : (hasTasks ? '下载完成后文件会显示在这里' : '还没有文件');
    final hint = isStorage
        ? '内部存储里没有可识别的文件，\n或权限尚未生效，可到「更多」里重新扫描'
        : (hasTasks
            ? '任务还在进行，去「下载」查看进度；完成后无需手动刷新'
            : '在「浏览器」里打开视频页面，\n用 Nerelict 播放后点「下载当前视频」即可');
    return Center(
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 28),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            Icon(Icons.folder_open_outlined, size: 54, color: p.textDisabled),
            const SizedBox(height: 14),
            Text(title, style: TextStyle(color: p.textFaint)),
            const SizedBox(height: 6),
            Text(
              hint,
              textAlign: TextAlign.center,
              style: TextStyle(color: p.textFaint, fontSize: 12, height: 1.5),
            ),
            const SizedBox(height: 16),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              alignment: WrapAlignment.center,
              children: <Widget>[
                if (!isStorage)
                  FilledButton.tonalIcon(
                    onPressed: onBrowse,
                    icon: const Icon(Icons.travel_explore, size: 17),
                    label: const Text('去浏览器嗅探'),
                    style: FilledButton.styleFrom(
                      visualDensity: VisualDensity.compact,
                      padding: const EdgeInsets.symmetric(
                          horizontal: 16, vertical: 9),
                    ),
                  ),
                if (hasTasks && !isStorage)
                  TextButton.icon(
                    onPressed: onOpenDownloads,
                    icon: const Icon(Icons.download_outlined, size: 17),
                    label: const Text('查看下载'),
                  ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

/// 筛选或搜索无结果：与「整个目录为空」分开说，避免误导用户去下载。
class _FilterEmpty extends StatelessWidget {
  const _FilterEmpty({required this.p, this.kind, this.query = ''});

  final AppPalette p;
  final LocalFileKind? kind;
  final String query;

  @override
  Widget build(BuildContext context) {
    final hasQuery = query.trim().isNotEmpty;
    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          Icon(
            hasQuery ? Icons.search_off : Icons.filter_alt_off_outlined,
            size: 40,
            color: p.textDisabled,
          ),
          const SizedBox(height: 10),
          Text(
            hasQuery ? '没有匹配「${query.trim()}」的文件' : '这个分类下还没有文件',
            style: TextStyle(fontSize: 12.5, color: p.textFaint),
          ),
          const SizedBox(height: 4),
          Text(
            hasQuery ? '换个关键词，或清除搜索' : '点一下分类或「全部」查看其他文件',
            style: TextStyle(fontSize: 11, color: p.textDisabled),
          ),
        ],
      ),
    );
  }
}

/// 全盘扫描遇到读不出的条目：结果可能不完整，提示但不打断使用。
class _StorageIncompleteBanner extends StatelessWidget {
  const _StorageIncompleteBanner({required this.p, required this.errors});

  final AppPalette p;
  final int errors;

  @override
  Widget build(BuildContext context) {
    return Container(
      width: double.infinity,
      margin: const EdgeInsets.fromLTRB(12, 6, 12, 0),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      decoration: BoxDecoration(
        color: const Color(0xFF3A2A12),
        borderRadius: BorderRadius.circular(9),
      ),
      child: Row(
        children: <Widget>[
          const Icon(Icons.warning_amber_outlined,
              size: 15, color: Color(0xFFF0B24A)),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              '有 $errors 个条目无法读取，结果可能不完整',
              style: TextStyle(fontSize: 11.5, color: p.textSub),
            ),
          ),
        ],
      ),
    );
  }
}

/// 全盘扫描达到文件数上限：明确告知「只列了前 N 个」，而不是让用户以为漏扫。
class _StorageTruncatedBanner extends StatelessWidget {
  const _StorageTruncatedBanner({required this.p});

  final AppPalette p;

  @override
  Widget build(BuildContext context) {
    return Container(
      width: double.infinity,
      margin: const EdgeInsets.fromLTRB(12, 6, 12, 0),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      decoration: BoxDecoration(
        color: const Color(0xFF1F2A3A),
        borderRadius: BorderRadius.circular(9),
      ),
      child: Row(
        children: <Widget>[
          Icon(Icons.info_outline, size: 15, color: p.accent),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              '文件太多，只显示了前 $kStorageScanMaxFiles 个，可用搜索缩小范围',
              style: TextStyle(fontSize: 11.5, color: p.textSub),
            ),
          ),
        ],
      ),
    );
  }
}

