import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart' show AppLifecycleListener;
import 'package:path_provider/path_provider.dart';

import '../models/download_task.dart';
import '../models/media_format_hint.dart';
import '../models/player_request.dart' show PlayerMode, PlayerRequest;
import '../models/sniffed_media.dart';
import '../services/app_log.dart';
import '../services/click_sniff.dart';
import '../services/conversion_policy.dart';
import '../services/download_notify.dart';
import '../services/download_store.dart';
import '../services/favorites.dart';
import '../services/file_manager.dart';
import '../services/file_browser.dart';
import '../services/file_share.dart';
import '../services/playlist.dart';
import '../services/hls_downloader.dart';
import '../services/media_source.dart';
import '../services/media_url_refresh.dart';
import '../services/file_trash.dart';
import '../services/native_http.dart';
import '../services/user_agent.dart';
import '../services/album_store.dart';
import '../services/photo_move_manager.dart';
import '../services/video_category_store.dart';
import '../services/web_probe.dart';
import '../services/hls_parser.dart' show HlsMasterPlaylist;
import '../services/header_policy.dart';
import '../services/cookie_store.dart';
import '../services/local_media_scanner.dart';
import '../services/mp4_converter.dart';
import '../services/network_status.dart';
import '../services/file_index.dart';
import '../services/playback_memory.dart';
import '../services/sniff_store.dart';
import 'browser_host.dart';
import '../services/storage_service.dart';
import '../services/app_paths.dart';

class AppState extends ChangeNotifier {
  AppState({
    this.resolveExportDir,
    this.loadPlayerOffset,
    this.savePlayerOffset,
    this.autoConvertMp4,
    this.downloadConcurrency,
    this.wifiOnly,
    this.downloadRetries,
    this.downloadSettings,
  }) {
    FileTrash.baseDirResolver = appDownloadDir;
    _downloader = HlsDownloader(
      resolveTempDir: _partsDir,
      resolveOutputDir: appDownloadDir,
      // 需要登录态的分片：用 WebView 里同一份 Cookie 下载，否则只能 403
      resolveCookie: (url) => CookieStore.instance.cookiesFor(url),
      // 403 时让缓存失效，下一次重试才会回源重读（人机验证 Cookie 会轮换）
      invalidateCookie: (url) =>
          CookieStore.instance.invalidate(Uri.tryParse(url)?.host),
      // 通行证是 HttpOnly，CookieManager 读不到：让 WebView 自己发一次请求，
      // 从真实出站头里把它取回来（仅本次任务内存里用，不落盘）
      captureProbe: (url) =>
          WebProbe.capture(url, userAgent: UserAgent.current),
      // 有些站点按 TLS / HTTP 栈识别客户端：同样的头，ExoPlayer 直连能过、
      // dart:io 被拒。下载兜底改走 Android 自带栈，与播放同一条链路。
      nativeFetch: (url, headers, range) =>
          NativeHttp.fetch(url, headers, range: range),
      // 0.12.1：直链下载被 dio 拒后改走原生栈流式回退（与播放代理同一套 HttpURLConnection）
      nativeStreamFetch: NativeHttp.fetchStream,
    );
    // 切后台 / 被系统回收前再落盘一次，尽量不丢最后几秒的进度
    _lifecycle = AppLifecycleListener(
      onResume: () => _foreground = true,
      onPause: () {
        _foreground = false;
        _persistNow();
      },
      onDetach: () {
        _foreground = false;
        _persistNow();
      },
      onHide: () => _foreground = false,
      onShow: () => _foreground = true,
    );
    _lastDownloadConcurrency = _concurrency;
    _lastWifiOnly = _wifiOnly;
    _lastDownloadRetries = _retryLimit;
    downloadSettings?.addListener(_onDownloadSettingsChanged);
    _bootstrap();
  }

  late final AppLifecycleListener _lifecycle;

  /// 读取用户自选的下载位置（由 main.dart 注入，避免状态之间互相依赖）
  final Future<String?> Function()? resolveExportDir;

  /// 浮层拖动位置的持久化回调（由 main.dart 注入 SharedPreferences）
  final Future<Offset?> Function()? loadPlayerOffset;
  final Future<void> Function(Offset)? savePlayerOffset;

  /// “下载完成后自动转 MP4”开关（由 main.dart 注入 SettingsState）
  final bool Function()? autoConvertMp4;

  /// 下载调度：并发上限 / 仅 Wi-Fi / 失败重试（同样由 SettingsState 注入）
  final int Function()? downloadConcurrency;
  final bool Function()? wifiOnly;
  final int Function()? downloadRetries;

  /// 下载参数所在的设置对象；只监听变化并在轮询 getter 时读取最新值。
  final Listenable? downloadSettings;

  /// 分片临时目录：放在应用私有支持目录，而不是系统临时目录。
  /// 系统清理临时目录时不会连分片一起删掉，因此重启后仍能续传。
  Future<Directory> _partsDir() async {
    final base = await getApplicationSupportDirectory();
    final dir = Directory(joinPath(base.path, 'parts'));
    if (!await dir.exists()) await dir.create(recursive: true);
    return dir;
  }

  Future<void> _bootstrap() async {
    try {
      final saved = await loadPlayerOffset?.call();
      if (saved != null) {
        _playerOffset = saved;
        notifyListeners();
      }
    } catch (_) {}
    await _restoreTasks();
    await refreshLocalFiles();
    // 恢复任务之后再清理：活跃 / 暂停任务的 ss_* 目录要留着供续传
    unawaited(cleanupStaleParts());
    // 分享临时副本在进程被杀时来不及删，这里补一刀（12 小时内的留着，
    // 可能还有应用正在读那个 content://）
    unawaited(FileShare.cleanupStale());
    logD(
        'App',
        'bootstrap done: ${_tasks.length} tasks, '
            '${_localFiles.length} files');
    _resumeRecovered();
  }

  /// 启动时恢复上次未完成 / 已完成的下载任务。
  /// 已完成但产物已被删除的条目直接丢弃，避免出现“已完成但不可播放”。
  Future<void> _restoreTasks() async {
    List<DownloadTask> restored;
    try {
      restored = await _store.load();
    } catch (_) {
      restored = <DownloadTask>[];
    }
    if (restored.isEmpty) return;

    final keep = <DownloadTask>[];
    for (final task in restored) {
      if (task.status == TaskStatus.done) {
        final ok =
            await _fileExists(task.filePath) || await _fileExists(task.mp4Path);
        if (!ok) continue;
      }
      keep.add(task);
    }
    _tasks
      ..clear()
      ..addAll(keep);
    logD('Download', 'restored ${keep.length}/${restored.length} tasks');
    if (keep.isNotEmpty) notifyListeners();
  }

  static Future<bool> _fileExists(String? path) async {
    if (path == null || path.isEmpty) return false;
    try {
      return await File(path).exists();
    } catch (_) {
      return false;
    }
  }

  /// 恢复出来的“下载中”任务会被自动继续：分片已在磁盘上，
  /// 续传只补缺失的部分，不会从头再下一次。
  void _resumeRecovered() {
    // 只自动继续“上次正在下载”的任务；用户手动暂停的任务保持暂停
    final pending = _tasks
        .where((t) =>
            t.recovered && t.savedActive && t.status == TaskStatus.paused)
        .toList(growable: false);
    if (pending.isEmpty) return;
    // 等首帧渲染后再启动网络协程，避免启动阶段互相抢资源
    Timer(const Duration(milliseconds: 1200), () {
      for (final task in pending) {
        if (task.detached || task.status != TaskStatus.paused) continue;
        resumeTask(task);
      }
      showHint('已恢复 ${pending.length} 个未完成任务，正在继续下载');
    });
  }

