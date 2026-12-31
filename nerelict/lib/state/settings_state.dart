import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../models/reduce_motion.dart';
import '../models/theme_mode.dart';
import '../services/file_browser.dart';
import '../services/streaming_proxy.dart';
import '../services/takeover_exceptions.dart';

/// 播放缓存上限的可选档位（MB），设置页与持久化共用。
const List<int> kCacheLimitOptionsMb = <int>[64, 128, 256, 512, 1024];
const int kDefaultCacheLimitMb = 256;

/// 地址栏搜索使用的搜索引擎。
enum SearchEngine { google, bing }

extension SearchEngineX on SearchEngine {
  String get label => switch (this) {
        SearchEngine.google => 'Google',
        SearchEngine.bing => 'Bing',
      };

  String get storageValue => switch (this) {
        SearchEngine.google => 'google',
        SearchEngine.bing => 'bing',
      };

  String searchUrl(String query) {
    final q = Uri.encodeQueryComponent(query);
    return switch (this) {
      SearchEngine.google => 'https://www.google.com/search?q=$q',
      SearchEngine.bing => 'https://www.bing.com/search?q=$q',
    };
  }

  static SearchEngine fromStorage(String? value) =>
      value == 'bing' ? SearchEngine.bing : SearchEngine.google;
}

/// 全局设置：持久化到 SharedPreferences，启动时同步载入避免主题闪烁。
class SettingsState extends ChangeNotifier {
  static const _kLightTheme = 'light_theme'; // 旧版本布尔开关，仅用于迁移
  static const _kThemeMode = 'theme_mode';

  /// 0.11.1：减少动效三态（跟随系统 / 始终减少 / 关闭）
  static const _kReduceMotion = 'reduce_motion';
  static const _kAutoTakeover = 'auto_takeover';
  static const _kClickCapture = 'click_capture';
  static const _kMp4Conversion = 'mp4_conversion';
  static const _kSearchEngine = 'search_engine';

  // 播放器与运行偏好，全部有保守默认值
  static const _kPlayerMediaControls = 'player_media_controls';
  static const _kPlayerAutoResume = 'player_auto_resume';
  static const _kPlayerGestures = 'player_gestures';
  static const _kPlayerBlockPagePopups = 'player_block_page_popups';

  /// 后台悬浮小窗（需要“显示在其他应用上层”权限）
  static const _kPlayerFloatingWindow = 'player_floating_window';
  static const _kPlayerStreamingCache = 'player_streaming_cache';
  static const _kPlayerCacheLimitMb = 'player_cache_limit_mb';
  static const _kPlayerSpeed = 'player_speed';
  static const _kKeepScreenOn = 'keep_screen_on';
  static const _kDownloadConcurrency = 'download_concurrency';
  static const _kWifiOnly = 'download_wifi_only';
  static const _kDownloadRetries = 'download_retries';
  static const _kGestureTipSeen = 'player_gesture_tip_seen';

  /// 文件页的排序选择（0.10.0，切走再回来 / 重启后记住）
  static const _kFilesSortBy = 'files_sort_by';
  static const _kFilesSortDesc = 'files_sort_desc';

  /// 0.10.3：目录管理最近 / 常用与按站点自动接管例外
  static const _kRecentDirs = 'recent_dirs';
  static const _kPinnedDirs = 'pinned_dirs';
  static const _kTakeoverExceptions = 'takeover_exceptions';
  static const int maxRecentDirs = 8;

  /// 用户自选下载位置（SAF 目录树 URI）与友好名称，由 AppState 读取
  static const kDownloadDirUri = 'download_dir_uri';
  static const kDownloadDirName = 'download_dir_name';

  AppThemeMode _themeMode = AppThemeMode.dark;
  ReduceMotionMode _reduceMotion = ReduceMotionMode.system;
  bool _autoTakeover = true;

  /// 点击捕获：识别“点开才加载”的浮层播放器（默认开启）
  bool _clickCapture = true;
  bool _mp4Conversion = true;
  SearchEngine _searchEngine = SearchEngine.google;
  String? _downloadDirUri;
  String? _downloadDirName;

  bool _playerMediaControls = false;
  bool _playerAutoResume = true;
  bool _playerGestures = true;

