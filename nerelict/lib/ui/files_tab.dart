import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../models/download_task.dart';
import '../services/app_paths.dart' show joinPath;
import '../services/apk_installer.dart';
import '../services/file_browser.dart';
import '../services/file_index.dart';
import '../services/file_index_cache_path.dart';
import '../services/file_share.dart';
import '../services/file_trash.dart';
import '../services/folder_manager.dart';
import '../services/local_media_scanner.dart';
import '../services/media_meta.dart';
import '../services/media_probe.dart';
import '../services/playback_memory.dart';
import '../services/share_policy.dart' show shareSizeText;
import '../services/storage_access.dart';
import '../services/storage_scanner.dart';
import '../state/app_state.dart';
import '../state/settings_state.dart';
import 'app_theme.dart';
import 'motion/motion.dart';
import 'dir_shortcuts_sheet.dart';
import 'download_tasks_page.dart';
import 'file_category_page.dart';
import 'file_manager_sheet.dart';
import 'folder_move_sheet.dart';
import 'image_viewer_page.dart';
import 'mp4_convert_sheet.dart';
import 'storage_overview_page.dart';
import 'trash_page.dart';

/// 排序维度。`duration` 只对已探测过元数据的视频有意义，拿不到的排末尾。
enum _SortBy { modified, name, size, duration }

/// “文件”标签页的当前视图。
enum _FilesView { storage, downloads }