  late final HlsDownloader _downloader;
  final DownloadStore _store = DownloadStore();

  final List<DownloadTask> _tasks = [];

  /// 没有任何标签挂上时的兜底嗅探状态。
  ///
  /// 0.8.0：主界面也是标签，嗅探只有一份口径——读**活动标签**的 store。
  /// 这个 `_mainStore` 不再是“主界面那一份”，只在 `BrowserHost` 里一个 session
  /// 都没挂上时（例如启动头一帧）兜底，正常情况下永远读不到。
  final SniffStore _fallbackStore = SniffStore(label: 'fallback');
  final BrowserHost _browserHost = BrowserHost();

  /// 当前活动标签的嗅探状态（0.8.0）。
  ///
  /// 0.7.x 时主界面有一份自己的 `_mainStore`，标签页各有各的；
  /// 主界面变成标签后“当前页面”只有一个，就是活动标签。
  SniffStore get _mainStore => _browserHost.active?.store ?? _fallbackStore;

  SniffStore get mainSessionStore => _mainStore;
  BrowserHost get browserHost => _browserHost;

  Timer? _persistTimer;

  /// 任务状态落盘（合并 600ms 内的多次变化，避免每个分片都写一次文件）。
  ///
  /// 已经排队就不再重置：分片回调每秒上百次，反复 cancel + 新建 Timer
  /// 除了多出一堆临时对象什么也换不来——首尾各一次落盘就够了。
  void _schedulePersist() {
    if (_persistTimer != null) return;
    _persistTimer = Timer(const Duration(milliseconds: 600), _persistNow);
  }

  /// 进度通知合并窗口。
  ///
  /// 下载器是按“网络分片”回调的，一个 4 连接的任务轻松每秒上百次；
  /// 每来一次就 `notifyListeners()`，会让挂在同一个 provider 上的整棵树
  /// ——包括 `IndexedStack` 里根本没显示的文件页——每秒重建上百次，
  /// 表现就是“边下边播时网页滑动发涩”。这里压到最多 8 次/秒，
  /// 状态切换（开始 / 合并 / 完成 / 失败）仍走即时通知，不受影响。
  static const Duration _progressNotifyGap = Duration(milliseconds: 120);
  Timer? _progressTimer;

  void _notifyProgress() {
    if (_disposed || _progressTimer != null) return;
    _progressTimer = Timer(_progressNotifyGap, () {
      _progressTimer = null;
      if (_disposed) return;
      notifyListeners();
    });
  }

  void _persistNow() {
    _persistTimer?.cancel();
    _persistTimer = null;
    unawaited(_store.save(_tasks));
  }

  // ---- 下载完成通知 ----
  //
  // 一批完成 / 失败合并成一条：下载是并发的，几个任务常在几秒内前后脚结束，
  // 一条一个通知等于把通知栏刷满，还盖住用户真正在看的东西。
  int _noticeDone = 0;
  int _noticeFailed = 0;
  Timer? _noticeTimer;
  bool _foreground = true;

  void _queueDownloadNotice({required bool ok}) {
    if (ok) {
      _noticeDone++;
    } else {
      _noticeFailed++;
    }
    if (_noticeTimer != null) return;
    _noticeTimer = Timer(const Duration(milliseconds: 1500), () {
      _noticeTimer = null;
      _flushDownloadNotice();
    });
  }

  void _flushDownloadNotice() {
    final done = _noticeDone;
    final failed = _noticeFailed;
    _noticeDone = 0;
    _noticeFailed = 0;
    if (done == 0 && failed == 0) return;
    // 全部完成且人就停在应用里：文件页已经在刷新，再弹一条通知只是噪音
    final busy = _tasks.any((t) => !t.status.isFinished);
    if (_foreground && !busy) return;
    unawaited(DownloadNotify.instance.notifyBatch(done: done, failed: failed));
  }

  // ---- 下载调度：并发上限 / 仅 Wi-Fi / 失败自动重试 ----
  bool _pumping = false;
  bool _pumpAgain = false;
  Timer? _wifiTimer;
  Timer? _retryTimer;
  bool? _wifiValue;
  DateTime _wifiCheckedAt = DateTime.fromMillisecondsSinceEpoch(0);
  int? _lastDownloadConcurrency;
  bool? _lastWifiOnly;
  int? _lastDownloadRetries;

  int get _concurrency => (downloadConcurrency?.call() ?? 2).clamp(1, 3);
  bool get _wifiOnly => wifiOnly?.call() ?? false;
  int get _retryLimit => (downloadRetries?.call() ?? 1).clamp(0, 3);

  void _onDownloadSettingsChanged() {
    if (_disposed) return;
    final concurrency = _concurrency;
    final wifiOnlyNow = _wifiOnly;
    final retryLimit = _retryLimit;
    if (concurrency == _lastDownloadConcurrency &&
        wifiOnlyNow == _lastWifiOnly &&
        retryLimit == _lastDownloadRetries) {
      return;
    }
    final wifiChanged = wifiOnlyNow != _lastWifiOnly;
    _lastDownloadConcurrency = concurrency;
    _lastWifiOnly = wifiOnlyNow;
    _lastDownloadRetries = retryLimit;
    if (wifiChanged) {
      _wifiValue = null;
      _wifiCheckedAt = DateTime.fromMillisecondsSinceEpoch(0);
    }
    refreshDownloadSchedule();
  }

  /// 下载并发、仅 Wi-Fi 或重试次数变化后立即重新调度排队任务。
  void refreshDownloadSchedule() {
    if (_disposed) return;
    if (!_wifiOnly) {
      _wifiTimer?.cancel();
      _wifiTimer = null;
    }
    unawaited(_pump());
  }

  Future<bool> _isOnWifi({bool force = false}) async {
    final fresh =
        DateTime.now().difference(_wifiCheckedAt) < const Duration(seconds: 8);
    if (!force && _wifiValue != null && fresh) return _wifiValue!;
    final value = await NetworkStatus.isWifi();
    _wifiValue = value;
    _wifiCheckedAt = DateTime.now();
    return value;
  }

  DownloadTask? _nextQueued() {
    final now = DateTime.now();
    // 列表是“新任务在前”，倒序即先来先下
    for (final task in _tasks.reversed) {
      if (task.detached || task.status != TaskStatus.queued) continue;
      if (_running.containsKey(task.id)) continue;
      final at = task.retryAt;
      if (at != null && at.isAfter(now)) continue;
      return task;
    }
    return null;
  }

  /// 调度循环：把排队任务按并发上限放进运行槽位
  Future<void> _pump() async {
    if (_pumping) {
      // 在探测网络/准备任务期间设置或队列又变了：收尾后再跑一轮。
      _pumpAgain = true;
      return;
    }
    _pumping = true;
    try {
      do {
        _pumpAgain = false;
        if (!_wifiOnly) {
          _wifiTimer?.cancel();
          _wifiTimer = null;
        }
        while (!_disposed && _running.length < _concurrency) {
          final task = _nextQueued();
          if (task == null) break;
          if (_wifiOnly) {
            final onWifi = await _isOnWifi();
            if (_disposed) return;
            if (!_wifiOnly) continue;
            if (!onWifi) {
              logD('Download', 'waiting for wifi: ${task.id}');
              _armWifiTimer();
              break;
            }
          }
          // 探测网络期间任务可能被暂停 / 删除，不能再把它塞进运行槽。
          if (task.detached ||
              task.status != TaskStatus.queued ||
              _running.containsKey(task.id)) {
            continue;
          }
          task.retryAt = null;
          _running[task.id] = _runTask(
            task,
            resume: task.bytes > 0 || task.doneSegments > 0,
          );
          notifyListeners();
        }
      } while (!_disposed && _pumpAgain);
    } finally {
      _pumping = false;
    }
    if (!_disposed) _armRetryTimer();
  }