  /// 播放期间拦截网页弹窗（window.open / alert / confirm / prompt）。
  /// 原生对话框会压在播放器之上，用户点按钮时点到的是弹窗而不是播放器。
  bool _playerBlockPagePopups = true;

  /// 切到后台时改用系统悬浮窗继续显示画面（默认关闭：要用户先去系统设置授权，
  /// 悄悄申请一个“显示在其他应用上层”的权限会让人莫名其妙）。
  bool _playerFloatingWindow = false;
  bool _playerStreamingCache = false;
  int _playerCacheLimitMb = kDefaultCacheLimitMb;
  double _playerSpeed = 1.0;

  /// 应用在前台时保持屏幕常亮（默认开启，避免下载/转换被息屏打断）
  bool _keepScreenOn = true;

  /// 自动归档闲置标签（0.7.3）。关掉后只能手动归档。
  bool _autoArchiveTabs = true;

  /// 长按链接 / 图片弹菜单（0.7.10）。关掉后不注入脚本，长按回到原生行为。
  bool _longPressMenu = true;

  /// 同时进行的下载任务数（1-3，默认 2）
  int _downloadConcurrency = 2;

  /// 仅在 Wi-Fi 下下载（默认关闭）
  bool _wifiOnly = false;

  /// 失败自动重试次数（0-3，默认 1）
  int _downloadRetries = 1;

  /// 播放器手势引导是否已展示过（只提示一次）
  bool _gestureTipSeen = false;

  /// 文件页排序（0.10.0）：字段值同 files_tab 的 `_SortBy` 的 name。
  String _filesSortBy = 'modified';
  bool _filesSortDesc = true;

  List<String> _recentDirs = <String>[];
  List<String> _pinnedDirs = <String>[];
  List<String> _takeoverExceptions = <String>[];

  bool _ready = false;

  AppThemeMode get themeMode => _themeMode;

  /// 减少动效三态设置，默认跟随系统。
  ReduceMotionMode get reduceMotion => _reduceMotion;

  /// 兼容旧调用：只有浅色主题才算“浅色”
  bool get lightTheme => _themeMode == AppThemeMode.light;
  bool get autoTakeover => _autoTakeover;
  bool get clickCapture => _clickCapture;
  bool get mp4Conversion => _mp4Conversion;
  SearchEngine get searchEngine => _searchEngine;
  bool get ready => _ready;
  String? get downloadDirUri => _downloadDirUri;
  String? get downloadDirName => _downloadDirName;

  /// 通知栏 / 锁屏媒体控制与音频焦点（默认关闭，避免影响原有播放）
  bool get playerMediaControls => _playerMediaControls;

  /// 从上次位置续播
  bool get playerAutoResume => _playerAutoResume;

  /// 画面手势（亮度 / 音量 / 进度 / 长按倍速）
  bool get playerGestures => _playerGestures;

  /// 播放期间拦截网页弹窗与对话框
  bool get playerBlockPagePopups => _playerBlockPagePopups;

  /// 切到后台时用系统悬浮窗继续显示画面（需 SYSTEM_ALERT_WINDOW 权限）
  bool get playerFloatingWindow => _playerFloatingWindow;

  /// 边下边播：本地代理缓存 HLS 分片（默认关闭）
  bool get playerStreamingCache => _playerStreamingCache;

  /// 播放缓存上限（MB），默认 256；写入时同步给本地代理
  int get playerCacheLimitMb => _playerCacheLimitMb;

  /// 默认倍速，播放器中调整后会记住
  double get playerSpeed => _playerSpeed;

  /// 倍速的展示文案：整数去掉小数位
  String get playerSpeedLabel => _playerSpeed == _playerSpeed.roundToDouble()
      ? '${_playerSpeed.toInt()}x'
      : '${_playerSpeed}x';

  bool get gestureTipSeen => _gestureTipSeen;

  /// 屏幕常亮：前台运行时阻止系统自动息屏
  bool get keepScreenOn => _keepScreenOn;

  /// 自动归档闲置标签（0.7.3）。
  bool get autoArchiveTabs => _autoArchiveTabs;

  /// 长按链接 / 图片弹菜单（0.7.10）。
  bool get longPressMenu => _longPressMenu;