/// “文件”标签页：默认递归扫描整个内部存储，统一分类管理所有文件；
/// 下载目录的文件管理收进“更多”菜单里。
///
/// 结构对齐系统文件管理器：分类宫格 → 最近播放 → 全部文件。
/// 两条刻意的简化：
///
/// - **视频不做独立页面**：点行直接进 Nerelict 播放器，播放失败由播放器自己报；
/// - **列表行不放操作按钮**：所有管理动作收进行尾 `⋮`，避免一行四个图标。
///
/// 安全边界：只有“下载目录”视图允许重命名 / 删除（那是本应用自己的产物目录）；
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

  /// 当前分类筛选；null 表示“全部”
  LocalFileKind? _filter;

  /// 当前浏览的子目录（0.10.1）；null 表示内部存储根。
  /// 只对存储视图有意义，下载目录视图不看它。
  String? _browseDir;

  final TextEditingController _searchCtrl = TextEditingController();
  final FocusNode _searchFocus = FocusNode();

  /// 已应用到列表 / 标题 / 空态的查询；输入防抖期间保持上一次值
  String _query = '';
  Timer? _searchDebounce;
  static const Duration _searchDebounceWindow = Duration(milliseconds: 90);

  _SortBy _sortBy = _SortBy.modified;
  bool _sortDesc = true;

  bool _selecting = false;
  final Set<String> _selected = <String>{};

  // ---- 全盘扫描：结果存在 FileIndex 里，页面切换不重扫 ----
  final FileIndex _index = FileIndex.instance;

  /// 应用下载目录。它在 `Android/data/<包名>/files/` 下，全盘遍历会跳过，
  /// 必须作为额外根补扫——否则“全部文件”里永远看不到自己下载的东西。
  String _downloadDir = '';

  String? _externalRoot;
  bool _allFilesOk = false;
  String? _indexCachePath;
  bool _cachePathTried = false;
  FolderManager? _folderManager;
  String? _folderJournalDir;

  // 视图结果缓存：同一快照 + 同条件重复 build 不再过滤 / 排序
  Object? _viewCacheToken;
  _FilesView? _viewCacheView;
  String? _viewCacheDir;
  LocalFileKind? _viewCacheFilter;
  String _viewCacheQuery = '';
  _SortBy? _viewCacheSortBy;
  bool _viewCacheSortDesc = false;
  List<LocalFile> _viewCache = const <LocalFile>[];

  @override
  void initState() {
    super.initState();
    _app = context.read<AppState>();
    _app.addListener(_onAppNotify);
    _index.addListener(_onIndexChanged);
    WidgetsBinding.instance.addObserver(this);
    // 0.10.0：恢复上次选的排序（切走再回来 / 重启后不再回到默认）
    _restoreSort();
    _refreshAccess();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _loadResume();
    });
  }

  /// 从 SettingsState 读回排序（0.10.0）。
  void _restoreSort() {
    final s = context.read<SettingsState>();
    for (final v in _SortBy.values) {
      if (v.name == s.filesSortBy) {
        _sortBy = v;
        break;
      }
    }
    _sortDesc = s.filesSortDesc;
  }

  @override
  void dispose() {
    _searchDebounce?.cancel();
    _app.removeListener(_onAppNotify);
    _index.removeListener(_onIndexChanged);
    WidgetsBinding.instance.removeObserver(this);
    _searchCtrl.dispose();
    _searchFocus.dispose();
    super.dispose();
  }

  void _onIndexChanged() {
    if (!mounted) return;
    // 重扫落地后当前目录可能已经没了：退到最近一个仍存在的上级（没有就回根）。
    // 扫描进行中的增量快照不参与判断，免得目录先出现后消失时把人踢回根。
    if (_browseDir != null && !_index.scanning && _index.hasResult) {
      final next = _index.snapshot.nearestExistingDir(_browseDir);
      if (next != _browseDir) _browseDir = next;
    }
    setState(() {});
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

  /// 这一页是否“没有子状态可退”——只有全退完了，返回键才该离开页面。
  ///
  /// 0.8.2：文件页从 0.7.0 起是 push 出来的路由，而全仓只有根路由挂 `PopScope`。
  /// 系统返回只问**栈顶路由**（`Navigator.maybePop` 里的 `lastEntry`），
  /// 所以以前挂在 `AppState` 上的拦截器永远不会被调用——多选 / 搜索中按返回，
  /// 整页会直接关掉。现在由本页自己挂 `PopScope`，`canPop` 就是这个 getter。
  bool get _inFolder => _view == _FilesView.storage && _browseDir != null;

  bool get _canLeaveFiles =>
      !_selecting &&
      _query.isEmpty &&
      _searchCtrl.text.isEmpty &&
      _view != _FilesView.downloads &&
      _filter == null &&
      !_inFolder;

  /// 系统返回的优先级：退多选 → 退搜索 → 退“下载”视图 → 退筛选。
  ///
  /// 都退完了就不再拦：`canPop` 为 true，路由自己 pop 回浏览器。
  /// （以前末尾还有一段 `Navigator.pop`，现在由 `canPop` 表达，不必再手写。）
  void _unwindSubState() {
    if (_selecting) {
      _clearSelection();
      return;
    }
    if (_query.isNotEmpty || _searchCtrl.text.isNotEmpty) {
      _searchDebounce?.cancel();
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
      return;
    }
    // 0.10.1：筛选也退完了，才是回上一级目录
    if (_inFolder) _goUpDir();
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
      if (_browseDir != null) setState(() => _browseDir = null);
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
      _app.showHint('请在系统设置里找到“所有文件访问权限”并允许');
      return;
    }
    // 设置页回来后由 didChangeAppLifecycleState 重新检查
  }

  /// 触发一次索引刷新。[force] 为 true 时忽略 TTL（菜单里的“重新扫描”）。
  ///
  /// 没权限时退回只扫下载目录：至少自己的产物能看到，不至于整页空白。
  Future<String?> _resolveIndexCachePath() async {
    if (_cachePathTried) return _indexCachePath;
    _cachePathTried = true;
    _indexCachePath = await defaultFileIndexCachePath();
    if (_indexCachePath != null) {
      _folderJournalDir = joinPath(
        File(_indexCachePath!).parent.path,
        'folder_ops',
      );
      _folderManager = FolderManager(journalDir: _folderJournalDir);
      try {
        await _folderManager!.recoverPending();
      } catch (_) {}
    }
    return _indexCachePath;
  }

  FolderManager get _folders =>
      _folderManager ??= FolderManager(journalDir: _folderJournalDir);

  Future<void> _ensureIndex({bool force = false}) async {
    final cachePath = await _resolveIndexCachePath();
    final root = _externalRoot;
    if (root != null && root.isNotEmpty) {
      await _index.ensureFresh(
        root: root,
        extraRoots: _downloadDir.isEmpty ? const <String>[] : <String>[_downloadDir],
        cachePath: cachePath,
        force: force,
      );
      return;
    }
    if (_downloadDir.isNotEmpty) {
      await _index.ensureFresh(
        root: _downloadDir,
        extraRoots: const <String>[],
        cachePath: cachePath,
        force: force,
      );
    }
  }

  /// 切换到全盘视图。已有索引就直接显示，只有过期才在后台补一轮。
  void _switchToStorage() {
    setState(() {
      _view = _FilesView.storage;
      _browseDir = null;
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
  /// 更早的条目已经不可信时，菜单里的“重新扫描”随时可以拉一次准确的。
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

  /// 搜索输入防抖：输入期间只重建轻量壳层更新返回判定，停 90ms 才应用查询
  void _onSearchChanged(String v) {
    _searchDebounce?.cancel();
    if (v.trim().isEmpty) {
      setState(() => _query = '');
      return;
    }
    setState(() {});
    _searchDebounce = Timer(_searchDebounceWindow, () {
      if (!mounted || _searchCtrl.text != v) return;
      setState(() => _query = v);
    });
  }

  /// 进入一个子目录（0.10.1）。多选态下文件夹不可选，也不进目录。
  void _enterDir(LocalFile dir) {
    if (!dir.isDir) return;
    _searchDebounce?.cancel();
    final next = trimDirPath(dir.path);
    setState(() {
      _browseDir = next;
      _query = '';
      _searchCtrl.clear();
      _searchFocus.unfocus();
      _filter = null;
      _clearSelectionSilently();
    });
    unawaited(context.read<SettingsState>().noteRecentDirectory(next));
  }

  /// 点面包屑上的某一层直接跳过去；根路径写回 null。
  void _jumpToDir(String path) {
    final root = _index.root ?? '';
    _searchDebounce?.cancel();
    final target = trimDirPath(path);
    final isRoot = root.isNotEmpty && sameDirPath(target, root);
    setState(() {
      _browseDir = isRoot ? null : target;
      _query = '';
      _searchCtrl.clear();
      _searchFocus.unfocus();
      _filter = null;
      _clearSelectionSilently();
    });
    if (!isRoot) {
      unawaited(context.read<SettingsState>().noteRecentDirectory(target));
    }
  }

  /// 退回上一级目录；目录不在当前主根下或已经到根时回根。
  void _goUpDir() {
    final cur = _browseDir;
    if (cur == null) return;
    final root = _index.root ?? '';
    final parent = parentDirOf(cur);
    final String? next = (root.isEmpty ||
            parent == null ||
            sameDirPath(parent, root) ||
            !isUnderDir(cur, root))
        ? null
        : parent;
    setState(() {
      _browseDir = next;
      _filter = null;
      _clearSelectionSilently();
    });
  }

  Future<void> _openDownloads() async {
    await Navigator.of(context).push(
      motionPageRoute<void>(context, (_) => const DownloadTasksPage()),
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
      headers: record.customHeaders,
      formatHint: record.formatHint,
    );
  }

  /// 点行的默认动作：视频播放、图片看图、安装包装机，其余进文件管理面板。
  ///
  /// 全盘视图与下载目录共用同一套写操作：重命名与删除走 `AppState` 的统一方法，
  /// 删除先落回收站（并记下原目录），误删仍可撤销。
  void _openFile(LocalFile file) {
    // 0.10.1：文件夹是导航项——点一下进入；多选态下文件夹不可选
    if (file.isDir) {
      if (_selecting) return;
      _enterDir(file);
      return;
    }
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

  /// 分类宫格点击：跳转到该类型自己的路由页面（0.10.4）
  void _openCategory(LocalFileKind kind) {
    final isStorage = _view == _FilesView.storage;
    if (isStorage && !_allFilesOk) return;
    final scopeLabel = isStorage
        ? (_browseDir == null ? kStorageRootLabel : baseNameOfPath(_browseDir!))
        : '下载目录';
    final actions = FileCategoryActions(
      openVideo: (f) =>
          _app.openPlayer(url: f.path, title: f.title, local: true),
      installApk: (f) => unawaited(_installApk(f)),
      manageFiles: _manageFiles,
      deleteFiles: _deleteFiles,
      shareFile: _shareFile,
    );
    Navigator.of(context)
        .push(
          motionPageRoute<void>(
            context,
            (_) => FileCategoryPage(
              kind: kind,
              root: _rootPath,
              scopeDir: _scopeDir,
              extraRoots: _index.extraRoots,
              scopeLabel: scopeLabel,
              actions: actions,
              downloadsOnly: !isStorage,
            ),
          ),
        )
        .then((_) {
      if (mounted) setState(() {});
    });
  }

  /// 打开看图页：只把同一批图片传进去，左右滑动就有了上下文。
  void _openImage(LocalFile file) {
    final all = _view == _FilesView.storage ? _index.files : _app.localFiles;
    final dirs = _view == _FilesView.storage ? _index.dirs : const <LocalFile>[];
    final images = _visibleEntries(all, dirs)
        .where((f) => f.kind == LocalFileKind.image && !f.isDir)
        .toList();
    var at = images.indexWhere((f) => f.path == file.path);
    // 从存储概览点进来的图片可能不在当前目录清单里：要看的这张本身必须在队列里
    if (images.isEmpty && file.kind != LocalFileKind.image) {
      _manageFiles(<String>[file.path]);
      return;
    }
    if (at < 0) {
      images.insert(0, file);
      at = 0;
    }
    Navigator.of(context).push(
      motionPageRoute<void>(
        context,
        (_) => ImageViewerPage(
          files: images,
          initialIndex: at,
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
        result.silent ? result.message : '已打开系统安装器，请点“安装”确认',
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
      motionPageRoute<void>(
        context,
        (_) => StorageOverviewPage(
          onOpenFile: _openFile,
          onFilter: (kind) {
            setState(() {
              _view = _FilesView.storage;
              // 概览是整机口径：点类型进入全盘该类型的独立页面
              _browseDir = null;
              _filter = null;
              _clearSelectionSilently();
            });
            _openCategory(kind);
          },
        ),
      ),
    );
  }

  /// 概览页回来时可能还停在多选态：直接清掉，避免出现
  /// “筛选了类型但底部还挂着批量条”的怪状态。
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

  Future<bool> _deleteFiles(List<LocalFile> files) async {
    if (files.isEmpty) return false;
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
    if (ok != true || !mounted) return false;
    final trashed = await _app.deleteDownloadedFiles(files.map((f) => f.path));
    for (final f in files) {
      _applyMoved(f.path, null);
    }
    _clearSelection();
    _onFilesChanged();
    if (!mounted) return true;
    // 删除先落回收站，给一次反悔的机会；误触的代价从“文件没了”降到“点一下撤销”
    if (trashed.isEmpty) return true;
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
    return true;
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

  String _rewriteUnder(String path, String from, String to) {
    final p = trimDirPath(path);
    final f = trimDirPath(from);
    final t = trimDirPath(to);
    if (sameDirPath(p, f)) return t;
    if (isUnderDir(p, f)) return '$t${p.substring(f.length)}';
    return p;
  }

  Future<void> _showNewFolderDialog() async {
    if (_view != _FilesView.storage || !_allFilesOk) return;
    final root = trimDirPath(_rootPath);
    if (root.isEmpty) return;
    final parent = _scopeDir;
    final ctrl = TextEditingController();
    final raw = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('新建文件夹', style: TextStyle(fontSize: 16)),
        content: TextField(
          controller: ctrl,
          autofocus: true,
          decoration: const InputDecoration(hintText: '文件夹名称'),
          onSubmitted: (v) => Navigator.of(ctx).pop(v),
        ),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(ctrl.text),
            child: const Text('创建'),
          ),
        ],
      ),
    );
    if (!mounted) {
      ctrl.dispose();
      return;
    }
    ctrl.dispose();
    if (raw == null || raw.trim().isEmpty) return;
    try {
      final path = await _folders.createFolder(
        parent: parent,
        name: raw,
        root: root,
      );
      final stat = await Directory(path).stat();
      _index.applyFolderAdded(LocalFile(
        path: trimDirPath(path),
        name: baseNameOfPath(path),
        size: 0,
        modifiedAt: stat.modified,
        kind: LocalFileKind.other,
        isDir: true,
      ));
      _index.markDirty();
      unawaited(_ensureIndex());
      if (mounted) _app.showHint('已新建文件夹 ${baseNameOfPath(path)}');
    } on FolderConflictException catch (e) {
      if (mounted) _app.showHint(e.message);
    } catch (e) {
      if (mounted) _app.showHint(e.toString());
    }
  }

  Future<void> _showFolderMenu(LocalFile folder) async {
    if (!folder.isDir || _view != _FilesView.storage) return;
    final p = paletteOf(context);
    final settings = context.read<SettingsState>();
    final pinned = settings.isPinnedDirectory(folder.path);
    await showModalBottomSheet<void>(
      context: context,
      backgroundColor: p.surface,
      showDragHandle: true,
      builder: (ctx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            ListTile(
              leading: Icon(Icons.folder_open_outlined, size: 20, color: p.accent),
              title: Text(
                folder.name,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(fontSize: 13.5, fontWeight: FontWeight.w600),
              ),
              onTap: () {
                Navigator.of(ctx).pop();
                _enterDir(folder);
              },
            ),
            ListTile(
              leading: const Icon(Icons.drive_file_rename_outline, size: 20),
              title: const Text('重命名', style: TextStyle(fontSize: 13.5)),
              onTap: () {
                Navigator.of(ctx).pop();
                _renameFolder(folder);
              },
            ),
            ListTile(
              leading: const Icon(Icons.drive_file_move_outline, size: 20),
              title: const Text('移动到…', style: TextStyle(fontSize: 13.5)),
              onTap: () {
                Navigator.of(ctx).pop();
                _moveFolder(folder);
              },
            ),
            ListTile(
              leading: Icon(
                pinned ? Icons.push_pin : Icons.push_pin_outlined,
                size: 20,
              ),
              title: Text(
                pinned ? '取消常用目录' : '固定到常用目录',
                style: const TextStyle(fontSize: 13.5),
              ),
              onTap: () {
                Navigator.of(ctx).pop();
                unawaited(settings.togglePinnedDirectory(folder.path));
              },
            ),
            ListTile(
              leading:
                  const Icon(Icons.delete_outline, size: 20, color: kDanger),
              title: const Text('删除',
                  style: TextStyle(fontSize: 13.5, color: kDanger)),
              onTap: () {
                Navigator.of(ctx).pop();
                _deleteFolder(folder);
              },
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _renameFolder(LocalFile folder) async {
    final old = trimDirPath(folder.path);
    final ctrl = TextEditingController(text: folder.name);
    final value = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('重命名文件夹', style: TextStyle(fontSize: 16)),
        content: TextField(
          controller: ctrl,
          autofocus: true,
          decoration: const InputDecoration(hintText: '新的文件夹名称'),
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
    if (!mounted) {
      ctrl.dispose();
      return;
    }
    ctrl.dispose();
    if (value == null || value.trim().isEmpty) return;
    final root = _rootPath;
    try {
      final next = await _folders.renameFolder(
        source: old,
        newName: value,
        root: root,
      );
      if (sameDirPath(next, old)) return;
      if (!mounted) return;
      final nb = _browseDir == null ? null : _rewriteUnder(_browseDir!, old, next);
      if (nb != _browseDir) setState(() => _browseDir = nb);
      _index.applyFolderPathChange(old, next);
      final settings = context.read<SettingsState>();
      await settings.retargetDirectoryPaths(fromDir: old, toDir: next);
      await _app.noteFolderMoved(fromDir: old, toDir: next);
      _index.markDirty();
      unawaited(_ensureIndex());
      if (mounted) _app.showHint('已重命名文件夹');
    } on FolderConflictException catch (e) {
      if (mounted) _app.showHint(e.message);
    } catch (e) {
      if (mounted) _app.showHint(e.toString());
    }
  }

  Future<void> _moveFolder(LocalFile folder) async {
    final root = _rootPath;
    final old = trimDirPath(folder.path);
    final dest = await showFolderMoveSheet(
      context,
      snapshot: _index.snapshot,
      root: root,
      sourcePath: old,
    );
    if (dest == null || !mounted) return;
    FolderMoveOutcome? outcome;
    try {
      outcome = await _folders.moveFolder(
        source: old,
        targetParent: dest,
        root: root,
      );
    } on FolderConflictException catch (e) {
      if (!mounted) return;
      final ok = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('目标位置已有同名文件夹', style: TextStyle(fontSize: 16)),
          content: Text(
            '不会覆盖已有内容。可自动改名为“${e.suggestedName}”后移动。',
            style: const TextStyle(fontSize: 13),
          ),
          actions: <Widget>[
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(false),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () => Navigator.of(ctx).pop(true),
              child: const Text('改名并移动'),
            ),
          ],
        ),
      );
      if (ok != true || !mounted) return;
      try {
        outcome = await _folders.moveFolder(
          source: old,
          targetParent: dest,
          root: root,
          desiredName: e.suggestedName,
        );
      } catch (e2) {
        if (mounted) _app.showHint(e2.toString());
        return;
      }
    } catch (e) {
      if (mounted) _app.showHint(e.toString());
      return;
    }
    if (!mounted) return;
    final next = trimDirPath(outcome.path);
    if (sameDirPath(next, old)) return;
    final nb = _browseDir == null ? null : _rewriteUnder(_browseDir!, old, next);
    if (nb != _browseDir) setState(() => _browseDir = nb);
    _index.applyFolderPathChange(old, next);
    final settings = context.read<SettingsState>();
    await settings.retargetDirectoryPaths(fromDir: old, toDir: next);
    await _app.noteFolderMoved(fromDir: old, toDir: next);
    _index.markDirty();
    unawaited(_ensureIndex());
    if (!mounted) return;
    final where = sameDirPath(dest, root) ? kStorageRootLabel : baseNameOfPath(dest);
    _app.showHint(outcome.warning ?? '已移动到 $where');
  }

  Future<void> _deleteFolder(LocalFile folder) async {
    final old = trimDirPath(folder.path);
    final files = _index.snapshot.scopeFilesOf(old);
    final bytes = files.fold<int>(0, (sum, f) => sum + f.size);
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('删除文件夹？', style: TextStyle(fontSize: 16)),
        content: Text(
          '${folder.name}\n文件夹内 ${files.length} 个文件，共 ${_sizeText(bytes)}，'
          '将整体移入回收站保留 7 天，期间可以撤销。',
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
    final trashed = await FileTrash.moveToTrash(old);
    if (!mounted) return;
    if (trashed == null) {
      _app.showHint('移入回收站失败，文件夹未删除');
      return;
    }
    _index.applyFolderRemoved(old);
    final settings = context.read<SettingsState>();
    await settings.removeDirectoryPath(old);
    await _app.noteFolderTrashed(old);
    _index.markDirty();
    unawaited(_ensureIndex());
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: const Text('文件夹已移入回收站（保留 7 天）'),
        action: SnackBarAction(
          label: '撤销',
          onPressed: () async {
            final n = await _app.restoreFromTrash(<String>[trashed]);
            if (n > 0) {
              _index.markDirty();
              unawaited(_ensureIndex());
            }
            if (mounted) {
              _app.showHint(n > 0 ? '已恢复文件夹' : '恢复失败，文件夹可能已被清理');
            }
          },
        ),
      ),
    );
  }

  Future<void> _openDirShortcuts() async {
    if (_view != _FilesView.storage) return;
    final target = await showDirShortcutsSheet(
      context,
      root: _rootPath,
      snapshot: _index.snapshot,
    );
    if (target != null && mounted) _jumpToDir(target);
  }

  /// 当前作用域的根（内部存储根）；没有权限时为空串。
  String get _rootPath => _index.root ?? '';

  /// 宫格计数 / 筛选 / 搜索的范围根：子目录里是那一层，根级回落到存储根。
  String get _scopeDir => _browseDir ?? _rootPath;

  /// 目录浏览 + 分类筛选 + 搜索 + 排序后的可见列表（0.10.2 快照取数 + 结果缓存）。
  ///
  /// 存储视图：
  /// - 无搜索、无筛选：只列当前目录的直接子目录与直接文件；
  /// - 只按类型筛选：当前目录子树里该类型的全部文件（递归、平铺）；
  /// - 搜索：当前目录子树里命中的目录（仅未按类型筛选时）+ 命中的文件。
  /// 下载目录视图保持 0.10.0 的平铺筛选。目录恒排在文件前。
  List<LocalFile> _visibleEntries(List<LocalFile> files, List<LocalFile> dirs) {
    final isStorage = _view == _FilesView.storage;
    final Object token = isStorage ? _index.snapshot : _app.filesRevision;
    final dir = isStorage ? _scopeDir : null;
    if (_viewCacheToken == token &&
        _viewCacheView == _view &&
        _viewCacheDir == dir &&
        _viewCacheFilter == _filter &&
        _viewCacheQuery == _query &&
        _viewCacheSortBy == _sortBy &&
        _viewCacheSortDesc == _sortDesc) {
      return _viewCache;
    }

    final q = _query.trim().toLowerCase();
    final List<LocalFile> list;
    if (isStorage) {
      final snap = _index.snapshot;
      final root = _rootPath;
      final current = _scopeDir;
      if (q.isEmpty && _filter == null) {
        list = root.isEmpty
            ? <LocalFile>[]
            : <LocalFile>[
                ...snap.directDirsOf(current),
                ...snap.directFilesOf(current),
              ];
      } else {
        final out = <LocalFile>[];
        if (_filter == null && q.isNotEmpty && root.isNotEmpty) {
          for (final d in snap.scopeDirsOf(current)) {
            if (snap.dirMatchesName(d, q)) out.add(d);
          }
        }
        if (root.isNotEmpty) {
          for (final f in snap.scopeFilesOf(current)) {
            if (_filter != null && f.kind != _filter) continue;
            if (q.isNotEmpty && !snap.matchesQuery(f, q)) continue;
            out.add(f);
          }
        }
        list = out;
      }
    } else {
      final out = <LocalFile>[];
      for (final f in files) {
        if (f.isDir) continue;
        if (_filter != null && f.kind != _filter) continue;
        if (q.isNotEmpty && !_matchesDownloadQuery(f, q)) continue;
        out.add(f);
      }
      list = out;
    }

    int compare(LocalFile a, LocalFile b) {
      final r = switch (_sortBy) {
        _SortBy.modified => a.modifiedAt.compareTo(b.modifiedAt),
        _SortBy.name => a.name.toLowerCase().compareTo(b.name.toLowerCase()),
        _SortBy.size => a.size.compareTo(b.size),
        _SortBy.duration => _durationKey(a).compareTo(_durationKey(b)),
      };
      return _sortDesc ? -r : r;
    }

    list.sort((a, b) {
      // 目录恒在前；分组内再按所选维度排，值相同用名称兜底保证顺序稳定
      if (a.isDir != b.isDir) return a.isDir ? -1 : 1;
      final r = compare(a, b);
      if (r != 0) return r;
      return a.name.toLowerCase().compareTo(b.name.toLowerCase());
    });
    final frozen = List<LocalFile>.unmodifiable(list);
    _viewCacheToken = token;
    _viewCacheView = _view;
    _viewCacheDir = dir;
    _viewCacheFilter = _filter;
    _viewCacheQuery = _query;
    _viewCacheSortBy = _sortBy;
    _viewCacheSortDesc = _sortDesc;
    _viewCache = frozen;
    return frozen;
  }

  /// 下载目录是小表，沿用平铺匹配；存储视图用快照预计算小写键
  bool _matchesDownloadQuery(LocalFile f, String q) {
    return f.name.toLowerCase().contains(q) ||
        f.path.toLowerCase().contains(q) ||
        f.typeLabel.toLowerCase().contains(q) ||
        f.kind.label.toLowerCase().contains(q) ||
        f.extension.toLowerCase().contains(q);
  }

  /// 全盘视图递归结果（筛选 / 搜索）里逐行标出所在目录；直接子项清单靠面包屑说明位置。
  String _dirLabelFor(LocalFile file, {required bool isStorage}) {
    if (!isStorage) return '';
    if (_filter == null && _query.trim().isEmpty) return '';
    return relativeDirOf(
      file.path,
      _rootPath,
      extraRoots: _index.extraRoots,
    );
  }

  /// 列表标题：说明当前看到的这一份清单是什么。
  String _listTitle(bool isStorage) {
    if (!isStorage) return '下载目录';
    if (_query.trim().isNotEmpty) return '搜索结果';
    if (_filter != null) {
      return _inFolder ? '${_filter!.label} · 含子文件夹' : '全部${_filter!.label}';
    }
    if (_inFolder) return baseNameOfPath(_browseDir!);
    return kStorageRootLabel;
  }

  /// 列表区（加载中 / 未授权 / 空态 / 清单）按状态分支。
  Widget _buildListArea({
    required AppPalette p,
    required bool isStorage,
    required bool scanning,
    required bool hasTasks,
    required List<LocalFile> files,
    required List<LocalFile> dirs,
    required List<LocalFile> visible,
  }) {
    final nothingScanned = files.isEmpty && (!isStorage || dirs.isEmpty);
    if (scanning && nothingScanned) {
      return Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            SizedBox(
              width: 22,
              height: 22,
              child: CircularProgressIndicator(strokeWidth: 2, color: p.accent),
            ),
            const SizedBox(height: 10),
            Text(
              isStorage ? '正在扫描整个存储…' : '正在扫描下载目录…',
              style: TextStyle(fontSize: 12.5, color: p.textFaint),
            ),
          ],
        ),
      );
    }
    if (isStorage && !_allFilesOk) {
      return Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            Icon(Icons.lock_outline, size: 44, color: p.textDisabled),
            const SizedBox(height: 10),
            Text('需要“所有文件访问权限”才能扫描整个存储',
                style: TextStyle(fontSize: 12.5, color: p.textFaint)),
          ],
        ),
      );
    }
    if (files.isEmpty && (!isStorage || dirs.isEmpty)) {
      return _EmptyState(
        p: p,
        hasTasks: hasTasks,
        isStorage: isStorage,
        onBrowse: () => Navigator.of(context).maybePop(),
        onOpenDownloads: _openDownloads,
      );
    }
    if (visible.isEmpty) {
      if (isStorage && _filter == null && _query.trim().isEmpty) {
        return _FolderEmpty(p: p, atRoot: !_inFolder);
      }
      return _FilterEmpty(p: p, kind: _filter, query: _query);
    }
    final listKey =
        'files-list:${isStorage ? (_browseDir ?? 'root') : 'downloads'}|${_filter?.name ?? ''}|${_query.trim()}';
    return ListView.builder(
      key: ValueKey<String>(listKey),
      padding: const EdgeInsets.fromLTRB(8, 0, 8, 24),
      itemCount: visible.length,
      itemBuilder: (context, i) {
        final file = visible[i];
        final dirLabel = _dirLabelFor(file, isStorage: isStorage);
        return _FileRow(
          key: ValueKey(file.path),
          file: file,
          dirLabel: dirLabel,
          selecting: _selecting,
          selected: _selected.contains(file.path),
          onTap: () => _openFile(file),
          onLongPress: () {
            if (file.isDir) {
              _showFolderMenu(file);
            } else {
              _enterSelection(file.path);
            }
          },
          onMenu: file.isDir ? null : () => _showRowMenu(file),
        );
      },
    );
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
                  // 0.10.0：记住排序选择
                  context
                      .read<SettingsState>()
                      .setFilesSort(_sortBy.name, _sortDesc);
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
    // 一次重建就要重算几千个文件的分类计数并重排列表——正是“边下边播时
    // 滑动发涩”的来源之一。只订阅真正影响本页结构的几个值（元组按值比较，
    // 进度变化时这几个值不变就不会重建）：文件列表版本号、是否有未完成任务、
    // 上次扫描是否不完整、是否存在任何任务。
    final state = context.read<AppState>();
    final (_, anyActive, lastScanIncomplete, hasTasks) = context
        .select<AppState, (int, bool, bool, bool)>((s) => (
              s.filesRevision,
              s.hasUnfinishedTasks,
              s.lastScanIncomplete,
              s.taskCount > 0,
            ));
    final p = paletteOf(context);
    final isStorage = _view == _FilesView.storage;
    final files = isStorage ? _index.files : state.localFiles;
    final dirs = isStorage ? _index.dirs : const <LocalFile>[];
    final visible = _visibleEntries(files, dirs);
    final scanning = isStorage && _index.scanning;

    // 缓存只为仍然存在的文件保留，避免删改后越积越多
    MediaProbe.instance.retainOnly(
      isStorage ? _index.snapshot.filePaths : files.map((f) => f.path).toSet(),
    );

    final counts = <LocalFileKind, int>{};
    var scopedCount = 0;
    if (isStorage) {
      final vector = _index.snapshot.countsFor(_scopeDir);
      final kinds = LocalFileKind.values;
      for (var i = 0; i < vector.length && i < kinds.length; i++) {
        final n = vector[i];
        if (n > 0) {
          counts[kinds[i]] = n;
          scopedCount += n;
        }
      }
    } else {
      for (final f in files) {
        if (f.isDir) continue;
        counts[f.kind] = (counts[f.kind] ?? 0) + 1;
        scopedCount++;
      }
    }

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
      appBar: _selecting ? _selectionAppBar(visible) : _normalAppBar(state, visible),
      body: Column(
        children: <Widget>[
          // 横幅自己订阅进度：只有这一小块按 8Hz 重建，列表不受影响
          if (anyActive) _ActiveDownloadsBanner(p: p, onOpen: _openDownloads),
          // 扫描有缓存结果时只留一条 2px 进度线：列表照常可看可点，
          // 不再整屏转圈——这是“后台扫”的观感来源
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
            onChanged: _onSearchChanged,
            hint: isStorage && _inFolder
                ? '搜索当前文件夹及子文件夹'
                : '搜索文件或类型',
            p: p,
          ),
          // 0.10.1：进了子目录才出现面包屑；每一段可点，直接跳回那一层
          if (isStorage && _inFolder)
            _Breadcrumb(
              crumbs: breadcrumbOf(
                _browseDir,
                root: _rootPath,
                extraRoots: _index.extraRoots,
              ),
              onTap: _jumpToDir,
              p: p,
            ),
          if (isStorage && !_allFilesOk)
            _AccessCard(p: p, onGrant: _requestAccess)
          else
            _KindGrid(
              counts: counts,
              total: scopedCount,
              selected: _filter,
              onSelect: _openCategory,
              p: p,
            ),
          if (!_selecting &&
              !isStorage &&
              _filter == null &&
              _query.isEmpty &&
              _resume != null)
            _RecentSection(record: _resume!, p: p, onOpen: _openResume),
          _ListHeader(
            title: _listTitle(isStorage),
            count: visible.length,
            sortLabel: _sortLabel,
            onSort: () => _showSortSheet(p),
            // 存储概览的**唯一入口**：筛选行右侧图标。
            // 不再往设置页里放第二处，免得两处数字各说各话。
            onOverview: isStorage && _allFilesOk ? _openOverview : null,
            p: p,
          ),
          Expanded(
            child: _buildListArea(
              p: p,
              isStorage: isStorage,
              scanning: scanning,
              hasTasks: hasTasks,
              files: files,
              dirs: dirs,
              visible: visible,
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
      // 0.10.1：存储视图的返回箭头与系统返回同一顺序——先把子状态逐层退掉
      // （多选由 _selectionAppBar 管；这里是搜索 / 筛选 / 子目录），都退完再离开页面。
      leading: isStorage
          ? IconButton(
              tooltip: '返回',
              icon: const Icon(Icons.arrow_back, size: 20),
              onPressed: () {
                if (!_canLeaveFiles) {
                  _unwindSubState();
                } else {
                  Navigator.of(context).maybePop();
                }
              },
            )
          : null,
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
                // 0.10.1：清单里文件夹排在最前，批量选择只能从文件开始
                LocalFile? first;
                for (final f in visible) {
                  if (!f.isDir) {
                    first = f;
                    break;
                  }
                }
                if (first != null) _enterSelection(first.path);
                break;
              case 'new_folder':
                _showNewFolderDialog();
                break;
              case 'dir_shortcuts':
                _openDirShortcuts();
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
              case 'trash':
                Navigator.of(context).push(
                  motionPageRoute<void>(context, (_) => const TrashPage()),
                ).then((_) {
                  if (!mounted) return;
                  setState(() {});
                  // 还原会把索引标脏；回到文件页立即补扫，恢复的文件不用等下一次触发
                  if (_view == _FilesView.storage) _ensureIndex();
                });
                break;
            }
          },
          itemBuilder: (_) => <PopupMenuEntry<String>>[
            const PopupMenuItem<String>(value: 'sort', child: Text('排序方式')),
            if (isStorage && _allFilesOk)
              const PopupMenuItem<String>(
                value: 'new_folder',
                child: Text('新建文件夹'),
              ),
            const PopupMenuItem<String>(value: 'select', child: Text('批量选择')),
            PopupMenuItem<String>(
              value: 'scan',
              child: Text(isStorage ? '重新扫描整个存储' : '重新扫描下载目录'),
            ),
            const PopupMenuItem<String>(value: 'convert', child: Text('MP4 转换')),
            const PopupMenuItem<String>(value: 'downloads', child: Text('下载管理')),
            if (isStorage && _allFilesOk)
              const PopupMenuItem<String>(
                value: 'dir_shortcuts',
                child: Text('常用与最近目录'),
              ),
            const PopupMenuItem<String>(value: 'trash', child: Text('回收站')),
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

  AppBar _selectionAppBar(List<LocalFile> visible) {
    final total = visible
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
              ..addAll(visible.where((f) => !f.isDir).map((f) => f.path));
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

/// 面包屑（0.10.1）：只在存储视图的子目录里出现，说明「我在哪」，每一段可点
/// 横向滚动并默认停在末尾——路径再深，当前这一层始终看得见；短路径仍从左侧起排
class _Breadcrumb extends StatefulWidget {
  const _Breadcrumb({
    required this.crumbs,
    required this.onTap,
    required this.p,
  });

  final List<DirCrumb> crumbs;
  final ValueChanged<String> onTap;
  final AppPalette p;

  @override
  State<_Breadcrumb> createState() => _BreadcrumbState();
}

class _BreadcrumbState extends State<_Breadcrumb> {
  final ScrollController _scroll = ScrollController();

  @override
  void initState() {
    super.initState();
    _scheduleScrollToEnd();
  }

  @override
  void didUpdateWidget(covariant _Breadcrumb oldWidget) {
    super.didUpdateWidget(oldWidget);
    final before = oldWidget.crumbs.map((c) => c.path).join('\n');
    final after = widget.crumbs.map((c) => c.path).join('\n');
    if (before != after) _scheduleScrollToEnd();
  }

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  void _scheduleScrollToEnd() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_scroll.hasClients) return;
      final end = _scroll.position.maxScrollExtent;
      if (end > 0) _scroll.jumpTo(end);
    });
  }

  @override
  Widget build(BuildContext context) {
    final crumbs = widget.crumbs;
    if (crumbs.isEmpty) return const SizedBox.shrink();
    return SizedBox(
      width: double.infinity,
      height: 30,
      child: SingleChildScrollView(
        controller: _scroll,
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.fromLTRB(12, 0, 12, 2),
        child: Row(
          children: <Widget>[
            for (var i = 0; i < crumbs.length; i++) ...<Widget>[
              if (i > 0)
                Icon(Icons.chevron_right,
                    size: 14, color: widget.p.textDisabled),
              InkWell(
                onTap: () => widget.onTap(crumbs[i].path),
                borderRadius: BorderRadius.circular(6),
                child: Padding(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 4, vertical: 5),
                  child: Text(
                    crumbs[i].label,
                    style: TextStyle(
                      fontSize: 11.5,
                      color: i == crumbs.length - 1
                          ? widget.p.text
                          : widget.p.textSub,
                      fontWeight: i == crumbs.length - 1
                          ? FontWeight.w600
                          : FontWeight.w400,
                    ),
                  ),
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

/// 未授权时的引导卡：说清楚“为什么需要”和“开了能得到什么”，而不是只弹一个按钮。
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
                  '需要“所有文件访问权限”，开启后可自动识别、浏览与播放整个存储里的文件',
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
    this.hint = '搜索文件或类型',
    required this.p,
  });

  final TextEditingController controller;
  final FocusNode focusNode;
  final ValueChanged<String> onChanged;
  final String hint;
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
            hintText: hint,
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

/// 单行条目：文件夹（`›`，点了进入）或文件（`⋮` 行尾菜单）。
///
/// 文件的元数据懒加载：首帧同步读缓存，没有就异步补一次；补完只重建这一行。
class _FileRow extends StatefulWidget {
  const _FileRow({
    super.key,
    required this.file,
    required this.selecting,
    required this.selected,
    required this.onTap,
    required this.onLongPress,
    required this.onMenu,
    this.dirLabel = '',
  });

  final LocalFile file;
  final bool selecting;
  final bool selected;
  final VoidCallback onTap;

  /// 文件夹为 null：不可多选。
  final VoidCallback? onLongPress;

  /// 文件夹为 null：行尾画 `›` 而不是 `⋮`。
  final VoidCallback? onMenu;

  /// 全盘递归结果（筛选 / 搜索）里的相对目录（0.10.0）；直接子项清单与下载目录留空。
  final String dirLabel;

  @override
  State<_FileRow> createState() => _FileRowState();
}

class _FileRowState extends State<_FileRow> {
  MediaMeta? _meta;

  @override
  void initState() {
    super.initState();
    // 0.10.1：文件夹没有可探测的媒体元数据，不占探测队列
    if (widget.file.isDir) return;
    _meta = MediaProbe.instance.peek(widget.file);
    if (_meta == null) _loadMeta();
  }

  @override
  void didUpdateWidget(_FileRow oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.file.path != widget.file.path ||
        oldWidget.file.size != widget.file.size) {
      if (widget.file.isDir) {
        _meta = null;
        return;
      }
      _meta = MediaProbe.instance.peek(widget.file);
      if (_meta == null) _loadMeta();
    }
  }

  Future<void> _loadMeta() async {
    final meta = await MediaProbe.instance.probe(widget.file);
    if (!mounted || meta == null) return;
    setState(() => _meta = meta);
  }

  IconData get _icon => widget.file.isDir
      ? Icons.folder_outlined
      : switch (widget.file.kind) {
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
    // 目录没有“大小”，别显示成一个破折号
    if (!file.isDir) parts.add(file.sizeText);
    parts.add(_relativeDate(file.modifiedAt));
    final subtitle = parts.join(' · ');

    final warn = !file.isDir && (meta?.attention ?? false);
    final isImage = !file.isDir && file.kind == LocalFileKind.image;

    return Material(
      color: widget.selected
          ? p.accent.withValues(alpha: 0.10)
          : Colors.transparent,
      borderRadius: BorderRadius.circular(10),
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
              if (widget.selecting && !file.isDir)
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
                      // 文件夹名里的点不是扩展名（`v1.2` 不能显示成 `v1`）
                      file.isDir ? file.name : file.title,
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
                    if (widget.dirLabel.isNotEmpty) ...<Widget>[
                      const SizedBox(height: 2),
                      Row(
                        children: <Widget>[
                          Icon(Icons.folder_outlined,
                              size: 11, color: p.textSub),
                          const SizedBox(width: 3),
                          Expanded(
                            child: Text(
                              widget.dirLabel,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 10.5,
                                color: p.textSub,
                              ),
                            ),
                          ),
                        ],
                      ),
                    ],
                  ],
                ),
              ),
              if (widget.selecting)
                const SizedBox(width: 4)
              else if (file.isDir)
                // 文件夹是导航项：不给 ⋮ 菜单，只留一个“可进入”的方向
                Padding(
                  padding: const EdgeInsets.only(left: 8, right: 12),
                  child: Icon(Icons.chevron_right,
                      size: 18, color: p.textFaint),
                )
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

/// 顶部“有任务在跑”提示：不切页也能看到下载进度，点一下进下载分支。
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
        ? '内部存储里没有可识别的文件，\n或权限尚未生效，可到“更多”里重新扫描'
        : (hasTasks
            ? '任务还在进行，去“下载”查看进度；完成后无需手动刷新'
            : '在“浏览器”里打开视频页面，\n用 Nerelict 播放后点“下载当前视频”即可');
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

/// 筛选或搜索无结果：与“整个目录为空”分开说，避免误导用户去下载。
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
            hasQuery ? '没有匹配“${query.trim()}”的文件' : '这个分类下还没有文件',
            style: TextStyle(fontSize: 12.5, color: p.textFaint),
          ),
          const SizedBox(height: 4),
          Text(
            hasQuery ? '换个关键词，或清除搜索' : '点一下分类或“全部”查看其他文件',
            style: TextStyle(fontSize: 11, color: p.textDisabled),
          ),
        ],
      ),
    );
  }
}

/// 当前目录没有可显示项（0.10.1）：与「筛选 / 搜索无结果」「整个存储没扫到文件」分开说。
class _FolderEmpty extends StatelessWidget {
  const _FolderEmpty({required this.p, this.atRoot = false});

  final AppPalette p;

  /// 根级仍为空通常只发生在：文件全在额外下载目录里、根下没有可直接列的项。
  final bool atRoot;

  @override
  Widget build(BuildContext context) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 28),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            Icon(Icons.folder_open_outlined, size: 42, color: p.textDisabled),
            const SizedBox(height: 10),
            Text(
              atRoot ? '这里没有可直接查看的文件' : '这个文件夹里没有可显示的内容',
              style: TextStyle(fontSize: 12.5, color: p.textFaint),
            ),
            const SizedBox(height: 4),
            Text(
              atRoot ? '试试上方搜索，或切到“下载目录”' : '返回上一级，或换个文件夹看看',
              style: TextStyle(fontSize: 11, color: p.textDisabled),
            ),
          ],
        ),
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

/// 全盘扫描达到文件数上限：明确告知“只列了前 N 个”，而不是让用户以为漏扫。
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