  /// 仅 Wi-Fi 时被挡住：隔一会儿重新探测网络，连上 Wi-Fi 后自动继续
  void _armWifiTimer() {
    if (_wifiTimer?.isActive ?? false) return;
    _wifiTimer = Timer(const Duration(seconds: 6), () {
      _wifiTimer = null;
      _wifiValue = null; // 强制重新探测
      unawaited(_pump());
    });
  }

  /// 有任务处于“重试冷却”时，到点再调度一次
  void _armRetryTimer() {
    DateTime? earliest;
    for (final t in _tasks) {
      final at = t.retryAt;
      if (at == null || t.status != TaskStatus.queued) continue;
      if (earliest == null || at.isBefore(earliest)) earliest = at;
    }
    _retryTimer?.cancel();
    if (earliest == null) return;
    final delay = earliest.difference(DateTime.now());
    _retryTimer = Timer(
      delay.isNegative ? Duration.zero : delay,
      () => unawaited(_pump()),
    );
  }

  /// 失败后按设置自动重试：退避 2s / 4s / 6s，次数用尽就保持失败态
  void _scheduleRetryIfNeeded(DownloadTask task) {
    if (task.detached) return;
    if (task.status == TaskStatus.done) {
      task.retryCount = 0;
      return;
    }
    if (task.status != TaskStatus.failed) return;
    if (task.retryCount >= _retryLimit) return;
    task.retryCount++;
    task.error = null;
    task.status = TaskStatus.queued;
    final seconds = 2 * task.retryCount;
    task.retryAt = DateTime.now().add(Duration(seconds: seconds));
    logW('Download', 'retry ${task.id} #${task.retryCount} in ${seconds}s');
    notifyListeners();
  }

  // ---- 统一的轻提示（替代散落的 SnackBar）：可自动消失、可点 ×、可带一个动作 ----
  String? _hint;
  int _hintToken = 0;
  String? _hintAction;
  VoidCallback? _hintActionTap;
  Duration _hintDuration = const Duration(milliseconds: 1600);

  String? get hint => _hint;
  int get hintToken => _hintToken;
  String? get hintAction => _hintAction;
  VoidCallback? get hintActionTap => _hintActionTap;
  Duration get hintDuration => _hintDuration;

  /// 轻提示：默认 1.6 秒自动消失，可点 × 立即关闭。
  /// 带 [actionLabel] 时停留更久一点，方便用户点到动作。
  void showToast(
    String text, {
    String? actionLabel,
    VoidCallback? onAction,
    Duration? duration,
  }) {
    _hint = text;
    _hintAction = actionLabel;
    _hintActionTap = onAction;
    _hintDuration = duration ??
        (actionLabel == null
            ? const Duration(milliseconds: 1600)
            : const Duration(milliseconds: 2600));
    _hintToken++;
    logD('Toast', text);
    notifyListeners();
  }

  /// 兼容旧调用
  void showHint(String text) => showToast(text);

  /// 错误提示：除了展示原因，附带“复制”动作，方便把完整错误贴出来。
  void showError(String message, {Object? detail, Duration? duration}) {
    final full = detail == null ? message : '$message\n$detail';
    showToast(
      message,
      actionLabel: '复制',
      duration: duration ?? const Duration(seconds: 4),
      onAction: () {
        Clipboard.setData(ClipboardData(text: full));
      },
    );
  }

  void clearHint(int token) {
    if (token != _hintToken) return; // 已有更新的提示，不要误清
    if (_hint == null) return;
    _hint = null;
    _hintAction = null;
    _hintActionTap = null;
    notifyListeners();
  }

  // ---- 浮层拖动位置 ----
  /// null 表示使用默认底部位置；拖动后固定到该左上角坐标
  Offset? _playerOffset;
  Offset? get playerOffset => _playerOffset;

  void setPlayerOffset(Offset offset) {
    _playerOffset = offset;
    notifyListeners();
    savePlayerOffset?.call(offset);
  }

  // ---- 下载目录里的文件（视频 / 音频 / 图片 / 文档 / 压缩包 / 其他） ----
  List<LocalFile> _localFiles = <LocalFile>[];
  List<LocalFile> get localFiles => List.unmodifiable(_localFiles);

  /// 扫描序号：下载完成、转换结束、清理任务、切回页面都会触发重扫。
  /// 只接受最新一次的结果，避免慢的旧扫描把列表回退成“文件还没出现”的快照。
  int _scanSeq = 0;
  bool _disposed = false;

  /// 文件列表版本号。每次扫描结果落地都会变，界面据此用 `select` 精准订阅，
  /// 不再因为“下载进度跳了一下”把整张文件列表跟着重建。
  int get filesRevision => _scanSeq;

  /// 上次扫描是否不完整（目录枚举或读取出错）。此时保留旧列表，
  /// 不让“部分结果”把已经显示出来的文件抹掉，并由界面给出提示。
  bool _lastScanIncomplete = false;
  bool get lastScanIncomplete => _lastScanIncomplete;

  bool _trashPurged = false;

  Future<void> refreshLocalFiles({bool filesChanged = false}) async {
    // 下载完成、改名、删除这类真改了磁盘的操作，把全盘索引标记为过期：
    // 下次进“全部文件”会重扫一次，而不是等到 10 分钟的 TTL 兜底。
    // 单纯切视图调用时不要置脏——那会变成“每次切页都重扫”。
    if (filesChanged) FileIndex.instance.markDirty();
    // 每次进程生命周期里清一次过期回收站：删除先落 .trash，保留 7 天
    if (!_trashPurged) {
      _trashPurged = true;
      unawaited(FileTrash.purgeExpired());
    }
    final seq = ++_scanSeq;
    final scan = await scanLocalFilesDetailed();
    if (_disposed || seq != _scanSeq) return;
    if (!scan.complete) {
      _lastScanIncomplete = true;
      logW('Files', 'scan incomplete: ${scan.errors} item(s) unreadable');
      notifyListeners();
      return;
    }
    _lastScanIncomplete = false;
    _localFiles = scan.files;
    notifyListeners();
  }

  /// 清理孤儿分片目录：保留所有未结束任务的目录，
  /// 其余（崩溃强杀、旧版本残留）全部删除，返回目录数与释放字节数。
  Future<({int dirs, int bytes})> cleanupStaleParts() async {
    final active = <String>{
      for (final task in _tasks)
        if (!task.detached && !task.status.isFinished) task.id,
    };
    return _downloader.cleanupStaleParts(active);
  }

  // ---- 下载文件管理：文件、任务、进度记忆、收藏、列表一次性同步 ----

  /// 重命名成品文件，返回新路径；任务引用与所有派生数据同步更新。
  Future<String> renameDownloadedFile(String path, String newName) async {
    final next = await FileManager.rename(path, newName);
    if (next == path) return path;
    for (final task in _tasks) {
      if (task.filePath == path) task.filePath = next;
      if (task.mp4Path == path) task.mp4Path = next;
    }
    await _syncFileSideStores(path, next);
    _closePlayerIfPlaying(path);
    await refreshLocalFiles(filesChanged: true);
    _persistNow();
    return next;
  }

  /// 删除单个成品文件（文件管理面板的单条操作）。
  Future<List<String>> deleteDownloadedFile(String path) =>
      deleteDownloadedFiles(<String>[path]);