  int get downloadConcurrency => _downloadConcurrency;
  bool get wifiOnly => _wifiOnly;
  int get downloadRetries => _downloadRetries;

  /// 文件页排序字段（0.10.0）：'modified' | 'name' | 'size' | 'duration'。
  String get filesSortBy => _filesSortBy;
  bool get filesSortDesc => _filesSortDesc;
  List<String> get recentDirs => List<String>.unmodifiable(_recentDirs);
  List<String> get pinnedDirs => List<String>.unmodifiable(_pinnedDirs);
  List<String> get takeoverExceptions =>
      List<String>.unmodifiable(_takeoverExceptions);

  Future<void> load() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      _themeMode = AppThemeModeX.fromStorage(
        prefs.getString(_kThemeMode),
        legacyLight: prefs.getBool(_kLightTheme) ?? false,
      );
      _reduceMotion =
          ReduceMotionModeX.fromStorage(prefs.getString(_kReduceMotion));
      _autoTakeover = prefs.getBool(_kAutoTakeover) ?? true;
      _clickCapture = prefs.getBool(_kClickCapture) ?? true;
      _mp4Conversion = prefs.getBool(_kMp4Conversion) ?? true;
      _searchEngine =
          SearchEngineX.fromStorage(prefs.getString(_kSearchEngine));
      _downloadDirUri = prefs.getString(kDownloadDirUri);
      _downloadDirName = prefs.getString(kDownloadDirName);
      _playerMediaControls = prefs.getBool(_kPlayerMediaControls) ?? false;
      _playerAutoResume = prefs.getBool(_kPlayerAutoResume) ?? true;
      _playerGestures = prefs.getBool(_kPlayerGestures) ?? true;
      _playerBlockPagePopups =
          prefs.getBool(_kPlayerBlockPagePopups) ?? true;
      _playerFloatingWindow =
          prefs.getBool(_kPlayerFloatingWindow) ?? false;
      _playerStreamingCache = prefs.getBool(_kPlayerStreamingCache) ?? false;
      final savedLimitMb = prefs.getInt(_kPlayerCacheLimitMb) ?? kDefaultCacheLimitMb;
      _playerCacheLimitMb = kCacheLimitOptionsMb.contains(savedLimitMb)
          ? savedLimitMb
          : kDefaultCacheLimitMb;
      _playerSpeed = prefs.getDouble(_kPlayerSpeed) ?? 1.0;
      _keepScreenOn = prefs.getBool(_kKeepScreenOn) ?? true;
      _autoArchiveTabs = prefs.getBool(_kAutoArchiveTabs) ?? true;
      _longPressMenu = prefs.getBool(_kLongPressMenu) ?? true;
      _downloadConcurrency =
          (prefs.getInt(_kDownloadConcurrency) ?? 2).clamp(1, 3);
      _wifiOnly = prefs.getBool(_kWifiOnly) ?? false;
      _downloadRetries = (prefs.getInt(_kDownloadRetries) ?? 1).clamp(0, 3);
      _gestureTipSeen = prefs.getBool(_kGestureTipSeen) ?? false;
      final sortBy = prefs.getString(_kFilesSortBy);
      if (sortBy == 'modified' ||
          sortBy == 'name' ||
          sortBy == 'size' ||
          sortBy == 'duration') {
        _filesSortBy = sortBy!;
      }
      _filesSortDesc = prefs.getBool(_kFilesSortDesc) ?? true;
      _recentDirs = _decodeStringList(prefs.getString(_kRecentDirs));
      if (_recentDirs.length > maxRecentDirs) {
        _recentDirs = _recentDirs.sublist(0, maxRecentDirs);
      }
      _pinnedDirs = _decodeStringList(prefs.getString(_kPinnedDirs));
      _takeoverExceptions = <String>{
        for (final raw in _decodeStringList(
          prefs.getString(_kTakeoverExceptions),
        ))
          if (TakeoverExceptions.normalizeRule(raw) != null)
            TakeoverExceptions.normalizeRule(raw)!,
      }.toList();
    } catch (_) {
      // 读不到就用默认值，不影响启动
    }
    // 设置层把上限同步给代理，避免代理首次启动时仍用默认 256MB
    StreamingProxy.instance.maxCacheBytes = _playerCacheLimitMb * 1024 * 1024;
    _ready = true;
    notifyListeners();
  }

  Future<void> _save(String key, bool value) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool(key, value);
    } catch (_) {}
  }

  Future<void> _saveInt(String key, int value) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setInt(key, value);
    } catch (_) {}
  }

  /// 切换主题：深色 / 浅色 / 赛博朋克，选中即生效并持久化
  Future<void> setThemeMode(AppThemeMode mode) async {
    if (_themeMode == mode) return;
    _themeMode = mode;
    notifyListeners();
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_kThemeMode, mode.storageValue);
      // 同步旧键，避免降级安装后主题错乱
      await prefs.setBool(_kLightTheme, mode == AppThemeMode.light);
    } catch (_) {}
  }

  Future<void> setLightTheme(bool value) =>
      setThemeMode(value ? AppThemeMode.light : AppThemeMode.dark);

  /// 切换减少动效三态，选中即生效并持久化。
  Future<void> setReduceMotion(ReduceMotionMode mode) async {
    if (_reduceMotion == mode) return;
    _reduceMotion = mode;
    notifyListeners();
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_kReduceMotion, mode.storageValue);
    } catch (_) {}
  }

  Future<void> setAutoTakeover(bool value) async {
    if (_autoTakeover == value) return;
    _autoTakeover = value;
    notifyListeners();
    await _save(_kAutoTakeover, value);
  }

  /// 点击捕获：只记录点击后的取流行为，不拦截、不改写页面交互
  Future<void> setClickCapture(bool value) async {
    if (_clickCapture == value) return;
    _clickCapture = value;
    notifyListeners();
    await _save(_kClickCapture, value);
  }

  /// 关闭时不显示转换按钮，也不执行任何转换
  Future<void> setMp4Conversion(bool value) async {
    if (_mp4Conversion == value) return;
    _mp4Conversion = value;
    notifyListeners();
    await _save(_kMp4Conversion, value);
  }

  /// 切换搜索引擎，仅影响之后在地址栏发起的搜索
  Future<void> setSearchEngine(SearchEngine value) async {
    if (_searchEngine == value) return;
    _searchEngine = value;
    notifyListeners();
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_kSearchEngine, value.storageValue);
    } catch (_) {}
  }

  /// 选择 / 清除下载位置；传 null 恢复应用默认目录
  Future<void> setDownloadDir(String? uri, String? name) async {
    _downloadDirUri = (uri == null || uri.isEmpty) ? null : uri;
    _downloadDirName = _downloadDirUri == null ? null : name;
    notifyListeners();
    try {
      final prefs = await SharedPreferences.getInstance();
      if (_downloadDirUri == null) {
        await prefs.remove(kDownloadDirUri);
        await prefs.remove(kDownloadDirName);
      } else {
        await prefs.setString(kDownloadDirUri, _downloadDirUri!);
        await prefs.setString(kDownloadDirName, _downloadDirName ?? '已选目录');
      }
    } catch (_) {}
  }

  Future<void> setPlayerMediaControls(bool value) async {
    if (_playerMediaControls == value) return;
    _playerMediaControls = value;
    notifyListeners();
    await _save(_kPlayerMediaControls, value);
  }

  Future<void> setPlayerAutoResume(bool value) async {
    if (_playerAutoResume == value) return;
    _playerAutoResume = value;
    notifyListeners();
    await _save(_kPlayerAutoResume, value);
  }

  Future<void> setPlayerGestures(bool value) async {
    if (_playerGestures == value) return;
    _playerGestures = value;
    notifyListeners();
    await _save(_kPlayerGestures, value);
  }

  Future<void> setPlayerBlockPagePopups(bool value) async {
    if (_playerBlockPagePopups == value) return;
    _playerBlockPagePopups = value;
    notifyListeners();
    await _save(_kPlayerBlockPagePopups, value);
  }

  /// 后台悬浮小窗开关。
  ///
  /// 只管“愿不愿意用”，权限是另一回事：`showFloating` 每次都会现查授权，
  /// 用户把权限收回之后开关还亮着也不会假装能弹窗。
  Future<void> setPlayerFloatingWindow(bool value) async {
    if (_playerFloatingWindow == value) return;
    _playerFloatingWindow = value;
    notifyListeners();
    await _save(_kPlayerFloatingWindow, value);
  }

  Future<void> setPlayerStreamingCache(bool value) async {
    if (_playerStreamingCache == value) return;
    _playerStreamingCache = value;
    notifyListeners();
    await _save(_kPlayerStreamingCache, value);
  }

  /// 调整播放缓存上限；调小后立即按新上限裁剪，不必等下次播放。
  Future<void> setPlayerCacheLimitMb(int value) async {
    if (!kCacheLimitOptionsMb.contains(value)) return;
    if (_playerCacheLimitMb == value) return;
    _playerCacheLimitMb = value;
    StreamingProxy.instance.maxCacheBytes = value * 1024 * 1024;
    notifyListeners();
    await _saveInt(_kPlayerCacheLimitMb, value);
    await StreamingProxy.instance.trimCache();
  }

  Future<void> setKeepScreenOn(bool value) async {
    if (_keepScreenOn == value) return;
    _keepScreenOn = value;
    notifyListeners();
    await _save(_kKeepScreenOn, value);
  }

  static const String _kAutoArchiveTabs = 'auto_archive_tabs';

  static const String _kLongPressMenu = 'long_press_menu';

  /// 长按链接 / 图片弹菜单（0.7.10）：默认开。
  /// 关掉后不注入脚本，长按回到 WebView 原生行为（文字选择原样可用）。
  Future<void> setLongPressMenu(bool value) async {
    if (_longPressMenu == value) return;
    _longPressMenu = value;
    notifyListeners();
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool(_kLongPressMenu, value);
    } catch (_) {}
  }

  /// 自动归档闲置标签（0.7.3）：默认开。关掉后只能手动收进归档。
  Future<void> setAutoArchiveTabs(bool value) async {
    if (_autoArchiveTabs == value) return;
    _autoArchiveTabs = value;
    notifyListeners();
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool(_kAutoArchiveTabs, value);
    } catch (_) {}
  }

  Future<void> setDownloadConcurrency(int value) async {
    final v = value.clamp(1, 3);
    if (_downloadConcurrency == v) return;
    _downloadConcurrency = v;
    notifyListeners();
    await _saveInt(_kDownloadConcurrency, v);
  }

  Future<void> setWifiOnly(bool value) async {
    if (_wifiOnly == value) return;
    _wifiOnly = value;
    notifyListeners();
    await _save(_kWifiOnly, value);
  }

  Future<void> setDownloadRetries(int value) async {
    final v = value.clamp(0, 3);
    if (_downloadRetries == v) return;
    _downloadRetries = v;
    notifyListeners();
    await _saveInt(_kDownloadRetries, v);
  }

  /// 标记手势引导已展示：后续不再重复提示。
  Future<void> markGestureTipSeen() async {
    if (_gestureTipSeen) return;
    _gestureTipSeen = true;
    await _save(_kGestureTipSeen, true);
  }

  Future<void> setPlayerSpeed(double value) async {
    final v = value.clamp(0.5, 3.0);
    if (_playerSpeed == v) return;
    _playerSpeed = v;
    notifyListeners();
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setDouble(_kPlayerSpeed, v);
    } catch (_) {}
  }

  /// 记下文件页的排序选择（0.10.0）。值是 `_SortBy` 的 name。
  Future<void> setFilesSort(String by, bool desc) async {
    if (by != 'modified' && by != 'name' && by != 'size' && by != 'duration') {
      return;
    }
    if (_filesSortBy == by && _filesSortDesc == desc) return;
    _filesSortBy = by;
    _filesSortDesc = desc;
    notifyListeners();
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_kFilesSortBy, by);
      await prefs.setBool(_kFilesSortDesc, desc);
    } catch (_) {}
  }

  static List<String> _decodeStringList(dynamic raw) {
    if (raw is! String || raw.trim().isEmpty) return <String>[];
    try {
      final list = jsonDecode(raw);
      if (list is! List) return <String>[];
      return <String>[
        for (final e in list)
          if (e is String && e.trim().isNotEmpty) e.trim(),
      ];
    } catch (_) {
      return <String>[];
    }
  }

  Future<void> _saveStringList(String key, List<String> values) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(key, jsonEncode(values));
    } catch (_) {}
  }

  String _retargetDir(String path, String from, String to) {
    final p = trimDirPath(path);
    if (sameDirPath(p, from)) return to;
    if (isUnderDir(p, from)) return '$to${p.substring(from.length)}';
    return p;
  }

  /// 进入目录时记入最近；最多 8 条、去重后置顶（0.10.3）
  Future<void> noteRecentDirectory(String path) async {
    final p = trimDirPath(path);
    if (p.isEmpty) return;
    _recentDirs.removeWhere((e) => sameDirPath(e, p));
    _recentDirs.insert(0, p);
    if (_recentDirs.length > maxRecentDirs) {
      _recentDirs = _recentDirs.sublist(0, maxRecentDirs);
    }
    notifyListeners();
    await _saveStringList(_kRecentDirs, _recentDirs);
  }

  /// 固定 / 取消固定常用目录（0.10.3）
  Future<void> togglePinnedDirectory(String path) async {
    final p = trimDirPath(path);
    if (p.isEmpty) return;
    final existed = _pinnedDirs.any((e) => sameDirPath(e, p));
    if (existed) {
      _pinnedDirs.removeWhere((e) => sameDirPath(e, p));
    } else {
      _pinnedDirs.removeWhere((e) => sameDirPath(e, p));
      _pinnedDirs.add(p);
    }
    notifyListeners();
    await _saveStringList(_kPinnedDirs, _pinnedDirs);
  }

  bool isPinnedDirectory(String path) =>
      _pinnedDirs.any((e) => sameDirPath(e, path));

  /// 文件夹重命名 / 移动后同步最近与常用目录（0.10.3）
  Future<void> retargetDirectoryPaths({
    required String fromDir,
    required String toDir,
  }) async {
    final from = trimDirPath(fromDir);
    final to = trimDirPath(toDir);
    if (sameDirPath(from, to)) return;
    var changed = false;
    List<String> mapList(List<String> src) {
      final out = <String>[];
      for (final e in src) {
        final next = _retargetDir(e, from, to);
        if (next != e) changed = true;
        if (!out.any((x) => sameDirPath(x, next))) out.add(next);
      }
      return out;
    }

    final recent = mapList(_recentDirs);
    final pinned = mapList(_pinnedDirs);
    if (!changed) return;
    _recentDirs = recent;
    _pinnedDirs = pinned;
    notifyListeners();
    await _saveStringList(_kRecentDirs, _recentDirs);
    await _saveStringList(_kPinnedDirs, _pinnedDirs);
  }

  /// 文件夹被删除 / 移入回收站后清除失效记录（0.10.3）
  Future<void> removeDirectoryPath(String path) async {
    final p = trimDirPath(path);
    bool affected(String e) =>
        sameDirPath(e, p) || isUnderDir(trimDirPath(e), p);
    final recent = _recentDirs.where((e) => !affected(e)).toList();
    final pinned = _pinnedDirs.where((e) => !affected(e)).toList();
    if (recent.length == _recentDirs.length &&
        pinned.length == _pinnedDirs.length) {
      return;
    }
    _recentDirs = recent;
    _pinnedDirs = pinned;
    notifyListeners();
    await _saveStringList(_kRecentDirs, _recentDirs);
    await _saveStringList(_kPinnedDirs, _pinnedDirs);
  }

  /// 新增一条自动接管例外；格式非法返回 false（0.10.3）
  Future<bool> addTakeoverException(String raw) async {
    final rule = TakeoverExceptions.normalizeRule(raw);
    if (rule == null) return false;
    if (_takeoverExceptions.contains(rule)) return true;
    _takeoverExceptions = <String>[..._takeoverExceptions, rule];
    notifyListeners();
    await _saveStringList(_kTakeoverExceptions, _takeoverExceptions);
    return true;
  }

  Future<void> removeTakeoverException(String raw) async {
    final rule = TakeoverExceptions.normalizeRule(raw) ?? raw;
    if (!_takeoverExceptions.contains(rule)) return;
    _takeoverExceptions = _takeoverExceptions.where((e) => e != rule).toList();
    notifyListeners();
    await _saveStringList(_kTakeoverExceptions, _takeoverExceptions);
  }
}