  /// 批量删除（文件管理多选）：文件、任务引用、进度记忆、收藏与列表
  /// 一次性同步；单个文件失败不阻塞其余文件，最后把第一个错误抛给界面。
  ///
  /// 文件先移进回收站（`<下载目录>/.trash/`，保留 7 天），返回回收站路径，
  /// 界面据此提供“撤销”。只有回收站搬不动时才退回硬删——宁可少一次撤销，
  /// 也不能让“删除”点了没反应。
  Future<List<String>> deleteDownloadedFiles(Iterable<String> paths) async {
    final targets = paths.where((e) => e.trim().isNotEmpty).toSet().toList();
    if (targets.isEmpty) return <String>[];
    final trashed = <String>[];

    FileManagerException? firstError;
    for (final path in targets) {
      final moved = await FileTrash.moveToTrash(path);
      if (moved != null) {
        trashed.add(moved);
      } else {
        // 回收站搬不动（跨卷、权限、文件已不在）：退回原来的硬删路径
        try {
          await FileManager.delete(path);
        } on FileManagerException catch (e) {
          firstError ??= e;
          continue;
        }
      }
      // 若某个已完成任务因此没有任何文件，则一并移除，
      // 避免留下“已完成 / 可播放”但文件不存在的状态不一致条目。
      final orphan = <DownloadTask>[];
      for (final task in _tasks) {
        if (task.filePath == path) task.filePath = null;
        if (task.mp4Path == path) {
          task.mp4Path = null;
          task.conversion = ConversionState.idle;
          task.conversionError = null;
          task.mp4Info = null;
        }
        if (task.status == TaskStatus.done &&
            task.filePath == null &&
            task.mp4Path == null) {
          task.detached = true;
          task.cancelRequested = true;
          orphan.add(task);
        }
      }
      for (final task in orphan) {
        _tasks.remove(task);
      }
      await _syncFileSideStores(path, null);
      _closePlayerIfPlaying(path);
    }
    await refreshLocalFiles(filesChanged: true);
    _persistNow();
    if (firstError != null) throw firstError;
    return trashed;
  }

  /// 撤销删除：把回收站里的条目还原回下载目录。
  Future<int> restoreFromTrash(Iterable<String> trashPaths) async {
    var restored = 0;
    for (final path in trashPaths) {
      final back = await FileTrash.restore(path);
      if (back != null) restored++;
    }
    if (restored > 0) await refreshLocalFiles(filesChanged: true);
    return restored;
  }

  String _retargetUnder(String path, String fromDir, String toDir) =>
      '$toDir${path.substring(trimDirPath(fromDir).length)}';

  /// 文件夹重命名 / 移动后：任务、本地续播、收藏与正在播放的本地地址同步改写
  Future<void> noteFolderMoved({
    required String fromDir,
    required String toDir,
  }) async {
    final from = trimDirPath(fromDir);
    final to = trimDirPath(toDir);
    if (sameDirPath(from, to)) return;
    for (final task in _tasks) {
      final f = task.filePath;
      if (f != null && isUnderDir(trimDirPath(f), from)) {
        task.filePath = _retargetUnder(trimDirPath(f), from, to);
      }
      final m = task.mp4Path;
      if (m != null && isUnderDir(trimDirPath(m), from)) {
        task.mp4Path = _retargetUnder(trimDirPath(m), from, to);
      }
    }
    await PlaybackMemory().retargetFolder(fromDir: from, toDir: to);
    await FavoritesStore().retargetFolder(fromDir: from, toDir: to);
    await VideoCategoryStore.instance.retargetFolder(from, to);
    await AlbumStore.instance.retargetFolder(from, to);
    _closePlayerIfUnder(from);
    await refreshLocalFiles(filesChanged: true);
    _persistNow();
  }

  /// 文件夹已移入回收站：清掉任务引用、本地续播 / 收藏并刷新列表（文件系统已由调用方搬走）
  Future<void> noteFolderTrashed(String dir) async {
    final from = trimDirPath(dir);
    final orphan = <DownloadTask>[];
    for (final task in _tasks) {
      var touched = false;
      final f = task.filePath;
      if (f != null && isUnderDir(trimDirPath(f), from)) {
        task.filePath = null;
        touched = true;
      }
      final m = task.mp4Path;
      if (m != null && isUnderDir(trimDirPath(m), from)) {
        task.mp4Path = null;
        task.conversion = ConversionState.idle;
        task.conversionError = null;
        task.mp4Info = null;
        touched = true;
      }
      if (touched &&
          task.status == TaskStatus.done &&
          task.filePath == null &&
          task.mp4Path == null) {
        task.detached = true;
        task.cancelRequested = true;
        orphan.add(task);
      }
    }
    for (final task in orphan) {
      _tasks.remove(task);
    }
    await PlaybackMemory().removeFolder(from);
    await FavoritesStore().removeFolder(from);
    await VideoCategoryStore.instance.removeFolder(from);
    await AlbumStore.instance.removeFolder(from);
    _closePlayerIfUnder(from);
    await refreshLocalFiles(filesChanged: true);
    _persistNow();
  }

  /// 相册批量移动完成后同步任务引用、续播 / 收藏 / 视频分类 / 相册标记（磁盘已由调用方搬完）
  Future<void> noteFilesMoved(List<PhotoMovePair> moves) async {
    if (moves.isEmpty) return;
    final mapping = <String, String>{
      for (final p in moves) p.from: p.to,
    };
    for (final task in _tasks) {
      final f = task.filePath;
      if (f != null && mapping.containsKey(f)) task.filePath = mapping[f];
      final m = task.mp4Path;
      if (m != null && mapping.containsKey(m)) task.mp4Path = mapping[m];
    }
    for (final pair in moves) {
      await _syncFileSideStores(pair.from, pair.to);
      _closePlayerIfPlaying(pair.from);
    }
    await refreshLocalFiles(filesChanged: true);
    _persistNow();
  }

  Future<void> _syncFileSideStores(String oldPath, String? nextPath) async {
    final memory = PlaybackMemory();
    final record = await memory.get('file:$oldPath');
    if (record != null) {
      await memory.remove('file:$oldPath');
      if (nextPath != null) {
        await memory.save(PlaybackRecord(
          key: 'file:$nextPath',
          url: nextPath,
          title: _baseName(nextPath),
          positionMs: record.positionMs,
          durationMs: record.durationMs,
          speed: record.speed,
          updatedAt: record.updatedAt,
          local: true,
          referer: record.referer,
          customHeaders: record.customHeaders,
          formatHint: record.formatHint,
        ));
      }
    }
    final favorites = FavoritesStore();
    if (nextPath == null) {
      await favorites.removeUrl(oldPath);
    } else {
      await favorites.retarget(oldPath, nextPath, _baseName(nextPath));
    }
    await VideoCategoryStore.instance.retargetFile(oldPath, nextPath);
    await AlbumStore.instance.retargetFile(oldPath, nextPath);
  }

  String _baseName(String path) {
    final name = path.split(RegExp(r'[/\\]')).last;
    final dot = name.lastIndexOf('.');
    return dot > 0 ? name.substring(0, dot) : name;
  }

  void _closePlayerIfPlaying(String path) {
    final current = _player;
    if (current != null && current.local && current.url == path) {
      // 正在播放的文件已被改名/删除，关闭浮层避免指向失效地址
      _player = null;
      _playerMode = PlayerMode.panel;
    }
  }

  void _closePlayerIfUnder(String dir) {
    final current = _player;
    if (current != null &&
        current.local &&
        isUnderDir(trimDirPath(current.url), trimDirPath(dir))) {
      _player = null;
      _playerMode = PlayerMode.panel;
    }
  }

  /// 每个任务正在执行的下载协程，用于“继续”前等待旧协程彻底退出
  final Map<String, Future<void>> _running = <String, Future<void>>{};

  List<SniffedMedia> get sniffed => _mainStore.items;
  List<DownloadTask> get tasks => List.unmodifiable(_tasks);

  /// 给 `context.select` 用的标量口径。
  ///
  /// 上面两个 getter 每次调用都会 `List.unmodifiable` 拷一份，
  /// 而 select 的 selector 在**每次通知**上都会执行；下载进度高频通知时，
  /// 这点拷贝会变成每秒上百次的临时分配。要读数量就直说，别为了一个长度拷整张表。
  int get sniffedCount => _mainStore.count;
  int get taskCount => _tasks.length;

  /// 未结束任务数（排队 / 解析 / 下载 / 合并 / 暂停），供顶栏下载图标徽标用。
  int get unfinishedTaskCount =>
      _tasks.where((t) => !t.status.isFinished).length;
  bool get hasUnfinishedTasks => unfinishedTaskCount > 0;

  SniffedMedia? get latest => _mainStore.latest;
  String? get selectedUrl => _mainStore.selectedUrl;

  int get activeCount => _tasks.where((t) => t.status.isActive).length;

  // ---- Nerelict 浮层：不跳转路由，保持当前页面不变 ----
  PlayerRequest? _player;
  PlayerRequest? get player => _player;

  PlayerMode _playerMode = PlayerMode.panel;
  PlayerMode get playerMode => _playerMode;

  void setPlayerMode(PlayerMode mode) {
    if (_playerMode == mode) return;
    logD('Player', 'mode -> ${mode.name}');
    _playerMode = mode;
    notifyListeners();
  }

  /// 是否正处在系统画中画（PiP）窗口里。
  ///
  /// 由原生 `onPictureInPictureModeChanged` 回报。PiP 时整个 Activity 被缩成
  /// 一个小窗口，界面必须只剩播放画面——否则用户看到的是“缩小的浏览器”。
  bool _pipActive = false;
  bool get pipActive => _pipActive;

  void setPipActive(bool value) {
    if (_pipActive == value) return;
    logD('Player', 'pip -> $value');
    _pipActive = value;
    notifyListeners();
  }

  /// 播放列表（0.9.3）：只存本次会话的临时队列，不落盘。
  final Playlist _playlist = Playlist();
  Playlist get playlist => _playlist;

  /// 队列里还有下一条（自动连播与“下一个”按钮都看它）。
  bool get playlistHasNext => _playlist.hasNext;

  /// 已经是第一条（首条时“上一个”该禁用）。
  bool get playlistHasPrev => _playlist.hasPrev;

  /// 已经到了队列末尾（末条时“下一个”该禁用）。
  bool get playlistAtEnd => _playlist.length > 0 && !_playlist.hasNext;

  /// 当前是不是“在播队列里的某一条”。只有多条目时才让 UI 显示上/下一集。
  bool get playlistActive =>
      _playlist.length > 1 && _playlist.current?.url == _player?.url;

  void _setPlayer(PlayerRequest request) {
    _player = request;
    _playerMode = PlayerMode.panel;
    notifyListeners();
  }

  String? _playlistRelaySessionId;

  PlayerRequest _requestOf(PlaylistItem item, {String? relaySessionId}) =>
      PlayerRequest(
        url: item.url,
        title: item.title,
        referer: item.referer,
        headers: item.headers,
        headersByOrigin: item.headersByOrigin,
        credentialsByOrigin: item.credentialsByOrigin,
        formatHint: item.formatHint,
        ephemeralHeaders: item.ephemeralHeaders,
        relaySessionId: relaySessionId ?? item.relaySessionId,
      );

  /// 用一批条目开一个播放列表，从 [startAt] 开始放（0.9.3）。
  ///
  /// 返回建队后的条数；0 表示没建起来（空列表 / 全被过滤），调用方据此提示。
  int playPlaylist(
    List<PlaylistItem> items, {
    int startAt = 0,
    String? relaySessionId,
  }) {
    _playlist.replaceAll(items, startAt: startAt);
    final current = _playlist.current;
    if (current == null) return 0;
    _playlistRelaySessionId = relaySessionId;
    _setPlayer(_requestOf(current, relaySessionId: relaySessionId));
    return _playlist.length;
  }

  /// 下一集：跨过队列末尾返回 false，不环绕。
  bool playNextInPlaylist() {
    final item = _playlist.next();
    if (item == null) return false;
    _setPlayer(
      _requestOf(item, relaySessionId: _playlistRelaySessionId),
    );
    return true;
  }

  /// 上一集：已在开头返回 false。
  bool playPrevInPlaylist() {
    final item = _playlist.prev();
    if (item == null) return false;
    _setPlayer(
      _requestOf(item, relaySessionId: _playlistRelaySessionId),
    );
    return true;
  }

  void openPlayer({
    required String url,
    String title = '',
    String? referer,
    bool local = false,
    Map<String, String> headers = const <String, String>{},
    Map<String, Map<String, String>> headersByOrigin =
        const <String, Map<String, String>>{},
    Map<String, String> credentialsByOrigin = const <String, String>{},
    MediaFormatHint? formatHint,
    bool ephemeralHeaders = false,
    String? relaySessionId,
  }) {
    // 单点一条就把队列丢掉：留着它会让人以为“下一集”还能用，
    // 而用户此刻的意图明显只是看这一条。
    _playlist.clear();
    _playlistRelaySessionId = null;
    _player = PlayerRequest(
      url: url,
      title: title,
      referer: referer,
      local: local,
      headers: headers,
      headersByOrigin: headersByOrigin,
      credentialsByOrigin: credentialsByOrigin,
      formatHint: formatHint,
      ephemeralHeaders: ephemeralHeaders,
      relaySessionId: relaySessionId,
    );
    _playerMode = PlayerMode.panel;
    notifyListeners();
  }

  /// 下载页 / 历史页的“继续观看”：从进度记忆恢复一次播放。
  void resumePlayback({
    required String url,
    String title = '',
    String? referer,
    bool local = false,
    Map<String, String> headers = const <String, String>{},
    Map<String, Map<String, String>> headersByOrigin =
        const <String, Map<String, String>>{},
    Map<String, String> credentialsByOrigin = const <String, String>{},
    MediaFormatHint? formatHint,
    bool ephemeralHeaders = false,
    String? relaySessionId,
  }) =>
      openPlayer(
        url: url,
        title: title,
        referer: referer,
        local: local,
        headers: headers,
        headersByOrigin: headersByOrigin,
        credentialsByOrigin: credentialsByOrigin,
        formatHint: formatHint,
        ephemeralHeaders: ephemeralHeaders,
        relaySessionId: relaySessionId,
      );

  void closePlayer() {
    if (_player == null && _playerMode == PlayerMode.panel) return;
    logD('Player', 'close (mode=${_playerMode.name})');
    _player = null;
    _playerMode = PlayerMode.panel;
    _playlist.clear();
    _playlistRelaySessionId = null;
    // 关掉播放后画中画没有意义：不重置这个标记，整个界面会一直是“只剩视频”。
    _pipActive = false;
    notifyListeners();
  }

  // ---- 返回键分发 ----
  //
  // 页面各自注册拦截器（浏览器处理网页回退，下载页先收筛选），
  // 由 HomeScreen 统一按“播放器 → 当前标签页 → 页面拦截器 → 双击退出”的顺序处理，
  // 避免多个 PopScope 争抢返回事件。
  final List<Future<bool> Function()> _backInterceptors =
      <Future<bool> Function()>[];

  void addBackInterceptor(Future<bool> Function() interceptor) {
    if (!_backInterceptors.contains(interceptor)) {
      _backInterceptors.add(interceptor);
    }
  }

  void removeBackInterceptor(Future<bool> Function() interceptor) {
    _backInterceptors.remove(interceptor);
  }

  /// 依次询问页面能否消费返回；返回 true 表示已处理。
  Future<bool> handleBack() async {
    for (final interceptor in _backInterceptors.reversed.toList()) {
      if (await interceptor()) return true;
    }
    return false;
  }

  /// 离开浏览器去别的页面（文件 / 设置 / 标签页）之前调用。
  ///
  /// 0.7.0 起没有底部导航，文件与设置是 push 出来的路由：浮层 / 全屏 / 迷你播放器
  /// 都挂在全局 `_PlayerLayer` 上，与浏览器是否可见无关，所以离开时只清本页嗅探数据，
  /// 播放会话与进度必须保留——否则从浏览器进文件页会把正在播放的视频直接销毁。
  void enterSubPage() {
    logD(
        'Page',
        'enter sub page (mode=${_playerMode.name}, '
            'player=${_player != null})');
    resetPageResources(keepPlayer: true);
  }

  /// 选中某个资源（播放 / 统一下载前调用），离开页面时自动清空
  void selectResource(String url) {
    if (_mainStore.selectedUrl == url) return;
    _mainStore.select(url);
    notifyListeners();
  }

  /// 离开当前网页 / 页面卸载时调用，避免上一页数据残留到后续页面。
  ///
  /// [keepPlayer] 为 true 时保留当前播放会话——**只有“切底部页面”这种
  /// 页面没被卸载的场景才用它**（0.7.4 起文件 / 设置已经是路由，
  /// 所以实际上只剩 `enterSubPage` 一处）。
  ///
  /// **小窗不再受特殊保护**（0.7.4）：用户明确要求“退出该网页时应自动关掉”，
  /// 小窗也是“这一页的播放”，退网页就该一起收掉，不然首页上挂着一个
  /// 第一页的小窗，谁也不知道它在放什么。
  void resetPageResources({bool notify = true, bool keepPlayer = false}) {
    _resetPageData(keepPlayer: keepPlayer);
    if (notify) notifyListeners();
  }

  void _resetPageData({bool keepPlayer = false}) {
    // 只清主界面这一份：多窗口的列表属于各自的 session，不受影响
    _mainStore.resetPage();
    if (keepPlayer) {
      logD('Page', 'reset kept player (mode=${_playerMode.name})');
      return;
    }
    logD('Page', 'reset closed player');
    _player = null;
    _playerMode = PlayerMode.panel;
    _playlist.clear();
  }

  // 0.8.6：原 `notifySniffUpdated()` 已删除。
  // 它没有调用点，注释里的“让 UI 重算面板与角标”实际上靠两条作用域化链路完成：
  // 切换器听 `_hostTicker`，嗅探面板听 `Listenable.merge([AppState, _hostTicker])`。
  // 如果接上它，每条嗅探都会触发一次整棵 `AppState` 重建（一页能冒出几十条），
  // 与 `files_tab` 那次“8Hz 重建”是同一个坑——不要再加回来。

  // ---- 点击捕获：识别“点开才加载”的浮层播放器 ----
  //
  // 页面脚本只在归因窗口内上报，所以这里几乎不会收到无关消息。
  // 命中 m3u8 / 分片时并入同一个资源列表（被动嗅探先建好的项会被原地补标记）；
  // mp4 直链不并入列表，避免和 HLS 的下载链路混在一起，但仍会返回给 UI
  // 用于弹出“浮层视频已捕获”浮标。
  ClickSniffEvent? get lastClick => _mainStore.lastClick;

  /// 跨域 iframe 播放器地址：读不到内容，只能提供“打开它继续嗅探”的入口
  List<ClickSniffEvent> get clickHints => _mainStore.hints;

  int get clickSession => _mainStore.clickSession;

  /// 主界面的点击捕获：解析与归因在 [SniffStore]，这里通知 UI。
  ///
  /// `blank` / `attach` 已由 `BrowserSession` 在进状态机之前分走，
  /// 不会走到这里——否则一次“开新窗口”会把资源列表也改掉。
  void clearClickHints() {
    if (_mainStore.hints.isEmpty) return;
    _mainStore.clearHints();
    notifyListeners();
  }

  void clearSniffed() {
    _mainStore.clear();
    _mainStore.resetPage();
    notifyListeners();
  }

  void dismissBanner() {
    if (_mainStore.latest == null) return;
    _mainStore.dismissBanner();
    notifyListeners();
  }

  /// 从嗅探结果或手动输入发起下载
  DownloadTask startDownload({
    required String url,
    String? title,
    String? referer,
    List<String>? segments,
    String? variantKey,
    String? variantLabel,
    Map<String, String> headers = const <String, String>{},
    Map<String, Map<String, String>> headersByOrigin =
        const <String, Map<String, String>>{},
    Map<String, String> credentialsByOrigin = const <String, String>{},
  }) {
    final task = DownloadTask(
      id: DownloadTask.newId(),
      url: url,
      title: (title == null || title.trim().isEmpty) ? 'video' : title.trim(),
    )
      ..referer = referer
      ..segments = segments
      ..variantKey = variantKey
      ..variant = variantLabel
      ..requestHeaders = HeaderPolicy.sanitize(headers)
      ..headersByOrigin = HeaderPolicy.sanitizeByOrigin(headersByOrigin)
      ..credentialsByOrigin =
          HeaderPolicy.sanitizeCredentialsByOrigin(credentialsByOrigin);

    _tasks.insert(0, task);
    logD('Download', 'enqueue ${task.id} ${task.url}');
    // Android 13+ 的通知权限在第一次下载时申请：早于用户真正会用到通知的时刻
    // 去弹权限框，只会被顺手拒绝。
    unawaited(DownloadNotify.instance.ensurePermission());
    if (task.requestHeaders.isNotEmpty) {
      logD('Download', 'pass ${task.requestHeaders.length} auth headers');
    }
    if (task.headersByOrigin.isNotEmpty) {
      logD(
        'Download',
        'pass ${task.headersByOrigin.length} origin header sets '
            '(primaryOrigin=${canonicalOriginKey(task.url)})',
      );
    }
    notifyListeners();
    _persistNow();

    unawaited(_pump());
    return task;
  }

  /// 下载前探测主播放列表：有几档清晰度、音轨是否独立成流。
  ///
  /// 返回 null 表示不是主播放列表（单码率 / 直链 / 探测失败），
  /// 调用方据此跳过选流直接下载，不打扰用户。
  Future<HlsMasterPlaylist?> probeDownloadOptions(
    String url, {
    String? referer,
    Map<String, String> headers = const <String, String>{},
    Map<String, Map<String, String>> headersByOrigin =
        const <String, Map<String, String>>{},
  }) =>
      _downloader.probeMaster(
        url,
        referer: referer,
        headers: headers,
        headersByOrigin: headersByOrigin,
      );

  Future<void> _runTask(DownloadTask task, {bool resume = false}) async {
    try {
      await _refreshTaskSourceBeforeRun(task);
      var retriedAfterRefresh = false;
      while (true) {
        await _downloader.run(
          task,
          onUpdate: () {
            if (task.detached) return;
            _notifyProgress();
            // 进度落盘做节流：崩溃 / 杀进程后能恢复到最接近的分片位置
            _schedulePersist();
          },
          isCanceled: () => task.cancelRequested,
          resume: resume || retriedAfterRefresh,
        );
        // P0/P2 补位：下载途中才撞上 401/403 时，若来源有取址配方，换成新址
        // 再用续传（保留 .part）重跑一次；不是可刷新来源就保持原失败态。
        if (!retriedAfterRefresh &&
            !task.detached &&
            task.status == TaskStatus.failed &&
            _downloadLooksForbidden(task.error)) {
          final refreshed = await _refreshTaskSource(
            task,
            MediaRefreshReason.forbidden,
          );
          if (refreshed) {
            retriedAfterRefresh = true;
            logD('Download',
                '403 on task ${task.id}, source refreshed, retry once');
            task.error = null;
            task.status = TaskStatus.queued;
            _notifyProgress();
            continue;
          }
        }
        break;
      }
      logD(
          'Download',
          'task ${task.id} -> ${task.status.name}'
              '${task.error == null ? '' : ' err=${task.error}'}');
      if (!task.detached && task.status == TaskStatus.done) {
        if (task.isLive) {
          showToast('直播流只保存了当前播放列表里的片段，可能不是完整视频',
              duration: const Duration(seconds: 4));
        } else if (task.variantNote != null) {
          showToast(task.variantNote!, duration: const Duration(seconds: 4));
        } else if (task.discontinuities > 0) {
          showToast('已下载，但含 ${task.discontinuities} 处片段断点，时间轴可能跳变',
              duration: const Duration(seconds: 4));
        }
        await _autoConvertIfEnabled(task);
        // 原生转换 / 导出都是 await 点，期间用户可能点了“清除已完成”。
        // 任务脱离后立刻收手，不再导出、不再重扫、不再弹提示。
        if (task.detached) return;
        await _exportIfNeeded(task);
        if (task.detached) return;
        await refreshLocalFiles(filesChanged: true);
      }
    } finally {
      _running.remove(task.id);
      _scheduleRetryIfNeeded(task);
      // 通知只在“终态”发：还在等重试的任务既不算完成也不算失败
      if (!task.detached) {
        if (task.status == TaskStatus.done) {
          _queueDownloadNotice(ok: true);
        } else if (task.status == TaskStatus.failed) {
          _queueDownloadNotice(ok: false);
        }
      }
      // 任务收尾要立刻落地：把还排着队的进度通知并掉，只发这一次
      _progressTimer?.cancel();
      _progressTimer = null;
      if (!task.detached) notifyListeners();
      _persistNow();
      unawaited(_pump());
    }
  }

  /// P0：启动 / 续传下载前按站点配方换一次新地址（flashvars / iwara 等）。
  ///
  /// 只对渐进式直链生效（HLS 的主 / 子清单已由下载器按分片续传处理）；失败不拦，
  /// 旧地址仍可尝试，下载器自己的 403 诊断保持原样。
  Future<void> _refreshTaskSourceBeforeRun(DownloadTask task) async {
    await _refreshTaskSource(task, MediaRefreshReason.beforePlayback);
  }

  bool _downloadLooksForbidden(String? error) {
    if (error == null || error.isEmpty) return false;
    return RegExp(r'(?<!\d)(401|403)(?!\d)|forbidden', caseSensitive: false)
        .hasMatch(error);
  }

  /// 返回是否真的换到了不同的新地址；失败 / 无配方返回 false。
  Future<bool> _refreshTaskSource(
    DownloadTask task,
    MediaRefreshReason reason,
  ) async {
    try {
      final uri = Uri.tryParse(task.url);
      if (uri == null) return false;
      final looksProgressive = task.url.contains('v-acctoken') ||
          isIwaraViewUrl(uri) ||
          isDirectMediaUrl(uri);
      final source = MediaSource.parse(
        url: task.url,
        title: task.title,
        referer: task.referer,
        headers: task.requestHeaders,
        originHeaders: task.headersByOrigin,
        formatHint: looksProgressive ? MediaFormatHint.progressive : null,
      );
      if (!MediaUrlRefresher.instance.canRefresh(source)) return false;
      final fresh = await MediaUrlRefresher.instance.refresh(
        source,
        reason: reason,
      );
      if (fresh == null || fresh.url == task.url) return false;
      task.url = fresh.url;
      if (fresh.customHeaders.isNotEmpty) {
        task.requestHeaders = fresh.customHeaders;
      }
      if (fresh.headersByOrigin.isNotEmpty) {
        task.headersByOrigin = fresh.headersByOrigin;
      }
      logD('Download', 'source refreshed (${reason.name}) task=${task.id}');
      _persistNow();
      return true;
    } catch (_) {
      // 取址失败不影响原下载流程
      return false;
    }
  }

  /// 设置里开启“一键转换为 MP4”时：下载完成即刻转封装，
  /// 成功后删除合并出来的视频轨，只保留 MP4。
  ///
  /// 音轨被拆成独立流的任务**必须**合并一次，与开关无关：不合并留下的
  /// 只是“无声视频 + 一条音轨”，不是能直接看的成品。
  Future<void> _autoConvertIfEnabled(DownloadTask task) async {
    if (task.detached) return;
    final mustMux = task.needsAudioMux;
    final enabled = autoConvertMp4?.call() ?? false;
    if (!mustMux && !enabled) return;
    if (!task.canConvert) return;
    await convertToMp4(task, deleteSource: true, automatic: true);
  }

  /// 暂停单个任务：立刻掐断在途请求，保留临时分片与当前进度。
  /// 其他任务的协程持有各自的 CancelToken，互不影响。
  void pauseTask(DownloadTask task) {
    if (!task.status.isActive) return;
    task.pauseRequested = true;
    // 立刻收敛状态：旧协程要等网络请求被中断才退出，在那之前用户点
    // “继续”会因 status 还不是 paused 而被静默忽略，按钮也一直显示暂停。
    task.status = TaskStatus.paused;
    logD('Download', 'pause ${task.id}');
    _downloader.interrupt(task.id);
    notifyListeners();
    _persistNow();
    unawaited(_pump());
  }

  /// 继续单个任务：等旧协程退出后，以续传模式重新跑。
  Future<void> resumeTask(DownloadTask task) async {
    if (task.resumeRequested) return;
    if (task.status != TaskStatus.paused && !task.pauseRequested) return;
    // 等待期间防重入：连续点“继续”只排队一次，避免产生多个续传协程。
    task.resumeRequested = true;
    try {
      final previous = _running[task.id];
      if (previous != null) {
        try {
          await previous;
        } catch (_) {
          // 旧协程收尾失败不应挡住恢复，下面按当前状态决定是否继续
        }
      }
      if (task.detached || task.status != TaskStatus.paused) return;

      task.pauseRequested = false;
      task.cancelRequested = false;
      task.error = null;
      task.status = TaskStatus.queued;
      task.retryAt = null;
      task.retryCount = 0;
      logD('Download', 'resume ${task.id}');
      notifyListeners();
      unawaited(_pump());
    } finally {
      task.resumeRequested = false;
    }
  }

  /// 手动重试失败任务：清理错误与自动重试状态，保留分片继续下载。
  Future<void> retryTask(DownloadTask task) async {
    if (task.resumeRequested || task.status != TaskStatus.failed) return;
    task.resumeRequested = true;
    try {
      final previous = _running[task.id];
      if (previous != null) {
        try {
          await previous;
        } catch (_) {
          // 旧协程收尾失败不应挡住手动重试
        }
      }
      if (task.detached || task.status != TaskStatus.failed) return;

      task.pauseRequested = false;
      task.cancelRequested = false;
      task.error = null;
      task.status = TaskStatus.queued;
      task.retryAt = null;
      task.retryCount = 0;
      logD('Download', 'retry manually ${task.id}');
      notifyListeners();
      _persistNow();
      unawaited(_pump());
    } finally {
      task.resumeRequested = false;
    }
  }

  /// “全部继续”：一次性恢复所有暂停中的任务
  Future<void> resumeAllPaused() async {
    final paused = _tasks.where((t) => t.status == TaskStatus.paused).toList();
    for (final task in paused) {
      await resumeTask(task);
    }
  }

  int get pausedCount =>
      _tasks.where((t) => t.status == TaskStatus.paused).length;

  /// 删除任务：先标记脱离、立刻中断网络并从列表移除，再通知 UI。
  /// 后台协程即使还没结束，也不会再刷新界面或写回状态，因此不会卡住/残留。
  void removeTask(DownloadTask task) {
    task.detached = true;
    task.cancelRequested = true;
    logD('Download', 'remove ${task.id}');
    _downloader.interrupt(task.id);
    unawaited(_downloader.discardParts(task.id));
    _tasks.remove(task);
    notifyListeners();
    _persistNow();
    unawaited(_pump());
  }

  /// 兼容旧调用：正在下载时的“×”也是删除（立即移除任务）
  void cancelTask(DownloadTask task) => removeTask(task);

  void clearFinished() {
    // 已结束任务的后台协程可能还在做“自动转 MP4 / 导出”：先让它们脱离，
    // 否则清理后还会写回已移除任务的状态、弹提示、继续往外部目录导出。
    for (final task in _tasks.where((t) => t.status.isFinished)) {
      task.detached = true;
      task.cancelRequested = true;
    }
    _tasks.removeWhere((t) => t.status.isFinished);
    notifyListeners();
    _persistNow();
    // 清掉任务记录后重扫一次，确保对应的成品立即出现在“文件”列表里
    unawaited(refreshLocalFiles());
    // 顺带清掉这些任务可能遗留的临时分片目录
    unawaited(cleanupStaleParts());
  }

  /// 转封装并校验产物：系统解码器读不出时长/画面时判定失败，
  /// 避免把“转换成功但打不开”的文件交给播放器。
  ///
  /// [audioPath] 非空表示音轨是独立下载的那一条，交给原生侧做双输入归并。
  Future<String> _convertAndVerify(String sourcePath,
      {String? audioPath}) async {
    final path = await Mp4Converter.convert(sourcePath, audioPath: audioPath);
    Map<String, dynamic> info = const <String, dynamic>{};
    try {
      info = await Mp4Converter.info(path);
    } catch (_) {}
    final ms = info['durationMs'];
    final duration = ms is int ? ms : 0;
    final width = info['width'] is int ? info['width'] as int : 0;
    final hasFrame = info['hasFrame'] == true;
    final hasVideo = width > 0 || hasFrame;
    final ok = duration > 0 && (!hasVideo || hasFrame);
    if (!ok) {
      // 产物不可解码：删掉，避免留在下载目录里变成“坏文件”
      try {
        await File(path).delete();
      } catch (_) {}
      throw Exception('转换产物无法解码，请稍后重试或重新下载');
    }
    return path;
  }

  String _describeMp4(Map<String, dynamic> info) {
    final w = info['width'];
    final h = info['height'];
    final ms = info['durationMs'];
    final seconds = (ms is int ? ms : 0) ~/ 1000;
    final parts = <String>[
      if (w is int && w > 0 && h is int && h > 0) '$w×$h',
      if (seconds > 0) '${seconds}s',
      if (info['hasAudio'] == true) '含音轨',
      if (info['hasFrame'] == true) '可解码',
    ];
    return parts.join(' · ');
  }

  /// 转换为 MP4。
  ///
  /// [deleteSource] 为 true 时（下载完成后自动转换）删除 TS 源文件，
  /// 最终只保留一个 MP4；手动转换时源文件保留，可随时重试。
  Future<void> convertToMp4(
    DownloadTask task, {
    bool deleteSource = false,
    bool automatic = false,
  }) async {
    if (task.detached || !canStartConversion(task: task)) return;

    final source = task.filePath;
    if (source == null) return;
    final audioSource = task.audioPath;

    task.conversion = ConversionState.converting;
    task.conversionError = null;
    notifyListeners();
    _persistNow();

    try {
      logD(
          'Convert',
          'start ${task.id} $source'
              '${audioSource == null ? '' : ' + audio'}');
      final path = await _convertAndVerify(source, audioPath: audioSource);
      // 原生转换是 await 点，期间任务可能已被“清除已完成”移除。
      // 此时不再写回状态 / 删源 / 导出 / 弹提示；产物留在下载目录，
      // 用户仍能在“文件”页看到它。
      if (task.detached) return;
      logD('Convert', 'done ${task.id} -> $path');
      task.mp4Path = path;
      task.conversion = ConversionState.done;
      try {
        task.mp4Info = _describeMp4(await Mp4Converter.info(path));
      } catch (_) {
        task.mp4Info = null;
      }

      if (deleteSource) {
        // 自动转换：只留 MP4，删掉合并出的视频轨与独立音轨
        try {
          if (await File(source).exists()) await File(source).delete();
          if (task.filePath == source) task.filePath = null;
          if (audioSource != null) {
            if (await File(audioSource).exists()) {
              await File(audioSource).delete();
            }
            if (task.audioPath == audioSource) task.audioPath = null;
          }
        } catch (_) {
          // 删除失败就保留源文件，不影响 MP4 可用
        }
      }
      await _exportIfNeeded(task, path: path);
      if (task.detached) return;
      await refreshLocalFiles(filesChanged: true);
      if (task.detached) return;
      if (automatic) {
        showHint(deleteSource ? '已自动转换为 MP4，源文件已清理' : '已自动转换为 MP4');
      }
    } catch (e) {
      if (task.detached) return;
      logE('Convert', 'failed ${task.id}', e);
      task.conversion = ConversionState.failed;
      final msg = e.toString().replaceFirst('Exception: ', '');
      task.conversionError =
          msg.length > 120 ? '${msg.substring(0, 120)}…' : msg;
      if (automatic) {
        showError('自动转换为 MP4 失败', detail: msg);
      }
    }
    if (task.detached) return;
    notifyListeners();
    _persistNow();
  }

  /// 下载页“MP4 转换”独立入口：转换下载目录里任意一个 TS 文件。
  /// 返回产物路径；失败时抛出可直接展示的错误信息。
  Future<String> convertLocalFile(
    String path, {
    bool deleteSource = false,
  }) async {
    final out = await _convertAndVerify(path);
    if (deleteSource) {
      try {
        if (await File(path).exists()) await File(path).delete();
      } catch (_) {}
    }
    // 若该文件属于某个任务，同步任务上的转换结果
    for (final task in _tasks) {
      if (task.filePath == path) {
        task.mp4Path = out;
        task.conversion = ConversionState.done;
        task.conversionError = null;
        try {
          task.mp4Info = _describeMp4(await Mp4Converter.info(out));
        } catch (_) {}
        if (deleteSource) task.filePath = null;
      }
    }
    await refreshLocalFiles(filesChanged: true);
    notifyListeners();
    _persistNow();
    return out;
  }

  /// 下载/转换完成后，若用户选了自定义位置，再导出一份。
  /// 应用私有目录里的原件始终保留，保证应用内直接播放可用。
  Future<void> _exportIfNeeded(DownloadTask task, {String? path}) async {
    if (task.detached) return;
    final uri = await resolveExportDir?.call();
    // 读取导出位置也是 await 点，期间任务可能已被清除
    if (task.detached) return;
    final src = path ?? task.filePath;
    // 音轨还没合进画面时先不导出：导出去的是一个没声音的文件，
    // 用户会以为下载坏了。等合并完成再按 MP4 导出。
    if (path == null && task.needsAudioMux) return;
    if (uri == null || uri.isEmpty || src == null) return;
    final name = src.split(Platform.pathSeparator).last;
    final ok = await StorageService.exportFile(uri: uri, path: src, name: name);
    if (!task.detached) {
      task.exported = ok;
      notifyListeners();
    }
  }

  @override
  void dispose() {
    _disposed = true;
    _pumpAgain = false;
    downloadSettings?.removeListener(_onDownloadSettingsChanged);
    _persistTimer?.cancel();
    _progressTimer?.cancel();
    _noticeTimer?.cancel();
    _wifiTimer?.cancel();
    _retryTimer?.cancel();
    _persistNow();
    _lifecycle.dispose();
    // 会话里挂着 controller 的通道，退出前统一清掉嗅探状态
    _browserHost.dispose();
    super.dispose();
  }
}
