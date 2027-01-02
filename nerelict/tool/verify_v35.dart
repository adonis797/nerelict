import 'dart:io';

import 'package:nerelict/models/installer_status.dart';
import 'package:nerelict/services/app_paths.dart';
import 'package:nerelict/services/sleep_timer.dart';

int passed = 0;
final List<String> failures = <String>[];

void check(bool ok, String label) {
  if (ok) {
    passed++;
    stdout.writeln('  ✓ $label');
  } else {
    failures.add(label);
    stdout.writeln('  ✗ $label');
  }
}

/// 项目根以脚本自身位置为准，不依赖运行时的工作目录。
/// 从任意目录执行 `dart /path/to/nerelict/tool/verify_v35.dart` 都能定位源码；
/// 特殊部署形态可显式设置 NERELICT_PROJECT_ROOT 覆盖。
final String projectRoot = () {
  final configured = readEnvPath(kProjectRootEnv);
  if (configured != null) return configured;
  final script = Platform.script;
  if (script.scheme == 'file' || script.scheme.isEmpty) {
    return File.fromUri(script).parent.parent.path;
  }
  throw StateError('无法定位项目根，请设置 $kProjectRootEnv');
}();

File projectFile(String relative) => File(joinPath(projectRoot, relative));

String read(String path) {
  try {
    final f = projectFile(path);
    return f.existsSync() ? f.readAsStringSync() : '';
  } catch (_) {
    return '';
  }
}

String settingsTabText() => read('lib/ui/settings_tab.dart');

void main() {
  stdout.writeln('=== 1. 安装能力解析 ===');
  final privileged = InstallerCapability.fromMap(<dynamic, dynamic>{
    'privileged': true,
    'root': false,
    'canSilent': true,
    'detail': '已获得系统安装权限，可静默安装',
  });
  check(privileged.canSilent, '系统权限 -> 可静默');
  check(privileged.modeLabel.contains('系统权限'), '能力文案区分系统权限');
  check(privileged.detail.contains('静默'), '说明文字透传');

  final rooted = InstallerCapability.fromMap(<dynamic, dynamic>{
    'privileged': false,
    'root': true,
    'canSilent': true,
    'detail': '检测到 root',
  });
  check(rooted.canSilent && rooted.modeLabel.contains('root'), 'root -> 可静默');

  final plain = InstallerCapability.fromMap(<dynamic, dynamic>{
    'privileged': false,
    'root': false,
    'canSilent': false,
    'detail': '普通应用无法静默安装',
  });
  check(!plain.canSilent, '普通应用 -> 不可静默');
  check(plain.modeLabel.contains('需确认'), '普通应用提示需要确认');

  check(InstallerCapability.unknown.detail.isNotEmpty, '未探测时有兜底文案');

  stdout.writeln('=== 2. 安装结果解析 ===');
  final silent = InstallResult.fromMap(<dynamic, dynamic>{
    'ok': true,
    'mode': 'root',
    'message': '已通过 root 静默安装',
  });
  check(silent.ok && silent.silent, 'root 安装被识别为静默成功');
  check(silent.modeLabel.contains('root'), '结果文案带安装方式');

  final fallback = InstallResult.fromMap(<dynamic, dynamic>{
    'ok': true,
    'mode': 'system',
    'message': '已打开系统安装器',
  });
  check(fallback.ok && !fallback.silent, '系统安装器不算静默');
  check(fallback.modeLabel.contains('系统安装器'), '回退路径可识别');

  final failed = InstallResult.fromMap(<dynamic, dynamic>{
    'ok': false,
    'mode': 'none',
    'message': '安装包不存在或为空',
  });
  check(!failed.ok && failed.message.isNotEmpty, '失败结果带原因');
  check(InstallResult.canceled.message == '已取消', '取消结果有固定文案');

  stdout.writeln('=== 3. 原生配置完整性 ===');
  final manifest = read('android/app/src/main/AndroidManifest.xml');
  check(manifest.contains('android.permission.REQUEST_INSTALL_PACKAGES'),
      'Manifest 声明 REQUEST_INSTALL_PACKAGES');
  check(manifest.contains('android.permission.INSTALL_PACKAGES'),
      'Manifest 声明 INSTALL_PACKAGES（系统权限）');
  check(manifest.contains('androidx.core.content.FileProvider'),
      'Manifest 注册 FileProvider');
  check(manifest.contains('@xml/file_paths'), 'FileProvider 指向 file_paths');

  final filePaths = read('android/app/src/main/res/xml/file_paths.xml');
  check(filePaths.contains('cache-path') && filePaths.contains('shared/'),
      'file_paths 只暴露 cache/shared 目录');
  check(
      filePaths.contains('external-files-path') &&
          filePaths.contains('path="Nerelict/"'),
      'file_paths 补上默认下载目录，分享成品不必先复制');

  final activity =
      read('android/app/src/main/kotlin/com/nerelict/nerelict/MainActivity.kt');
  check(activity.contains('com.nerelict/screen'), '常亮通道已注册');
  check(activity.contains('com.nerelict/install'), '安装通道已注册');
  check(activity.contains('setKeepAwake'), '常亮方法名一致');
  check(activity.contains('REQ_PICK_APK'), '有 APK 选择请求码');
  check(activity.contains('FLAG_KEEP_SCREEN_ON'), '使用窗口常亮 flag');

  final installer =
      read('android/app/src/main/kotlin/com/nerelict/nerelict/ApkInstaller.kt');
  check(installer.contains('INSTALL_PACKAGES'), '原生侧校验系统安装权限');
  check(installer.contains('su') && installer.contains('pm install'),
      '原生侧实现 root 静默安装');
  check(installer.contains('PackageInstaller'), '原生侧实现系统权限静默安装');
  check(installer.contains('canRequestPackageInstalls'), '回退前检查未知来源授权');

  stdout.writeln('=== 4. 安装能力留在应用内、点击确认交给 Skill ===');
  check(!manifest.contains('BIND_ACCESSIBILITY_SERVICE'), '应用不再声明无障碍服务');
  check(!manifest.contains('InstallConfirmService'), '已移除安装确认服务');
  check(
      !projectFile(
              'android/app/src/main/res/xml/accessibility_service_config.xml')
          .existsSync(),
      '已移除无障碍配置文件');
  check(!activity.contains('accessibilityEnabled'), '安装通道不再暴露无障碍开关');
  check(!settingsTabText().contains('installAutoConfirm'), '设置不再保存自动确认偏好');
  check(activity.contains('getPackageArchiveInfo'), '安装前校验更新包包名');

  stdout.writeln('=== 5. 安装确认脚本（可选，独立于应用） ===');
  final skillDir = resolveConfiguredPath(readEnvPath(kInstallSkillDirEnv),
      relativeBase: projectRoot);
  if (skillDir == null) {
    stdout.writeln('  - 跳过：未设置 $kInstallSkillDirEnv，脚本不在本仓库内');
  } else {
    final skillMd = File(joinPath(skillDir, 'SKILL.md'));
    final skillScript = File(
        joinPath(skillDir, joinPath('scripts', 'adb_install_autoconfirm.py')));
    check(skillMd.existsSync(), 'Skill 文档存在');
    check(skillScript.existsSync(), 'Skill 脚本存在');
    final skillText = skillMd.existsSync() ? skillMd.readAsStringSync() : '';
    check(skillText.contains('触发方式'), 'Skill 声明触发方式');
    check(skillText.contains('输入'), 'Skill 声明输入');
    check(skillText.contains('输出'), 'Skill 声明输出');
    check(skillText.contains('执行步骤'), 'Skill 声明执行步骤');
    check(skillText.contains('可复用边界'), 'Skill 声明可复用边界');
    final scriptText =
        skillScript.existsSync() ? skillScript.readAsStringSync() : '';
    check(scriptText.contains('uiautomator'), '脚本用 uiautomator 读取界面');
    check(scriptText.contains('input') && scriptText.contains('tap'),
        '脚本通过 adb input tap 点击');
    check(scriptText.contains('is_installer_window'), '脚本只在安装器窗口操作');
    check(!scriptText.contains('accessibility'), '脚本不依赖无障碍服务');
  }

  stdout.writeln('=== 6. MP4 音频修复（ADTS -> 裸 AAC 帧） ===');
  final converter =
      read('android/app/src/main/kotlin/com/nerelict/nerelict/Mp4Converter.kt');
  check(converter.contains('adtsFrames'), '解析 ADTS 帧边界');
  check(converter.contains('headerLen'), '按保护位决定 7/9 字节头');
  check(converter.contains('isSupportedAudio'), '音频编码选择独立判断');
  check(converter.contains('framePts += audioFrameDurUs'), '逐帧累加音频时间戳');
  check(converter.contains('hasAudio') == false, '音轨信息由 MainActivity 输出');

  stdout.writeln('=== 6b. MP4 时间轴（带 B 帧不再被压平） ===');
  check(converter.contains('analyzeTrack'), '转换前试读样本判断时间戳特征');
  check(converter.contains('reordered'), '识别解码顺序里的 PTS 回退（B 帧）');
  check(converter.contains('Mode.GRID'), '带 B 帧的视频按解码序号重建等间隔网格');
  check(!converter.contains('PASSTHROUGH'), '不再直通原始 PTS（MediaMuxer 实测会把回退压平）');
  check(converter.contains('class TrackClock'), '每条轨道独立的时间轴钟');
  check(converter.contains('count * frameDurUs'), '兜底时按解码序号乘帧间隔重建网格');
  check(converter.contains('deltas[deltas.size / 2]'), '帧间隔取排序后间隔的中位数');
  check(converter.contains('probeTimeline'), '产物抽查时间轴单调性与帧间隔');
  check(converter.contains('gap += jump - frameDurUs'), '缺段缺口计入网格，避免音画错位');
  check(converter.contains('droppedVideo > writtenVideo / 10'),
      '直通失败（丢帧过多）时自动改走网格');

  stdout.writeln('=== 7. 更新入口（自动检查，不再手动挑包） ===');
  final settingsTab = read('lib/ui/settings_tab.dart');
  check(!settingsTab.contains("_SectionTitle('应用安装'"), '设置页不再有安装开关区块');
  check(settingsTab.contains('检查更新'), '关于区提供检查更新入口');
  check(!projectFile('lib/ui/app_update_sheet.dart').existsSync(), '已移除旧的更新面板');
  check(settingsTab.contains('UpdateTile('), '更新入口是带状态的检查控件，不再直接调起安装');

  stdout.writeln('=== 8. 迷你小窗与提示框 ===');
  final appState = read('lib/state/app_state.dart');
  check(appState.contains('keepPlayer'), '页面重置支持保留播放会话');
  // 0.7.4：小窗不再靠“形态判断”免死——只有显式 keepPlayer（切底部页面）才保留，
  // 退出网页（回首页 / 换页）时一并收掉，用户要求“退出该网页时应自动关掉”
  check(!appState.contains('keepPlayer || _playerMode == PlayerMode.mini'),
      '小窗不再按形态自动豁免，只有显式 keepPlayer 才保留');
  check(appState.contains('if (keepPlayer) {'), '保留播放会话只取决于 keepPlayer 参数');
  check(appState.contains('resetPageResources(keepPlayer: true)'),
      '底部切页保留全部播放形态（不仅小窗）');
  final browser = read('lib/ui/browser_windows_page.dart');
  check(browser.contains('context.read<AppState>().showToast'), '收藏等反馈统一走轻提示');
  // 0.9.0：收藏改回带一个“查看收藏”出口——0.8.0 当时的“不带动作”是为了去重，
  // 但收藏是“做完就找不到”的动作，反而更需要入口。
  check(browser.contains("actionLabel: '查看收藏'"), '收藏等反馈走轻提示，且带“查看收藏”出口');
  check(!browser.contains('SnackBar'), '浏览器页不再散落 SnackBar');

  stdout.writeln('=== 9. 版本号与二级设置 ===');
  final pubspec = read('pubspec.yaml');
  check(pubspec.contains('version: 0.12.1+99'), 'pubspec 基础版本为 0.12.1 / code 99');
  final gradle = read('android/app/build.gradle.kts');
  check(gradle.contains('versionName = flutter.versionName'),
      '展示版本统一取 pubspec 三段版本');
  // 版本历史：当前版本插在上一版之前；全段统一三段号、严格从新到旧。
  // 后两条是给“改号 / 插条目”用的护栏——历史一旦被写乱，README 就不再能当版本索引。
  final historyText = read('README.md');
  final newEntry = historyText.indexOf('> v0.8.0 ');
  final prevEntry = historyText.indexOf('> v0.7.10 ');
  check(
      newEntry > 0 && prevEntry > newEntry, 'README 版本历史把 0.8.0 插在 0.7.10 之前');
  final historyNumbers = RegExp(r'^> v(\d+\.\d+\.\d+)\b', multiLine: true)
      .allMatches(historyText)
      .map((m) => m.group(1)!)
      .toList();
  check(historyNumbers.length >= 30,
      'README 版本历史条目完整（${historyNumbers.length} 条）');
  check(!RegExp(r'^> v\d+\.\d+\.\d+\.', multiLine: true).hasMatch(historyText),
      '版本历史统一为三段号，不再出现四段');
  var historyDescending = true;
  for (var i = 1; i < historyNumbers.length; i++) {
    final prev = historyNumbers[i - 1].split('.').map(int.parse).toList();
    final cur = historyNumbers[i].split('.').map(int.parse).toList();
    if (prev[0] != cur[0]) {
      if (prev[0] < cur[0]) historyDescending = false;
      continue;
    }
    if (prev[1] != cur[1]) {
      if (prev[1] < cur[1]) historyDescending = false;
      continue;
    }
    if (prev[2] <= cur[2]) historyDescending = false;
  }
  check(historyDescending, '版本历史按从新到旧排列');
  final settingsFile = read('lib/ui/settings_tab.dart');
  check(settingsFile.contains("appVersion = '0.12.1'"), '设置页版本为 0.12.1');
  check(read('README.md').contains('v0.4.4'), 'README 版本号已同步');
  check(settingsFile.contains('_CategoryTile'), '设置改为分类入口');
  check(settingsFile.contains('_SettingsPage'), '存在二级设置页');
  check(settingsFile.contains("'常规'") && settingsFile.contains("'播放'"),
      '设置按类别分组');
  check(!settingsFile.contains("_InfoRow('包名'"), '关于页不再显示包名');
  check(settingsFile.contains("'安装应用更新'"), '保留安装应用更新选项');

  stdout.writeln('=== 10. 更名 nerelict ===');
  check(pubspec.contains('name: nerelict'), 'pubspec 包名已改为 nerelict');
  check(gradle.contains('namespace = "com.nerelict.nerelict"'),
      'namespace 已改为 nerelict');
  check(gradle.contains('applicationId = "com.nerelict.nerelict"'),
      'applicationId 与项目标识一致（独立安装，旧包数据不复用）');
  check(read('tool/verify_download.dart').contains('package:nerelict/'),
      '主机端验证脚本使用当前包名');
  check(
      projectFile(
              'android/app/src/main/kotlin/com/nerelict/nerelict/MainActivity.kt')
          .existsSync(),
      'Kotlin 包目录已迁移');
  check(manifest.contains('com.nerelict.nerelict.MainActivity'),
      'Manifest 使用新的全限定类名');

  stdout.writeln('=== 11. 迷你窗进度与贴边 ===');
  final player = read('lib/ui/player_page.dart');
  check(player.contains('_MiniProgress'), '小窗新增进度条组件');
  check(player.contains('onTapDown'), '进度条支持点击定位');
  final mainFile = read('lib/main.dart');
  check(mainFile.contains('snapRight') || mainFile.contains('_miniWidth / 2'),
      '松手按左右侧吸附');
  check(mainFile.contains('AnimatedPositioned'), '吸附带过渡动画');
  check(mainFile.contains('_dragDelta += details.delta'), '拖动位移逐帧累加');
  check(mainFile.contains('_dragStart'), '拖动以起始位置为基准');
  check(player.contains('playerMode == PlayerMode.mini'), '系统 stop 不销毁小窗');

  stdout.writeln('=== 12. 下载调度（并发/Wi-Fi/重试） ===');
  check(appState.contains('_pump()'), '存在下载调度泵');
  check(appState.contains('_concurrency'), '按并发上限调度');
  check(appState.contains('_armWifiTimer'), '仅 Wi-Fi 时会等待并自动恢复');
  check(appState.contains('_scheduleRetryIfNeeded'), '失败按次数自动重试');
  check(
      read('lib/services/network_status.dart').contains('isWifi'), '提供网络类型探测');
  check(activity.contains('com.nerelict/network'), '原生侧提供网络通道');
  final settingsState = read('lib/state/settings_state.dart');
  check(settingsState.contains("_kDownloadConcurrency"), '并发数持久化');
  check(settingsState.contains("_kWifiOnly"), '仅 Wi-Fi 持久化');
  check(settingsState.contains("_kDownloadRetries"), '重试次数持久化');

  stdout.writeln('=== 13. 统一提示与诊断日志 ===');
  check(appState.contains('void showToast('), '统一轻提示入口');
  check(appState.contains('hintAction'), '提示支持动作按钮');
  check(mainFile.contains('_dismiss'), '提示可主动关闭');
  check(projectFile('lib/services/app_log.dart').existsSync(), '新增诊断日志模块');
  final logFile = read('lib/services/app_log.dart');
  check(logFile.contains('maxLines'), '日志有容量上限');
  check(logFile.contains('Future<String?> export'), '日志可导出');
  check(mainFile.contains('installGlobalErrorLogging'), '全局异常接入日志');
  check(settingsFile.contains('导出诊断日志'), '关于页提供导出入口');
  check(settingsFile.contains('清空诊断日志'), '关于页提供清空入口');

  stdout.writeln('=== 14. 主题化下拉菜单 ===');
  final menuFile = projectFile('lib/ui/widgets/app_menu.dart');
  check(menuFile.existsSync(), '新增统一的菜单组件');
  final menuText = menuFile.readAsStringSync();
  check(menuText.contains('Future<T?> showAppMenu'), '提供 showAppMenu 入口');
  check(menuText.contains('AppMenuItem'), '菜单条目数据化');
  check(menuText.contains('p.isCyber'), '菜单样式跟随主题（含赛博）');
  check(menuText.contains('safe.top') && menuText.contains('maxBottom'),
      '菜单自动避让安全区并向上翻转');
  check(menuText.contains('selected == item.value'), '选中项有统一标记');
  final allUi = Directory(joinPath(projectRoot, 'lib'))
      .listSync(recursive: true)
      .whereType<File>()
      .where((f) => f.path.endsWith('.dart'))
      .map((f) => f.readAsStringSync())
      .join('\n');
  check(!allUi.contains('PopupMenuButton('), '不再使用系统 PopupMenuButton');
  check(!allUi.contains('showMenu<'), '不再使用无主题的 showMenu');
  check(
      settingsFile.contains('_PickerRow<int>') &&
          settingsFile.contains('_PickerRow<double>'),
      '设置页下拉统一走 AppMenu');

  stdout.writeln('=== 15. 播放器置顶与拖动 ===');
  check(mainFile.contains('final minTop = media.padding.top + _topInset'),
      '播放面板默认贴住页面顶部');
  check(mainFile.contains('top: top'), '面板按纵向位置定位');
  check(mainFile.contains('_clampPanel'), '面板拖动有安全区约束');
  check(mainFile.contains('_panelOffset'), '面板位置按播放会话管理');
  check(mainFile.contains('onPanStart'), '拖动入口已接通');
  check(mainFile.contains('_dragDelta += details.delta'), '拖动位移逐帧累加');
  check(player.contains('onPanStart: widget.onDragStart'), '标题栏可拖动');
  check(player.contains('Icons.drag_indicator'), '标题栏有拖动把手');
  check(mainFile.contains('left: 0,') && mainFile.contains('right: 0,'),
      '播放面板铺满两侧');
  check(!mainFile.contains('_sideMargin * 2'), '面板不保留左右浮动边距');
  check(mainFile.contains('_clampMini'), '小窗拖动避让安全区');
  check(player.contains('panelRadius'), '面板使用上方圆角');

  stdout.writeln('=== 16. 交互细节 ===');
  check(player.contains('_handleDoubleTap'), '双击按区域处理');
  check(player.contains('_seekBy'), '双击左右快退/快进 10 秒');
  check(player.contains('gestureTipSeen'), '首次使用提示手势');
  check(player.contains('_MiniBuffering'), '小窗显示缓冲状态');
  check(player.contains('setPlayerMode(PlayerMode.panel)'), '小窗双击还原浮层');
  final filesTab = read('lib/ui/files_tab.dart');
  final downloadPage = read('lib/ui/download_tasks_page.dart');
  check(downloadPage.contains('Dismissible'), '下载卡片支持滑动操作');
  check(downloadPage.contains('_SwipeHint'), '滑动有方向提示');
  check(filesTab.contains('去浏览器嗅探'), '文件空状态有引导按钮');
  // 0.8.2：文件页自己挂 PopScope（以前挂 AppState 拦截器是死代码——
  // 系统返回只问栈顶路由，根路由的 PopScope 不参与）
  check(
      filesTab.contains('PopScope<Object?>(') &&
          filesTab.contains('_unwindSubState'),
      '文件页返回先收筛选（PopScope + 逐层退子状态）');
  // 0.8.0：完整面板抽到 sniff_sheet.dart，两处共用
  final sheet = read('lib/ui/sniff_sheet.dart');
  check(sheet.contains('SniffGroup'), '嗅探面板按类型分组');
  check(sheet.contains('全部下载'), '嗅探面板支持批量下载');
  check(sheet.contains('搜索资源名称或地址'), '嗅探面板支持搜索');
  check(appState.contains('addBackInterceptor'), '返回键由状态层分发');
  check(mainFile.contains('再按一次退出'), '首页双击返回退出');
  check(
      read('lib/ui/web_favorites_page.dart').contains('粘贴网址收藏'), '收藏空状态支持粘贴网址');
  check(appState.contains('void showError(') && appState.contains('Clipboard'),
      '错误提示可复制详情');
  check(settingsFile.contains('_SearchField'), '设置页支持搜索');
  check(settingsFile.contains('_SettingsEntry'), '设置项有可搜索索引');
  check(settingsFile.contains('_FocusBanner'), '搜索命中会定位提示');
  check(settingsFile.contains('focusTitle'), '二级页支持高亮定位');

  stdout.writeln('=== 17. 文件页与下载分支 ===');
  check(
      projectFile('lib/ui/files_tab.dart').existsSync() &&
          !projectFile('lib/ui/downloads_tab.dart').existsSync(),
      '下载页拆分为文件页 + 下载分支');
  check(
      filesTab.contains('_view == _FilesView.storage'), '文件页默认全盘视图，下载目录是菜单入口');
  check(!filesTab.contains('knownPaths'), '不再排除已完成任务引用的文件（修复文件不显示）');
  check(filesTab.contains('DownloadTasksPage'), '顶部菜单可进入下载分支');
  check(!filesTab.contains('cleaning_services_outlined'), '文件页顶部不再放清理扫把');
  check(downloadPage.contains('cleaning_services_outlined'), '扫把移入下载页并保留');
  check(downloadPage.contains('清除已完成'), '下载页保留清理功能');
  check(downloadPage.contains('进行中') && downloadPage.contains('已结束'),
      '下载页区分进行中/已结束');
  check(filesTab.contains('_ActiveDownloadsBanner'), '文件页提示进行中的下载');
  // 0.7.0：底部导航去掉，文件入口在首页宫格末尾与右上角 ⋮ 菜单
  final homeView = read('lib/ui/browser_home_view.dart');
  final browserForFiles = read('lib/ui/browser_windows_page.dart');
  // 0.7.4：文件从“常用站点宫格末尾”挪进“常用功能”宫格
  check(
      read('lib/services/home_actions.dart')
              .contains('HomeActionId.files, label: \'文件\'') &&
          homeView.contains('HomeActionsSection'),
      '首页常用功能里有“文件”格（文件夹图标在浏览器页的图标表里）');
  // 0.8.0：文件入口在首页“常用功能”里（顶栏 ⋮ 保留了下载 / 历史 / 标签管理）
  check(
      browserForFiles.contains('const FilesTab()') &&
          browserForFiles.contains('HomeActionId.files'),
      '文件页从首页常用功能进');
  check(!mainFile.contains("label: '下载'"), '底部不再保留“下载”入口');
  check(appState.contains('unawaited(refreshLocalFiles())'), '清除任务后重扫文件列表');

  stdout.writeln('=== 18. 设置项默认值 ===');
  final settings = read('lib/state/settings_state.dart');
  check(settings.contains("_kKeepScreenOn = 'keep_screen_on'"), '常亮设置键已持久化');
  check(settings.contains('_keepScreenOn = true'), '常亮默认开启');
  check(settings.contains('bool get keepScreenOn'), '暴露常亮 getter');

  stdout.writeln('=== 19. 稳定性修复 ===');
  final store = read('lib/services/download_store.dart');
  final downloaderDart = read('lib/services/hls_downloader.dart');
  final converterKt =
      read('android/app/src/main/kotlin/com/nerelict/nerelict/Mp4Converter.kt');
  check(store.contains('_lastSave'), '任务持久化写入串行化');
  check(store.contains('List<DownloadTask>.of(tasks)'), '持久化取任务快照');
  check(store.contains('_tmpSeq'), '临时文件不共用固定名');
  check(appState.contains('_scanSeq'), '文件列表只接受最新一次扫描结果');
  check(appState.contains('_disposed = true'), '销毁后不再刷新列表');
  check(
      downloaderDart.contains('!key.isAes128') &&
          downloaderDart.contains('暂不支持') &&
          downloaderDart.contains('加密的视频'),
      '未知加密方式显式报错');
  check(converterKt.contains('length > scratch.capacity()'), '大样本按需扩容，避免静默丢帧');
  check(downloaderDart.contains('下载不完整（已收'), '直链下载校验实际字节数');

  stdout.writeln('=== 20. P0 下载正确性 ===');
  final taskModel = read('lib/models/download_task.dart');
  final tasksPage = read('lib/ui/download_tasks_page.dart');
  check(
      downloaderDart.contains('Uri _resolveRedirectChain(') &&
          downloaderDart.contains('res.redirects.map((hop) => hop.location)'),
      '多跳相对 Location 逐跳解析为绝对 URI');
  check(downloaderDart.contains('var base = first.uri'), '播放列表基于重定向后地址解析');
  check(downloaderDart.contains('String _partName(HlsSegment seg)'),
      '分片按 URL 身份命名');
  check(downloaderDart.contains('SHA256Digest()'), '分片身份使用稳定摘要');
  check(downloaderDart.contains('_writeAtomic(part, data)'), '分片原子落盘');
  check(downloaderDart.contains("directHeaders['If-Range'] = validator"),
      '直链续传校验源文件版本');
  check(downloaderDart.contains('task.isLive = media.isLive'), '直播流标记到任务');
  check(
      taskModel.contains("'isLive': isLive") &&
          taskModel.contains("task.isLive = raw['isLive'] == true"),
      '直播标记可持久化');
  check(taskModel.contains('bool resumeRequested'), '续传防重入标志');
  check(
      appState.contains('task.status = TaskStatus.paused;') &&
          appState.contains('立刻收敛状态'),
      '暂停即时反馈状态');
  check(appState.contains('if (task.resumeRequested) return;'), '继续操作防重入');
  check(appState.contains('直播流只保存了当前播放列表里的片段'), '直播完成给出明确提示');
  check(tasksPage.contains('直播片段 · 可能不完整'), '任务卡标注直播片段');
  check(
      tasksPage.contains('if (task.pauseRequested ||') &&
          tasksPage.contains('state.resumeTask(task)'),
      '右滑方向感知暂停请求');
  check(projectFile('tool/verify_p0.dart').existsSync(), '提供可运行的 P0 行为测试');

  stdout.writeln('=== 21. 播放代理与切页播放 ===');
  final proxy = read('lib/services/streaming_proxy.dart');
  final rewriter = read('lib/services/playlist_rewriter.dart');
  check(
      proxy.contains('current.resolve(rawLocation)') &&
          proxy.contains('finalUri: current'),
      '播放列表按逐跳解析后的最终 URI 解析');
  check(proxy.contains('rewritePlaylistUrisSlotted('), '代理复用统一的槽位改写逻辑');
  check(
      proxy.contains('request.followRedirects = false') &&
          proxy.contains('_kMaxRedirects = 8'),
      '代理手动逐跳跟随重定向并限制跳数');
  check(proxy.contains('range == null'), 'Range 请求不命中整文件缓存');
  check(proxy.contains('cachedContentType(target)'), '缓存命中按扩展名给 MIME');
  check(proxy.contains('stableCacheKey(target)'), '缓存键使用稳定摘要');
  check(proxy.contains("scheme != 'http'"), '代理拒绝非 http(s) 回源');
  check(proxy.contains('proxyPathSuffix(path, target)'),
      '代理地址带可推断扩展名，HLS 不被误判为渐进式流');
  check(proxy.contains("route.startsWith('/hls')"), '代理路由兼容带文件名的路径');
  check(rewriter.contains('Utf8Decoder(allowMalformed: true)'),
      '容忍 BOM 与非 UTF-8 playlist');
  check(rewriter.contains('#EXT-X-MEDIA:'), '独立音轨标签被改写');
  check(rewriter.contains('SHA256Digest()'), '缓存摘要与下载分片同源');
  check(appState.contains('resetPageResources(keepPlayer: true)'),
      '切 tab 保留播放会话');
  check(
      projectFile('tool/verify_playback.dart').existsSync(), '提供可运行的播放链路行为测试');

  stdout.writeln('=== 22. P1 稳定性与 0.4.0 版本规则 ===');
  final scanner = read('lib/services/local_media_scanner.dart');
  check(appState.contains('scanLocalFilesDetailed()'), '目录扫描改用带完整性标记的结果');
  check(
      scanner.contains('class LocalFileScanResult') &&
          scanner.contains('final bool complete'),
      '扫描结果区分完整与部分');
  check(scanner.contains('errors++'), '单个条目读取失败会被记录');
  check(appState.contains('if (!scan.complete)'), '扫描不完整时不覆盖已有列表');
  check(appState.contains('bool get lastScanIncomplete'), '扫描状态可被界面读取');
  check(filesTab.contains('s.lastScanIncomplete'), '文件页提示扫描不完整');
  check(downloaderDart.contains('await sink.addStream('), '直链写入带背压');
  check(!downloaderDart.contains('sink.add(chunk)'), '不再无背压堆积分片');
  check(
      downloaderDart.contains('.takeWhile((_) => !canceled())'), '流式写入保留取消语义');
  check(
      downloaderDart.contains('cleanupStaleParts(') &&
          downloaderDart.contains("name.startsWith('ss_')"),
      '下载器提供孤儿分片目录清理');
  check(downloaderDart.contains('activeTaskIds.contains(name.substring(3))'),
      '清理时保留活跃任务分片');
  check(
      appState.contains('Future<({int dirs, int bytes})> cleanupStaleParts()'),
      '状态层暴露清理入口');
  check(
      appState.contains('unawaited(cleanupStaleParts());') &&
          tasksPage.contains("'清理残留临时分片'"),
      '启动自动清理 + 下载页手动清理入口');
  check(tasksPage.contains('Icons.cleaning_services_outlined'), '清除已完成的扫把图标保留');
  check(
      appState.contains(
          'for (final task in _tasks.where((t) => t.status.isFinished))'),
      '清除已完成任务时逐个标记为脱离');
  check(appState.contains('if (task.detached || !canStartConversion'),
      '转换入口拒绝已脱离任务');
  check('if (task.detached) return;'.allMatches(appState).length >= 8,
      '转换 / 导出 / 完成链路各 await 点都有脱离守卫');
  check(projectFile('tool/verify_p1.dart').existsSync(), '提供可运行的 P1 行为测试');

  stdout.writeln('=== 23. 发版护栏、品牌命名与 0.4.1 资源 ===');
  // 已正式发布的最高 versionCode；每次 Release 后上调，防止忘记 +1 或复用旧码
  const int publishedVersionCode = 98;
  final pubspecText = read('pubspec.yaml');
  final settingsText = read('lib/ui/settings_tab.dart');
  final gradleText = read('android/app/build.gradle.kts');
  final readmeText = read('README.md');
  final versionLine = RegExp(
          r'^version:\s*([0-9]+\.[0-9]+\.[0-9]+)\+([0-9]+)\s*$',
          multiLine: true)
      .firstMatch(pubspecText);
  final semver = versionLine?.group(1) ?? '';
  final currentCode = int.tryParse(versionLine?.group(2) ?? '') ?? 0;
  check(semver == '0.12.1', '当前展示版本为 0.12.1');
  check(currentCode > publishedVersionCode,
      'versionCode $currentCode 严格大于已发布最高值 $publishedVersionCode');
  check(
      settingsText.contains("appVersion = '$semver'"), '设置页版本与 pubspec 三段版本一致');
  check(readmeText.contains('v$semver'), 'README 版本历史含 v$semver');
  check(
      gradleText.contains('versionCode = flutter.versionCode') &&
          gradleText.contains('versionName = flutter.versionName'),
      'Gradle 版本号统一由 pubspec 派生');
  check(
      !RegExp(r'versionName\s*=\s*"').hasMatch(gradleText), 'Gradle 未硬编码展示版本');

  // MA8N 代号只允许以“迁移旧键”的形式残留，其余一律视为回归
  const legacyBrandKeys = <String>{
    'ma8_player_favorites',
    'ma8_playback_memory',
    'ma8_play_cache',
    'ma8_player_media',
  };
  final brandSources = <File>[
    ...Directory(joinPath(projectRoot, 'lib'))
        .listSync(recursive: true)
        .whereType<File>(),
    ...Directory(joinPath(projectRoot, 'tool'))
        .listSync(recursive: true)
        .whereType<File>(),
    ...Directory(joinPath(projectRoot, 'android/app/src/main'))
        .listSync(recursive: true)
        .whereType<File>(),
    projectFile('README.md'),
    projectFile('../README.md'),
    projectFile('../AGENTS.md'),
  ];
  final brandResidue = <String>[];
  for (final f in brandSources) {
    if (!f.existsSync()) continue;
    // 检查器自身持有旧代号字面量，跳过以免自我命中
    if (f.path.endsWith('verify_v35.dart')) continue;
    if (!RegExp(r'\.(dart|kt|md|xml)$').hasMatch(f.path)) continue;
    final text = f.readAsStringSync();
    // 只查大写代号，避免把小写迁移键（`ma8_...`）误判成回归
    if (RegExp(r'MA8N|MA8播放器|MA8Player|"MA8"|MA8_').hasMatch(text) ||
        text.toLowerCase().contains('ma8n')) {
      brandResidue.add(f.path);
    }
    for (final m
        in RegExp(r'ma8_[a-z_]+', caseSensitive: false).allMatches(text)) {
      final key = m.group(0)!.toLowerCase();
      if (!legacyBrandKeys.contains(key)) brandResidue.add('${f.path}: $key');
    }
  }
  check(brandResidue.isEmpty,
      '源码与文档已统一为 Nerelict（残留 ${brandResidue.take(3).join(' / ')}）');
  final favoritesText = read('lib/services/favorites.dart');
  final memoryText = read('lib/services/playback_memory.dart');
  check(
      favoritesText.contains('kLegacyStorageKey') &&
          favoritesText.contains('_migrate(prefs)'),
      '收藏键换名带一次性迁移，不丢历史收藏');
  check(
      memoryText.contains('kLegacyStorageKey') &&
          memoryText.contains('_migrate(prefs)'),
      '续播记忆键换名带一次性迁移');
  check(
      read('android/app/src/main/kotlin/com/nerelict/nerelict/PlayerPlatform.kt')
          .contains('deleteNotificationChannel(LEGACY_CHANNEL_ID)'),
      '旧通知渠道会被主动删除，不残留孤儿渠道');

  const res = 'android/app/src/main/res/';
  check(
      projectFile('${res}mipmap-anydpi-v26/ic_launcher.xml').existsSync() &&
          projectFile('${res}mipmap-anydpi-v26/ic_launcher_round.xml')
              .existsSync(),
      '提供 Android 12+ 自适应图标');
  check(projectFile('${res}drawable/ic_launcher_foreground.xml').existsSync(),
      '自适应图标前景为矢量资源');
  check(
      read('android/app/src/main/AndroidManifest.xml')
          .contains('android:roundIcon'),
      '清单声明圆形图标');
  var iconsOk = true;
  for (final dpi in const <String>[
    'mdpi',
    'hdpi',
    'xhdpi',
    'xxhdpi',
    'xxxhdpi'
  ]) {
    final f = projectFile('${res}mipmap-$dpi/ic_launcher.png');
    if (!f.existsSync() || f.lengthSync() < 1500) iconsOk = false;
  }
  check(iconsOk, '五档密度图标均已替换默认 Flutter 图标');

  final proxyText = read('lib/services/streaming_proxy.dart');
  check(
      proxyText.contains('Future<int> cacheSizeBytes()') &&
          proxyText.contains('Future<int> clearCache()'),
      '播放代理提供占用统计与清理');
  check(
      proxyText.contains('set maxCacheBytes') &&
          proxyText.contains('total > _maxCacheBytes'),
      '缓存上限可配置且裁剪按生效值执行');
  check(proxyText.contains("kLegacyCacheDirName = 'ma8_play_cache'"),
      '旧缓存目录换名后有清理入口');
  final settingsStateText = read('lib/state/settings_state.dart');
  check(
      settingsStateText.contains('kCacheLimitOptionsMb') &&
          settingsStateText.contains('setPlayerCacheLimitMb'),
      '设置层持久化缓存上限档位');
  check(settingsText.contains('_PlaybackCacheTile'), '设置页展示缓存占用与清理');
  check(projectFile('tool/smoke_device.dart').existsSync(), '提供可独立运行的真机冒烟脚本');

  stdout.writeln('=== 24. 0.4.2 选流、Cookie 鉴权与分片时序 ===');
  final parserText = read('lib/services/hls_parser.dart');
  check(parserText.contains('#EXT-X-MEDIA:'), '解析 #EXT-X-MEDIA 音轨 / 字幕组');
  check(parserText.contains('#EXT-X-BYTERANGE:'), '解析 #EXT-X-BYTERANGE 字节区间');
  check(parserText.contains("line == '#EXT-X-DISCONTINUITY'"),
      'DISCONTINUITY 精确匹配，不误算 DISCONTINUITY-SEQUENCE');
  check(parserText.contains('class HlsMasterPlaylist'),
      '主播放列表给出“码率 + 音轨 + 字幕”的完整结果');
  check(parserText.contains('separateAudioFor'), '能识别音轨被拆成独立流的档位');
  check(parserText.contains('discontinuities'), '断点数进入播放列表结果');

  final downloaderText = read('lib/services/hls_downloader.dart');
  check(downloaderText.contains('var chosen = master.pick(task.variantKey)'),
      '下载按用户选择的档位执行，不再硬取最高码率');
  check(
      downloaderText.contains('task.variantNote =') &&
          downloaderText.contains('audio == null') &&
          downloaderText.contains('会与画面合并成一个 MP4'),
      '音轨独立时留下可见说明，而不是静默降级或直接失败');
  check(downloaderText.contains('range: seg.hasRange'), '字节区间分片按 Range 请求');
  check(downloaderText.contains('字节区间不符'), '服务端忽略 Range 时报错，而不是把全量写进分片');
  check(downloaderText.contains('task.discontinuities = media.discontinuities'),
      '断点数记录到任务上');
  check(downloaderText.contains('resolveCookie'), '下载器支持注入 Cookie 解析');
  check(downloaderText.contains("headers['Cookie']"), '出站请求注入 Cookie 头');

  final cookieStoreText = read('lib/services/cookie_store.dart');
  check(cookieStoreText.contains("MethodChannel('com.nerelict/cookie')"),
      'Cookie 走独立平台通道');
  check(cookieStoreText.contains('Duration(seconds: 90)'),
      'Cookie 缓存有短有效期，跟得上签名刷新');
  check(
      !cookieStoreText.contains('logD') && !cookieStoreText.contains('print('),
      'Cookie 不写入日志');

  final activityText =
      read('android/app/src/main/kotlin/com/nerelict/nerelict/MainActivity.kt');
  check(
      activityText.contains('COOKIE_CHANNEL') &&
          activityText.contains('CookieManager.getInstance()'),
      '原生侧从 WebView 的 CookieManager 读取登录态');

  final taskModelText = read('lib/models/download_task.dart');
  check(
      taskModelText.contains("'variantKey': variantKey") &&
          taskModelText.contains("'variantNote': variantNote") &&
          taskModelText.contains("'discontinuities': discontinuities"),
      '选流结果与断点信息随任务持久化');
  // 0.4.4 起任务模型会持久化 Authorization / X-*；Cookie 仍由 CookieStore
  // 按站点实时取，磁盘上不留副本，这里断言的是“没有 Cookie 字段”而不是
  // “源码里不能出现 cookie 这个词”（注释里需要解释为什么排除它）。
  check(
      !taskModelText.contains("'Cookie'") &&
          !taskModelText.contains("'cookie'"),
      'Cookie 不作为字段写入任务模型（不落盘）');

  check(projectFile('lib/ui/variant_picker.dart').existsSync(), '提供下载前选流面板');
  check(read('lib/ui/variant_picker.dart').contains('音轨独立'),
      '选流面板把音轨独立的档位标注为不可选');
  check(projectFile('tool/verify_v042.dart').existsSync(), '提供 0.4.2 行为测试');

  stdout.writeln('=== 25. 点击捕获（浮层播放）===');
  final clickJsText = read('lib/services/click_sniff_js.dart');
  final clickModelText = read('lib/models/sniffed_media.dart');
  final aggregatorText = read('lib/services/resource_aggregator.dart');
  final browserText = read('lib/ui/browser_windows_page.dart');
  check(
      clickJsText.contains("addEventListener('pointerdown'") &&
          clickJsText.contains('capture: true, passive: true'),
      '点击在捕获阶段被动记录，不干扰页面交互');
  // 全脚本只允许三处阻止默认行为，且都属于“必须由我们接管”的场景：
  // 1. 刚识别出广告遮挡层的那一次点击（否则仍会触发广告层自己的跳转，
  //    click 目标在 pointerdown 时已锁定）；
  // 2. 附件直链：交给下载任务，不能让 WebView 去打开（0.6.0）；
  // 3. `target="_blank"` 的链接：WebView 侧没有 onCreateWindow，
  //    由 App 开新窗口（0.6.0 之前是降级成同页跳转）。
  // 除这三处之外，任何新增的 preventDefault 都视为回归。
  check(
      clickJsText.split('preventDefault(').length - 1 == 3 &&
          clickJsText.contains('blockClickUntil') &&
          clickJsText.contains("closest('a[href]')"),
      '遮挡层 / 附件 / target=_blank 三处接管才阻止默认行为');
  check(
      clickJsText.contains('MutationObserver') &&
          clickJsText.contains('ATTR_MS = 16000') &&
          clickJsText.contains('7200') &&
          clickJsText.contains('13200'),
      '点击后新插入的播放器在 16 秒归因窗口内被抓到（慢起播兜底）');
  check(
      clickJsText.contains('OVERLAY_MIN = 50') &&
          clickModelText.contains('kOverlayThreshold = 50'),
      '浮层阈值在脚本与模型两侧一致');
  check(
      clickModelText.contains('class ClickAttribution') &&
          clickModelText.contains('bool get overlayPlay'),
      '资源项带上点击归因与浮层判定');
  check(
      aggregatorText.contains('ClickAttribution? attribution') &&
          aggregatorText.contains('noteAttribution'),
      '聚合层支持把点击归因并到已有资源项');
  check(
      read('lib/services/browser_session.dart').contains("'ClickChannel'") &&
          read('lib/services/browser_session.dart').contains('kClickSniffJs'),
      '点击捕获通道与脚本已接入 BrowserSession（主界面与多窗口共用）');
  check(
      read('lib/ui/sniff_sheet.dart').contains('浮层捕获') &&
          browserText.contains('ClickEventType'),
      '资源面板可按浮层筛选');
  check(
      read('lib/state/settings_state.dart')
          .contains("_kClickCapture = 'click_capture'"),
      '点击捕获开关可持久化');
  check(projectFile('tool/verify_click_sniff.dart').existsSync(), '提供点击捕获行为测试');

  stdout.writeln('=== 26. 广告识别、跳转兜底与播放器健壮性 ===');
  final adFilterText = read('lib/services/ad_filter.dart');
  check(
      adFilterText.contains("'doubleclick.net'") &&
          adFilterText.contains('highConfidence'),
      '已知广告网络给出高置信判定');
  check(
      adFilterText.contains("'preroll'") &&
          adFilterText.contains('_adSegments'),
      '广告路径按整段匹配，而不是子串');
  check(!adFilterText.contains('contains(segment)'),
      '没有退化成子串包含判断（会误伤 download / shadow）');

  final aggregatorAd = read('lib/services/resource_aggregator.dart');
  check(
      aggregatorAd.contains('AdFilter.inspect(url)') &&
          aggregatorAd.contains('markSuspectAd'),
      '聚合时给广告项打标记');
  check(aggregatorAd.contains('orderForDisplay'), '提供真实项在前、广告沉底的展示排序');
  check(read('lib/services/sniff_store.dart').contains('orderForDisplay('),
      '嗅探列表使用统一排序（在每窗口的 SniffStore 里）');

  check(
      read('lib/services/takeover_arbiter.dart').contains('AdFilter.isAdUrl') &&
          browserText.contains('_onTakeoverUnresolved'),
      '自动接管跳过广告媒体，不确定时保留列表并提示');
  check(
      browserText.contains('_handleAdNavigation') &&
          browserText.contains('goBack()'),
      '点击后跳到高置信广告页会自动回退');
  check(browserText.contains('_autoSkippedAd'), '同一次广告跳转只回退一次，避免死循环');
  check(
      read('lib/ui/sniff_sheet.dart').contains("'疑似广告'") &&
          read('lib/ui/sniff_sheet.dart').contains('_SniffScope.ads') &&
          read('lib/ui/sniff_sheet.dart').contains('_matchesScope'),
      '面板提供疑似广告专属范围，默认只列非广告资源');
  check(browserText.contains('isHighConfidenceAd'), '只有高置信广告页才自动回退');

  final playerText = read('lib/ui/player_page.dart');
  check(playerText.contains('播放中断') && playerText.contains('core.error'),
      '运行期播放错误可见，不再是黑屏');
  // 0.9.5：重试入口带 retryProxy，用户可重新尝试代理
  check(
      playerText.contains('Future<void> _retry({bool retryProxy = false})') &&
          playerText.contains('PlayerErrorCard(') &&
          read('lib/ui/player_error_view.dart').contains("'重试'"),
      '播放错误提供重试入口');
  check(playerText.contains('_tick?.cancel()'), '重试前收掉旧定时器，避免重复计费');
  check(projectFile('tool/verify_ad_filter.dart').existsSync(), '提供广告识别行为测试');
  check(projectFile('docs/SPECS/v0.4.2-ad-adaptation.md').existsSync(),
      '提供广告适配的判断规则与边界说明');

  stdout.writeln('=== 27. 播放器触控与播放期弹窗守卫 ===');
  final playerTouchText = read('lib/ui/player_page.dart');
  check(playerTouchText.contains('const double kPlayerMinTap = 44'),
      '播放器控件热区下限 44dp');
  check(!playerTouchText.contains('visualDensity: VisualDensity.compact'),
      '不再使用 compact 密度（旧热区仅 28~34dp）');
  check(!playerTouchText.contains('scrollDirection: Axis.horizontal'),
      '控制条不再用横向滚动容器抢手势');
  check(playerTouchText.contains('bool get _inputShielded'),
      '播放器打开后 350ms 内屏蔽手势');

  final guardText = read('lib/services/playback_guard_js.dart');
  for (final fn in <String>['open', 'alert', 'confirm', 'prompt']) {
    check(guardText.contains('w.$fn = function'), '播放期接管 window.$fn');
    check(guardText.contains('w.$fn = o.$fn'), '关闭播放器还原 window.$fn');
  }
  check(
      browserText.contains('_syncPopupGuard') &&
          browserText.contains('kPlaybackGuardRestoreJs'),
      '播放结束立即还原网页弹窗出口');
  check(
      read('lib/state/settings_state.dart')
          .contains("'player_block_page_popups'"),
      '弹窗拦截有独立开关');
  check(
      projectFile('tool/verify_player_touch.dart').existsSync(), '提供播放器触控行为测试');

  stdout.writeln('=== 28. 遮挡层防护、错误文案与胶囊尺寸 ===');
  check(
      clickJsText.contains('looksLikeAdLayer') &&
          clickJsText.contains("alphaOf(st.backgroundColor) > 0.35"),
      '遮挡层判定保守：不透明遮罩不处理');
  check(
      clickJsText
          .contains("setProperty('pointer-events', 'none', 'important')"),
      '只关指针事件，不删节点');
  check(clickJsText.contains("Date.now() - shell.tapAt < 1500"),
      '点击后 1.5 秒内拒绝 window.open');
  check(clickJsText.contains('window.__ssClearLayers'), '提供手动清理遮挡层入口');
  check(
      read('lib/services/click_sniff.dart').contains('shield'), 'shield 事件可解析');
  check(read('lib/services/click_sniff_js.dart').contains('kClickSniffScanJs'),
      '手动清理遮挡层能力在脚本侧（scan 脚本）');
  check(read('lib/services/playback_error.dart').contains('视频源打不开'),
      '原始播放错误翻译成人话');
  check(
      playerTouchText.contains('const double kChipWidth = 50') &&
          playerTouchText.contains('FontFeature.tabularFigures()'),
      '倍速等四个胶囊等宽、数字不跳动');
  check(projectFile('tool/verify_ad_shield.dart').existsSync(),
      '提供遮挡层 / 错误文案 / 胶囊尺寸测试');

  stdout.writeln('=== 29. 多段 init / 分片组播放 / 响应体抓地址 / DASH 边界 ===');
  final dl29 = read('lib/services/hls_downloader.dart');
  check(dl29.contains('final initPaths = <String, String>{}'),
      '按分片切换 init，支持多段 #EXT-X-MAP');
  check(dl29.contains('if (key.isNotEmpty && key != writtenInit)'),
      '合并时 init 变化就重写');
  check(dl29.contains('暂不支持下载 DASH'), '.mpd 下载被明确拒绝');
  final sp29 = read('lib/services/streaming_proxy.dart');
  check(
      sp29.contains('playbackUrlForSegments') &&
          sp29.contains("request.uri.path.startsWith('/local')"),
      '分片组可合成播放列表边下边播');
  final sn29 = read('lib/services/sniffer_js.dart');
  check(sn29.contains('scanBody') && sn29.contains('res.clone()'),
      '从响应体里抓媒体地址（POST/JSON 站点）');
  check(projectFile('tool/verify_v043.dart').existsSync(), '提供 0.4.3 行为测试');
  check(projectFile('docs/SPECS/v0.4.3-unsniffable-catalog.md').existsSync(),
      '提供无法嗅探场景与适配方案文档');

  stdout.writeln('=== 30. 0.4.4 请求头透传 ===');
  final hp30 = read('lib/services/header_policy.dart');
  check(hp30.contains('class HeaderPolicy'), '存在请求头策略模块');
  check(
      hp30.contains('authorization|x-') &&
          hp30.contains('cookie|set-cookie|host'),
      '放行鉴权头、排除链路自管头');
  check(hp30.contains('kMaxValueLength') && hp30.contains(r"contains('\n')"),
      '超长与换行头值被拒绝（防头注入）');
  check(hp30.contains('tokenFor'), '代理令牌由地址派生');
  final sp30 = read('lib/services/streaming_proxy.dart');
  check(sp30.contains('_registerHeaders') && sp30.contains('_headersByToken'),
      '代理用内存表登记鉴权头，URL 不带头值');
  check(sp30.contains(r"'&h=$h'"), '代理地址只携带令牌');
  check(
      sp30.contains('Headers: headerToken') || sp30.contains('h: headerToken'),
      '分片沿用同一令牌');
  final sn30 = read('lib/services/sniffer_js.dart');
  check(
      sn30.contains('setRequestHeader') &&
          sn30.contains('XMLHttpRequest.prototype.send'),
      '嗅探脚本采集 XHR 请求头');
  check(sn30.contains('headersToList(init && init.headers'),
      'fetch 读取 init.headers');
  check(sn30.contains('seenHdr'), 'perf 先发现、网络后命中时可补报头');
  final dt30 = read('lib/models/download_task.dart');
  check(dt30.contains('requestHeaders') && dt30.contains("'headers'"),
      '下载任务可持久化鉴权头并随磁盘恢复');
  final pr30 = read('lib/models/player_request.dart');
  check(pr30.contains('Map<String, String> headers'), '播放请求携带鉴权头');
  check(projectFile('tool/verify_v044.dart').existsSync(), '提供 0.4.4 行为测试');

  stdout.writeln('=== 31. 嗅探提示不刷屏 ===');
  final browser31 = read('lib/ui/browser_windows_page.dart');
  check(!browser31.contains('播放器在跨域页面内'), '跨域播放器不再每点一次就弹提示');
  // 0.8.3：面板改读传入的 store（`store.hints`），不再读全局活动 store
  check(read('lib/ui/sniff_sheet.dart').contains('store.hints'),
      '跨域播放器仍记进候选，⚡ 面板仍可打开');
  check(browser31.contains('_mseNotified'), 'MSE 回扫提示每页只弹一次');
  check(browser31.contains('_shieldNotified'), '遮挡层提示仍然每页只弹一次');

  // 真机验证必须装正式签名包：一旦又回到“临时移走 key.properties 回退 debug 签名”，
  // 装机的包和对外发布的包就不是同一份产物，还会因为签名冲突被逼着卸载清数据。
  stdout.writeln('=== 32. 真机验证只装正式签名包 ===');
  final agents32 = read('../AGENTS.md');
  check(
      readmeText.contains('adb install -r') &&
          readmeText.contains('不要') &&
          readmeText.contains('debug 签名'),
      'README 说明真机装正式签名包、不再回退 debug 签名');
  check(agents32.contains('真机验证一律安装正式签名包'), 'AGENTS.md 固化“真机验证装正式签名包”');
  check(
      agents32.contains('INSTALL_FAILED_UPDATE_INCOMPATIBLE') ||
          agents32.contains('不能互相覆盖'),
      'AGENTS.md 记录两套签名不能互相覆盖');

  // 登录入口的四个出口：遮挡层误判、window.open、target=_blank、自定义深链。
  // 这四条任何一条回退，都会表现成“点了登录没反应”，所以逐条锁住。
  stdout.writeln('=== 33. 登录按钮不被自己的防护弄死 ===');
  final click33 = read('lib/services/click_sniff_js.dart');
  check(click33.contains("querySelector('form,input,select,textarea,dialog,'"),
      '含表单控件的层不判广告遮挡层');
  check(click33.contains('[aria-modal="true"]'), '对话框语义（aria-modal）同样豁免');
  check(click33.contains('wasKilled') && click33.contains('killedLayers'),
      '命中的层记入列表，不再向父层扩散');
  check(click33.contains('anyPlaying') && click33.contains('tapInPlayer'),
      'window.open 只在播放中或点在视频容器时拦');
  check(
      !click33.contains(
          'if (Date.now() - shell.tapAt < 1500) {\n          shell.popups++;'),
      '不再“点击后 1.5 秒内一律拒绝 window.open”');
  check(!click33.contains('location.href = target'),
      '不再用同页跳转降级（0.6.0 改成通知 App 开新窗口）');
  check(click33.contains("post({ t: 'blank'"),
      'window.open 与 target=_blank 都 post blank，由 App 开新窗口');
  check(click33.contains("post({ t: 'attach'"),
      '附件直链 post attach，进下载任务而不是在窗口里打开');
  final browser33 = read('lib/ui/browser_windows_page.dart');
  check(
      browser33.contains('_openDeepLink') &&
          browser33.contains('_loginSchemes'),
      '自定义 scheme 深链交给系统处理');
  check(browser33.contains('unawaited(_openDeepLink'), '导航拦截里异步转交深链');
  check(
      read('lib/services/open_external.dart').contains('com.nerelict/external'),
      '深链通道名与原生一致');
  final activity33 =
      read('android/app/src/main/kotlin/com/nerelict/nerelict/MainActivity.kt');
  check(
      activity33.contains('EXTERNAL_CHANNEL = "com.nerelict/external"') &&
          activity33.contains('Intent.ACTION_VIEW'),
      '原生侧用 ACTION_VIEW 打开深链');
  check(projectFile('tool/click_js_test.js').existsSync(), '提供点击脚本的 Node 行为验证');

  // 文件页：分类宫格 + 最近播放 + 单列行，视频不做独立页面。
  // 数据层的规则单独由 verify_media_meta.dart 跑，这里锁“结构没被改回去”。
  stdout.writeln('=== 35. 文件页与媒体元数据 ===');
  final kinds35 = read('lib/services/file_kinds.dart');
  check(kinds35.contains('ebook') && kinds35.contains('apk'), '类型细分出电子书与安装包');
  check(kinds35.contains("'.m3u8': LocalFileKind.video"), '.m3u8 归入视频（可播放）');
  check(kinds35.contains('kPlaylistExts') && kinds35.contains('isPlaylistName'),
      '清单文件单独识别');
  final meta35 = read('lib/services/media_meta.dart');
  check(
      meta35.contains('parsePlaylistText') && meta35.contains('formatDuration'),
      '清单解析与时长格式化在纯 Dart 层');
  check(meta35.contains("startsWith('#EXTM3U')"),
      '首个非空行必须是 #EXTM3U（防盗链的 HTML 不会被当成清单）');
  check(meta35.contains('resolutionLabel'), '分辨率档位化');
  final probe35 = read('lib/services/media_probe.dart');
  check(probe35.contains("'com.nerelict/media'"), '元数据走独立原生通道');
  check(probe35.contains('modifiedMs') && probe35.contains('_inflight'),
      '按 size+mtime 缓存并合并并发探测');
  check(probe35.contains('_maxSegmentChecks'), '清单分片核对有上限，不阻塞 UI');
  final activity35 =
      read('android/app/src/main/kotlin/com/nerelict/nerelict/MainActivity.kt');
  check(
      activity35.contains('MEDIA_CHANNEL = "com.nerelict/media"') &&
          activity35.contains('MediaMetadataRetriever'),
      '原生用 MediaMetadataRetriever 读时长与分辨率');
  final files35 = read('lib/ui/files_tab.dart');
  check(files35.contains('_KindGrid') && files35.contains('kGridKinds'),
      '分类宫格取代原来的类型 chips');
  check(!files35.contains('_FilterBar('), '旧的横向筛选条已移除');
  check(files35.contains('_SearchField') && files35.contains('_showSortSheet'),
      '搜索与排序入口在页内');
  check(files35.contains('_enterSelection') && files35.contains('_BatchBar'),
      '长按进多选、底部批量操作条');
  check(files35.contains('_showRowMenu') && files35.contains('_FileRow'),
      '行尾 ⋮ 菜单承载重命名/删除/信息');
  check(files35.contains('MediaProbe.instance.probe('), '行内元数据懒加载');
  check(!files35.contains('PlayerPage'), '视频不另开页面，直接走 Nerelict 播放器');
  check(projectFile('tool/verify_media_meta.dart').existsSync(),
      '提供文件页数据层的纯 Dart 断言');

  // 删除先落回收站：起因是一次真实的误删，成品视频直接被删掉、无法挽回。
  stdout.writeln('=== 36. 删除可撤销 ===');
  final trash36 = read('lib/services/file_trash.dart');
  check(trash36.contains("dirName = '.trash'"), '回收站目录是 .trash（扫描会跳过）');
  check(
      trash36.contains('keepFor') && trash36.contains('days: 7'), '回收站保留 7 天');
  check(trash36.contains('moveToTrash') && trash36.contains('restore('),
      '支持移入与还原');
  check(trash36.contains('_恢复_'), '同名文件还原时不覆盖，改名留痕');
  final state36 = read('lib/state/app_state.dart');
  check(state36.contains('FileTrash.moveToTrash('), '删除走回收站');
  check(state36.contains('return trashed'), '删除返回回收站路径供撤销');
  check(state36.contains('restoreFromTrash'), '提供撤销还原入口');
  check(
      state36.contains('FileManager.delete(path)'), '回收站搬不动时退回硬删，不让“删除”点了没反应');
  check(state36.contains('purgeExpired'), '过期回收站会被清理');
  final files36 = read('lib/ui/files_tab.dart');
  check(files36.contains("label: '撤销'"), '删除后给一次撤销机会');
  check(files36.contains('restoreFromTrash'), '撤销接到状态层');

  // 浏览整个内部存储：Android 11+ 只能靠“所有文件访问权限”，且必须用户手动开。
  stdout.writeln('=== 37. 全盘浏览（所有文件访问权限） ===');
  final manifest37 = read('android/app/src/main/AndroidManifest.xml');
  check(manifest37.contains('MANAGE_EXTERNAL_STORAGE'), '声明所有文件访问权限');
  final activity37 =
      read('android/app/src/main/kotlin/com/nerelict/nerelict/MainActivity.kt');
  check(activity37.contains('isExternalStorageManager'),
      '原生按 isExternalStorageManager 判断授权');
  check(
      activity37.contains('ACTION_MANAGE_APP_ALL_FILES_ACCESS_PERMISSION') &&
          activity37.contains('ACTION_MANAGE_ALL_FILES_ACCESS_PERMISSION'),
      '跳转到授权页，并对缺失该页的 ROM 兜底');
  check(activity37.contains('getExternalStorageDirectory'), '能给出内部存储根路径');
  final access37 = read('lib/services/storage_access.dart');
  check(
      access37.contains('hasAllFilesAccess') &&
          access37.contains('openSettings'),
      'Dart 侧封装检查与跳转');
  final scanner37 = read('lib/services/local_media_scanner.dart');
  check(
      scanner37.contains('scanDirectory(') && scanner37.contains('includeDirs'),
      '扫描支持任意目录与目录条目');
  check(scanner37.contains('isDir'), '目录是单独的条目类型');
  final files37 = read('lib/ui/files_tab.dart');
  check(
      files37.contains('_switchToStorage') &&
          files37.contains('_switchToDownloads'),
      '全盘视图与下载目录视图之间可切换');
  check(files37.contains('FileIndex') && files37.contains('_ensureIndex'),
      '全盘视图走常驻索引，切页不再重扫');
  check(files37.contains('_AccessCard') && files37.contains('_requestAccess'),
      '未授权时给出引导卡');
  check(
      files37.contains('didChangeAppLifecycleState'), '回到前台重新检查授权（系统设置里开完即生效）');
  check(
      files37.contains('_manageFiles') &&
          files37.contains('onMoved: _applyMoved'),
      '全盘视图的重命名与删除走统一管理面板，并把结果就地回写列表');
  check(files37.contains('_StorageNoiseBanner') == false,
      '不再显示分片 / 缓存过滤横幅：按固定策略过滤，不做开关');
  // 全盘可删之后，回收站必须记住原目录，否则撤销会把系统目录里的文件搬进下载目录
  final trash37 = read('lib/services/file_trash.dart');
  check(trash37.contains('originSuffix') && trash37.contains('_readOrigin'),
      '回收站记录原路径，撤销回到删除前的目录');
  check(
      trash37.contains('_moveEntity') &&
          trash37.contains('_copyEntity') &&
          trash37.contains('File(from).copy(target)'),
      '跨挂载点时 rename 失败退回“复制 + 删源”（Android 11+ 公共目录与私有目录不同挂载点）');
  check(files37.contains('_applyMoved'), '改名 / 删除后就地回写全盘列表');
  // 返回键必须先把“页面自己的子状态”问一遍：
  // 以前 main.dart 先无条件 setTab(0)，文件页的退多选/退目录永远轮不到。
  // 0.7.0 起文件 / 设置是路由，子状态退完后由页面自己 pop 回浏览器。
  final main37 = read('lib/main.dart');
  final backIdx = main37.indexOf('await state.handleBack()');
  check(backIdx > 0 && !main37.contains('setTab'), '返回键先问页面状态；没有底部导航可切');
  // 0.8.2：文件页自挂 PopScope，退完子状态自动放行（不再手工 pop）
  check(
      files37.contains('PopScope<Object?>(') &&
          files37.contains('canPop: _canLeaveFiles'),
      '文件页子状态退完后自动放行回浏览器（canPop 表达）');

  stdout.writeln('=== 39. 文件索引：补扫下载目录 / 看图 / 装机 ===');
  final scanner39 = read('lib/services/storage_scanner.dart');
  check(scanner39.contains('extraRoots'), '全盘扫描支持额外根（应用下载目录在 Android/ 下）');
  check(scanner39.contains('ctx.seen'), '主根与额外根重叠时按路径去重');
  check(
      scanner39.contains('onChunk') &&
          scanner39.contains('kScanChunkIntervalMs'),
      '扫描过程中按节流推送增量结果');
  check(scanner39.contains('depth: 1, includeNoise: includeNoise);'),
      '额外根从 depth 1 起算，不被 .nomedia 规则误杀');
  final index39 = read('lib/services/file_index.dart');
  check(index39.contains('Duration ttl') && index39.contains('needsScan'),
      '索引按 TTL 与 dirty 判断要不要重扫');
  check(index39.contains('markDirty'), '文件变更可主动置脏');
  check(index39.contains('applyMove'), '改名 / 删除就地回写，不触发重扫');
  check(index39.contains('_inflight'), '同一时刻只跑一轮扫描（单飞）');
  check(files37.contains('extraRoots:'), '下载目录作为额外根参与全盘扫描');
  check(files37.contains('appDownloadDir'), '额外根取自应用自己的产物目录');
  check(files37.contains('if (scanning && files.isNotEmpty)'),
      '有缓存时只显示细进度条，不整屏转圈');
  check(!files37.contains('_storageScanning'), '页面不再自己持有扫描状态');
  check(files37.contains("_app.addListener(_onAppNotify)"), '切回文件页时才按需触发刷新');
  final viewer39 = read('lib/ui/image_viewer_page.dart');
  check(viewer39.contains('PageView') && viewer39.contains('InteractiveViewer'),
      '图片可左右翻页与双指缩放');
  check(viewer39.contains('NeverScrollableScrollPhysics'),
      '放大后禁用翻页手势，避免“想平移却翻页”');
  check(viewer39.contains('getMaxScaleOnAxis'), '缩放倍数从变换矩阵读，不用手势累积值');
  check(files37.contains('ImageViewerPage'), '点图片进看图页');
  check(files37.contains('ApkInstaller.install'), '点安装包走原生安装通道');
  check(files37.contains('openUnknownSourcesSettings'), '未授权时能给出去授权入口');
  final state39 = read('lib/state/app_state.dart');
  check(state39.contains('filesChanged: true'), '下载完成 / 改名 / 删除后把索引置脏');
  check(state39.contains('refreshLocalFiles({bool filesChanged = false})'),
      '单纯切视图不置脏，避免“每次切页都重扫”');
  check(projectFile('tool/verify_files.dart').existsSync(), '提供可运行的索引行为测试');

  // 通行证是 HttpOnly，只能让 WebView 自己发一次请求，读它的真实出站头。
  stdout.writeln('=== 38. WebView 代取通行证 ===');
  check(activity37.contains('WEBPROBE_CHANNEL = "com.nerelict/webprobe"'),
      '原生注册代取通道');
  check(
      activity37.contains('shouldInterceptRequest') &&
          activity37.contains('requestHeaders'),
      '从真实出站请求头里取 Cookie');
  check(activity37.contains('wv.destroy()'), '抓到或超时都销毁 WebView');
  check(activity37.contains('18_000'), '代取有整体超时，不死等');
  // 光有状态码分不出“防盗链 403”和“人机验证 403”，正文才是判据。
  check(activity37.contains('__probeFetchResult'), '回传 fetch 的状态码与正文开头');
  check(activity37.contains('__probeDomainCookies'), '回传该域一共几份 Cookie');
  final res38 = read('lib/services/web_probe_result.dart');
  check(res38.contains('Cloudflare 挑战页'), '能认出正文是挑战页');
  check(res38.contains('该域一份 Cookie 都没下发'), '区分“该域没给 cookie”与“给了但没带上”');
  // 人机验证常是“先给挑战页、几秒后自动跳回”：只 fetch 一次正好撞在挑战页上，
  // 所以要一轮轮重试。
  check(
      activity37.contains('fetchLoop') &&
          activity37.contains('postDelayed(this'),
      '代取每 2 秒重试一次 fetch，给挑战页留出自动通过的窗口');
  check(activity37.contains('__probeFetches'), '回传一共试了几轮，区分“试过多次”与“只来得及一次”');
  // 这台 ROM 会过滤第三方应用的 Log.d——用 Log.i，并且**诊断必须回传给界面**，
  // 否则“为什么没抓到”只能靠用户描述。
  check(!activity37.contains('Log.d("NerelictProbe"'),
      '探针不用 Log.d（部分 ROM 会过滤第三方 debug 日志）');
  check(activity37.contains('Log.i("NerelictProbe"'), '探针用 Log.i');
  check(
      activity37.contains('__probeRequests') &&
          activity37.contains('__probeWithCookie') &&
          activity37.contains('__probePages'),
      '没抓到 Cookie 也要回传诊断字段，不能只回 null');
  check(read('lib/services/web_probe_result.dart').contains('隐藏页面'),
      '诊断能说清卡在“页面没开 / 没发请求 / 没带 Cookie”哪一步');
  final probe38 = read('lib/services/web_probe.dart');
  check(probe38.contains("'com.nerelict/webprobe'"), '两端通道名一致');
  check(probe38.contains('captureCookie'), '只对外暴露 Cookie 串');
  final hd38 = read('lib/services/hls_downloader.dart');
  check(hd38.contains('captureProbe') && hd38.contains('_clearanceOverrides'),
      '下载器接受代取结果并按 host 复用');
  final capIdx = hd38.indexOf('await _captureBeforeRetry();');
  final delayIdx =
      hd38.indexOf('await Future<void>.delayed(Duration(milliseconds: 400');
  check(
      capIdx > 0 && delayIdx > 0 && capIdx < delayIdx, '先补凭证再退避重试（顺序反了就白跑一次）');
  check(
      hd38.contains('missingClearance') ||
          hd38.contains('_lastClearanceSent == false'),
      '只在“缺通行证”时触发代取，不无脑抓');
  check(read('lib/state/app_state.dart').contains('WebProbe.capture('),
      '状态层把代取接到下载器');
  // 代取到的 Cookie 只有“重试时重新算头”才用得上：
  // 头在闭包外算一次的话，三次重试发的都是同一份旧头，代取等于白做。
  check(hd38.contains('每轮重试都重新算头'), '重试时重算请求头（否则代取到的 Cookie 用不上）');
  // 同一个地址、同样只剩 UA+Referer，播放代理（dart:io HttpClient）能取到、Dio 403：
  // 差异在客户端本身，所以失败时直接复用“已经跑通”的那套实现。
  check(
      hd38.contains('_fetchTextViaClient') &&
          hd38.contains('_fetchBytesViaClient'),
      '清单与分片都有“代理同款 HttpClient”兜底');
  final altIdx = hd38.indexOf('_fetchTextViaClient(url, referer, extra)');
  check(altIdx > 0, 'Dio 失败后才走兜底，不改变正常路径');
  check(activity37.contains('window.__nr'),
      'fetch 结果写到 window 上（evaluateJavascript 对 Promise 只回 {}）');

  // 用户实测：关掉“边下边播缓存”时 HLS 直连能播，开启后改走 Dart 代理就播不了。
  // 说明站点按 TLS / HTTP 栈识别客户端：ExoPlayer（Android 栈）能过，dart:io 被拒。
  check(activity37.contains('NATIVE_HTTP_CHANNEL = "com.nerelict/nativehttp"'),
      '原生提供 Android HTTP 栈的取字节通道');
  check(activity37.contains('HttpURLConnection'),
      '用与 ExoPlayer 同层的 HttpURLConnection');
  check(
      read('lib/services/native_http.dart')
          .contains("'com.nerelict/nativehttp'"),
      '两端通道名一致');
  check(hd38.contains('nativeFetch') && hd38.contains('_fetchTextFallback'),
      '下载兜底优先走原生栈');
  final nativeIdx = hd38.indexOf('_tryNative(url, headers, null)');
  final clientIdx = hd38.indexOf('_fetchTextViaClient(url, referer, extra);');
  check(nativeIdx > 0 && clientIdx > 0 && nativeIdx < clientIdx,
      '先原生、再 dart:io（顺序反了就还在用被拦的那条）');
  check(read('lib/state/app_state.dart').contains('NativeHttp.fetch'),
      '状态层把原生取字节接到下载器');

  // 代理失败不能直接报错：换个客户端就播不了，等于“开缓存”=“这个站废了”。
  final pp38 = read('lib/ui/player_page.dart');
  // 0.9.6：回退策略收口到可测的 PlaybackFallback，仍是单次回退
  final fallback38 = read('lib/services/playback_fallback.dart');
  check(
      pp38.contains('PlaybackFallback') &&
          fallback38.contains('manualRetry') &&
          !pp38.contains('_proxyBlockedHosts'),
      '代理失败时仅本次改直连，并记下失败原因供卡片展示');
  check(pp38.contains('proxy failed, retry direct'), '代理失败自动换直连重试，而不是直接甩错误');
  // 直链以前完全没有重试：被挑战只能直接失败，必须补一条“补凭证后重试”。
  check(
      hd38.contains('Future<Response<ResponseBody>> start()'), '直链下载抽出可重试的请求');
  final capCount = '_captureBeforeRetry()'.allMatches(hd38).length;
  check(capCount >= 2, '播放列表/分片与直链两条路都接了代取重试');
  check(files37.contains('if (!file.isDir) parts.add(file.sizeText)'),
      '目录行不显示大小');
  // 拦截器全局注册，必须各自判断“我是不是当前页”，否则会互相抢返回。
  // 0.7.0 起没有 tabIndex：文件页按“路由是不是当前页”判断，浏览器页只剩它一层。
  check(files37.contains("ModalRoute.of(context)?.isCurrent != true"),
      '文件页只在自己是当前路由时处理返回');
  check(!read('lib/ui/browser_windows_page.dart').contains('tabIndex'),
      '浏览器页不再判断 tabIndex（它就是最底层）');

  // 下载被 Cloudflare 挡下的两层原因：Cookie 读不到（可能 HttpOnly）与请求特征不像浏览器。
  // 方案见 docs/SPECS/v0.4.12-download-auth-recap.md，这里锁住“实现别走偏”：
  // 头只补浏览器必带的项、诊断三种情况不混、ExoPlayer 直连不被动过。
  stdout.writeln('=== 34. 回源请求的浏览器一致性与 403 诊断 ===');
  final bh34 = read('lib/services/browser_headers.dart');
  check(bh34.contains("'Sec-Fetch-Site'") && bh34.contains("'Sec-Fetch-Dest'"),
      '补齐 Sec-Fetch-* 三项');
  check(bh34.contains("'Accept': '*/*'"), '补 Accept');
  check(!bh34.contains("'User-Agent'") && !bh34.contains("'Cookie'"),
      '不产出 UA / Cookie（会覆盖真实会话）');
  // 注释里会提到 Range / sec-ch-ua 以解释“为什么不加”，所以只匹配作为键出现的形态
  check(!bh34.contains("'Range'") && !bh34.contains("'sec-ch-ua"),
      '不产出 Range，也不猜 sec-ch-ua（值必须与 UA 版本对应）');
  final hd34 = read('lib/services/hls_downloader.dart');
  check(hd34.contains('browserMediaHeaders(url'), '下载回源用到这份头');
  check(hd34.contains('describeAuthFailure('), '403 文案走统一诊断');
  check(hd34.contains('PageCookieProbe.lengthFor('), '诊断里带上页面可见 Cookie 读数');
  // “带了 9 项 Cookie”和“带了通行证”不是一回事：前者可能是 9 个无关的小饼干，
  // 后者才是能过 Cloudflare 的那一张。这一位决定下一步是代取凭证还是查指纹。
  check(
      hd34.contains('_lastClearanceSent') &&
          hd34.contains('hasClearanceCookie'),
      '记录这次带的 Cookie 里有没有通行证');
  check(
      read('lib/services/download_diagnosis.dart')
          .contains('kClearanceCookieNames'),
      '通行证名字表集中在诊断模块');
  // 播放器只发 UA + Referer 就能 200，下载多带 Cookie / Sec-Fetch 却 403：
  // 403 的第一步应该是“退回播放器那套头”，而不是去猜凭证。
  check(hd34.contains('_minimalHosts') && hd34.contains('_minimalTriedHosts'),
      '403 先降级到播放器的最小请求头');
  check(hd34.contains('_minimalTriedHosts.add(reqHost)'),
      '精简模式只给 UA + Referer，不写 Cookie');
  // Dio 的 BaseOptions 会合并进每个请求：那里还留着 `Accept: */*` 的话，
  // “精简模式”其实是 UA + Referer + Accept，跟播放代理并不一致。
  check(!hd34.contains("'Accept': '*/*'"),
      'BaseOptions 不再兜底带 Accept（否则精简模式名不副实）');
  check(hd34.contains('_lastHeaderNames') && hd34.contains('_headerNamesOf'),
      '记录本次实际发出的头名字，并带进错误提示');
  // “server 含 cloudflare 就算被挑战”是误判来源：普通防盗链 403 也会带这个头
  check(!hd34.contains("server.contains('cloudflare')"),
      '不再把 server: cloudflare 当成被挑战');
  check(hd34.contains("value('cf-mitigated')"), '只认 cf-mitigated 这个明确信号');
  // 播放代理**不能**跟着下载器一起加浏览器特征头：0.4.6 加过一次，
  // 把本来能播的 HLS 站点打回 403。播放是通的路径，不许拿来做实验。
  final proxy34 = read('lib/services/streaming_proxy.dart');
  check(!proxy34.contains('browserMediaHeaders'),
      '播放代理不加浏览器特征头（只发 UA + Referer + Cookie）');
  check(
      proxy34.contains(
              "req.headers.set('User-Agent', MediaSource.userAgent)") &&
          proxy34.contains("req.headers.set('Referer', referer)"),
      '播放代理的身份头仍是 UA + Referer 那套最小集合');
  check(read('lib/services/browser_headers.dart').contains('只给下载器用'),
      '浏览器头的适用边界写在模块里，避免再被复用');
  check(!read('lib/services/media_source.dart').contains('Sec-Fetch'),
      'ExoPlayer 直连不被动过（当前播放是通的）');
  check(read('lib/services/page_cookie_probe.dart').contains('lastHost'),
      '页面 Cookie 读数按 host 存，换站不串');
  // 0.8.3：探针不再有全局 attach（任一标签 dispose 会把大家的读法一起清掉）
  check(
      !read('lib/ui/browser_windows_page.dart')
              .contains('PageCookieProbe.attach(') &&
          read('lib/ui/browser_windows_page.dart')
              .contains('PageCookieProbe.refresh('),
      'WebView 侧每次带自己的读法刷新探针（不再是全局单例）');
  check(projectFile('tool/verify_browser_headers.dart').existsSync(),
      '提供头映射与诊断的纯 Dart 断言');
  check(projectFile('docs/SPECS/v0.4.12-download-auth-recap.md').existsSync(),
      '方案文档落在 docs 下');
  // 实测：master 与 media 两条 m3u8 都会因 Cookie 缺失被拦，换源绕不过这一层。
  // 提示不能再声称“换 video.m3u8 通常能过”。
  check(!hd34.contains('换那条下载通常能过') && hd34.contains('Cookie 这条仍然存在'),
      '提示不再承诺“换源就能过”（两条都被拦过）');
  check(
      hd34.contains('crossHost') &&
          read('lib/services/download_diagnosis.dart').contains('crossHost'),
      '跨域与 HttpOnly 分开判（分片的 Cookie 读数不通用）');

  // ---- 网页加载失败与后台小窗（0.4.13 之前的问题） ----
  //
  // 两件事曾经长期存在：① 只支持 HTTP 的站点被强行补 https，直接停在 WebView
  // 自带的“网页无法打开”页，既没有重试入口也没有超时兜底；② 切到后台后小窗
  // 被系统冻住、退到桌面就彻底消失。
  final tab35 = read('lib/ui/browser_windows_page.dart');
  // 部分 Android WebView 回调里 `isForMainFrame` 是 null；只有明确为 false
  // 才属于子框架，不能把 null 当成子框架静默忽略。
  check(
      tab35.contains('error.isForMainFrame == false') &&
          tab35.contains('_onLoadFailed(error)'),
      '主框架加载错误一律处理，不静默吞掉');
  check(tab35.contains('_armLoadWatchdog') && tab35.contains('25'),
      '主框架加载有超时兜底，不会无限转圈');
  check(
      tab35.contains('_autoScheme') &&
          tab35.contains("uri.replace(scheme: 'http')"),
      '只有 https 是补出来的时候才自动回退 http');
  check(tab35.contains('_httpRetried'),
      'http 回退按 host 只做一次，不会 https → http → https 来回跳');
  // 0.8.0：错误卡片抽到 tab_page_view.dart，两处共用
  check(
      read('lib/ui/tab_page_view.dart').contains('class TabLoadErrorCard') &&
          read('lib/ui/tab_page_view.dart').contains("'重试'") &&
          read('lib/ui/tab_page_view.dart').contains("'改用 HTTP'") &&
          read('lib/ui/tab_page_view.dart').contains("'回到首页'"),
      '加载失败落在可重试的应用内卡片上，而不是只剩 WebView 错误页');
  check(tab35.contains('网页无法打开') && tab35.contains('_reportErrorPage'),
      'HTTP 状态错误（4xx/5xx）也按错误页兜底，且不写进浏览历史');
  check(
      tab35.contains('Webpage not available'), '系统语言为英文时错误页标题也要拦掉，否则历史里会混进死链');
  check(tab35.contains('_loadToken'), '异步回调带加载令牌，旧页面的错误不会盖到新页面上');

  final mainDart = read('lib/main.dart');
  final playerDart = read('lib/ui/player_page.dart');
  final platformKt = read(
      'android/app/src/main/kotlin/com/nerelict/nerelict/PlayerPlatform.kt');
  final activityKt =
      read('android/app/src/main/kotlin/com/nerelict/nerelict/MainActivity.kt');
  check(
      activityKt.contains('onPictureInPictureModeChanged') &&
          activityKt.contains('notifyPipChanged'),
      '画中画进出状态回报给 Flutter');
  check(
      !activityKt.contains('onUserLeaveHint') &&
          !platformKt.contains('shouldEnterPip'),
      '不再接管首页键：切后台不等于进画中画');
  check(
      platformKt.contains('setAspectRatio(Rational(') &&
          platformKt.contains('coerceIn(0.418f, 2.39f)'),
      '画中画比例取视频自身宽高并夹到系统允许区间');
  final serviceKt = read(
      'android/app/src/main/kotlin/com/nerelict/nerelict/PlaybackService.kt');
  check(
      serviceKt.contains('FOREGROUND_SERVICE_TYPE_MEDIA_PLAYBACK') &&
          serviceKt.contains('startForeground('),
      '后台播放靠 mediaPlayback 前台服务保活，而不是画中画');
  check(
      manifest.contains('FOREGROUND_SERVICE_MEDIA_PLAYBACK') &&
          manifest.contains('foregroundServiceType="mediaPlayback"'),
      '清单里声明前台服务类型与权限，Android 14+ 才允许启动');
  check(
      platformKt.contains('"keepAlive"') &&
          platformKt.contains('PlaybackService.start(') &&
          platformKt.contains('PlaybackService.stop('),
      '保活服务随播放器生命周期开关，关掉播放器即停');
  check(
      playerDart.contains('keepAlive(true)') &&
          playerDart.contains('keepAlive(false)'),
      '播放器打开时开保活，关闭时撤掉服务与常驻通知');
  final keepAliveAt = playerDart.indexOf('platform.keepAlive(true)');
  final mediaGateAt = playerDart.indexOf('if (_settings.playerMediaControls)');
  check(keepAliveAt >= 0 && mediaGateAt > keepAliveAt,
      '保活在“媒体控制”判断之前打开，关掉通知控制也照样后台播');
  check(
      read('lib/services/player_core.dart')
          .contains('allowBackgroundPlayback: true'),
      '播放内核允许后台播放，不用默认的切后台暂停');
  check(
      playerDart.contains('Widget _buildPip()') &&
          !playerDart.contains('_buildPip() => _buildMini()'),
      'PiP 窗口只画画面，不复用带标题栏的小窗布局');
  check(
      mainDart.contains('Offstage(offstage: true') &&
          mainDart.contains('Positioned.fill(child: panel)'),
      'PiP 时收起页面但保留 State，画面铺满系统小窗');
  check(
      mainDart.contains('_PlayerLayer') &&
          mainDart.contains('builder: (context, child)'),
      '播放层挂在 MaterialApp.builder 上，是应用内最高层');

  // ---- 后台悬浮小窗（SYSTEM_ALERT_WINDOW）----
  final floatKt = read(
      'android/app/src/main/kotlin/com/nerelict/nerelict/FloatingPlayer.kt');
  check(manifest.contains('android.permission.SYSTEM_ALERT_WINDOW'),
      '清单里声明悬浮窗权限，否则系统设置页不会出现该开关');
  check(
      floatKt.contains('TYPE_APPLICATION_OVERLAY') &&
          floatKt.contains('Settings.canDrawOverlays'),
      '悬浮窗用系统级 overlay 窗口，开窗前先查授权');
  check(
      floatKt.contains('ExoPlayer.Builder(') &&
          floatKt.contains('setVideoTextureView('),
      '悬浮窗自带独立播放器并直接渲染到窗口纹理，不依赖 Flutter 画面');
  check(floatKt.contains('FLAG_NOT_FOCUSABLE'), '悬浮窗不拿焦点，盖在别人上面也不抢输入');
  check(
      floatKt.contains('bringToFront') &&
          platformKt.contains('FloatingPlayer.bringToFront'),
      '点小窗回到应用，而不是呆在原地不动');
  check(
      platformKt.contains('"showFloating"') &&
          platformKt.contains('"hideFloating"') &&
          platformKt.contains('"hasOverlayPermission"') &&
          platformKt.contains('"requestOverlayPermission"'),
      '悬浮窗的权限查询 / 申请 / 显示 / 隐藏都走同一条通道');
  check(
      platformKt.contains('private fun route(') &&
          platformKt.contains('override fun onPlay() = route("play")'),
      '媒体按键按“谁在播”分流：悬浮窗接管时不把动作转给已暂停的 Dart 侧');
  check(
      platformKt.contains('if (floatingActive) {') &&
          platformKt
              .contains('result.success(null)\n                        return'),
      '悬浮窗期间不接受 Flutter 侧冻结的会话状态');
  check(
      playerDart.contains('WidgetsBindingObserver') &&
          playerDart.contains('didChangeAppLifecycleState'),
      '播放器监听前后台，切换时在悬浮窗与本机内核之间交接');
  check(
      playerDart.contains('_enterFloating') &&
          playerDart.contains('_exitFloating') &&
          playerDart.contains('showFloating(') &&
          playerDart.contains('hideFloating()'),
      '切后台起悬浮窗、回前台收回并按进度接上');
  check(playerDart.contains('playerFloatingWindow'), '悬浮小窗是用户开关，默认不偷偷申请权限');
  final enterAt = playerDart.indexOf('await platform.hasOverlayPermission()');
  final showAt = playerDart.indexOf('await platform.showFloating(');
  check(enterAt >= 0 && showAt > enterAt, '每次弹窗前现查权限，用户收回权限后不会再弹');

  // ---- 悬浮小窗的形状与缩放 ----
  final stageKt = read(
      'android/app/src/main/kotlin/com/nerelict/nerelict/FloatingStageLayout.kt');
  check(stageKt.contains('const val ASPECT = 16f / 9f'),
      '小窗台面固定 16:9 横屏，竖屏视频不再把窗口挤成细长竖条');
  check(
      stageKt.contains('override fun onLayout(') &&
          stageKt.contains('videoAspect'),
      '画面按视频自身比例等比缩放后居中，两侧补黑边而不是拉伸变形');
  check(
      floatKt.contains('FloatingStageLayout(appContext)') &&
          floatKt.contains('onVideoSizeChanged('),
      '小窗用台面承载画面，并按解码器回报的真实比例重新适配');
  check(
      floatKt.contains('ACTION_POINTER_DOWN') &&
          floatKt.contains('private fun applyWidth('),
      '双指可以拉伸缩放小窗，缩放只改窗口宽高、不重建视图');
  check(
      floatKt.contains('putFloat("scale"') &&
          floatKt.contains('getFloat("scale"'),
      '缩放倍率记在本地，下次弹窗沿用用户挑的大小');
  check(!floatKt.contains('maxVideoHeight'), '窗口尺寸不再跟着视频比例走，宽度只由屏幕与缩放倍率决定');

  // ---- 首页改版（信息层级 / 首屏焦点 / 响应式）----
  //
  // 旧首页有两个输入框（地址栏 + 首屏搜索卡）、三张同款白卡、两块零信息量的
  // 空状态，首屏 5 个区块要滚动才能看完。改版把地址栏在首页收起，其余内容
  // 收成“继续上次 / 常用站点 / 分段内容区”三段。
  // 0.7.0：首页组件搬进 `browser_home_view.dart`，主界面与每个标签共用同一份
  final homeTab = read('lib/ui/browser_home_view.dart');
  final browserHome = read('lib/ui/browser_windows_page.dart');
  // 0.8.0：两态由 isHome 决定，首页用主页顶栏（没有地址栏）
  check(
      browserHome
              .contains('final showHome = active != null && active.isHome;') &&
          browserHome.contains('if (showHome)'),
      '首页收起地址栏：整页只剩搜索框一个输入焦点');
  check(
      browserHome.contains("'Nerelict'") &&
          browserHome.contains('fontSize: 17') &&
          browserHome.contains('fontWeight: FontWeight.w700'),
      '首页标题栏只留品牌与右侧动作');
  check(homeTab.contains('class ContinueCard') && homeTab.contains('继续上次 ·'),
      '首屏有“继续上次”，回访不用翻到第三屏');
  final continueIndex = homeTab.indexOf('class ContinueCard');
  final startPageAt = homeTab.indexOf('class BrowserHomeView');
  check(startPageAt >= 0 && continueIndex > startPageAt, '继续上次卡属于起始页，不进网页视图');
  // 0.7.4：去掉“快速访问”——它与常用站点重复，站点改为从收藏里挑
  check(
      homeTab.contains("const labels = <String>['收藏', '历史'];") &&
          !homeTab.contains('QuickAccessBody'),
      '分段只剩“收藏 / 历史”，没有重复的快速访问');
  check(
      homeTab.contains('class HomeSegment') &&
          homeTab.contains('AnimatedContainer'),
      '分段控件有选中态（主色淡底 + 主色文字）');
  check(
      homeTab.contains('class ShortcutSection') &&
          homeTab.contains('class ShortcutTile') &&
          homeTab.contains('width: 46'),
      '常用站点从 chip 改成 4 列图标宫格，单格点击目标约 90×70');
  check(
      homeTab.contains('class DashedHint') &&
          homeTab.contains('class DashedBorderPainter'),
      '空状态改成虚线细条，不再和真实内容卡长得一样');
  check(
      homeTab.contains('kHomePad = 20') &&
          homeTab.contains('kHomeGap = 22') &&
          homeTab.contains('kHomeRadius = 14'),
      '页面边距 / 区块间距 / 圆角收敛到唯一一组常量');
  check(
      homeTab.contains('fontSize: 15') &&
          homeTab.contains('fontSize: 12.5') &&
          homeTab.contains('fontSize: 11.5'),
      '字号阶梯回到 15 / 12.5 / 11.5 三档可读层级');
  check(homeTab.contains('BoxShadow(') && homeTab.contains('blurRadius: 8'),
      '浅色主题的卡片有淡投影，不再是 1px 描边的白条');
  check(
      homeTab.contains('maxWidth: 560') &&
          homeTab.contains('c.maxWidth >= 700') &&
          homeTab.contains('c.maxHeight < 640'),
      '窄屏定宽居中、宽屏两列、矮屏让出继续上次卡');
  check(
      !homeTab.contains('_WindowsEntryCard') && !homeTab.contains('_QuickChip'),
      '旧的通栏入口卡与 chip 组件已删除');
  check(
      homeTab.contains('class HomeContent') &&
          homeTab.contains('class _HomeContentState'),
      '首页内容区是独立组件，分段状态自持');
  // 0.7.0：主界面与标签页用的是同一个组件，不会再各改各的
  check(
      browserHome.contains('BrowserHomeView(') &&
          read('lib/ui/browser_windows_page.dart').contains('BrowserHomeView('),
      '主界面与每个标签共用同一张首页');

  final homeSearch = read('lib/ui/widgets/home_search_box.dart');
  check(homeSearch.contains('height: 52') && homeSearch.contains('width: 40'),
      '搜索框加高到 52dp，发送键是 40dp 实心圆');
  check(!homeSearch.contains('gradient: LinearGradient'),
      '搜索框不再用霓虹渐变环（与其余组件不是同一套语言）');
  check(read('lib/ui/site_icon.dart').contains('_fallback(p),'),
      'favicon 未下回来时先显示首字母色块，宫格不会留一块空白');

  stdout.writeln('=== 24b. 边下边播时的卡顿治理 ===');
  // 进度是按网络分片回调的，一个任务每秒上百次；直接 notifyListeners
  // 会把整棵树（含 IndexedStack 里没显示的页）一起重建，网页滚动就是在抢这部分的帧。
  check(
      appState.contains('void _notifyProgress()') &&
          appState.contains('_progressNotifyGap'),
      '下载进度通知做了合并，最多 8 次/秒');
  final runTaskStart = appState.indexOf('Future<void> _runTask(');
  final runTaskBody = runTaskStart < 0
      ? ''
      : appState.substring(runTaskStart, runTaskStart + 1600);
  check(
      runTaskBody.contains('_notifyProgress()') &&
          !runTaskBody.contains(
              'if (task.detached) return;\n          notifyListeners();'),
      'onUpdate 不再直接 notifyListeners');
  check(
      appState.contains(
          '_progressTimer?.cancel();\n      _progressTimer = null;\n      if (!task.detached) notifyListeners();'),
      '任务收尾时合并掉排队中的进度通知，只发一次最终状态');

  check(
      filesTab.contains('final state = context.read<AppState>()') &&
          !filesTab.contains('final state = context.watch<AppState>()'),
      '文件页不再整页订阅 AppState（它在 IndexedStack 里，看不见也会重建）');
  check(
      filesTab.contains('s.filesRevision') &&
          appState.contains('int get filesRevision'),
      '文件列表按版本号订阅，只有扫描落地才重建');
  check(
      filesTab.contains('class _ActiveDownloadsBanner') &&
          filesTab.contains('context.watch<AppState>().tasks'),
      '下载横幅自己订阅进度，列表不跟着刷新');
  check(
      appState.contains('int get sniffedCount') &&
          appState.contains('bool get hasUnfinishedTasks') &&
          !homeTab.contains('s.sniffed.length'),
      '给 select 提供标量口径，不再为了一个长度拷贝整张表');

  check(
      mainDart.contains('Selector<AppState, Object?>') &&
          !mainDart
              .contains('builder: (context, child) => Consumer<AppState>('),
      '浮层只订阅播放相关的值，不跟着下载进度重建');

  check(
      downloaderDart.contains('static Future<Uint8List> _decryptSegment') &&
          downloaderDart.contains('Isolate.run(() => aes128Decrypt('),
      'AES-128 分片解密挪到独立 isolate，不占 UI 线程');
  check(downloaderDart.contains('data.length < 128 * 1024'),
      '小分片仍走原地解密，不为几 KB 起 isolate');

  final proxyDart = read('lib/services/streaming_proxy.dart');
  check(
      proxyDart.contains('HttpClient _upstreamClient()') &&
          proxyDart.contains('idleTimeout'),
      '播放代理复用连接池，不再每个分片握一次 TLS');

  stdout.writeln('=== 40. 0.5.2 定时关闭 / 分享 / 存储概览 / 下载通知 ===');

  // ---- 定时关闭：纯逻辑先钉住口径 ----
  check(
      sleepRemainingText(const Duration(minutes: 12, seconds: 5)) == '13 分钟后关闭',
      '剩余时间向上取整到分钟，不说“12 分钟”骗人');
  check(
      sleepRemainingText(const Duration(seconds: 30)) == '30 秒后关闭', '最后一分钟给到秒');
  check(sleepRemainingText(Duration.zero) == '即将关闭', '归零时有兜底文案');
  check(
      sleepReachedTail(
          const Duration(minutes: 10), const Duration(minutes: 10)),
      '位置到达时长即判播完');
  check(
      !sleepReachedTail(
          const Duration(minutes: 1), const Duration(minutes: 10)),
      '中段不算播完');
  check(!sleepReachedTail(Duration.zero, Duration.zero),
      '时长读不出来（直播 / 元数据缺失）时不当成播完');
  check(sleepTimerMenuLabel(SleepTimerMode.off) == '定时关闭', '默认菜单项文案');
  check(
      sleepTimerMenuLabel(SleepTimerMode.minutes30,
              remaining: const Duration(minutes: 12))
          .contains('12 分钟后关闭'),
      '开着定时时菜单项回显剩余时间');
  check(kSleepTimerChoices.length == 4, '四档：15 / 30 / 60 / 播完当前');
  check(SleepTimerMode.minutes60.minutes == const Duration(minutes: 60),
      '档位与时长一一对应');

  // ---- 定时关闭：播放器接线 ----
  check(
      player.contains('_showSleepSheet') &&
          player.contains('kSleepTimerChoices'),
      '播放器三点菜单里有“定时关闭”入口');
  check(player.contains('sleepReachedTail(v.position, v.duration)'),
      '“播完当前”用位置监听判定，不拿首帧时长硬算');
  final disposeStart = player.indexOf('void dispose()');
  final sleepCancel = player.indexOf(
      '_sleepTick?.cancel();', disposeStart < 0 ? 0 : disposeStart);
  check(disposeStart > 0 && sleepCancel > disposeStart,
      'Timer 在 dispose 里取消，关掉播放器后不会去暂停别的页面');
  check(
      player.contains(
          '_sleepDeadline = minutes == null ? null : DateTime.now().add(minutes)'),
      '分钟档按截止时刻计时（切后台 / 悬浮窗接手照常走）');
  check(player.contains('if (_floating && core != null)'), '悬浮窗在播时先把画面收回来再暂停');

  // ---- 分享：路径声明不许放宽 ----
  check(
      !filePaths.contains('<root-path') &&
          !filePaths.contains('<external-path') &&
          !filePaths.contains('path="."'),
      'file_paths 没有放开根目录 / 整张存储');
  check(
      filePaths.contains('避免整个私有目录被外部读取') ||
          filePaths.contains('刻意不写 root-path'),
      'file_paths 里写明为什么只暴露这两处');
  check(activity.contains('"share" ->') && activity.contains('ACTION_SEND'),
      '原生侧复用 external 通道提供 share（ACTION_SEND）');
  check(activity.contains('getUriForFile') && activity.contains('EXTRA_STREAM'),
      '分享走 FileProvider 的 content://，不暴露 file://');
  final shareService = read('lib/services/file_share.dart');
  check(shareService.contains("MethodChannel('com.nerelict/external')"),
      'Dart 侧复用同一个通道名');
  check(
      shareService.contains('shareCopyName') &&
          shareService.contains('cleanupStale'),
      '声明目录外的文件复制到 cache/shared 并带清理');
  check(filesTab.contains("'分享'") && player.contains('_shareLocalFile'),
      '文件页行菜单与播放器菜单都有分享');
  check(
      filesTab.contains('plan.needsConfirm') &&
          player.contains('plan.needsConfirm'),
      '大文件复制前先确认体积');

  // ---- 存储概览：只读索引 ----
  final overviewPage = read('lib/ui/storage_overview_page.dart');
  final overviewPageFile = projectFile('lib/ui/storage_overview_page.dart');
  check(overviewPageFile.existsSync(), '提供存储概览页');
  check(
      overviewPage.contains('FileIndex.instance') &&
          overviewPage.contains('StorageOverview.fromFiles(_index.files)'),
      '概览只用 FileIndex 的常驻结果');
  check(
      !overviewPage.contains('scanAllStorage') &&
          !overviewPage.contains('ensureFresh'),
      '概览页不发起任何扫描');
  check(
      filesTab.contains('StorageOverviewPage') &&
          filesTab.contains('onOverview'),
      '入口收在文件页筛选行右侧（单一入口）');
  check(
      overviewPage.contains('deleteDownloadedFile') &&
          !overviewPage.contains('File(path).delete()'),
      '删除走 AppState → FileTrash，不在页面里硬删');
  check(read('lib/services/file_trash.dart').contains('File(from).copy(target)'),
      '回收站保留“复制 + 删源”退路（Android 11+ 跨挂载点 EXDEV）');

  // ---- 下载完成通知：两端名字一致 ----
  final notifyService = read('lib/services/download_notify.dart');
  final notifier = read(
      'android/app/src/main/kotlin/com/nerelict/nerelict/DownloadNotifier.kt');
  check(notifyService.contains("MethodChannel('com.nerelict/notify')"),
      'Dart 侧使用 com.nerelict/notify');
  check(
      activity
          .contains('private const val NOTIFY_CHANNEL = "com.nerelict/notify"'),
      '原生侧注册同名通道');
  check(notifier.contains('CHANNEL_ID = "nerelict_downloads"'),
      '下载完成用独立通知渠道 download');
  check(
      notifier.contains('EXTRA_OPEN_DOWNLOADS') &&
          activity.contains('onNewIntent'),
      '点通知回到应用，落点交给 Dart');
  check(
      mainDart.contains('DownloadNotify.instance.onOpenDownloads') &&
          mainDart.contains('DownloadTasksPage'),
      '前台界面把通知点击落到下载页');
  check(
      appState.contains('_queueDownloadNotice') &&
          appState.contains('_flushDownloadNotice'),
      '完成 / 失败合并成一条通知');
  check(appState.contains('if (_foreground && !busy) return;'),
      '全部完成且应用在前台时不发通知');
  check(
      notifier.contains('下载部分失败') && notifier.contains('下载完成'), '文案区分已完成与部分失败');
  check(!notifier.contains('filePath') && !notifier.contains('url'),
      '通知文案不暴露路径与地址');
  check(manifest.contains('android.permission.POST_NOTIFICATIONS'),
      '清单声明 POST_NOTIFICATIONS');
  check(!pubspec.contains('permission_handler'),
      '运行时授权走原生 requestPermissions，未引入权限插件');

  stdout.writeln('=== 41. 0.5.3 前后台播放交接（先接后放）===');
  final floatingKt = read(
      'android/app/src/main/kotlin/com/nerelict/nerelict/FloatingPlayer.kt');
  final handoffKt = read(
      'android/app/src/main/kotlin/com/nerelict/nerelict/PlayerPlatform.kt');
  final handoffDart = read('lib/services/floating_handoff.dart');
  final platformDart = read('lib/services/player_platform.dart');

  check(floatingKt.contains('override fun onRenderedFirstFrame()'),
      '就绪信号用 onRenderedFirstFrame，而不是 STATE_READY');
  check(floatingKt.contains('lp.alpha = 0f'), '预热期窗口 alpha 为 0（不先弹一块黑窗）');
  check(
      floatingKt.contains('p.volume = 0f') &&
          floatingKt.contains('p.volume = 1f'),
      '预热静音只改 player.volume，对齐后恢复');
  check(
      floatingKt.contains('fadeTo(1f, FADE_MS)') &&
          floatingKt.contains('const val FADE_MS = 150'),
      '淡入 150ms，且常量与 Dart 侧一致');
  check(floatingKt.contains('ALIGN_TOLERANCE_MS = 120L'),
      '对齐容差 120ms，不为几十毫秒打断画面');
  check(floatingKt.contains('fun align(positionMs: Long): Boolean'),
      '原生提供 align(positionMs)');
  check(floatingKt.contains('fun snapshot()'), '原生提供只读进度 snapshot（取状态与收窗分开）');
  check(
      floatingKt.contains('handler.post { onFailed() }') &&
          !floatingKt.contains('hide()\n                    onFailed()'),
      'onPlayerError 不再直接收窗，交回 Dart 走收尾顺序');

  check(handoffKt.contains('private const val READY_TIMEOUT_MS = 3_000L'),
      '原生等首帧 3 秒');
  check(
      handoffKt.contains('result.success("failed")') &&
          handoffKt.contains('answer("timeout")') &&
          handoffKt.contains('answer("ready")'),
      'showFloating 返回三态字符串');
  check(
      handoffKt.contains('"alignFloating" ->') &&
          handoffKt.contains('"floatingState" ->'),
      '通道注册 alignFloating 与 floatingState');
  check(
      handoffKt.contains('floating?.hide(FloatingPlayer.FADE_MS)') ||
          handoffKt.contains('fp.hide(FloatingPlayer.FADE_MS)'),
      'hideFloating 走淡出收窗');

  check(handoffDart.contains('if (raw is bool)'), 'Dart 兼容旧原生层的布尔返回');
  check(
      handoffDart.contains('kFloatingReadyTimeout') &&
          handoffDart.contains('Duration(seconds: 3)'),
      'Dart 侧超时常量同为 3 秒');
  check(
      handoffDart.contains('kFloatingFadeMs = 150') &&
          handoffDart.contains('kFloatingAlignToleranceMs = 120'),
      '淡入与对齐常量与原生一致');
  check(
      handoffDart.contains('FloatingEnterStep.pauseLocal') &&
          handoffDart.contains('FloatingExitStep.hideWindow'),
      '进出两段流程都有显式步骤枚举');

  check(
      platformDart.contains('Future<FloatingShowState> showFloating') &&
          platformDart.contains('Future<bool> alignFloating'),
      'Dart 侧接口改成三态 + align');
  check(platformDart.contains('Future<FloatingPlayback?> floatingState'),
      '取状态与收窗拆成两个方法');

  final enterBody = player.indexOf('Future<void> _enterFloating()');
  final enterText =
      enterBody < 0 ? '' : player.substring(enterBody, enterBody + 2600);
  check(
      enterText
          .contains('if (_floating || _disposed || _error != null) return;'),
      '切后台有 _floating 早退守卫，不会重复起窗');
  check(
      enterText.contains('FloatingShowState.failed') &&
          enterText.contains('floating unavailable, keep in-process playback'),
      'failed 时本机继续播，什么都不做');
  check(
      enterText.indexOf('FloatingShowState.timeout') <
          enterText.indexOf('await core.pause()'),
      'timeout 分支会暂停本机（防重音）');
  check(enterText.contains('alignFloating(core.position.inMilliseconds)'),
      '对齐用就绪时刻的本机位置，不是发起时的快照');
  check(
      enterText.indexOf('alignFloating') <
          enterText.lastIndexOf('core.pause()'),
      '先对齐再让位（先接后放）');

  final exitBody = player.indexOf('Future<void> _exitFloating()');
  final exitText =
      exitBody < 0 ? '' : player.substring(exitBody, exitBody + 2200);
  check(exitText.contains('await platform.floatingState()'), '回前台先取小窗进度');
  check(exitText.indexOf('_waitLocalBuffer') < exitText.indexOf('core.play()'),
      '先等本机缓冲再起播');
  // 0.12.0 起 _exitFloating 顶部多了原生内核共享实例的即时收窗分支（不 seek / 不静音），
  // 旧的“先静音起播再收窗”顺序只约束另一内核（非共享）走的那段。
  final legacyExitAt = exitText.indexOf('if (state != null) {');
  final legacyExit = legacyExitAt < 0 ? '' : exitText.substring(legacyExitAt);
  check(
      legacyExit.indexOf('setVolume(0)') < legacyExit.indexOf('core.play()') &&
          legacyExit.indexOf('core.play()') <
              legacyExit.indexOf('hideFloating()'),
      '先静音起播、再收窗（不叠音也不会黑一下）');
  check(exitText.indexOf('hideFloating()') < exitText.lastIndexOf('setVolume('),
      '收窗之后才恢复本机音量');
  check(
      player.contains('bool get _isForegroundNow') &&
          enterText.contains('if (_isForegroundNow)'),
      '首帧就绪后复查前台状态（快速折返不留在暂停态）');
  check(!player.contains('volume <= 0 ? 1 : volume'),
      '恢复音量原样还原，不把用户按到 0 的音量顶回 1');

  stdout.writeln('=== 42. 0.6.0 多窗口能力对等（BrowserSession）===');
  final sessionDart = read('lib/services/browser_session.dart');
  final storeDart = read('lib/services/sniff_store.dart');
  final policyDart = read('lib/services/session_policy.dart');
  final hostDart = read('lib/state/browser_host.dart');
  final windowsUi = read('lib/ui/browser_windows_page.dart');
  final clickJs = read('lib/services/click_sniff_js.dart');

  check(
      sessionDart.contains('class BrowserSession') &&
          sessionDart.contains("'SniffChannel'") &&
          sessionDart.contains("'ClickChannel'"),
      'BrowserSession 统一挂四个 JS 通道');
  check(
      sessionDart.contains('ClickEventType.blank') &&
          sessionDart.contains('ClickEventType.attach'),
      'blank / attach 在 session 里被分流，不进嗅探状态机');
  check(sessionDart.contains(r'catch(e){}'), '注入时每支脚本各自 try/catch，一支抛错不拖累其余');
  check(
      storeDart.contains('class SniffStore') &&
          storeDart.contains('void resetPage()'),
      '嗅探状态收进每窗口一份的 SniffStore');
  check(!appState.contains('final List<SniffedMedia> _sniffed'),
      'AppState 不再持有全局嗅探表');
  // 0.8.0：mainId 已删——主界面就是标签，嗅探只有一份口径（读活动标签）
  check(
      appState.contains('SniffStore get mainSessionStore') &&
          appState.contains(
              'SniffStore get _mainStore => _browserHost.active?.store'),
      '嗅探读活动标签的 store（不再有独立的主界面那一份）');
  check(
      hostDart.contains('class BrowserHost') &&
          !hostDart.contains('static const String mainId'),
      'BrowserHost 不再有 mainId 兜底分支');
  check(
      policyDart.contains('kAttachmentExtensions') &&
          policyDart.contains('bool isAttachmentUrl'),
      '附件扩展名与命名是纯策略（可 dart run 验）');
  check(!policyDart.contains('decideWindowOpen'),
      '“满额复用”只由 WindowRegistry 实现，不再养一份没人调用的策略');

  check(
      browser.contains('BrowserSession.attach') &&
          browser.contains('_app.browserHost.register(_session)'),
      '标签把 controller 交给 session');
  check(browser.contains('_app.browserHost.unregister(widget.windowId)'),
      '标签销毁时注销会话');
  // 0.8.0：分流在 BrowserSession 里（blank / attach / longpress 同级），
  // 标签 view 只负责接住之后怎么做
  check(
      read('lib/services/browser_session.dart')
              .contains('case ClickEventType.blank:') &&
          read('lib/services/browser_session.dart')
              .contains('case ClickEventType.attach:'),
      '点击事件分流覆盖 blank / attach');
  check(
      browser.contains('_onBlank(String url)') &&
          browser.contains('_onAttach(String url, String title)'),
      '标签页把 _blank 变成新标签、把附件变成下载任务');
  check(
      browser.contains('_newWindow(url: url)'), '点 _blank 直接开新标签（真的开窗，不再同页跳转）');
  check(windowsUi.contains('op.message') && windowsUi.contains('无法打开新标签'),
      '标签页在标签满 / 开标签失败时提示，不静默失败');

  check(windowsUi.contains('BrowserSession.attach'), '多窗口每个窗口一份 session');
  check(windowsUi.contains('SniffStore(label: widget.windowId)'), '嗅探状态按窗口隔离');
  // 0.8.0：标签页也用同一份完整面板（搜索 / 分组 / 筛选 / 批量下载）
  check(
      windowsUi.contains('_showSniffSheet') &&
          windowsUi.contains('showSniffedSheet'),
      '标签页用完整的嗅探面板（不再能力残缺）');
  check(
      windowsUi.contains('onOpenPlayer: _onTakeoverOpen') &&
          windowsUi.contains('void _onTakeoverOpen(OpenPlayerEffect effect)') &&
          windowsUi.contains('ephemeralHeaders: decision.ephemeralHeaders'),
      '多窗口按仲裁落定结果打开播放器并透传完整身份');
  check(
      !windowsUi.contains('_EdgeSwipeArea') &&
          !windowsUi.contains('onEdgeSwitch'),
      '没有边缘横滑（手势导航会抢，用户也不需要）');
  // 0.8.0：底部工具条整段删除，“长按切上一个”随之消失；
  // 切换统一走“点右上角标签数 → 选卡片”
  check(
      !windowsUi.contains('_switchWindow') &&
          !windowsUi.contains('onLongPress: () =>'),
      '长按切上一个已随底栏删除（切换走标签数按钮）');
  check(
      windowsUi.contains('_session.beginDocument(url)') &&
          read('lib/services/browser_session.dart')
              .contains('store.resetPage();'),
      '换页通过会话推进代次，只清本窗口的资源');

  check(
      clickJs.contains("post({ t: 'blank'") &&
          clickJs.contains("post({ t: 'attach'"),
      'JS 侧把 _blank 与附件改成 post 消息');
  check(!clickJs.contains('location.href = target'), '不再用同页跳转降级（会把原页面顶掉）');

  stdout.writeln('=== 43. 0.6.1 收口（切窗口停声 / 返回确认 / 下载入口）===');
  final probeJs = read('lib/services/player_probe_js.dart');
  final readme061 = read('README.md');
  final downloadPage061 = read('lib/ui/download_tasks_page.dart');

  // 切走窗口时暂停离开的窗口：脚本本身不动（播放器已在多处用它），只加调用点。
  // 真机验证时“点 + 新建窗口”这条路径漏过，所以收口成“监听活动窗口变化”一个点。
  check(
      probeJs.contains('const String kPauseWebVideosJs') &&
          probeJs.contains("querySelectorAll('video')"),
      '暂停脚本仍只停 <video>，不被本版改写');
  check(windowsUi.contains('kPauseWebVideosJs'), '多窗口页调用暂停脚本（切窗口停声）');
  check(
      windowsUi.contains('_windows.addListener(_onActiveWindowChanged)') &&
          windowsUi.contains('_windows.removeListener(_onActiveWindowChanged)'),
      '停声收口在“活动窗口变化”一个监听上，订阅与注销成对');
  // 0.7.6 起先 `setState` 再判断要不要停声，所以守卫写成 `!switched || ...`
  check(
      windowsUi.contains(
              'if (!switched || previous == null || previous == current) return;') &&
          windowsUi.contains('_pauseWindowMedia(previous)'),
      '暂停的是“离开的那个窗口”，不是进入的那个');
  check(!windowsUi.contains('_activateWindow'),
      '不再逐个入口包一层：点卡片 / 长按 / 点 + / _blank 开窗都走同一个监听');
  check(
      windowsUi.contains('vids[i].pause()') == false &&
          !windowsUi.contains('.play()'),
      '不自动续播（切回来不会突然出声）');
  // 0.8.0：主界面就是标签，没有“进多窗口页”这个动作了；
  // 切标签时的停声收口在“活动标签变化”监听里
  check(
      windowsUi.contains('_pauseWindowMedia(previous)'), '切标签时暂停离开的那个标签的网页媒体');

  // 返回：0.6.1 是“≥2 个窗口要确认”，0.7.0 改成“离开不关标签，只有全部关闭才确认”
  // 0.8.1：标签页不再自挂 PopScope（同一路由两个 PopScope 会把一次返回各处理一遍），
  // 改为向 AppState 登记拦截器，由根路由统一调度
  check(
      !windowsUi.contains('onPopInvokedWithResult') &&
          windowsUi.contains('addBackInterceptor(_handlePageBack)') &&
          windowsUi.contains('removeBackInterceptor(_handlePageBack)'),
      '标签页用返回拦截器接管页面层返回（登记与注销成对）');
  check(
      windowsUi.contains('resolvePageBack(') &&
          !windowsUi.contains("tooltip: '回到浏览器（标签保留）'"),
      '页面层返回走 back_router 判定，左上角返回箭头已删');
  check(
      windowsUi.contains('_confirmCloseAll') &&
          windowsUi.contains('将关闭') &&
          windowsUi.contains('页面与进度不会保留'),
      '只有“关闭全部标签”才二次确认');
  check(!windowsUi.contains('maybePop'), '不再用会绕过确认的 maybePop');

  // 下载入口与进行中圆点
  check(
      windowsUi.contains("unfinished > 0 ? '下载任务 · \$unfinished 个未完成' : '下载任务'") &&
          windowsUi.contains('onPressed: _openDownloadTasks') &&
          windowsUi.contains('DownloadTasksPage'),
      '顶栏有“下载任务”图标并跳到下载页（0.9.14 从 ⋮ 移出）');
  // 0.9.15：下载状态改挂顶栏下载图标，不再让标签数按钮兼任
  check(
      windowsUi.contains('unfinishedTaskCount') &&
          windowsUi.contains("unfinished > 9 ? '9+' : '\$unfinished'") &&
          !windowsUi.contains('_hasActiveDownload') &&
          !windowsUi.contains('hasActiveDownload:'),
      '未结束下载数量显在顶栏下载图标上，标签数按钮不再挂下载圆点');
  check(
      read('lib/ui/widgets/tab_count_button.dart')
          .contains('hasActiveDownload'),
      '标签数组件保留可选下载圆点参数（本版不再传入）');
  check(downloadPage061.contains('class DownloadTasksPage'),
      '下载页仍是任务队列的唯一实现（多窗口只是多一个入口）');

  // 0.8.0：角标换成右上角的“方框数字”，恒 ≥1（主界面自己就是一个标签）
  check(
      browser.contains('TabCountButton') &&
          browser.contains('count: state.count'),
      '右上角标签数按钮显示真实标签数（含主界面）');

  // README：0.6.0 推翻的两句不能再回来，满额描述与代码一致
  check(!readme061.contains('不注入嗅探') && !readme061.contains('轻量浏览上下文'),
      'README 不再写多窗口不注入嗅探');
  check(!readme061.contains('不会自动新开窗口'), 'README 不再写 window.open 不开新窗口');
  check(readme061.contains('拒绝新建') && readme061.contains('请先关闭一个'),
      'README 的满额描述与代码一致（拒绝新建并提示）');

  stdout.writeln('=== 44. 0.7.0 浏览器化（去底部导航 / 统一首页 / 标签页）===');
  final main070 = read('lib/main.dart');
  final home070 = read('lib/ui/browser_home_view.dart');
  final tabs070 = read('lib/ui/browser_windows_page.dart');
  final grid070 = read('lib/ui/tab_grid.dart');
  final browser070 = read('lib/ui/browser_windows_page.dart');
  final registry070 = read('lib/state/window_registry.dart');
  final model070 = read('lib/models/browser_window.dart');
  final files070 = read('lib/ui/files_tab.dart');
  final thumbsDoc = read('docs/SPECS/v0.7.0-tab-thumbnails.md');

  // 去掉底部导航：单页浏览器，小窗与面板的避让不再按 62dp
  check(!main070.contains('NavigationBar') && !main070.contains('IndexedStack'),
      'main.dart 不再有底部导航与三页 IndexedStack');
  check(main070.contains('static const double _navBarHeight = 0;'),
      '小窗 / 面板的底部避让不再留 62dp（只避系统手势条）');
  check(main070.contains('bottom: media.padding.bottom +'), '悬停提示的底部位置加上手势条高度');
  check(
      !read('lib/state/app_state.dart').contains('int get tabIndex') &&
          !read('lib/state/app_state.dart').contains('void setTab'),
      'AppState 不再有 tabIndex / setTab（没有标签可切）');

  // 文件与设置改为路由
  check(
      files070.contains('class FilesTab') &&
          browser070.contains(
              "motionPageRoute<void>(context, (_) => const FilesTab())"),
      '文件页是 push 出来的路由');
  // 0.8.0：设置仍在右上角 ⋮ 里（底栏删除后它也是首页“常用功能”的一格）
  check(
      browser070.contains('const SettingsTab()') &&
          browser070.contains('_runHomeAction'),
      '设置从右上角 ⋮ 与首页常用功能都能进');
  check(files070.contains('Navigator.of(context).maybePop()'),
      '文件页空态的“去浏览器”改成 pop');
  check(
      read('lib/ui/download_tasks_page.dart')
          .contains('Navigator.of(context).maybePop()'),
      '下载页空态的“去浏览器”改成 pop');

  // 统一首页
  check(
      home070.contains('class BrowserHomeView') &&
          home070.contains('class ContinueCard') &&
          home070.contains('class ShortcutSection') &&
          home070.contains('class HomeContent'),
      '首页四段都在共用组件里');
  check(
      home070.contains('class HomeActionsSection') &&
          read('lib/services/home_actions.dart').contains('HomeActionId.files'),
      '常用功能宫格含“文件”（0.7.4 从站点宫格挪过来）');
  check(!tabs070.contains('_WindowHomeView'), '标签页不再有自己那套只有搜索框的首页');

  // 标签状态提升
  check(
      main070.contains('ChangeNotifierProvider(') &&
          main070.contains('WindowsState()'),
      'WindowsState 提到应用级');
  check(!tabs070.contains('ChangeNotifierProvider<WindowsState>'),
      '标签页不再自建 WindowsState');
  check(tabs070.contains('if (_windows.count == 0)'),
      '进入标签页时只在没有标签时才新建（不每次多开一个）');
  // 0.8.1：`_leaveTabs` 随 0.8.0 的“标签页入口”一起退役，根路由只收起总览
  check(
      tabs070.contains('void _closeGrid()') &&
          !tabs070.contains('关闭全部 \$count 个标签？'),
      '返回只收起总览，不关标签');

  // 标签页按 Chrome 重排
  check(
      grid070.contains('class TabGridView') &&
          grid070.contains("hintText: '搜索标签页'") &&
          grid070.contains('crossAxisCount: 2'),
      '顶部动作行 + 搜索框 + 2 列网格');
  check(grid070.contains('切换为列表') && grid070.contains('切换为网格'), '网格 / 列表可切换');
  check(grid070.contains('class _TabCard') && grid070.contains('class _TabRow'),
      '卡片与列表两种形态');
  check(grid070.contains('RawImage(') && grid070.contains('class _TabPreview'),
      '内容区优先缩略图，取不到退化成主色首字');
  check(
      grid070.contains('onNew: full ? null : widget.onNew') &&
          grid070.contains('tabLimitMessage()'),
      '达到上限时“+”禁用并说明原因，不静默失败');
  check(
      tabs070.contains('captureThumbnail') &&
          tabs070.contains('RepaintBoundary('),
      '切走标签时截一张快照给总览卡片');

  // 缩略图可行性有结论，且没有为此新增原生通道
  check(
      thumbsDoc.contains('RepaintBoundary.toImage()') &&
          thumbsDoc.contains('可用'),
      '缩略图可行性结论写在 docs/SPECS/v0.7.0-tab-thumbnails.md');
  check(
      !read('android/app/src/main/kotlin/com/nerelict/nerelict/MainActivity.kt')
          .contains('PixelCopy'),
      'toImage 可用，不新增原生 PixelCopy 通道');

  // 模型与注册表
  check(
      model070.contains('final String? iconUrl') &&
          model070.contains("'iconUrl': iconUrl"),
      '标签快照带站点图标');
  check(
      registry070.contains('bool markUsed(String id)') &&
          registry070.contains('List<String> get leastRecentlyUsed'),
      '注册表记使用顺序（为 0.7.1 的 LRU 冻结预留）');
  check(registry070.contains('static const int maxWindows = maxTabs'),
      '标签总数上限改为取 tab_freeze 的 maxTabs（0.7.1 放到 20）');

  // 路由页必须自带底色：拆掉 IndexedStack 之后，没有上层 Scaffold 兜底，
  // 透明 Scaffold 会露出 Material 的 canvasColor，浅色主题下就是纯黑（0.7.7 修复）。
  for (final f in <String>[
    'lib/ui/settings_tab.dart',
    'lib/ui/files_tab.dart',
    'lib/ui/storage_overview_page.dart',
  ]) {
    final src = read(f);
    final name = f.split('/').last;
    check(!src.contains('backgroundColor: Colors.transparent'),
        '$name 的 Scaffold 不许用透明底（拆 tab 后会露黑）');
    check(src.contains('backgroundColor: p.bg'), '$name 的 Scaffold 必须自带 p.bg');
  }
  check(main070.contains('backgroundColor: p.bg'),
      '根 Scaffold 显式给底色，不依赖 Theme 的默认值');

  stdout.writeln('=== 45. 0.7.1 容量：20 个标签，按需冻结 ===');
  final freeze070 = read('lib/services/tab_freeze.dart');
  final registry071 = read('lib/state/window_registry.dart');
  final model071 = read('lib/models/browser_window.dart');
  final tabs071 = read('lib/ui/browser_windows_page.dart');
  final grid071 = read('lib/ui/tab_grid.dart');
  final readme071 = read('README.md');

  check(
      freeze070.contains('const int maxTabs = 20') &&
          freeze070.contains('const int maxLive = 5'),
      '容量常量：20 个标签、5 个活的');
  check(
      freeze070.contains('FreezePlan planFreeze(') &&
          freeze070.contains('protectedIds'),
      '冻结策略是纯函数，且能跳过被保护的标签');
  check(freeze070.contains('class FreezePlan') && freeze070.contains('allowed'),
      '能报告“全都在用时不允许再占活位”');

  check(registry071.contains('static const int maxWindows = maxTabs'),
      '标签总数上限取 maxTabs');
  check(registry071.contains('static const int maxLiveTabs = maxLive'),
      '活的 WebView 上限取 maxLive');
  check(
      registry071.contains('int get liveCount') &&
          registry071.contains('List<String> get liveIdsLeastRecentlyUsed'),
      '注册表能报活的标签数与它们的 LRU 顺序');
  check(
      registry071.contains('bool markFrozen(') &&
          registry071.contains('bool markLive('),
      '冻结 / 唤醒是快照上的状态切换');
  check(
      registry071.contains('bool setScrollY(') &&
          registry071.contains('y < 0) return false'),
      '滚动位置可记可读，负数是取错值不是“到顶部”');

  check(
      model071.contains('enum TabState') &&
          model071.contains('bool get isFrozen'),
      '标签快照带 frozen 状态');
  check(model071.contains('final double scrollY'), '标签快照带滚动位置');

  check(tabs071.contains('windows.where((w) => !w.isFrozen)'),
      'IndexedStack 只装活着的标签（冻结的不在树上）');
  check(
      tabs071.contains('Future<void> _freezeTab(String id)') &&
          tabs071.contains('_windows.markFrozen(id)'),
      '冻结 = 标状态 + 卸载 controller');
  check(
      tabs071.contains('void _wakeTab(String id)') &&
          tabs071.contains('_windows.markLive(id)'),
      '唤醒 = 标活，由 view 重建并 reload');
  check(tabs071.contains('Future<void> _freezeOverflow()'),
      '建 / 切之后按 LRU 把超额的冻掉');
  check(tabs071.contains('w.loading || _isPlaying(w.id)'), '正在加载或正在播放的标签不冻');
  check(
      tabs071.contains('window.scrollY') &&
          tabs071.contains('window.scrollTo(0,'),
      '唤醒后滚回切走时的位置');

  check(grid071.contains('kFrozenLabel') && grid071.contains('Opacity('),
      '冻结卡片降饱和并标“已暂停”');
  check(grid071.contains('tabLimitMessage()'), '上限文案取统一函数，不写死数字');

  check(readme071.contains('20') && readme071.contains('已暂停'),
      'README 写明 20 个标签与“已暂停”');
  check(readme071.contains('reload') || readme071.contains('重新加载'),
      'README 写明唤醒必然 reload');

  stdout.writeln('=== 46. 0.7.2 标签落盘与冷启动恢复 ===');
  final codec072 = read('lib/services/tab_codec.dart');
  final store072 = read('lib/services/tab_store.dart');
  final state072 = read('lib/state/windows_state.dart');
  final main072 = read('lib/main.dart');
  final page072 = read('lib/ui/browser_windows_page.dart');

  check(
      codec072.contains('class TabCodec') &&
          codec072.contains('static Map<String, Object?> encodeTab'),
      '编解码是纯 Dart（能 dart run 验）');
  check(!codec072.contains("import 'package:shared_preferences"),
      '纯 Dart 侧不 import shared_preferences（注释里提到不算）');
  check(
      codec072.contains("if (w.isHome) 'home': true"), '首页标签有可识别标记（否则恢复出来认不出）');
  check(codec072.contains('滚动') || codec072.contains('scrollY'), '滚动位置进 JSON');
  check(
      !codec072.contains("'tabState': ") &&
          codec072.contains('冻结态不进 JSON') == false,
      '冻结态不写进 JSON（用注释与结构保证）');
  check(codec072.contains('static List<BrowserWindow> applyLiveBudget'),
      '有“前 5 个活”的预算函数');
  check(
      codec072.contains('static TabRestoreResult decodeList') &&
          codec072.contains('TabRestoreStatus.failed'),
      '解析失败有独立状态，不抛异常');

  check(
      store072.contains('kStorageKey') && store072.contains('nerelict_tabs_v1'),
      '落盘键名是 nerelict_tabs_v1');
  check(
      store072.contains('if (tabs.isEmpty)') &&
          store072.contains('prefs.remove'),
      '空列表时删键，不留空数组');
  check(store072.contains('export') || store072.contains('TabCodec'),
      '存储层复用纯编解码');

  check(
      state072.contains('Future<void> restore()') &&
          state072.contains('bool get restoreDone'),
      '状态层有恢复接口与完成标记');
  check(
      state072.contains('_schedulePersist') ||
          state072.contains('void _schedulePersist()'),
      '落盘有合并窗口');
  check(state072.contains('Future<void> persistNow()'), '有立即落盘（切后台用）');
  check(
      main072.contains('WidgetsBindingObserver') &&
          main072.contains('AppLifecycleState.paused') &&
          main072.contains('persistNow'),
      '切后台强制落盘');
  check(page072.contains('ensureRestored()'), '进标签页先等恢复完成，避免抢先生成一个');
  // 0.8.7：冷启动从“只保当前 1 个”改成“保活动 + 最近两个”（kColdStartLive = 3）
  check(
      page072.contains('void _keepRecentLive()') &&
          page072.contains('leastRecentlyUsed.reversed') &&
          read('lib/services/tab_freeze.dart')
              .contains('const int kColdStartLive = 3;'),
      '恢复后保活最近 3 个标签（活动 + 最近两个）');
  check(page072.contains('reloadFromSnapshot'),
      '唤醒时按快照地址重新加载（view 复用旧 State，initState 不会重跑）');
  check(
      page072.contains('takeRestoreScroll'), '滚动位置由 view 主动取，不靠一次性 widget 参数');
  check(read('README.md').contains('不预加载'), 'README 写明恢复不预加载');

  stdout.writeln('=== 47. 0.7.3 标签分组与闲置归档 ===');
  final groups073 = read('lib/services/tab_groups.dart');
  final archive073 = read('lib/services/tab_archive.dart');
  final registry073 = read('lib/state/window_registry.dart');
  final grid073 = read('lib/ui/tab_grid.dart');
  final readme073 = read('README.md');

  check(
      groups073.contains('class TabGroup') &&
          groups073.contains('List<TabGroupBucket> bucketize'),
      '分组是纯 Dart：组模型 + 按组聚合');
  check(
      groups073.contains('kTabGroupColors') &&
          groups073.contains('String nextGroupId'),
      '组有预设色，新组 id 不与已有冲突');
  check(groups073.contains('kUngroupedLabel'), '未分组有固定展示名');
  check(groups073.contains('collapsedGroupIds'), '折叠状态由调用方传入，聚合函数不持有状态');

  check(
      archive073.contains('const Duration kArchiveIdleFor') &&
          archive073.contains('Duration(days: 7)'),
      '闲置阈值是 7 天');
  check(
      archive073.contains('List<String> pickArchivable') &&
          archive073.contains('isActive') &&
          archive073.contains('hasGroup'),
      '归档判定跳过当前 / 上组 / 首页标签');
  check(archive073.contains('const int kArchiveMax'), '归档有上限，不做无限堆积');
  check(archive073.contains('String archiveSummary'), '归档区文案统一');

  check(
      registry073.contains('List<TabGroup> get groups') &&
          registry073.contains('TabGroup addGroup('),
      '注册表管组');
  check(
      registry073.contains('bool removeGroup(String groupId)') &&
          registry073.contains('closeGroup'),
      '能只删组（标签留下）与整组关闭（连标签）');
  check(
      registry073.contains('List<BrowserWindow> get activeWindows') &&
          registry073.contains('int get archivedCount'),
      '活动与归档是两个口径');
  check(
      registry073.contains('bool get isFull => count >= maxWindows') &&
          registry073.contains('count => activeWindows.length'),
      '20 个上限只算活动标签（归档不占名额）');
  check(
      registry073.contains('bool archive(String id') &&
          registry073.contains('TabState.frozen'),
      '归档的标签同时被冻结（不占活的预算）');
  check(
      registry073.contains('lastUsedAt: DateTime.now().millisecondsSinceEpoch'),
      '使用时间写进快照（跨进程判闲置）');

  check(
      grid073.contains('class _GroupBar') && grid073.contains('ArchiveSection'),
      'UI 有分组条与归档区');
  check(
      grid073.contains('class _GroupHeader') && grid073.contains('_collapsed'),
      '组可折叠（折叠只出组头）');
  check(grid073.contains('class _CardMenu') && grid073.contains("收进归档"),
      '卡片菜单能移组与收进归档');
  check(grid073.contains('kFrozenLabel') || grid073.contains('isFrozen'),
      '冻结状态在卡片上仍可见');
  check(read('lib/state/settings_state.dart').contains('autoArchiveTabs'),
      '自动归档可在设置里关');
  check(readme073.contains('不占 20 个名额'), 'README 写明归档不占名额');

  stdout.writeln('=== 48. 0.7.4 每个标签都是一张首页 ===');
  final actions074 = read('lib/services/home_actions.dart');
  final home074 = read('lib/ui/browser_home_view.dart');
  final tabs074 = read('lib/ui/browser_windows_page.dart');
  final favPage074 = read('lib/ui/web_favorites_page.dart');
  final readme074 = read('README.md');

  check(
      actions074.contains('const List<HomeAction> kHomeActions') &&
          actions074.contains('HomeActionId.files') &&
          actions074.contains('HomeActionId.downloads') &&
          actions074.contains('HomeActionId.settings'),
      '常用功能三格是纯 Dart 常量表');
  // 0.7.4 收尾：历史 / 收藏在第三段已有入口，标签在标签页里是冗余——三格只留文件 / 下载 / 设置
  check(
      !actions074.contains('HomeActionId.history') &&
          !actions074.contains('HomeActionId.favorites') &&
          !actions074.contains('HomeActionId.tabs'),
      '常用功能不重复第三段的历史 / 收藏，也不放冗余的标签入口');
  check(actions074.contains('const int kQuickSitesMax = 8'), '常用站点上限 8');
  check(actions074.contains('quickSitesFullMessage'), '满了有提示文案，不静默丢弃');
  check(!actions074.contains("import 'package:flutter"),
      '功能定义不引 Flutter（可 dart run 验）');

  // 标签首页形态：isHome 时不出地址栏与底部工具条
  check(
      tabs074.contains('if (showHome)') &&
          tabs074.contains('_buildHomeTopBar(p, active)'),
      '标签停在首页时用主页顶栏，而不是地址栏');
  // 0.8.0：底部工具条整段删除，两种形态都没有
  check(
      !tabs074.contains('_buildBottomBar') &&
          !tabs074.contains('_bottomButton'),
      '底部工具条已整段删除（两种形态都没有）');
  // 0.8.0：顶栏的 `+` 删掉，新建只留在切换器顶栏
  check(
      tabs074.contains('Widget _buildHomeTopBar') &&
          tabs074.contains('TabCountButton') &&
          !tabs074.contains("tooltip: '新建标签'"),
      '主页顶栏是 品牌 / 标签数 / ⋮，没有 +');
  check(tabs074.contains('final showHome = active != null && active.isHome;'),
      '两态由 isHome 决定（与主界面 _hasPage 同一套判断）');

  // 首页三段：功能 → 站点 → 收藏 / 历史
  check(
      home074.contains('class HomeActionsSection') &&
          home074.contains('class ShortcutSection'),
      '首页有常用功能与常用站点两段');
  check(home074.contains('Text(\'常用功能\'') && home074.contains('Text(\'常用站点\''),
      '两段各有标题');
  final actionsIdx = home074.indexOf('child: actions');
  final shortcutsIdx = home074.indexOf('child: shortcuts');
  check(actionsIdx > 0 && shortcutsIdx > actionsIdx, '功能段在站点段之前（手段先于目标）');
  check(home074.contains('final sites = favorites.quickAccessItems'),
      '常用站点读收藏里的 quickAccess，不再写死');
  check(
      !home074.contains('hlsjs.video-dev.org') &&
          !home074.contains('www.baidu.com'),
      '写死的四个站点已删掉');
  check(!home074.contains('class QuickAccessBody'), '“快速访问”分段已删除');

  check(
      home074.contains('iconUrl: site.iconUrl') ||
          home074.contains('iconUrl: iconUrl'),
      '常用站点带收藏抓到的图标（取不到由 SiteIcon 降级）');
  check(favPage074.contains('加到常用站点') && favPage074.contains('canAddQuickSite'),
      '收藏页能加 / 移常用站点，并做上限判定');
  check(
      favPage074.contains('bookmark_add_outlined'), '收藏页用的是书签图标（与“收藏本页”的星标区分）');

  check(readme074.contains('常用功能') && readme074.contains('常用站点'),
      'README 写明首页两段的名称');
  check(readme074.contains('地址栏'), 'README 提到地址栏形态');

  stdout.writeln('=== 49. 返回键优先级与播放器生命周期 ===');
  final main049 = read('lib/main.dart');
  final tabs049 = read('lib/ui/browser_windows_page.dart');

  final state049 = read('lib/state/app_state.dart');

  String bodyOf(String src, String needle, [int len = 1200]) {
    final i = src.indexOf(needle);
    return i < 0 ? '' : src.substring(i, (i + len).clamp(0, src.length));
  }

  // 顺序：先关播放器 → 再退网页 → 再回首页
  final hb = bodyOf(main049, 'Future<void> _handleBack(');
  final closeIdx = hb.indexOf('state.closePlayer()');
  final pageIdx = hb.indexOf('await state.handleBack()');
  check(closeIdx > 0 && pageIdx > 0 && closeIdx < pageIdx, '主界面返回先关播放器，再让页面后退');
  check(
      !hb.contains('setPlayerMode(PlayerMode.panel)') ||
          hb.indexOf('setPlayerMode') > pageIdx,
      '全屏不再只缩成浮层：一次关干净，不用按第二下');

  // 0.8.1：播放器归壳层（main.dart 的 resolveShellBack），页面层只管
  // 总览 / 网页后退 / 回首页——两段顺序写在 back_router.dart 的两个纯函数里
  final hbT = bodyOf(tabs049, 'Future<bool> _handlePageBack()', 3200);
  check(!hbT.contains('closePlayer()'), '页面层不再自己关播放器（顺序交给壳层，避免两边各关一次）');
  check(hbT.contains('resolvePageBack(') && !hbT.contains('gridShown'),
      '页面层返回由 back_router 判定（0.8.4 起不再有“总览”这一维）');

  // 问题 1：标签页不再无条件离开
  check(
      tabs049.contains('Future<bool> _handlePageBack()') &&
          tabs049.contains('addBackInterceptor(_handlePageBack)'),
      '系统返回走统一优先级（登记拦截器，不自挂 PopScope）');
  check(!tabs049.contains('unawaited(_leaveTabs());'), '返回不再无条件走 _leaveTabs');
  check(hbT.contains('await controller.goBack()'), '能后退就退一页，而不是把标签页关掉');

  // 问题 2：小窗也不受保护
  check(!state049.contains('keepPlayer || _playerMode == PlayerMode.mini'),
      '小窗不再被 keepPlayer 保护：退出网页时一并关掉');
  check(
      main049.contains('state.closePlayer()') &&
          !bodyOf(main049, 'Future<void> _handleBack(')
              .contains('_playerMode == PlayerMode.mini'),
      '返回时不再区分形态，浮层 / 全屏 / 小窗都关');

  // 问题 3：退出网页（回首页）时收掉播放器（0.8.0：主界面与标签页是同一份实现）
  check(
      bodyOf(tabs049, 'void _goHomeActive()', 700)
          .contains('resetPageResources()'),
      '回首页时一并收播放器');
  check(
      bodyOf(tabs049, 'void _goHomeActive()', 700)
          .contains('resetPageResources()'),
      '标签页回首页时一并收播放器');

  // 退无可退时不要和“关播放器”抢：交回上层处理
  final sb = bodyOf(tabs049, 'Future<bool> _handlePageBack()', 2600);
  // 0.8.2：canGoBack 加了 400ms 超时，不再是 `await controller.canGoBack()` 的字面形态
  check(sb.contains('.canGoBack()') && sb.contains('await controller.goBack()'),
      '网页还能后退就退页，退到底才回首页');
  check(sb.contains('PageBack.notHandled') && sb.contains('return false'),
      '停在首页时交回壳层走退出流程');

  stdout.writeln('=== 50. 0.7.6 标签页切标签必须重建 ===');
  final tabs076 = read('lib/ui/browser_windows_page.dart');

  String seg(String needle, [int len = 1600]) {
    final i = tabs076.indexOf(needle);
    return i < 0
        ? ''
        : tabs076.substring(i, (i + len).clamp(0, tabs076.length));
  }

  // 根因：只靠 context.watch 时，同一帧里的多次状态变动会把重建合并掉，
  // 界面停在旧标签上（用户报的“点 + 没反应”“点首页回不去”）
  check(seg('void _onActiveWindowChanged()').contains('setState'),
      '活动标签变化时自己重建，不等 context.watch');
  final newWin = seg('void _newWindow(');
  check(newWin.contains('setState'), '新建标签后重建（点 + 立刻切到新标签）');
  final goHome = seg('void _goHomeActive()');
  check(goHome.contains('setState'), '回首页后重建（点首页真的回到主页形态）');
  check(seg('void _closeWindow(').contains('setState'), '关闭标签后重建（换到相邻标签）');
  check(seg('void _loadInWindow(').contains('setState'), '在标签里导航后重建（切到网页形态）');
  check(seg('void _closeGroup(').contains('setState'), '整组关闭后重建');
  check(seg('void _restoreAllArchived()').contains('setState'), '全部恢复归档后重建');

  // 首页形态与地址栏形态由 isHome 决定，两者不能同时出现
  check(
      tabs076.contains('final showHome = active != null && active.isHome;') &&
          tabs076.contains('_buildHomeTopBar(p, active)'),
      '两态由 isHome 决定：首页用主页顶栏，网页用地址栏');

  stdout.writeln('=== 51. 0.7.8 标签页入口与小窗返回 ===');
  final tabs078 = read('lib/ui/browser_windows_page.dart');
  final main078 = read('lib/main.dart');

  // 点“标签页”按钮就该看到总览：默认落在当前页等于“点了没反应”
  // 0.8.4：切换器是路由，没有“进来先看总览”这种初值了
  check(
      !tabs078.contains('_showGrid') &&
          !tabs078.contains('showGridInitially') &&
          tabs078.contains('bool _gridOpen = false;'),
      '切换器不再是页面内状态（0.8.4 改成独立路由）');
  check(
      !tabs078.contains('PageBack.closeGrid') &&
          tabs078.contains('_pushCovered<void>(_gridRoute())') &&
          !tabs078.contains('widget.onExit'),
      '切换器是独立路由：返回由 Navigator pop，不进判定表');
  // 0.9.2：新建后不再收起切换器，直接转发 `_newWindow`
  check(tabs078.contains('onNew: _newWindow,'), '总览里能新建标签，且建完留在切换器');

  // 小窗（mini）不抢返回：先退网页，退无可退才收窗
  check(
      main078.contains('playerIsMini: state.playerMode == PlayerMode.mini') &&
          main078.contains('ShellBack.closeMini'),
      '主界面的返回对小窗让路（判定在 back_router）');
  check(main078.contains('close mini player after page back'), '网页退无可退才关小窗');
  check(
      read('lib/services/back_router.dart').contains('playerIsMini') &&
          !tabs078.contains('app.playerMode'),
      '小窗让路收口在壳层（页面层不再判播放器形态）');

  stdout.writeln('=== 51b. 0.7.9 输入与退路 ===');
  final suggest079 = read('lib/services/url_suggest.dart');
  final closed079 = read('lib/models/closed_tab.dart');
  final closedStore079 = read('lib/services/closed_tabs.dart');
  final box079 = read('lib/ui/widgets/home_search_box.dart');
  final tabs079 = read('lib/ui/browser_windows_page.dart');
  final ws079 = read('lib/state/windows_state.dart');

  // 联想：纯 Dart、只读、收藏优先
  check(
      suggest079.contains('List<UrlSuggestion> buildSuggestions') &&
          suggest079.contains('const int kSuggestionMax = 8'),
      '联想是纯 Dart 函数，上限 8');
  check(!suggest079.contains("import 'package:flutter"),
      '联想不引 Flutter（可 dart run 验）');
  check(
      suggest079.contains('s.url.toLowerCase().contains(q)') &&
          suggest079.contains('s.title.toLowerCase().contains(q)'),
      'url 与 title 都参与不区分大小写匹配');
  check(suggest079.contains('if (q.isEmpty) return const <UrlSuggestion>[]'),
      '空查询返回空（不把首页内容重复一遍）');
  check(suggest079.contains('seen.add(suggestionKey(s.url))'),
      '同 URL 只出一条（按归一化键去重，尾斜杠 / 大小写不产生重复）');
  check(suggest079.contains('fromFavorite: true'), '收藏那条带标记（排序与图标都靠它）');
  check(!suggest079.contains('http.get') && !suggest079.contains('dio'),
      '不做网络搜索建议');

  // 输入框：订阅 controller、点击走 onSubmit
  check(
      box079.contains('_ctrl.addListener(_refreshSuggestions)') &&
          box079.contains('_ctrl.removeListener(_refreshSuggestions)'),
      '输入框订阅 / 注销 controller，成对');
  check(
      box079.contains('widget.onSubmit(s.url)') &&
          box079.contains('void _pick(UrlSuggestion s)'),
      '点候选走与手输相同的 onSubmit 路径');
  check(
      box079.contains('_showSuggestions = next.isNotEmpty'), '没有候选时不展开下拉（不占位）');

  // 最近关闭：模型纯 Dart、上限 5、同址替换
  check(
      closed079.contains('class ClosedTab') &&
          closed079.contains('const int kClosedTabsMax = 5'),
      '最近关闭快照模型 + 上限 5');
  check(!closed079.contains("import 'package:flutter"), '快照模型不引 Flutter');
  check(
      closed079.contains('List<ClosedTab> pushClosedTab') &&
          closed079.contains('...current.where((e) => e.url != tab.url)'),
      '同址再关替换而不是并存');
  check(closed079.contains('static ClosedTab? fromJson'), '坏数据能逐条跳过（返回 null）');
  check(closedStore079.contains("kClosedTabsKey = 'nerelict_closed_tabs_v1'"),
      '落盘键是版本化的 nerelict_closed_tabs_v1');
  check(closedStore079.contains('if (tab.url.isEmpty) return'),
      '空白首页不入栈（没有可恢复的内容）');
  check(closedStore079.contains('catch (_)'), '读写失败不抛，只丢恢复能力');

  // 页面接线
  check(tabs079.contains('unawaited(_windows.rememberClosed(snapshot))'),
      '关闭标签时把快照推进最近关闭');
  final closedPushIdx =
      tabs079.indexOf('unawaited(_windows.rememberClosed(snapshot))');
  final forgetIdx = tabs079.indexOf('_forgetTab(id);', closedPushIdx);
  check(closedPushIdx > 0 && forgetIdx > closedPushIdx,
      '入栈发生在 close / forget 之前（关了就取不到 url）');
  check(tabs079.contains('_showClosedTabs'), '有“最近关闭”弹层');
  check(tabs079.contains('_toggleFavorite'), '有“收藏本页 / 取消收藏”');
  check(tabs079.contains("return fav.contains(w.url!) ? '取消收藏' : '收藏本页';"),
      '已在收藏里时文案变成“取消收藏”');
  check(
      tabs079.contains('onPressed: hasPage ? _toggleFavorite : null') &&
          tabs079.contains('!active.isHome && (active.url?.isNotEmpty ?? false)'),
      '停在首页时“收藏本页”图标置灰（没有网址可收藏）');
  check(
      ws079.contains('Future<void> loadClosedTabs()') &&
          ws079.contains('Future<void> rememberClosed(BrowserWindow w)'),
      '状态层负责最近关闭的读写');

  // 三条关闭路径都要入栈（真机暴露过：只补了单条关闭，关闭全部没写盘）
  String seg79(String needle, [int len = 900]) {
    final i = tabs079.indexOf(needle);
    return i < 0
        ? ''
        : tabs079.substring(i, (i + len).clamp(0, tabs079.length));
  }

  check(seg79('void _closeAllTabs()').contains('rememberClosed'),
      '“关闭全部”逐条入最近关闭（否则误点后一条都找不回）');
  check(
      seg79('void _closeGroup(').contains('rememberClosed'), '“整组关闭”也逐条入最近关闭');
  check(seg79('void _closeWindow(').contains('rememberClosed'), '单个关闭入最近关闭');

  // 0.8.1：最近关闭只在切换器 ⋮ 里（页面 ⋮ 归位成“这一页”的四项）
  check(!tabs079.contains("value: 'closed'"), '页面 ⋮ 不再放最近关闭（归切换器）');
  check(read('lib/ui/tab_grid.dart').contains("value: 'closed'"),
      '总览顶栏也有最近关闭（0.7.8 起进标签页先看总览，只在页面里加等于看不到）');
  check(
      read('lib/ui/tab_grid.dart').contains('closedTabCount'), '总览菜单能显示最近关闭条数');

  // 版本与文档
  check(read('README.md').contains('最近关闭'), 'README 写到最近关闭');

  stdout.writeln('=== 52. 0.7.10 长按菜单与批量出口 ===');
  final lpJs = read('lib/services/long_press_js.dart');
  final lp = read('lib/services/long_press.dart');
  final sess = read('lib/services/browser_session.dart');
  final tabs710 = read('lib/ui/browser_windows_page.dart');
  final grid710 = read('lib/ui/tab_grid.dart');
  final browser710 = read('lib/ui/browser_windows_page.dart');
  final reg710 = read('lib/state/window_registry.dart');
  final settings710 = read('lib/state/settings_state.dart');
  final settingsUi710 = read('lib/ui/settings_tab.dart');
  final readme710 = read('README.md');

  // 脚本独立成文件，不动 click_sniff_js 的护栏
  check(
      lpJs.contains('const String kLongPressJs') &&
          !read('lib/services/click_sniff_js.dart').contains('longpress'),
      '长按脚本独立成文件，没有并进 click_sniff_js');
  check(
      'preventDefault'
              .allMatches(read('lib/services/click_sniff_js.dart'))
              .length ==
          3,
      'click_sniff_js 的 preventDefault 计数仍是 3（护栏未松动）');
  check(lpJs.contains('if (!hitOf(e.target)) return;'),
      'contextmenu 只在命中 a[href] / img 时才 preventDefault（文字留给原生选择）');
  check(lpJs.contains('insideVideo'), '视频优先给浮标，长按脚本不抢');

  // 解析层纯 Dart
  check(
      lp.contains('LongPressEvent? parseLongPress') &&
          !lp.contains("import 'package:flutter"),
      '解析层是纯 Dart（可 dart run 验）');
  check(
      lp.contains('bool shouldHandleLongPress') &&
          lp.contains("return t == 'a' || t == 'img'"),
      '只认 a 与 img');

  // 通道复用：longpress 在进嗅探状态机之前分走
  check(
      sess.contains('case ClickEventType.longpress:') &&
          sess.contains('parseLongPress(raw)'),
      'longpress 与 blank / attach 同级，在进状态机之前分走');
  check(sess.contains('if (longPress) kLongPressJs'), '注入受开关控制，关掉就不注入');
  check(sess.contains('final void Function(LongPressEvent event)? onLongPress'),
      'SessionHandlers 有 onLongPress');

  // 菜单三档
  check(
      browser710.contains('新标签打开') &&
          browser710.contains('复制链接') &&
          browser710.contains('下载'),
      '主界面菜单三档齐全');
  check(
      tabs710.contains('新标签打开') &&
          tabs710.contains('复制图片地址') &&
          tabs710.contains('下载'),
      '标签页菜单三档齐全');
  check(
      browser710.contains("case 'copy':") &&
          browser710.contains('Clipboard.setData'),
      '复制走系统剪贴板');

  // 0.6.0 漏掉的能力对等：标签页要接 onFloatMessage
  check(
      tabs710.contains('onFloatMessage: _onFloatMessage') &&
          tabs710.contains('用 Nerelict 打开'),
      '标签页也接了 onFloatMessage（0.6.0 漏的能力对等）');

  // 开关
  check(
      settings710.contains('bool get longPressMenu') &&
          settings710.contains('_kLongPressMenu = \'long_press_menu\''),
      '有“长按菜单”开关与版本化键名');
  check(settingsUi710.contains("const Text('长按菜单')"), '开关接进设置页');
  check(
      browser710.contains(
              'longPress: context.read<SettingsState>().longPressMenu') ||
          browser710.contains(
              'longPress: context.read<SettingsState>().longPressMenu'),
      '主界面注入读开关');
  check(
      tabs710
          .contains('longPress: context.read<SettingsState>().longPressMenu'),
      '标签页注入读开关');

  // 关闭其他
  check(reg710.contains('List<String> closeOthers(String keepId)'),
      '注册表有 closeOthers');
  check(reg710.contains('where((w) => w.id != keepId && !w.isArchived)'),
      'closeOthers 只关活动标签，归档区不动');
  // 0.8.1：这三项归切换器（0.8.0 §12 已定），页面 ⋮ 只留这一页的事
  check(
      tabs710.contains('_confirmCloseOthers') &&
          !tabs710.contains("child: const Text('关闭其他标签')") &&
          !tabs710.contains("value: 'close_all'"),
      '页面 ⋮ 不再放“关闭其他 / 关闭全部”（归切换器）');
  check(grid710.contains("value: 'close_others'"), '总览顶栏也有“关闭其他标签”');
  check(tabs710.contains('“最近关闭”最多保留') && tabs710.contains('kClosedTabsMax'),
      '超过 5 条时确认文案写明只保留 5 条');
  check(
      tabs710.contains('unawaited(_windows.rememberClosed(w))'), '关闭其他逐条入最近关闭');

  // 文档收口
  check(readme710.contains('最多同时开 20 个'), 'README 上限已改成 20');
  check(!readme710.contains('最多同时开 5 个'), 'README 不再说最多 5 个');
  check(!readme710.contains('谷歌快捷入口'), 'README 已删“快速访问”入口那行');
  check(
      read('docs/SPECS/README.md').contains('| 0.7.8 |') &&
          read('docs/SPECS/README.md').contains('| 0.7.7 |'),
      'SPECS 索引补了 0.7.7 / 0.7.8 两行');

  stdout.writeln('=== 53. 0.8.0 主界面就是标签 #1 ===');
  final tabs080 = read('lib/ui/browser_windows_page.dart');
  final host080 = read('lib/state/browser_host.dart');
  final app080 = read('lib/state/app_state.dart');
  final reg080 = read('lib/state/window_registry.dart');
  final main080 = read('lib/main.dart');
  final page080 = read('lib/ui/tab_page_view.dart');
  final count080 = read('lib/ui/widgets/tab_count_button.dart');
  final sheet080 = read('lib/ui/sniff_sheet.dart');
  final readme080 = read('README.md');

  // 主界面不再自建 WebView
  check(!main080.contains('BrowserTab()') && main080.contains('TabBrowserHost'),
      '根路由渲染 TabBrowserHost，不再用 BrowserTab');
  check(!File('lib/ui/browser_tab.dart').existsSync(),
      'browser_tab.dart 已删除（两套实现收成一套）');
  check(
      !main080.contains('showGridInitially') &&
          main080.contains('const TabBrowserHost()'),
      '根路由只放 TabBrowserHost，没有“先看总览”的初值（0.8.4）');

  // mainId 与独立主界面 store
  check(!host080.contains('static const String mainId'),
      'BrowserHost 不再有 mainId 兜底分支');
  check(
      app080
          .contains('SniffStore get _mainStore => _browserHost.active?.store'),
      '嗅探读活动标签的 store（只有一份口径）');

  // 标签数恒 ≥1
  check(
      reg080.contains('void _ensureOne()') &&
          reg080.contains('void ensureOne()'),
      '注册表保证标签数恒 ≥1');
  check(
      reg080.contains('if (activeWindows.isNotEmpty)'), '_ensureOne 先看有没有活动标签');

  // 顶部统一
  check(tabs080.contains('TabCountButton'), '右上角是标签数按钮');
  check(!tabs080.contains("tooltip: '新建标签'"), '顶栏没有 +（新建只留在切换器）');
  check(
      count080.contains('class TabCountButton') &&
          count080.contains('hasActiveDownload'),
      '标签数按钮带下载小圆点');

  // 底部条删除
  check(
      !tabs080.contains('_buildBottomBar') &&
          !tabs080.contains('_bottomButton') &&
          !tabs080.contains('_WindowCountIcon'),
      '底部工具条整段删除');
  check(!tabs080.contains('_switchWindow'), '长按切上一个随之删除');
  check(!tabs080.contains("tooltip: '回到浏览器（标签保留）'"), '左上角返回箭头已删');
  check(!tabs080.contains('Navigator.of(context).pop()'),
      '根路由不再 pop（否则最后一个标签关掉会黑屏）');

  // 网页形态 ⋮
  check(
      tabs080.contains("value: 'history'") &&
          tabs080.contains('unfinishedTaskCount'),
      '⋮ 里有历史记录，下载任务在顶栏图标（0.9.14）');
  check(tabs080.contains("value: 'close'"), '⋮ 里有关闭当前标签');
  check(!tabs080.contains("value: 'windows'"), '⋮ 里没有与标签数重复的“标签页”');

  // 页面能力没有因为主界面退役而回退
  check(tabs080.contains('_handleAdNavigation'), '广告跳转拦截在标签 view 里');
  check(tabs080.contains('_retryAsHttp') && tabs080.contains('_autoScheme'),
      'https 失败自动回退 HTTP 在标签 view 里');
  check(tabs080.contains('_armLoadWatchdog'), '25 秒加载看门狗在标签 view 里');
  check(tabs080.contains('_reportErrorPage'), 'HTTP 状态错误兜底在标签 view 里');
  check(tabs080.contains('_syncPopupGuard'), '播放期弹窗守卫在标签 view 里');
  check(tabs080.contains('showSniffedSheet'), '标签页用完整的嗅探面板');
  check(sheet080.contains('class SniffSheet') && sheet080.contains('全部下载'),
      '完整面板抽到 sniff_sheet.dart');
  check(
      page080.contains('class TabPageView') &&
          page080.contains('class TabLoadErrorCard'),
      '页面视图与错误卡片抽到 tab_page_view.dart');

  // 文档
  check(readme080.contains('主界面就是标签'), 'README 写明 0.8.0 的目标');
  check(readme080.contains('底部工具条整段删除'), 'README 写明底栏删除');

  stdout.writeln('=== 54. 0.8.1 返回只算一次、切换器不拆页面 ===');
  final router081 = read('lib/services/back_router.dart');
  final tabs081 = read('lib/ui/browser_windows_page.dart');
  final main081 = read('lib/main.dart');
  final grid081 = read('lib/ui/tab_grid.dart');
  final readme081 = read('README.md');
  final agents081 = read('../AGENTS.md');

  // 判定表本身
  check(
      router081.contains('enum ShellBack') &&
          router081.contains('ShellBack resolveShellBack('),
      '壳层判定（播放器 / 页面层 / 小窗 / 退出）在 back_router');
  check(
      router081.contains('enum PageBack') &&
          router081.contains('PageBack resolvePageBack('),
      '页面层判定（总览 / 后退 / 回首页）在 back_router');
  check(
      router081.contains(
              'if (hasPlayer && !playerIsMini) return ShellBack.closePlayer;') &&
          router081.contains('if (!pageTried) return ShellBack.askPage;') &&
          router081.contains('if (hasPlayer) return ShellBack.closeMini;'),
      '壳层顺序：播放器 → 页面层 → 小窗 → 退出');
  check(
      !router081.contains('gridShown') &&
          !router081.contains('PageBack.closeGrid') &&
          !router081.contains('enum PageBack {\n  /// 总览') &&
          router081.contains('if (!hasPage) return PageBack.notHandled;') &&
          router081.contains('if (canGoBack) return PageBack.backInPage;') &&
          router081.contains('return PageBack.goHome;'),
      '页面层顺序：后退 → 回首页 → 交回壳层（总览维随路由化删除）');

  // 同一路由只能有一个 PopScope
  check(!tabs081.contains('onPopInvokedWithResult'),
      '标签宿主不再自挂 PopScope（同一路由两个会被各处理一次）');
  check(
      tabs081.contains('addBackInterceptor(_handlePageBack)') &&
          tabs081.contains('removeBackInterceptor(_handlePageBack)'),
      '拦截器登记与注销成对');
  check(
      !tabs081.contains('Future<bool> _handleTabsBack()') &&
          tabs081.contains('Future<bool> _handlePageBack()'),
      '旧的多入口返回处理已并入 _handlePageBack');
  check(
      main081.contains('resolveShellBack(') &&
          main081.indexOf('resolveShellBack(') <
              main081.indexOf('await state.handleBack()'),
      '根路由先问壳层，再问页面层');

  // 切换器盖在页面上，不再替换 body
  check(
      !tabs081.contains('body: Stack(') &&
          !tabs081.contains('if (_showGrid)') &&
          tabs081.contains('body: SafeArea('),
      '页面就是 body，切换器不再和它挤在同一棵树里（0.8.4）');
  check(
      tabs081.contains('if (_showGrid)') == false &&
          tabs081.contains('Route<void> _gridRoute()') &&
          tabs081.contains('IndexedStack('),
      '切换器是一条 opaque:false 的路由，页面留在 IndexedStack 里');
  final openGrid081 = () {
    final i = tabs081.indexOf('Future<void> _openGrid()');
    return i < 0
        ? ''
        : tabs081.substring(i, (i + 520).clamp(0, tabs081.length));
  }();
  check(openGrid081.contains('_pauseWindowMedia(id)'),
      '进总览时暂停当前标签的网页媒体（页面不卸载了，不停就会继续响）');
  check(
      tabs081.contains('void _closeGrid()') &&
          !tabs081.contains('Future<void> _leaveTabs()'),
      '收起总览是独立动作，_leaveTabs 已删');

  // 菜单归位
  final menu081 = bodyOf(tabs081, 'Widget _buildMoreMenu(', 3200);
  check(
      menu081.contains("value: 'history'") &&
          menu081.contains("value: 'bookmarks'") &&
          menu081.contains("value: 'close'") &&
          menu081.contains("value: 'sniff'") &&
          menu081.contains("value: 'settings'") &&
          !menu081.contains("value: 'downloads'") &&
          !menu081.contains("value: 'favorite'"),
      '页面 ⋮ 余下五项：嗅探资源 / 历史记录 / 书签 / 设置 / 关闭当前标签；收藏与下载在顶栏');
  check(
      !tabs081.contains("value: 'close_others'") &&
          !tabs081.contains("value: 'close_all'") &&
          !tabs081.contains("value: 'closed'"),
      '最近关闭 / 关闭其他 / 关闭全部只在切换器 ⋮');
  check(
      !tabs081.contains("Text('回到浏览器')") &&
          !grid081.contains('onExit') &&
          !grid081.contains("Text('回到浏览器')"),
      '“回到浏览器”菜单项与参数已删（根路由下点了没反应）');

  // 死代码
  check(
      !tabs081.contains('class BrowserWindowsPage') &&
          !tabs081.contains('widget.onExit') &&
          !tabs081.contains('_BrowserWindowsView(\n        initialUrl'),
      'BrowserWindowsPage / 入口 initialUrl / onExit 已删');

  // 0.8.0 拆主界面时弄丢的 UA 采纳（0.8.1 补回）
  check(
      tabs081.contains('_adoptWebViewUserAgent') &&
          tabs081.contains('UserAgent.adopt(') &&
          tabs081.contains('controller.getUserAgent()'),
      'WebView 建好后把真实 UA 交给下载器与代理');

  // 文档
  check(readme081.contains('v0.8.1') && readme081.contains('返回只算一次'),
      'README 版本历史写了 0.8.1');
  check(
      !readme081.contains('关掉最后一个标签则回到浏览器首页') &&
          !readme081.contains('主界面与标签页共用一条顺序') &&
          !readme081.contains('底部“标签”按钮旁有一个小圆点'),
      'README 不再留 0.7.x 的标签页 / 底栏说法');
  check(
      agents081.contains('返回键只有一个调度者') &&
          agents081.contains('back_router.dart'),
      'AGENTS 写明返回键只有一个调度者');

  stdout.writeln('=== 55. 0.8.2 返回键归位到每条路由 ===');
  final files082 = read('lib/ui/files_tab.dart');
  final tabs082 = read('lib/ui/browser_windows_page.dart');
  final main082 = read('lib/main.dart');
  final router082 = read('lib/services/back_router.dart');

  // 文件页：从“AppState 拦截器”改成“自己挂 PopScope”
  check(
      !files082.contains('addBackInterceptor') &&
          !files082.contains('removeBackInterceptor'),
      '文件页不再向 AppState 登记拦截器（根路由拿不到栈顶路由的返回）');
  check(
      files082.contains('PopScope<Object?>(') &&
          files082.contains('canPop: _canLeaveFiles'),
      '文件页自己挂 PopScope，canPop 由子状态决定');
  check(
      files082.contains('bool get _canLeaveFiles') &&
          files082.contains('!_selecting') &&
          files082.contains('_query.isEmpty') &&
          files082.contains("_view != _FilesView.downloads") &&
          files082.contains('_filter == null'),
      '多选 / 搜索 / 下载视图 / 筛选四件套都参与判定');
  check(
      files082.contains('void _unwindSubState()') &&
          !files082.contains('Future<bool> _handleSystemBack()'),
      '_handleSystemBack 改名 _unwindSubState，不再返回 bool');
  final unwind082 = bodyOf(files082, 'void _unwindSubState()', 900);
  check(
      unwind082.isNotEmpty && !unwind082.contains('Navigator.of(context).pop'),
      '退子状态里不再手工 pop（放行交给 canPop）');
  check(
      files082.contains('onPopInvokedWithResult: (bool didPop, Object? _)') &&
          files082.contains('if (didPop) return;'),
      'PopScope 只在被拦下时退子状态，放行时不动');

  // 总览：先开再截图
  final openGrid082 = bodyOf(tabs082, 'Future<void> _openGrid()', 900);
  final capIdx082 = openGrid082.indexOf('unawaited(_captureThumbnail(id))');
  final pushIdx082 = openGrid082.indexOf('_pushCovered<void>(_gridRoute())');
  check(capIdx082 > 0 && pushIdx082 > 0, '截图与 push 都在 _openGrid 里');
  check(!openGrid082.contains('await _captureThumbnail'),
      '截图不 await，不挡着打开切换器（重页面上不再像没反应）');
  // 取到下一个方法之前为止，避免把 _forgetTab 里的 remove 算进来
  final thumb082 = bodyOf(tabs082, 'void _onThumbnail(', 432);
  check(
      thumb082.contains('if (image == null) return;') &&
          !thumb082.contains('_thumbnails.remove('),
      '截图返回 null 不再删掉已有缩略图（并发时的那张好图）');

  // 地址栏：有焦点时让路
  final sync082 = bodyOf(tabs082, 'void _syncUrlBar(', 700);
  final focusIdx = sync082.indexOf('_urlFocus.hasFocus');
  final stampIdx = sync082.indexOf('_syncedUrl = expected');
  check(focusIdx > 0 && stampIdx > 0 && focusIdx < stampIdx,
      '有焦点时不同步，且**不**推进 _syncedUrl（否则失焦后永远同步不回来）');
  check(
      tabs082.contains('_urlFocus.addListener(_onUrlFocusChanged)') &&
          tabs082.contains('void _onUrlFocusChanged()'),
      '失焦时补一次地址同步');

  // 返回链：超时兜底 + 不阻塞
  check(
      tabs082.contains('milliseconds: 400') &&
          tabs082.contains('canGoBack timeout, using cached='),
      'canGoBack 有 400ms 超时，超时改用缓存值（0.9.1 起不再硬判“不能后退”）');
  check(tabs082.contains('unawaited(_refreshNav(id, controller))'),
      '后退后的导航状态刷新不挡返回');

  // 退出武装：消费即作废
  check(router082.contains('DateTime? exitArmAfterPageBack('),
      '武装作废抽成纯函数（可 dart run 测）');
  check(
      main082.contains('final consumed = await state.handleBack();') &&
          main082.contains('exitArmAfterPageBack(_lastBackAt, consumed)'),
      'HomeScreen 页面层消费返回后清武装');

  // 关闭其他：只剩一个标签就收起切换器（0.8.4 改成 pop 路由）
  check(tabs082.contains('if (_windows.count <= 1) _closeGrid();'),
      '“关闭其他”只剩一个标签时收起切换器');

  // 文档
  final readme082 = read('README.md');
  check(readme082.contains('v0.8.2') && readme082.contains('返回键归位到每条路由'),
      'README 版本历史写了 0.8.2');

  stdout.writeln('=== 56. 0.8.3 嗅探跟对人（接线型断言）===');
  final host083 = read('lib/state/browser_host.dart');
  final rule083 = read('lib/state/active_session_rule.dart');
  final tabs083 = read('lib/ui/browser_windows_page.dart');
  final sheet083 = read('lib/ui/sniff_sheet.dart');
  final probe083 = read('lib/services/page_cookie_probe.dart');

  // 判定本身
  check(
      rule083.contains('String? resolveActiveSessionId(') &&
          rule083
              .contains("if (preferred != null && live.contains(preferred))"),
      '活动会话判定是纯函数（dart run 可测）');
  check(
      host083.contains('resolveActiveSessionId(') &&
          host083.contains('static String? resolveActiveId('),
      'BrowserHost 转发这条判定');

  // 接线：这一版的重点，断言的是**调用点**而不是被调用方存在
  final activeCb083 = bodyOf(tabs083, 'void _onActiveWindowChanged()', 1600);
  check(activeCb083.contains('browserHost.activate(current)'),
      '切标签时真的调用了 browserHost.activate');
  check(
      activeCb083.indexOf('browserHost.activate(current)') <
          activeCb083.indexOf('if (!switched'),
      'activate 在“没切换就 return”之前：首帧进入也要归位');
  final sessCb083 = bodyOf(tabs083, 'void _onSessionReady(', 700);
  check(
      sessCb083.contains('if (id == _windows.activeId)') &&
          sessCb083.contains('browserHost.activate(id)'),
      '会话就绪时若正是活动标签，补一次 activate（恢复冷启动的空窗）');

  // 面板绑到当前标签的 store
  check(tabs083.contains('session.store,\n'), '嗅探面板用当前会话的 store 取数');
  check(
      sheet083.contains('final SniffStore store;') &&
          sheet083.contains('final all = widget.store.items;') &&
          sheet083.contains('final hints = widget.store.hints;'),
      'SniffSheet 只认传进来的 store，不再读 AppState 的“活动”');
  check(!sheet083.contains('widget.state.sniffed'), '面板不再读全局活动 store');

  // 探针
  check(
      !probe083.contains('static Future<int?> Function()? _reader') &&
          probe083.contains('static final Map<String, int> _byHost'),
      '探针没有全局读法槽了，读数按 host 存');
  check(
      probe083.contains('static void clear([String? host])') &&
          probe083.contains('static Future<void> refresh(\n    String host,'),
      'clear 可按 host 作废、refresh 由调用方带读法');
  check(
      tabs083.contains("PageCookieProbe.clear(Uri.tryParse(url)?.host ?? '')"),
      '换页只作废当前页面那个 host 的读数');
  check(tabs083.contains('_readDocumentCookieLength,\n            )'),
      '刷新时把本页的读法传进去');

  // 关标签 / 整组：只剩一个时收总览（与“关闭其他”同一口径）
  final closeWin083 = bodyOf(tabs083, 'void _closeWindow(String id)', 700);
  final closeGrp083 = bodyOf(tabs083, "void _closeGroup(String groupId)", 900);
  check(closeWin083.contains('if (_windows.count <= 1) _closeGrid();'),
      '关单个标签后只剩一个：收起切换器');
  check(closeGrp083.contains('if (_windows.count <= 1) _closeGrid();'),
      '整组关闭后只剩一个：收起切换器');

  // 文档
  final readme083 = read('README.md');
  check(readme083.contains('v0.8.3') && readme083.contains('嗅探跟对人'),
      'README 版本历史写了 0.8.3');
  check(read('../AGENTS.md').contains('活动会话必须跟着可见标签走'), 'AGENTS 写明活动会话随标签走');

  stdout.writeln('=== 57. 0.8.4 切换器做成路由 ===');
  final tabs084 = read('lib/ui/browser_windows_page.dart');
  final router084 = read('lib/services/back_router.dart');
  final main084 = read('lib/main.dart');

  // 页面内状态彻底消失
  check(!tabs084.contains('_showGrid'), '页面里不再有 _showGrid');
  check(
      !tabs084.contains('showGridInitially') &&
          !main084.contains('showGridInitially'),
      'showGridInitially 参数已删（不再有“进来先看总览”）');

  // 打开：一条 opaque:false 的路由
  final gridRoute084 = bodyOf(tabs084, 'Route<void> _gridRoute()', 900);
  check(
      gridRoute084.contains('PageRouteBuilder<void>(') &&
          gridRoute084.contains('opaque: false'),
      '切换器是 PageRouteBuilder + opaque:false（下层页面继续存活并绘制）');
  check(
      gridRoute084.contains('transitionDuration') &&
              gridRoute084.contains('ReverseTransitionDuration') ||
          gridRoute084.contains('reverseTransitionDuration'),
      '正反两个方向的转场时长都在');
  check(
      gridRoute084.contains('FadeTransition(') &&
          gridRoute084.contains('ScaleTransition('),
      '转场是淡入 + 轻微缩放，不再硬切');
  final open084 = bodyOf(tabs084, 'Future<void> _openGrid()', 900);
  check(open084.contains('_pushCovered<void>(_gridRoute())'),
      '_openGrid 真的 push 了切换器路由');
  check(open084.contains('if (!mounted || _gridOpen) return;'),
      '重复点按钮不会叠出两条切换器路由');

  // 关闭：两道守卫
  final close084 = bodyOf(tabs084, 'void _closeGrid()', 500);
  check(
      close084.contains('if (!_gridOpen) return;') &&
          close084.contains('nav.canPop()'),
      '收起切换器有 _gridOpen + canPop 双守卫（否则会 pop 掉根路由）');

  // 路由内容靠合并监听重建
  check(
      tabs084.contains(
              'Listenable.merge(<Listenable>[_windows, _settings, _hostTicker])') &&
          !tabs084.contains('merge(<Listenable>[_windows, _app'),
      '切换器监听 标签 / 设置 / ticker，**不挂 AppState**（每秒数次通知会把网格带抖）');
  final build084 = bodyOf(tabs084, 'Widget _buildGrid()', 700);
  check(
      build084.contains('listenable: _gridListenable') == false &&
          build084.contains('TabGridView(') &&
          build084.contains('tabs: _windows.windows'),
      '内容用现取的数据画（TabGridView 收到的是当前标签列表）');
  check(tabs084.contains('listenable: _gridListenable'),
      'route 的 pageBuilder 里挂了 ListenableBuilder');
  check(tabs084.contains('_hostTicker.tick()'), '缩略图 / 会话变化会 tick 路由重建');

  // 判定表少一维
  check(
      !router084.contains('gridShown') &&
          !router084.contains('PageBack.closeGrid'),
      'resolvePageBack 不再有总览维（返回由 Navigator pop 路由）');
  check(
      tabs084.contains('PageBack.notHandled') &&
          !tabs084.contains('case PageBack.closeGrid'),
      '页面层 switch 里没有 closeGrid 分支');

  // body 不再和切换器挤在一起
  check(
      tabs084.contains('body: SafeArea(') && !tabs084.contains('body: Stack('),
      'body 只有页面本体');

  // 文档
  final readme084 = read('README.md');
  check(readme084.contains('v0.8.4') && readme084.contains('切换器做成路由'),
      'README 版本历史写了 0.8.4');
  check(read('../AGENTS.md').contains('切换器是独立路由'), 'AGENTS 写明切换器是路由');

  stdout.writeln('=== 58. 0.8.5 重新嗅探、面板跟着动 ===');
  final sheet085 = read('lib/ui/sniff_sheet.dart');
  final tabs085 = read('lib/ui/browser_windows_page.dart');
  final readme085 = read('README.md');

  // 面板：重建源与按钮
  check(
      sheet085.contains(
          'Listenable.merge(<Listenable>[widget.state, widget.ticker])'),
      '面板监听 AppState + 宿主 ticker（否则开着时列表不动）');
  check(
      sheet085.contains('final Future<void> Function() onResniff;') &&
          sheet085.contains('final Listenable ticker;'),
      'SniffSheet 收 onResniff / ticker 两个参数');
  check(sheet085.contains('Icons.refresh') && sheet085.contains('正在重新嗅探'),
      '头部与空态都有“重新嗅探”，跑的时候转圈');
  check(sheet085.contains('if (_resniffing) return;'), '重扫按钮挡住连点');
  check(!sheet085.contains('雷达图标手动嗅探'), '空态不再指向不存在的“雷达图标手动嗅探”');

  // 宿主：四支脚本与顺序
  final resniff085 =
      bodyOf(tabs085, 'Future<void> _resniff(BrowserSession session)', 700);
  final o1 = resniff085.indexOf('kClickSniffResetJs');
  final o2 = resniff085.indexOf('kClickSniffJs');
  final o3 = resniff085.indexOf('await session.run(kSniffJs)');
  final o4 = resniff085.indexOf('kManualSniffJs');
  check(o1 > 0 && o2 > o1 && o3 > o2 && o4 > o3,
      '重扫顺序：重置点击捕获 → 重挂点击脚本 → 嗅探器 → 手动扫一轮');
  check(resniff085.contains('session.store.clearHints()'), '重扫顺带清掉旧的点击提示');
  check(
      tabs085.contains('onResniff: () => _resniff(session)') &&
          tabs085.contains('ticker: _hostTicker,'),
      '面板拿到重扫回调与宿主 ticker');

  // 两支脚本不再是孤儿
  check(tabs085.contains('session.run(kClickSniffResetJs)'),
      'kClickSniffResetJs 有了调用点（此前全仓零引用）');
  check(tabs085.contains('session.run(kManualSniffJs)'),
      'kManualSniffJs 不再只在 MSE 兜底分支里被跑');

  // ticker 释放
  final dispose085 = bodyOf(tabs085, 'void dispose()', 700);
  check(
      dispose085.contains('_hostTicker.dispose()'), '宿主销毁时释放 ticker（0.8.4 漏的）');

  // 文档冲突
  // 只查功能表那一行：版本历史里回顾“以前有个菜单项”是合理的
  check(!readme085.contains('自动（点到透明整屏层时）/ 菜单'),
      'README 功能表不再承诺不存在的“清理页面遮挡层”菜单项');
  check(readme085.contains('仅自动') || readme085.contains('自动（点到透明整屏层时）'),
      'README 的遮挡层清理写明只走自动');
  check(readme085.contains('v0.8.5') && readme085.contains('重新嗅探'),
      'README 版本历史写了 0.8.5');

  stdout.writeln('=== 59. 0.8.6 三个小口子 ===');
  final app086 = read('lib/state/app_state.dart');
  final tabs086 = read('lib/ui/browser_windows_page.dart');
  final probe086 = read('lib/services/page_cookie_probe.dart');

  // 死 API 删掉
  check(!app086.contains('void notifySniffUpdated'),
      'notifySniffUpdated 已删除（没有调用点，接上会把每条嗅探变成整树重建）');

  // 0.9.9：删除按 URL / 10 秒屏蔽的旧状态，改由仲裁器一次性消费。
  check(
      !app086.contains('playerClosedUrl') && !app086.contains('playerClosedAt'),
      '不再保留按 URL 与 10 秒窗口抑制自动接管的旧状态');
  final closeP086 = bodyOf(app086, 'void closePlayer()', 700);
  check(
      !closeP086.contains('playerClosedUrl') &&
          closeP086.contains('_playlist.clear()'),
      '关闭播放器只收状态与队列，不留下抑制下一次点击的残影');
  final reset086 = bodyOf(app086, 'void _resetPageData(', 500);
  check(
      !reset086.contains('playerClosedUrl') &&
          !reset086.contains('playerClosedAt'),
      '换页也不再清理由 URL 屏蔽留下的状态');
  final openTakeover086 =
      bodyOf(tabs086, 'void _onTakeoverOpen(OpenPlayerEffect effect)', 2000);
  check(
      !tabs086.contains('void _onPlayerMessage') &&
          !tabs086.contains('_openPlayer(event.url') &&
          openTakeover086.contains('decision.ephemeralHeaders') &&
          openTakeover086.contains('_app.openPlayer('),
      '只有仲裁落定并停声成功后才打开，旧消息与命中不再直开');

  // 探针表上限
  check(
      probe086.contains('static const int _maxHosts = 32;') &&
          probe086.contains('while (_byHost.length > _maxHosts)'),
      '探针 host 表有 32 条上限并淘汰最早的');
  check(readme085.contains('v0.8.6') || readme085.contains('三个小口子'),
      'README 版本历史写了 0.8.6');

  stdout.writeln('=== 60. 0.8.7 切标签不重载 / 下拉刷新 / ⋮ 两项 ===');
  final tabs087 = read('lib/ui/browser_windows_page.dart');
  final sess087 = read('lib/services/browser_session.dart');
  final pull087 = read('lib/services/pull_refresh_js.dart');
  final readme087 = read('README.md');

  // 切标签不再截图（本版核心怀疑对象）
  final activeCb087 = bodyOf(tabs087, 'void _onActiveWindowChanged()', 2000);
  check(!activeCb087.contains('_captureThumbnail'),
      '切走标签不再截图（toImage 碰 platform view，重载的最大嫌疑）');
  final openGrid087 = bodyOf(tabs087, 'Future<void> _openGrid()', 900);
  check(openGrid087.contains('_captureThumbnail(id)'), '缩略图只在打开切换器时截当前标签');

  // 生命周期日志
  check(tabs087.contains("logD('Tabs', 'switch "), '切换标签有日志（谁切到谁、当前几个活的）');
  check(
      tabs087.contains("logD('Tabs', 'controller ready ") &&
          tabs087.contains("logD('Tabs', 'controller released "),
      'controller 建 / 释放都有日志');
  check(
      tabs087.contains("logD('Tabs', 'wake-reload ") &&
          tabs087.contains("logD('Tabs', 'pull refresh "),
      '唤醒重载与下拉刷新各自留痕');

  // ⋮ 两项
  final menu087 = bodyOf(tabs087, 'Widget _buildMoreMenu(', 2200);
  check(
      menu087.contains("value: 'sniff'") &&
          menu087.contains("value: 'settings'"),
      '⋮ 有“嗅探资源”与“设置”');
  check(menu087.contains('_sessions.containsKey(active.id)'),
      '嗅探项按“有页面 + 会话就绪”置灰');
  check(
      tabs087.contains('Future<void> _openSettings()') &&
          tabs087.contains('await _openSettings();'),
      '设置页入口抽成一个方法，首页三格与 ⋮ 共用');

  // 下拉刷新：JS
  check(
      pull087.contains('THRESHOLD = 72') &&
          pull087.contains('scrollingElement') &&
          pull087.contains('scrollTop <= 0'),
      '下拉刷新只在页面顶部响应，阈值 72');
  check(
      pull087.contains('PullChannel.postMessage(') &&
          pull087.contains('__ssPullInjected'),
      '松手才 post，且脚本只装一次');
  check(pull087.contains("passive: true, capture: true"),
      'touch 监听全部 passive（不阻断页面自己的滚动）');

  // 下拉刷新：通道与注入
  check(
      sess087.contains("'PullChannel'") &&
          sess087.contains('handlers.onPullRefresh?.call()'),
      'PullChannel 单独一条通道，不进点击归因状态机');
  check(sess087.contains('kPullRefreshJs'), '页面加载时注入下拉刷新脚本');
  check(tabs087.contains('await controller.reload();'), '下拉松手后真的重载');

  // 冷启动保 3
  check(
      tabs087.contains('void _keepRecentLive()') &&
          read('lib/services/tab_freeze.dart').contains('kColdStartLive = 3'),
      '冷启动保活 3 个（活动 + 最近两个）');

  // 文档
  check(readme087.contains('v0.8.7') || readme087.contains('下拉刷新'),
      'README 版本历史写了 0.8.7');

  stdout.writeln('=== 61. 0.8.8 三处修正 ===');
  final pull088 = read('lib/services/pull_refresh_js.dart');
  final freeze088 = read('lib/services/tab_freeze.dart');
  final state088 = read('lib/state/windows_state.dart');
  final tabs088 = read('lib/ui/browser_windows_page.dart');

  // 下拉刷新：内层滚动不再误触
  check(
      pull088.contains('function atTop(from)') &&
          pull088.contains('while (el && el !== document.documentElement)') &&
          pull088.contains('if (el.scrollTop > 0) return false;') &&
          pull088.contains('el = el.parentElement;'),
      '顶部判定逐层看祖先的 scrollTop（内层 div 滚动时文档级恒为 0）');
  check(pull088.contains('startEl = e.target || null;'),
      'touchstart 记下触摸起点，后续几处都用它判断');
  check(!pull088.contains('!atTop()'), '不再有“只看文档级滚动”的旧写法');

  // 冷启动预算落位
  check(freeze088.contains('const int kColdStartLive = 3;'),
      'kColdStartLive 与 maxLive 放在一处');
  check(state088.contains('budget: kColdStartLive'), '恢复时就按冷启动预算分活位（不依赖调度顺序）');
  check(!tabs088.contains('static const int kColdStartLive'), '页面不再自己定义这个常量');

  // 下拉防连点
  final pullCb088 =
      bodyOf(tabs088, 'Future<void> _onPullRefresh(String id)', 400);
  check(pullCb088.contains('?.loading == true) return;'), '正在加载时再拉不再叠加 reload');

  // 行为测试存在
  check(projectFile('tool/pull_js_test.js').existsSync(),
      '提供下拉刷新的 JS 行为测试（Node，不进 Dart 回归链）');

  stdout.writeln('=== 62. 0.9.0 浮层不再挡路，失败只说一次 ===');
  final player090 = read('lib/ui/player_page.dart');
  final main090 = read('lib/main.dart');
  final tabs090 = read('lib/ui/browser_windows_page.dart');
  final win090 = read('lib/models/browser_window.dart');
  final settings090 = read('lib/ui/settings_tab.dart');
  final fav090 = read('lib/ui/web_favorites_page.dart');
  final sheet090 = read('lib/ui/sniff_sheet.dart');

  // P0-1：菜单不再被视频区高度截断
  check(
      player090.contains('final body = ConstrainedBox(') &&
          player090.contains('height: size.height,'),
      '菜单开着时这一层撑到整屏（以前只铺满面板那块 ~402dp）');
  check(
      player090
          .contains('Positioned(left: 0, right: 0, bottom: 0, child: body)'),
      '面板本身仍贴底，菜单在整屏上居中');
  check(player090.contains('MediaQuery.of(context).size.height * 0.7'),
      '菜单限高从 50% 提到 70%');
  check(
      player090.contains('_moreBelow') &&
          player090.contains('Icons.expand_more'),
      '内容没露完时底部有渐隐 + 箭头提示');

  // P0-2：小窗避让底部面板
  check(
      main090.contains('bottomSheetDepth') &&
          main090.contains('BottomSheetObserver()'),
      '用 NavigatorObserver 数底部面板层数');
  check(main090.contains('final sheetOpen = bottomSheetDepth.value > 0;'),
      '小窗位置按“面板是否开着”切换');
  check(main090.contains('小窗可拖动'), '首次进小窗提示一次“可拖动”');

  // P1：错误态只说一次
  check(!player090.contains('无法直接播放该内容：\$_error'), '播放器不再有第二处同义错误文案（红横幅已删）');
  check(
      tabs090.contains('child: ColoredBox(') &&
          tabs090.contains('color: p.bg,'),
      '失败时先用页面底色盖住 WebView 原生错误页');

  // P1：地址栏与历史
  check(
      tabs090
          .contains('TextSelection(baseOffset: 0, extentOffset: text.length)'),
      '聚焦地址栏自动全选（不再把新地址拼在原地址后面）');
  check(tabs090.contains('editing ? p.accent : p.border'),
      '聚焦态描边换成强调色（editing = 聚焦或编辑态）');
  check(
      tabs090.contains('if (!isErrorPage) {') &&
          tabs090.contains('_recordHistory(url, title);'),
      '失败页不写浏览历史');

  // P1：本地地址不再被强升 HTTPS
  check(
      win090.contains('bool isLocalOrPrivateHost(String host)') &&
          win090.contains('192') &&
          win090.contains('172'),
      '本机 / 内网网段判定是纯函数');
  check(
      win090.contains('preferHttp') &&
          win090.contains("'\${preferHttp ? 'http' : 'https'}://\$text'"),
      '补 scheme 时本地地址走 http');

  // P1：两处反馈缺口
  check(
      settings090.contains('清空诊断日志？') &&
          settings090.contains('showDialog<bool>('),
      '清空诊断日志有二次确认');
  check(
      fav090.split('toggleQuickAccess').length >= 3 &&
          fav090.contains('已加到首页常用站点'),
      '常用站点的加/移都有 toast');

  // P2：关键动作给出口
  check(tabs090.contains("actionLabel: '查看收藏'"), '“收藏本页”的提示带“查看收藏”');
  check(
      sheet090.contains("actionLabel: '查看任务'") &&
          player090.contains("actionLabel: '查看任务'"),
      '下载入队的提示带“查看任务”（复用通知点击那条钩子）');

  // 文档
  check(
      read('README.md').contains('v0.9.0') ||
          read('README.md').contains('浮层不再挡路'),
      'README 版本历史写了 0.9.0');

  stdout.writeln('=== 63. 0.9.1 搜索结果返回不再掉回首页 ===');
  final win091 = read('lib/models/browser_window.dart');
  final reg091 = read('lib/state/window_registry.dart');
  final st091 = read('lib/state/windows_state.dart');
  final rt091 = read('lib/services/back_router.dart');
  final tabs091 = read('lib/ui/browser_windows_page.dart');

  // 来源标签字段
  check(
      win091.contains('final String? openerId;'), 'BrowserWindow 记住“从哪个标签打开”');
  check(win091.contains('openerId: identical(openerId, _kUnset)'),
      'copyWith 能保留来源');
  check(!win091.contains("'openerId': openerId"), '来源不进 toJson（跨重启的关系会悬空）');

  // 打开时传来源
  check(
      reg091.contains(
              'WindowOp open(String url, {String? title, String? openerId})') &&
          reg091.contains('openerId: openerId,'),
      'Registry.open 接收并记录来源');
  check(reg091.contains('if (w.openerId == null && openerId != null)'),
      '复用已有标签时也补来源（点已在标签里的结果同样要能回去）');
  check(
      st091.contains(
          'WindowOp open(String url, {String? title, String? openerId})'),
      'WindowsState 转发来源');
  check(tabs091.contains('_windows.open(url, openerId: widget.windowId)'),
      '_onBlank 把当前标签作为来源传进去');

  // 判定表
  check(
      rt091.contains('bool hasOpener = false') &&
          rt091.contains('returnToOpener'),
      '判定表新增“退回来源”这一维与动作');
  final resolve091 = bodyOf(rt091, 'PageBack resolvePageBack(', 700);
  check(
      resolve091.indexOf('if (canGoBack) return PageBack.backInPage;') <
          resolve091.indexOf('if (hasOpener) return PageBack.returnToOpener;'),
      '有历史优先退一页，来源只在无路可退时才用');

  // 宿主处理
  final back091 = bodyOf(tabs091, 'Future<bool> _handlePageBack()', 3000);
  check(
      back091.contains(
          'final hasOpener = openerId != null && _windows.byId(openerId) != null;'),
      '来源标签被关掉后不再算有来源');
  check(
      back091.contains('case PageBack.returnToOpener:') &&
          back091.contains('_closeWindow(id);') &&
          back091.contains('_windows.activate(opener);'),
      '退回来源 = 关掉新标签 + 激活来源标签');
  check(
      back091.contains(
          'if (_windows.byId(opener)?.isFrozen == true) _wakeTab(opener);'),
      '来源标签被冻结时先唤醒（唤醒会按快照恢复滚动位置）');

  // 超时不再直接判“不能后退”
  check(
      back091.contains('if (timedOut) {') &&
          back091.contains('_windows.byId(activeId)?.canGoBack ?? false') &&
          back091.contains('canGoBack timeout, using cached='),
      'canGoBack 超时改用缓存值，并留日志');

  // 文档
  check(
      read('README.md').contains('v0.9.1') ||
          read('README.md').contains('回到来源'),
      'README 版本历史写了 0.9.1');

  stdout.writeln('=== 64. 0.9.2 窗口能力对齐与调试产物 ===');
  final grid092 = read('lib/ui/tab_grid.dart');
  final tabs092 = read('lib/ui/browser_windows_page.dart');
  final scan092 = read('lib/services/storage_scanner.dart');
  final fav092 = read('lib/ui/web_favorites_page.dart');

  // ① 列表行补“⋯”，与网格共用同一份菜单
  check(
      grid092.contains(
          'if (onSetGroup != null || onArchive != null)\n              _CardMenu('),
      '列表行尾部有“⋯”，且复用 `_CardMenu`（不另写一份）');
  check(grid092.split('_CardMenu(').length >= 3, '网格卡片与列表行都用 `_CardMenu`');
  check(
      grid092.contains('this.groups = const <TabGroup>[],') &&
          grid092.contains('final String? Function(String name)? onAddGroup;'),
      '列表行接收分组 / 归档回调（与卡片同参）');

  // ② 新建标签后留在切换器
  check(
      tabs092.contains('onNew: _newWindow,') &&
          !tabs092.contains('_closeGrid();\n          _newWindow();'),
      '点“+”不再先收起切换器（能看到标签数 +1，也能连续新建）');

  // ③ 同标题标签用“最近使用”区分
  final notes092 = bodyOf(grid092, 'Map<String, String> _titleNotes()', 700);
  check(
      notes092.contains('count[k] = (count[k] ?? 0) + 1') &&
          notes092.contains('> 1'),
      '只给“标题归一后重复”的标签加说明');
  check(
      grid092.contains('String _ageNote(BrowserWindow w)') &&
          grid092.contains("if (ms <= 0)") &&
          grid092.contains("return '#"),
      '没有 lastUsedAt 时退回 id 尾号');
  check(
      grid092.contains("return '刚刚';") &&
          grid092.contains("分钟前") &&
          grid092.contains("小时前"),
      '相对时间覆盖刚刚 / 分钟 / 小时');
  check(grid092.contains('_hostLabel(host, note)'), '网格卡片与列表行都用带说明的域名行');

  // ④ 根目录 ui.xml 不算用户文档
  check(
      scan092.contains("if (depth <= 1 && itemName.toLowerCase() == 'ui.xml')"),
      '只按根目录 + 精确文件名排除 ui.xml');
  check(
      !scan092.contains("endsWith('.xml')") ||
          !scan092.contains('kDocumentExts'),
      '没有按扩展名一刀切（用户 XML 仍可扫描）');

  // ⑤ 常用站点 toast 带回首页出口
  check(
      fav092.contains("actionLabel: '查看首页'") &&
          fav092.contains('popUntil((r) => r.isFirst)'),
      '常用站点提示带“查看首页”，点击回到首页');

  // 文档
  check(
      read('README.md').contains('v0.9.2') ||
          read('README.md').contains('窗口能力对齐'),
      'README 版本历史写了 0.9.2');

  stdout.writeln('=== 65. 0.9.3 播放列表与连播 ===');
  final app093 = read('lib/state/app_state.dart');
  final page093 = read('lib/ui/player_page.dart');
  final sheet093 = read('lib/ui/sniff_sheet.dart');
  final host093 = read('lib/ui/browser_windows_page.dart');
  final model093 = read('lib/services/playlist.dart');

  // 纯模型
  check(
      model093.contains('class PlaylistItem') &&
          model093.contains('class Playlist') &&
          model093.contains('static const int maxItems = 50;'),
      '队列是纯 Dart 模型，上限 50');
  check(
      model093.contains(
          'bool get hasNext => _cursor >= 0 && _cursor + 1 < _items.length;'),
      '游标不环绕（末尾就是没有下一条）');

  // 状态层
  check(
      app093.contains('int playPlaylist(') &&
          app093.contains('bool playNextInPlaylist(') &&
          app093.contains('bool playPrevInPlaylist('),
      'AppState 提供建队 / 下一条 / 上一条');
  check(
      app093.contains('bool get playlistActive') &&
          app093.contains('bool get playlistHasPrev') &&
          app093.contains('bool get playlistHasNext'),
      'UI 需要的三个状态位齐全');
  final openP093 = bodyOf(app093, 'void openPlayer({', 1500);
  check(openP093.contains('_playlist.clear()'), '单点一条播放会清空队列');
  final closeP093 = bodyOf(app093, 'void closePlayer()', 700);
  check(closeP093.contains('_playlist.clear()'), '关闭播放器同样清队列');

  // 播放器：自动连播 + 控制条
  final onValue093 = bodyOf(page093, 'void _onValue()', 2000);
  check(
      onValue093.contains('playlistHasNext') &&
          onValue093.contains('Future<void>.microtask') &&
          onValue093.contains('playNextInPlaylist'),
      '播完自动下一条，且延后到微任务（不在监听回调里换片）');
  check(
      page093.contains('Icons.skip_previous') &&
          page093.contains('Icons.skip_next'),
      '控制条有上一个 / 下一个');
  check(
      page093.contains(': null,\n                      tooltip: \'播放上一个\',') &&
          page093
              .contains(': null,\n                      tooltip: \'播放下一个\','),
      '到首条 / 末条时按钮禁用（不是静默无反应）');

  // 面板：播放全部 + 建队反馈
  check(sheet093.contains('onPlayAll') && sheet093.contains('播放全部'),
      '面板头部有“播放全部 N 个”');
  check(
      sheet093.contains("widget.state.showToast('没有可播放的条目')"), '空列表点播放全部会明确提示');
  check(
      sheet093.contains('widget.onPlayAll(items);') &&
          sheet093.contains('Navigator.of(context).pop();'),
      '点了先建队再收起面板');
  check(
      host093.contains('_app.playPlaylist(') &&
          host093.contains('referer: m.pageUrl.isEmpty ? null : m.pageUrl') &&
          host093.contains('headersByOrigin: item.headersByOriginFor(candidate.url)') &&
          host093.contains('_pickPlaybackCandidate(session.store, m, \'playAll\')'),
      '建队保留 referer；每个条目先选带精确头的候选，再按目标 origin 带身份表');
  check(host093.contains("_toast('仅播放前 \${Playlist.maxItems} 条')"),
      '超过上限时提示截断，不静默少播');

  // 文档
  check(
      read('README.md').contains('v0.9.3') ||
          read('README.md').contains('播放列表'),
      'README 版本历史写了 0.9.3');

  stdout.writeln('=== 66. 0.9.4 HLS 一律走代理，缓存只管落盘 ===');
  final page094 = read('lib/ui/player_page.dart');
  final proxy094 = read('lib/services/streaming_proxy.dart');

  check(!page094.contains('_settings.playerStreamingCache &&'),
      'HLS 是否走代理不再取决于缓存开关');
  check(
      page094.contains('_source.kind == MediaKind.hls') &&
          page094.contains('StreamingProxy.instance.playbackUrl(') &&
          page094.contains('_source'),
      'HLS 一律经本地代理回源');
  check(
      page094.contains('StreamingProxy.instance.cacheSegments =') &&
          page094.contains('_settings.playerStreamingCache'),
      '缓存开关只决定分片是否落盘');
  check(
      proxy094.contains('bool cacheSegments = true;'), '代理对外暴露 cacheSegments');
  check(
      proxy094.contains('cache: cacheSegments') &&
          proxy094.contains('h: headerToken, sessionId: sessionId'),
      '分片路由按 cacheSegments 决定是否落盘（仍经代理带鉴权头）');
  check(
      page094.contains(
              '_fallback.usingProxy && _settings.playerStreamingCache') &&
          page094.contains('边下边播缓存已启用'),
      '“边下边播缓存已启用”只在缓存真的开着时显示');

  // 文档
  check(
      read('README.md').contains('v0.9.4') ||
          read('README.md').contains('分片也验防盗链'),
      'README 版本历史写了 0.9.4');

  stdout.writeln('=== 67. 0.9.5 代理失败不再永久封禁该域，原因随身带 ===');
  check(!page094.contains('static final Set<String> _proxyBlockedHosts'),
      '不再有会话级静态封禁集合（一次偶发失败不会让该域整场直连）');
  check(!page094.contains('_proxyBlockedHosts'), '代理条件里不再查封禁集合');

  final fallback095 = read('lib/services/playback_fallback.dart');
  final fail095 = bodyOf(page094, 'void _fail(', 3200);
  check(
      fail095.contains('errorForSession') &&
          fail095.contains('onFailure(liveProxyError: liveProxyError)'),
      '回退直连前先取本次播放的代理失败原因');
  check(fallback095.contains('已回退直连仍失败'), '回退后直连再失败，卡片仍带出代理那一步的原因');
  check(
      fallback095.contains('reasonForFailure') &&
          fallback095.contains('directStartedSuccessfully'),
      '未回退时取本次代理错误，直连成功后清掉旧原因');

  final retry095 =
      bodyOf(page094, 'Future<void> _retry({bool retryProxy = false})', 800);
  check(
      retry095.contains('_fallback.manualRetry();') &&
          fallback095.contains('void manualRetry() {') &&
          fallback095.contains('_proxyDisabled = false;') &&
          fallback095.contains('_proxyFailure = null;'),
      '用户点重试会重新尝试代理');
  check(page094.contains('onRetry: () => _retry(retryProxy: true)'),
      '错误卡的重试走手动重试（重新允许代理）');

  // 文档
  check(
      read('README.md').contains('v0.9.5') ||
          read('README.md').contains('不再永久封禁'),
      'README 版本历史写了 0.9.5');

  stdout.writeln('=== 68. 0.9.6 错误可见、诊断隔离与本地代理鉴权 ===');
  final page096 = read('lib/ui/player_page.dart');
  final proxy096 = read('lib/services/streaming_proxy.dart');
  final diagnostics096 = read('lib/services/proxy_diagnostics.dart');
  final errorView096 = read('lib/ui/player_error_view.dart');

  final full096 = bodyOf(page096, 'Widget _buildFullscreen()', 900);
  final mini096 = bodyOf(page096, 'Widget _buildMini()', 2600);
  final panel096 = bodyOf(page096, 'Widget _buildPanel()', 2600);
  check(
      full096.contains('if (error != null)') &&
          mini096.contains('PlayerErrorCard(') &&
          panel096.contains('core != null && error == null'),
      '面板 / 全屏 / 小窗都先看错误态，不被旧核心遮住');
  check(
      errorView096.contains('maxMessageChars = 220') &&
          errorView096.contains('maxLines: 3') &&
          errorView096.contains("action('重试', onRetry!)"),
      '错误卡展示长诊断并提供重试入口');

  check(
      diagnostics096.contains('describeProxyTransportFailure') &&
          diagnostics096.contains('describeProxyHtmlFailure') &&
          diagnostics096.contains('describeProxyEmptyFailure') &&
          diagnostics096.contains('proxyResponseLooksLikeHtml'),
      '超时 / 连接 / TLS / HTML / 空响应都有独立诊断');
  check(
      proxy096.contains('errorForSession') &&
          proxy096.contains('_sessionErrors') &&
          !proxy096.contains('lastUpstreamError'),
      '代理错误按播放会话隔离，不再使用全局可变字符串');
  check(
      proxy096.contains('proxyAccessTokenMatches(q[\'t\'], _accessToken)') &&
          proxy096.contains('_sessionErrors.containsKey(sessionId)'),
      '回环代理校验进程随机令牌与有效播放会话');
  check(
      proxy096.contains('final client = _upstreamClient();') &&
          !proxy096.contains('final client = HttpClient()'),
      '播放列表和分片共用同一回源连接池');
  check(
      proxy096.contains('describeProxyHttpFailure') &&
          proxy096.contains('response.statusCode != 200') &&
          proxy096.contains('_dropResponse(response)'),
      '播放列表先看状态码，不先读完 403 正文');

  check(projectFile('tool/verify_v096.dart').existsSync(),
      '提供 0.9.6 纯 Dart 诊断与回退行为测试');
  check(projectFile('test/player_error_view_test.dart').existsSync(),
      '提供错误卡组件与紧凑布局测试');
  check(projectFile('test/streaming_proxy_test.dart').existsSync(),
      '提供本地 HTTP 真实代理集成测试');
  check(
      read('README.md').contains('v0.9.6') ||
          read('README.md').contains('错误卡和重试入口'),
      'README 版本历史写了 0.9.6');

  stdout.writeln('=== 69. 0.9.7 加载护栏、代理鉴权与恢复链路 ===');
  final browser097 = read('lib/ui/browser_windows_page.dart');
  final proxy097 = read('lib/services/streaming_proxy.dart');
  final player097 = read('lib/ui/player_page.dart');
  final memory097 = read('lib/services/playback_memory.dart');
  final app097 = read('lib/state/app_state.dart');
  final main097 = read('lib/main.dart');

  check(
      browser097.contains('error.isForMainFrame == false') &&
          browser097.contains('_loadGuard.acceptsPageCallback(') &&
          browser097.contains('_loadGuard.acceptsFailure(') &&
          browser097.contains('canAutoRetryHttp(') &&
          browser097.contains('autoScheme: parsed.autoScheme'),
      '主框架错误处理 null，并用加载代次拦住迟到回调');
  check(
      read('lib/services/web_load_guard.dart').contains('canAutoRetryHttp(') &&
          read('lib/models/browser_window.dart').contains('autoScheme:'),
      '自动补 HTTPS 的地址才具备一次 HTTP 回退资格');
  check(
      proxy097.contains('_kMaxRedirects = 8') &&
          proxy097.contains('request.followRedirects = false'),
      '渐进式媒体与 HLS 共用逐跳重定向代理');
  check(
      proxy097.contains('cookieInvalidator =') &&
          proxy097.contains('_refreshCookieForRetry(') &&
          proxy097.contains('alreadyRetried'),
      '401 / 403 / 登录页会刷新 Cookie 且只重试一次');
  check(
      proxy097.contains('_headersByToken[headerToken]?.forUri(current)') &&
          proxy097.contains('_headersByToken[effectiveToken]') &&
          proxy097.contains('chain: \'\$prefix\$slotKey\''),
      '页面鉴权头按目标 origin 回放，分片改写带槽位链');
  check(
      proxy097.contains('_copyUpstreamHeaders(') &&
          proxy097.contains('HttpHeaders.contentRangeHeader') &&
          proxy097.contains('accept-ranges'),
      '渐进式代理保留 HEAD / Range 响应头');
  check(
      player097.contains('_source.kind == MediaKind.progressive') &&
          player097.contains('PlaybackRecord.headersForStorage(') &&
          player097.contains('ephemeral: _source.ephemeralHeaders') &&
          memory097.contains('headersForStorage('),
      'MP4 走代理，自动采集的鉴权头只用于本次播放、不写入续播记录');
  check(
      player097.contains('customHeaders: PlaybackRecord.headersForStorage(') &&
          player097.contains('legacyMemoryKey'),
      '手动入口续播仍保存鉴权头并兼容旧键');
  check(
      memory097.contains('migrateLegacy(') &&
          read('lib/services/media_source.dart')
              .contains('playbackMemoryKeyForUri(uri)') &&
          read('lib/services/playback_identity.dart')
              .contains('playbackMemoryKeyForUri('),
      '续播身份使用方案 / 端口 / 查询参数稳定键并迁移旧记录');
  check(
      app097.contains('Future<void> retryTask(DownloadTask task)') &&
          app097.contains('downloadSettings?.addListener') &&
          main097.contains('downloadSettings: settings'),
      '失败下载可重试，并发 / 仅 Wi-Fi / 重试设置变化立即调度');
  check(
      projectFile('tool/verify_web_load_guard.dart').existsSync() &&
          projectFile('tool/verify_v097_download_recovery.dart').existsSync() &&
          projectFile('test/playback_memory_test.dart').existsSync(),
      '提供加载、下载恢复与续播数据层行为测试');
  check(
      read('README.md').contains('v0.9.7') && read('README.md').contains('逐跳'),
      'README 版本历史写清 0.9.7 更新要点');

  stdout.writeln('=== 70. 0.9.8 播放代理原生回源 ===');
  final proxy098 = read('lib/services/streaming_proxy.dart');
  final native098 = read('lib/services/native_http.dart');
  final player098 = read('lib/ui/player_page.dart');
  final activity098 =
      read('android/app/src/main/kotlin/com/nerelict/nerelict/MainActivity.kt');
  final test098 = read('test/streaming_proxy_test.dart');

  check(proxy098.contains('NativeFetcher? nativeFetcher'), '播放代理暴露原生回源注入点');
  check(
      proxy098.contains('_nativeOpen(') &&
          proxy098.contains('_openUpstreamDartIo(') &&
          proxy098.contains('if (native != null) return native'),
      '回源优先原生栈，返回 null 时回退 dart:io');
  check(
      proxy098.contains('_DartIoUpstreamResponse') &&
          proxy098.contains('_NativeUpstreamResponse') &&
          proxy098.contains('abstract class _NativeResponse'),
      '两种回源栈统一成同一读接口');
  check(native098.contains('fetchStream'), '原生 HTTP 提供流式回源');
  check(native098.contains('EventChannel(\'com.nerelict/nativehttp_stream\')'),
      '流式响应经 EventChannel 边读边发');
  check(
      activity098.contains('"startStream" ->') &&
          activity098.contains('"cancelStream" ->'),
      'Kotlin 侧实现流式启动与单请求取消');
  check(
      activity098.contains('streamNativeHttp(') &&
          activity098.contains('NATIVE_HTTP_STREAM_CHANNEL'),
      'Kotlin 侧经多路复用 EventChannel 流式读体');
  check(
      player098.contains(
          'StreamingProxy.instance.nativeFetcher = NativeHttp.fetchStream'),
      '真机播放页把原生回源接进代理');
  check(
      test098.contains('原生回源可用时走原生栈') &&
          test098.contains('原生回源返回 null 时回退 dart:io'),
      '集成测试覆盖原生命中与 dart:io 回退两条路径');
  check(
      read('README.md').contains('v0.9.8') &&
          read('README.md').contains('客户端栈指纹'),
      'README 版本历史写清 0.9.8 原生回源要点');

  stdout.writeln('=== 71. 0.9.9 点击接管先判主视频 ===');
  final hint099 = read('lib/models/media_format_hint.dart');
  final arbiter099 = read('lib/services/takeover_arbiter.dart');
  final session099 = read('lib/services/browser_session.dart');
  final clickJs099 = read('lib/services/click_sniff_js.dart');
  final store099 = read('lib/services/sniff_store.dart');
  check(hint099.contains('enum MediaFormatHint') &&
      hint099.contains('unknown'),
      '格式提示枚举独立于 Flutter，含 unknown 禁止再靠后缀猜');
  check(arbiter099.contains('class TakeoverArbiter') &&
      arbiter099.contains('pressLimit') &&
      arbiter099.contains('moveLimitPx') &&
      arbiter099.contains('observationWindow') &&
      arbiter099.contains('clickDeadline') &&
      arbiter099.contains('stopSoundDeadline'),
      '纯 Dart 仲裁器持有确认、观察窗、deadline 与停声时限');
  check(arbiter099.contains('Duration(milliseconds: 700)') &&
      arbiter099.contains('Duration(milliseconds: 12') &&
      arbiter099.contains('Duration(milliseconds: 500)') &&
      arbiter099.contains('Duration(seconds: 16)') &&
      arbiter099.contains('Duration(milliseconds: 300)'),
      '700ms / 12px / 500ms / 16s / 300ms 边界与规格一致');
  check(arbiter099.contains('AdFilter.isAdUrl'),
      '仲裁器跳过广告媒体，不确定时保留列表');
  check(session099.contains('TakeoverArbiter(') &&
      session099.contains('_stopSound'),
      '会话只归 BrowserSession：独占仲裁器并执行停声');
  check(clickJs099.contains('isTrusted') &&
      clickJs099.contains('pointerdown') &&
      clickJs099.contains('pointerup'),
      '点击脚本按下建暂定会话，可信 click 才确认');
  check(
      store099.contains('headerOrigin') &&
          store099.contains('_capturedHeadersFor') &&
          store099.contains('canonicalOriginKey(owner)'),
      '鉴权头按观测时的目标 origin 绑定，跨源重定向不再整批丢弃');
  check(read('lib/services/playback_memory.dart').contains('formatHint') &&
      read('lib/services/playback_memory.dart').contains('fromWire'),
      '续播记录带显式格式提示，旧数据回退兼容');
  check(read('lib/state/settings_state.dart').contains('auto_takeover') &&
      read('lib/state/settings_state.dart').contains('click_capture'),
      '自动接管与点击捕获双开关仍在设置里');
  check(read('README.md').contains('v0.9.9') &&
      read('README.md').contains('主视频'),
      'README 版本历史写清 0.9.9 点击接管要点');

  stdout.writeln('=== 72. 0.9.10 更新面板结构化渲染 ===');
  final releaseInfo0910 = read('lib/models/release_info.dart');
  final sheet0910 = read('lib/ui/update_sheet.dart');
  check(releaseInfo0910.contains('enum NoteBlockKind') &&
      releaseInfo0910.contains('heading') &&
      releaseInfo0910.contains('section') &&
      releaseInfo0910.contains('table') &&
      releaseInfo0910.contains('listItem') &&
      releaseInfo0910.contains('paragraph'),
      '更新要点拆成标题 / 小节 / 表格 / 列表 / 段落五类块');
  check(releaseInfo0910.contains('List<NoteBlock> parseNoteBlocks(String notes)') &&
      releaseInfo0910.contains('List<NoteBlock> get noteBlocks => parseNoteBlocks(notes);'),
      '解析纯 Dart 不依赖 Flutter，Release 模型直接暴露结构化块');
  check(releaseInfo0910.contains('String get plainNotes'),
      'plainNotes 保留作纯文本兜底');
  // 只取 _inlineCleanup 函数体（到下一个顶层定义为止）；plainNotes 兜底里
  // 仍会去反引号，不能拿来当这条断言的对象。
  final inlineStart0910 = releaseInfo0910.indexOf('String _inlineCleanup');
  final inlineEnd0910 = releaseInfo0910.indexOf('\nList<String> _splitTableCells');
  final inlineCleanup0910 =
      releaseInfo0910.substring(inlineStart0910, inlineEnd0910);
  check(inlineCleanup0910.contains(r"RegExp(r'\[([^\]]*)\]\([^)]*\)')") &&
      inlineCleanup0910.contains(r"RegExp(r'(\*\*|__)(.*?)\1')") &&
      !inlineCleanup0910.contains("replaceAll('`', '')"),
      '行内清理链接与加粗；反引号刻意保留（pointerdown 这类标记有语义）');
  check(sheet0910.contains('info.noteBlocks') &&
      sheet0910.contains('_buildNoteBlocks(context, blocks, p, _expanded)'),
      '面板按结构化块渲染，不再取 plainNotes');
  check(sheet0910.contains('展开全文') && sheet0910.contains('收起'),
      '超长正文仍截断并支持展开 / 收起');
  check(read('tool/verify_update.dart').contains('NoteBlockKind.table') &&
      read('tool/verify_update.dart').contains('firstColumn'),
      'verify_update 覆盖结构化解析与行名加粗断言');
  check(read('README.md').contains('v0.9.10') &&
      read('README.md').contains('结构化内容'),
      'README 版本历史写清 0.9.10 更新面板要点');

  stdout.writeln('=== 73. 0.9.11 原生 HTTP 回源的 EventSink 主线程投递 ===');
  // 回源在工作线程上边读边发，EventSink.success 只能从主线程调：
  // FlutterJNI.dispatchPlatformMessage 标了 @UiThread，违反直接抛
  // RuntimeException，进程当场退出（模拟器实测：接管后 100% 崩溃）。
  final mainKt = read(
      'android/app/src/main/kotlin/com/nerelict/nerelict/MainActivity.kt');
  check(mainKt.contains('private val nativeHttpMainHandler = Handler(Looper.getMainLooper())'),
      'MainActivity 持有主线程 Handler');
  check(
      mainKt.contains('private fun EventChannel.EventSink.emit(event: Any)') &&
          RegExp(r'emit\(event: Any\) \{\s*nativeHttpMainHandler\.post \{ success\(event\) \}',
                  dotAll: true)
              .hasMatch(mainKt),
      'EventSink.emit 用主线程 Handler 跳转投递');
  final sinkCalls = RegExp(r'\bsink\.emit\(').allMatches(mainKt).length;
  check(sinkCalls == 4, '4 处原生回源 sink 调用都还在（未被回退成裸调）');
  check(
      RegExp(r'\bsink\.success\(').allMatches(mainKt).isEmpty,
      '没有绕过 emit 的 sink.success 裸调');
  check(mainKt.contains('import android.os.Handler') &&
      mainKt.contains('import android.os.Looper'),
      'Handler / Looper 的 import 齐全');
  check(
      !RegExp(r'nerelict-http[^\n]*\n[^\n]*sink\.success\(').hasMatch(mainKt),
      '工作线程上没有直连的 sink.success');
  // 只跳线程：正文读取与取消语义不变，不引入额外缓冲或队列
  check(mainKt.contains('ConcurrentHashMap<Int, NativeHttpStreamJob>()') &&
      mainKt.contains('ConcurrentLinkedQueue<NativeHttpStreamJob>()'),
      '并发任务表与待处理队列保持原样，未被改成主线程队列');
  check(read('README.md').contains('v0.9.11'), 'README 版本历史含 v0.9.11');

  stdout.writeln('=== 74. 0.9.12 顶部补首页按钮与书签菜单 ===');
  // 地址栏最左侧的“首页”：0.8.0 删掉的是“回到浏览器”（根路由下没有浏览器
  // 可回，点了没反应），不是“回首页”——后者是标签自己的动作，任何形态都有意义。
  final addrBar = bodyOf(tabs087, 'Widget _buildAddressBar(', 1400);
  check(addrBar.contains("message: '首页'") && addrBar.contains('onTap: _goHomeActive'),
      '地址栏最左侧有“首页”按钮，点它回首页');
  check(addrBar.contains('Icons.home_outlined'), '首页按钮用 home 图标');
  // ⋮ 菜单的“书签”：直达“全部网页收藏”，与“收藏本页”不是一回事。
  check(
      menu087.contains("value: 'bookmarks'") && menu087.contains("label: '书签'"),
      '⋮ 菜单有“书签”项');
  check(tabs087.contains("case 'bookmarks':"), '书签项接到打开收藏页的分支');
  check(tabs087.contains('Future<void> _openBookmarks()'),
      '打开收藏页抽成 _openBookmarks，三个入口共用');
  check(
      tabs087.contains('onAddSite: _openBookmarks') &&
          tabs087.contains('onAction: () => unawaited(_openBookmarks())') &&
          tabs087.contains('unawaited(_openBookmarks())'),
      '首页常用站点 / 查看收藏提示 / ⋮ 书签三处都走同一条路径');
  check(
      !RegExp(r'_openFavoritesForQuickAccess\(\)').hasMatch(tabs087),
      '旧名 _openFavoritesForQuickAccess 的调用已全部改成 _openBookmarks');
  check(read('README.md').contains('v0.9.12'), 'README 版本历史含 v0.9.12');

  stdout.writeln('=== 75. 0.9.14 顶栏快捷图标、菜单图标与嗅探标注 ===');
  final tabs914 = read('lib/ui/browser_windows_page.dart');
  final home914 = bodyOf(tabs914, 'Widget _buildHomeTopBar(', 2600);
  final addr914 = bodyOf(tabs914, 'Widget _buildAddressBar(', 5600);
  final actions914 = bodyOf(tabs914, 'Widget _buildTopActions(', 2400);
  final menu914 = bodyOf(tabs914, 'Widget _buildMoreMenu(', 5000);
  final sheet914 = read('lib/ui/sniff_sheet.dart');
  final verdict914 = read('lib/services/sniff_verdict.dart');
  final readme914 = read('README.md');

  check(
      home914.contains('_buildTopActions(p, active)') &&
          addr914.contains('_buildTopActions(p, active)'),
      '首页顶栏与网页地址栏共用收藏 / 下载图标行');
  check(
      actions914.contains("unfinished > 0 ? '下载任务 · \$unfinished 个未完成' : '下载任务'") &&
          actions914.contains('onPressed: _openDownloadTasks') &&
          actions914.contains('onPressed: hasPage ? _toggleFavorite : null') &&
          actions914.contains('Icons.bookmark') &&
          actions914.contains('Icons.download_outlined'),
      '收藏本页与下载任务提到顶栏：图标可点、首页收藏置灰、已收藏高亮');
  check(!addr914.contains('_sniffCountOf(') && !addr914.contains('Icons.bolt'),
      '地址栏右侧的嗅探角标整个删除（统一走 ⋮）');
  check(
      menu914.contains('AppMenuIconButton') &&
          menu914.contains('AppMenuItem<Object?>') &&
          menu914.contains('trailingText: sniffCount > 0'),
      '⋮ 改用统一主题菜单，并给嗅探项带结果数');
  for (final label in <String>['嗅探资源', '历史记录', '书签', '设置', '关闭当前标签']) {
    final i = menu914.indexOf("label: '$label'");
    final slice =
        i < 0 ? '' : menu914.substring(i, (i + 240).clamp(0, menu914.length));
    check(i >= 0 && slice.contains('icon:'), '⋮“$label”有前置图标');
  }
  check(
      !menu914.contains("value: 'downloads'") &&
          !menu914.contains("value: 'favorite'") &&
          menu914.contains("case 'sniff':") &&
          menu914.contains("case 'bookmarks':"),
      '⋮ 不再有收藏 / 下载，余下分支仍可走通');

  check(
      verdict914.contains('enum SniffRole') &&
          verdict914.contains('class SniffReport') &&
          verdict914.contains('SniffReport buildSniffReport(') &&
          verdict914.contains("'主要视频'") &&
          verdict914.contains("'视频候选'") &&
          verdict914.contains("'疑似广告'"),
      '纯 Dart 分类器给出主要视频 / 视频候选 / 疑似广告 / 其他');
  check(
      verdict914.contains('if (proven.isNotEmpty)') &&
          verdict914.contains('else if (candidates.length == 1)') &&
          verdict914.contains("'当前唯一视频候选'") &&
          verdict914.contains('尚无播放或点击证据'),
      '多候选不猜：有证据才多选，唯一候选兜底，其余标候选');
  check(
      sheet914.contains('buildSniffReport(all)') &&
          sheet914.contains('_SniffRoleBadge') &&
          sheet914.contains('verdict.reason') &&
          sheet914.contains('判定依据：'),
      '嗅探条目与完整地址弹窗都渲染分类 / 依据');
  check(
      sheet914.contains('_SniffScope.regular') &&
          sheet914.contains('_SniffScope.main') &&
          sheet914.contains('_SniffScope.ads') &&
          sheet914.contains('_matchesScope(verdict)') &&
          !sheet914.contains('_showAds'),
      '筛选改成全部（非广告）/ 主要视频 / 疑似广告，计数随范围变化');
  check(
      sheet914.contains('SafeArea(') &&
          sheet914.contains('Wrap(') &&
          sheet914.contains('全部下载') &&
          sheet914.contains('播放全部') &&
          sheet914.contains("m.isPlayable ? '播放' : '边下边播'") &&
          sheet914.contains('showSniffMediaActions('),
      '面板安全区 / 可换行批量按钮 / 上下两段条目，窄屏不再被操作挤住');
  check(projectFile('tool/verify_v914.dart').existsSync(),
      '提供纯 Dart 的 0.9.14 行为回归脚本');
  check(
      readme914.contains('v0.9.14') &&
          readme914.contains('顶栏快捷图标') &&
          readme914.contains('视频候选'),
      'README 版本历史与功能说明同步 0.9.14');
  check(
      projectFile('docs/SPECS/v0.9.14-top-actions-sniff-labels.md').existsSync(),
      '0.9.14 规格文件存在');

  stdout.writeln('=== 76. 0.9.15 界面与交互打磨 ===');
  final tabs915 = read('lib/ui/browser_windows_page.dart');
  final addr915 = bodyOf(tabs915, 'Widget _buildAddressBar(', 8000);
  final actions915 = bodyOf(tabs915, 'Widget _buildTopActions(', 3200);
  final sheet915 = read('lib/ui/sniff_sheet.dart');
  final win915 = read('lib/models/browser_window.dart');
  final app915 = read('lib/state/app_state.dart');
  final home915 = read('lib/ui/browser_home_view.dart');
  final fav915 = read('lib/ui/web_favorites_page.dart');
  final readme915 = read('README.md');

  check(
      win915.contains('String compactAddressLabel(String raw)') &&
          win915.contains('uri.hasPort ?') &&
          win915.contains("'[\$host]'"),
      '地址栏紧凑标签只保留 host[:port]（IPv6 补方括号）');
  check(
      tabs915.contains('bool _editingAddress = false') &&
          tabs915.contains('void _beginAddressEdit()') &&
          tabs915.contains(
              'setState(() => _editingAddress = _urlFocus.hasFocus)') &&
          tabs915.contains('WidgetsBinding.instance.addPostFrameCallback'),
      '地址栏先切输入态再下一帧 requestFocus，失焦回紧凑态');
  check(
      addr915.contains("compactAddressLabel(active?.url ?? '')") &&
          addr915.contains('if (!editing) _buildTopActions(p, active)') &&
          addr915.contains('if (!editing)') &&
          addr915.contains('TabCountButton(') &&
          addr915.contains('_buildMoreMenu(p, active)'),
      '未聚焦显示 host；聚焦时隐藏收藏 / 下载 / 标签数图标');
  check(
      app915.contains('int get unfinishedTaskCount =>') &&
          app915.contains(
              'bool get hasUnfinishedTasks => unfinishedTaskCount > 0') &&
          actions915.contains('unfinishedTaskCount') &&
          actions915.contains("unfinished > 9 ? '9+' : '\$unfinished'") &&
          !tabs915.contains('_hasActiveDownload') &&
          !tabs915.contains('hasActiveDownload:'),
      '未结束任务数量徽标挂顶栏下载图标，标签数按钮不再挂下载圆点');
  check(
      home915.contains('点网页顶栏的书签图标即可收藏') &&
          !home915.contains('三点菜单里可以“收藏本页”') &&
          fav915.contains('在网页页点顶栏的书签图标即可收藏本页') &&
          !fav915.contains('地址栏右上角“⋮”→ 收藏本页'),
      '两处收藏引导从旧入口改指顶栏书签图标');
  check(
      sheet915.contains('if (all.isNotEmpty)') &&
          sheet915.contains('_toolbar(') &&
          sheet915.contains('_emptyState(p)'),
      '空嗅探隐藏搜索与“全部 0”筛选，只留空态引导');
  check(
      sheet915.contains('showDragHandle: true') &&
          sheet915.contains('heightFactor: expanded ? 0.95 : 0.82') &&
          sheet915.contains("widget.expanded ? '恢复默认高度' : '展开到全屏'") &&
          sheet915.contains('onToggleExpanded'),
      '嗅探面板有系统拖动把手与 82% / 95% 全屏切换');
  check(
      sheet915.contains('bool _hintsExpanded = false') &&
          sheet915.contains("'跨域播放器 \${hints.length} 个'") &&
          sheet915.contains('if (_hintsExpanded)') &&
          sheet915.contains('hints.take(3)'),
      '跨域播放器提示折叠成一行，展开最多 3 个候选');
  check(
      sheet915.contains('enum SniffMediaAction') &&
          sheet915.contains('Future<SniffMediaAction?> showSniffMediaActions(') &&
          sheet915.contains('Clipboard.setData(') &&
          sheet915.contains("label: const Text('复制地址')") &&
          !sheet915.contains('void showFullMediaUrl('),
      '点嗅探条目弹底部操作面板：播放 / 下载 / 复制地址 / 判定依据');
  check(
      sheet915.contains('final Set<String> _selected = <String>{};') &&
          sheet915.contains('onLongPress: () => _toggleSelection(m.id)') &&
          sheet915.contains("'已选 \${items.length} 项'") &&
          sheet915.contains("label: const Text('复制所选')") &&
          sheet915.contains("label: const Text('下载所选')") &&
          sheet915.contains("tooltip: '退出多选'"),
      '长按多选底栏：计数 / 复制所选 / 下载所选 / 退出多选');
  check(
      sheet915.contains('_selected.clear();') &&
          bodyOf(sheet915, 'void _selectScope(', 420)
              .contains('_selected.clear()') &&
          bodyOf(sheet915, 'void _resetFilters(', 420)
              .contains('_selected.clear()'),
      '切换范围 / 重置筛选时退出多选');
  check(projectFile('tool/verify_v915.dart').existsSync(),
      '提供 0.9.15 纯 Dart 行为回归脚本');
  check(projectFile('test/sniff_actions_test.dart').existsSync(),
      '提供空态 / 操作面板 / 多选 / 跨域提示组件测试');
  check(
      readme915.contains('v0.9.15') &&
          readme915.contains('地址栏紧凑显示') &&
          readme915.contains('复制所选 / 下载所选'),
      'README 版本历史与功能说明同步 0.9.15');
  check(
      projectFile('docs/SPECS/v0.9.15-ui-interaction-polish.md').existsSync(),
      '0.9.15 规格文件存在');

  stdout.writeln('=== 77. 0.9.16 rule34video flashvars 接管 ===');
  final probe916 = read('lib/services/player_probe_js.dart');
  final click916 = read('lib/services/click_sniff_js.dart');
  final arbiter916 = read('lib/services/takeover_arbiter.dart');
  final identity916 = read('lib/services/playback_identity.dart');
  final player916 = read('lib/ui/player_page.dart');
  final refresher916 = read('lib/services/media_url_refresh.dart');
  final readme916 = read('README.md');
  check(
      probe916.contains('parseFlashvars') &&
          probe916.contains("from: 'flashvars'") &&
          probe916.contains('__ssFlashvars') &&
          probe916.contains('qualityLabel'),
      'player_probe_js 解析 flashvars 并上报 quality / from');
  check(
      click916.contains('sendFlashvars') && click916.contains('__ssFlashvars'),
      'click_sniff_js 在确认会话且 MSE 时把最高档 flashvars 候选送点击池');
  check(
      arbiter916.contains('flashvars,') &&
          arbiter916.contains("entry.from == 'flashvars'") &&
          arbiter916.contains('a.quality != b.quality'),
      '仲裁器新增 flashvars 档并按质量取代表');
  check(
      identity916.contains("'v-acctoken'") &&
          refresher916.contains('parseFlashvarsHtml') &&
          refresher916.contains('refreshedFlashvarsUrl') &&
          player916.contains('MediaUrlRefresher.instance.refresh(') &&
          player916.contains('_sawForbidden') &&
          player916.contains('_fallback.manualRetry()'),
      '续播键忽略 v-acctoken；通用取址器含 flashvars 配方，播放器经 MediaUrlRefresher 换 token（403 证据跨代理回退保留）');
  check(
      readme916.contains('v0.9.16') &&
          readme916.contains('flashvars') &&
          projectFile('docs/SPECS/v0.9.16-flashvars-takeover.md').existsSync(),
      'README 与 0.9.16 规格同步');

  stdout.writeln('=== 78. 0.9.17 iwara 嗅探适配 + 下拉刷新动画 ===');
  final probe917 = read('lib/services/player_probe_js.dart');
  final click917 = read('lib/services/click_sniff_js.dart');
  final pull917 = read('lib/services/pull_refresh_js.dart');
  final dl917 = read('lib/services/hls_downloader.dart');
  final readme917 = read('README.md');
  check(
      probe917.contains('function scanIwara') &&
          probe917.contains("from: 'iwara'") &&
          probe917.contains('api.iwara.tv/video/') &&
          probe917.contains('iwaraSourceList'),
      'player_probe_js 有 iwara 站点适配（api → files → sources → from:iwara 候选）');
  check(
      probe917.contains('isIwaraHost') &&
          probe917.contains(r'iwara\.tv$/i.test'),
      'iwara 适配限 iwara 域名（不影响其它站点）');
  check(
      click917.contains('isIwaraViewUrl') &&
          click917.contains("x.pathname || '') === '/view'"),
      'click_sniff_js 的 formatOfUrl 把 iwara /view 地址认成 progressive');
  check(
      dl917.contains('isIwaraViewUrl') && dl917.contains('isDirectMediaUrl(Uri uri)'),
      'hls_downloader 的 isDirectMediaUrl 认 iwara /view 直链（下载走直链下载器）');
  check(
      pull917.contains('function ensureHead()') &&
          pull917.contains('data-ss-pull-ring') &&
          pull917.contains('sspullspin') &&
          pull917.contains('translateY('),
      '下拉刷新换成自绘圆盘头部（跟手平移 + 圆环 + 旋转弧）');
  check(
      readme917.contains('v0.9.17') &&
          projectFile('docs/SPECS/v0.9.17-iwara-sniff-and-pull-anim.md')
              .existsSync(),
      'README 与 0.9.17 规格同步');

  stdout.writeln('=== 79. 0.9.18 标题识别增强 + 下载进度（百分比 + 网速） ===');
  final probe918 = read('lib/services/player_probe_js.dart');
  final task918 = read('lib/models/download_task.dart');
  final dl918 = read('lib/services/hls_downloader.dart');
  final readme918 = read('README.md');
  check(
      probe918.contains('function pageTitleBest()') &&
          probe918.contains('isPlaceholderTitle') &&
          probe918.contains('og:title') &&
          probe918.contains('h1'),
      '占位标题（载入中 / Loading…）改从 og:title / h1 兜底（player_probe_js）');
  check(
      probe918.contains('iwaraVideoTitle') &&
          probe918.contains('video.title') &&
          probe918.contains('iwaraVideoTitle(video)'),
      'iwara 的真标题来自 api 的 video.title（不再用 document.title 的占位）');
  check(
      read('lib/services/sniffer_js.dart').contains('isPlaceholderTitle') &&
          read('lib/services/click_sniff_js.dart').contains('isPlaceholderTitle') &&
          read('lib/services/video_float_js.dart').contains('floatTitle'),
      '占位标题兜底延伸到 sniffer / click / float 三条脚本');
  check(
      task918.contains('class DownloadSpeedMeter') &&
          task918.contains('formatSpeedBps') &&
          task918.contains('int speedBps = 0') &&
          task918.contains("'\$pct · \${formatSpeedBps(speedBps)}'"),
      'DownloadTask 速度计 + progressText 改百分比·网速');
  check(
      dl918.contains('DownloadSpeedMeter()') &&
          dl918.contains('task.speedBps = bps') &&
          dl918.contains('task.speedBps = 0'),
      'hls_downloader 的 tick 里喂速度计并写回 speedBps');
  check(
      !task918.contains('doneSegments / \$totalSegments 分片') &&
          !task918.contains('/ \$totalSegments 分片'),
      '进度文案不再列 分片 数');
  check(
      projectFile('tool/verify_v918.dart').existsSync() &&
          readme918.contains('v0.9.18') &&
          projectFile('docs/SPECS/v0.9.18-title-and-progress.md')
              .existsSync(),
      'verify_v918 / README / 0.9.18 规格就位');

  stdout.writeln('=== 80. 0.9.19 直链判定补漏（/ 结尾）+ flashvars 兜底 + iwara 过期重取 ===');
  final dl919 = read('lib/services/hls_downloader.dart');
  final probe919 = read('lib/services/player_probe_js.dart');
  final page919 = read('lib/ui/player_page.dart');
  final refresher919 = read('lib/services/media_url_refresh.dart');
  final readme919 = read('README.md');
  check(
      dl919.contains(r'\.(mp4|m4v|mov|webm|mkv)(?:[?#]|/?$)') &&
          dl919.contains('if (isManifestUrl(uri)) return false;'),
      '_directMediaPattern 只认末尾的 /（.mp4/ 直链），清单路径优先排除（0.11.3 修正）');
  check(
      probe919.contains('FLASHVARS_HEAD') &&
          probe919.contains('"flashvars"\\s*:\\s*\\{'),
      'flashvars 解析兜底：let/const/window./JSON 冒号形');
  check(
      refresher919.contains('IwaraUrlResolver') &&
          refresher919.contains('api.iwara.tv/video/') &&
          page919.contains('MediaUrlRefresher.instance.refresh('),
      'iwara view 过期（403）由通用取址器走 api → fileUrl → sources 换新 view 重试');
  check(
      probe919.contains('iwaraVideoIdFromUrl') &&
          probe919.contains('iwaraFileUrlFromVideoJson') &&
          probe919.contains('iwaraViewsFromSourcesJson') &&
          probe919.contains('pickIwaraViewFor'),
      'iwara 解析 helper 就位（player_probe_js 的 Dart 部分）');
  check(
      projectFile('tool/verify_v919.dart').existsSync() &&
          readme919.contains('v0.9.19') &&
          projectFile('docs/SPECS/v0.9.19-direct-media-and-iwara-expiry.md')
              .existsSync(),
      'verify_v919 / README / 0.9.19 规格就位');

  stdout.writeln('=== 81. 0.10.0 文件管理体验：路径可见 + 排序记忆 + 回收站 ===');
  final filesTab100 = read('lib/ui/files_tab.dart');
  final trash100 = read('lib/services/file_trash.dart');
  final trashPage100 = read('lib/ui/trash_page.dart');
  final settings100 = read('lib/state/settings_state.dart');
  final kinds100 = read('lib/services/file_kinds.dart');
  final readme100 = read('README.md');
  check(
      kinds100.contains('relativeDirOf(') &&
          filesTab100.contains('relativeDirOf(') &&
          filesTab100.contains('dirLabel'),
      '全盘文件行显示相对目录（relativeDirOf → dirLabel）');
  check(
      filesTab100.contains('f.path.toLowerCase().contains(q)'),
      '搜索也匹配路径（目录名）');
  check(
      settings100.contains('files_sort_by') &&
          settings100.contains('files_sort_desc') &&
          filesTab100.contains('setFilesSort') &&
          settings100.contains('Future<void> setFilesSort('),
      '文件页排序选择持久化（SettingsState + files_sort_by/desc）');
  check(
      trash100.contains('class TrashEntry') &&
          trash100.contains('Future<List<TrashEntry>> list()') &&
          trash100.contains('purgeOne(') &&
          trash100.contains('purgeAll()') &&
          trashPage100.contains('class TrashPage') &&
          filesTab100.contains('TrashPage') &&
          filesTab100.contains("value: 'trash'"),
      '回收站页 FileTrash.list + 入口（⋮ 菜单 回收站）');
  check(
      read('lib/services/file_index.dart').contains('String? get root => _root'),
      'FileIndex 暴露 root');
  check(
      projectFile('tool/verify_v1000.dart').existsSync() &&
          readme100.contains('v0.10.0') &&
          projectFile('docs/SPECS/v0.10.0-file-management-ux.md').existsSync(),
      'verify_v1000 / README / 0.10.0 规格就位');

  stdout.writeln('=== 82. 0.10.1 目录浏览：点文件夹进入 + 面包屑 ===');
  final scanner101 = read('lib/services/storage_scanner.dart');
  final index101 = read('lib/services/file_index.dart');
  final browser101 = read('lib/services/file_browser.dart');
  final filesTab101 = read('lib/ui/files_tab.dart');
  final readme101 = read('README.md');
  check(
      scanner101.contains('final List<LocalFile> dirs;') &&
          scanner101.contains('dirCandidates') &&
          scanner101.contains('ctx.emit(out, dirsOut)') &&
          index101.contains('List<LocalFile> get dirs => _snapshot.dirs;'),
      '扫描器产出目录项（只为有可显示文件的目录），索引同步保存');
  check(
      browser101.contains('breadcrumbOf(') &&
          browser101.contains('childDirsOf(') &&
          browser101.contains('scopeFilesOf(') &&
          browser101.contains('nearestExistingDir('),
      '目录导航纯函数就位（breadcrumbOf / childDirsOf / scopeFilesOf / nearestExistingDir）');
  check(
      filesTab101.contains('_browseDir') &&
          filesTab101.contains('_enterDir(') &&
          filesTab101.contains('class _Breadcrumb') &&
          filesTab101.contains('onTap: _jumpToDir') &&
          filesTab101.contains('if (_inFolder) _goUpDir();') &&
          filesTab101.contains('class _FolderEmpty'),
      '文件页接入目录浏览：点文件夹进入、面包屑可点、返回退上一级、空文件夹单独空态');
  check(
      filesTab101.contains('snap.directDirsOf(current)') &&
          filesTab101.contains('snap.directFilesOf(current)') &&
          filesTab101.contains('snap.scopeFilesOf(current)') &&
          filesTab101.contains('snap.scopeDirsOf(current)') &&
          filesTab101.contains('_index.snapshot.countsFor(_scopeDir)'),
      '筛选与搜索以当前目录子树为范围，根级仍是全盘口径');
  check(
      filesTab101.contains('_showFolderMenu(file)') &&
          filesTab101.contains('onMenu: file.isDir ? null :') &&
          filesTab101.contains('if (widget.selecting && !file.isDir)') &&
          filesTab101.contains('if (widget.file.isDir) return;'),
      '文件夹可长按管理，不参与多选 / 行内 ⋮ / 元数据探测');
  check(
      projectFile('tool/verify_v1001.dart').existsSync() &&
          readme101.contains('v0.10.1') &&
          projectFile('docs/SPECS/v0.10.1-directory-browsing.md').existsSync(),
      'verify_v1001 / README / 0.10.1 规格就位');

  stdout.writeln('=== 83. 0.10.2 文件索引 2.0：目录树快照 + 后台 Isolate + 常驻缓存 ===');
  final index102 = read('lib/services/file_index.dart');
  final snapshot102 = read('lib/services/file_index_snapshot.dart');
  final cache102 = read('lib/services/file_index_cache.dart');
  final worker102 = read('lib/services/storage_scan_worker.dart');
  final filesTab102 = read('lib/ui/files_tab.dart');
  final scanner102 = read('lib/services/storage_scanner.dart');
  final readme102 = read('README.md');
  check(
      snapshot102.contains('class FileIndexSnapshot') &&
          snapshot102.contains('countsFor(') &&
          snapshot102.contains('scopeFilesOf(') &&
          snapshot102.contains('matchesQuery(') &&
          index102.contains('FileIndexSnapshot get snapshot') &&
          filesTab102.contains('_index.snapshot.countsFor(_scopeDir)') &&
          filesTab102.contains('snap.scopeFilesOf(current)'),
      '不可变目录树快照：邻接表 / 子树计数 / 预计算搜索键接入文件页');
  check(
      worker102.contains('class StorageScanWorker') &&
          worker102.contains('Isolate.spawn<SendPort>') &&
          worker102.contains('usedWorker: false') &&
          index102.contains('StorageScanWorker.instance.scan(') &&
          index102.contains('restoreCached(') &&
          projectFile('lib/services/file_index_cache_path.dart').existsSync(),
      '长驻后台扫描 Isolate、回退与 FileIndex 接入就位');
  check(
      cache102.contains("magicText = 'NERIDX01'") &&
          cache102.contains('checksum32(') &&
          cache102.contains('schemaVersion = 1') &&
          cache102.contains('Isolate.run(() => decode(bytes))') &&
          cache102.contains('static Future<void> write(') &&
          cache102.contains('await tmp.rename(path)'),
      '版本化 FNV-1a 校验缓存 + 大缓存后台解码 + 原子写入');
  check(
      filesTab102.contains('_searchDebounceWindow = Duration(milliseconds: 90)') &&
          filesTab102.contains('_viewCacheToken == token') &&
          filesTab102.contains('_searchCtrl.text.isEmpty') &&
          filesTab102.contains('defaultFileIndexCachePath()'),
      '搜索 90ms 防抖、视图缓存、缓存路径接线');
  check(
      scanner102.contains('const int kStorageScanMaxFiles = 50000;') &&
          projectFile('tool/verify_v1002.dart').existsSync() &&
          projectFile('tool/bench_file_index.dart').existsSync() &&
          readme102.contains('v0.10.2') &&
          projectFile('docs/SPECS/v0.10.2-index-engine.md').existsSync(),
      '上限放宽到 5 万；verify_v1002 / bench_file_index / README / 0.10.2 规格就位');

  stdout.writeln('=== 84. 0.10.3 目录管理完整版 + 按站点自动接管例外 ===');
  final folderMgr103 = read('lib/services/folder_manager.dart');
  final trash103 = read('lib/services/file_trash.dart');
  final filesTab103 = read('lib/ui/files_tab.dart');
  final settings103 = read('lib/state/settings_state.dart');
  final settingsTab103 = read('lib/ui/settings_tab.dart');
  final arbiter103 = read('lib/services/takeover_arbiter.dart');
  final session103 = read('lib/services/browser_session.dart');
  final windows103 = read('lib/ui/browser_windows_page.dart');
  final readme103 = read('README.md');
  check(
      folderMgr103.contains('class FolderManager') &&
          folderMgr103.contains('createFolder(') &&
          folderMgr103.contains('renameFolder(') &&
          folderMgr103.contains('moveFolder(') &&
          folderMgr103.contains('_moveByCopy(') &&
          folderMgr103.contains('recoverPending(') &&
          folderMgr103.contains('_verifyManifest(') &&
          folderMgr103.contains('FolderConflictException'),
      'FolderManager：新建 / 重命名 / 移动 / 冲突 / 日志恢复与校验');
  check(
      trash103.contains('final bool isDir') &&
          trash103.contains('_copyEntity(') &&
          trash103.contains('Directory(path).delete(recursive: true)') &&
          trash103.contains('measureFolder(') &&
          read('lib/ui/trash_page.dart').contains("entry.isDir ? '文件夹"),
      '回收站支持目录条目、递归搬运 / 还原 / 彻底删除');
  check(
      read('lib/services/storage_scanner.dart')
              .contains('files.isEmpty &&') &&
          read('lib/services/storage_scanner.dart').contains('dirs.isEmpty') &&
          read('lib/services/file_index.dart').contains('void applyFolderAdded') &&
          read('lib/services/file_index.dart')
              .contains('void applyFolderPathChange') &&
          read('lib/services/file_index.dart')
              .contains('void applyFolderRemoved'),
      '真正空目录可扫描；FileIndex 支持目录新增 / 路径改写 / 子树移除');
  check(
      filesTab103.contains('_showNewFolderDialog') &&
          filesTab103.contains('_showFolderMenu') &&
          filesTab103.contains('_renameFolder') &&
          filesTab103.contains('_moveFolder') &&
          filesTab103.contains('_deleteFolder') &&
          filesTab103.contains('_openDirShortcuts') &&
          filesTab103.contains('showFolderMoveSheet') &&
          filesTab103.contains('FileTrash.moveToTrash(old)') &&
          filesTab103.contains('noteFolderMoved') &&
          filesTab103.contains('noteFolderTrashed'),
      '文件页长按文件夹管理与最近 / 常用入口接线');
  check(
      settings103.contains("_kRecentDirs = 'recent_dirs'") &&
          settings103.contains("_kPinnedDirs = 'pinned_dirs'") &&
          settings103.contains("_kTakeoverExceptions = 'takeover_exceptions'") &&
          settings103.contains('noteRecentDirectory') &&
          settings103.contains('togglePinnedDirectory') &&
          settings103.contains('retargetDirectoryPaths') &&
          settings103.contains('removeDirectoryPath'),
      '最近 / 常用目录与例外规则持久化、目录迁移');
  check(
      arbiter103.contains('setTakeoverExceptions') &&
          arbiter103.contains('_autoFor(') &&
          arbiter103.contains('TakeoverExceptions.matchesPage') &&
          session103.contains('setTakeoverExceptions') &&
          windows103.contains('setTakeoverExceptions(_settings.takeoverExceptions)') &&
          settingsTab103.contains('自动接管例外站点') &&
          settingsTab103.contains('_showTakeoverExceptions') &&
          projectFile('lib/services/takeover_exceptions.dart').existsSync(),
      '按站点跳过自动接管：规则匹配、设置 UI、会话同步、不自动打开/停声');
  check(
      projectFile('lib/ui/folder_move_sheet.dart').existsSync() &&
          projectFile('lib/ui/dir_shortcuts_sheet.dart').existsSync() &&
          projectFile('tool/verify_v1003.dart').existsSync() &&
          readme103.contains('v0.10.3') &&
          projectFile('docs/SPECS/v0.10.3-folder-management.md').existsSync(),
      '移动选择器 / 常用面板 / verify_v1003 / README / 0.10.3 规格就位');

  stdout.writeln('=== 85. 0.10.4 分类独立页面：视频分类 / 图片相册 / 类型定制 ===');
  final categoryPage104 = read('lib/ui/file_category_page.dart');
  final categoryModel104 = read('lib/services/video_category_model.dart');
  final categoryStore104 = read('lib/services/video_category_store.dart');
  final filesTab104 = read('lib/ui/files_tab.dart');
  final appState104 = read('lib/state/app_state.dart');
  final readme104 = read('README.md');
  check(
      categoryModel104.contains('class VideoCategory') &&
          categoryModel104.contains('encodeVideoCategories') &&
          categoryModel104.contains('decodeVideoCategories') &&
          categoryModel104.contains('setVideoCategoryMembers') &&
          categoryModel104.contains('retargetVideoCategoryFolder') &&
          categoryModel104.contains('removeVideoCategoryFolder') &&
          categoryStore104.contains('class VideoCategoryStore extends ChangeNotifier') &&
          categoryStore104.contains('nerelict_video_classification_v1'),
      '视频分类纯模型（编解码 / 成员增删 / 路径迁移）与持久化 store 就位');
  check(
      filesTab104.contains('void _openCategory(LocalFileKind kind)') &&
          filesTab104.contains('FileCategoryPage(') &&
          filesTab104.contains('onSelect: _openCategory') &&
          filesTab104.contains('downloadsOnly: !isStorage') &&
          filesTab104.contains('_openCategory(kind);') &&
          filesTab104.contains('Future<bool> _deleteFiles'),
      '分类宫格与存储概览改为独立路由；下载视图隔离取数；删除动作回传成功状态');
  check(
      categoryPage104.contains('class _VideoCategoryView') &&
          categoryPage104.contains('_showAssignSheet') &&
          categoryPage104.contains('CheckboxListTile(') &&
          categoryPage104.contains('tristate: true') &&
          categoryPage104.contains('_manageCategories') &&
          categoryPage104.contains('_createCategory'),
      '视频页：自建分类管理 + 单个 / 多选归类 + 半选态');
  check(
      categoryPage104.contains('class _ImageGalleryView') &&
          categoryPage104.contains('Image.file(') &&
          categoryPage104.contains('cacheWidth: 360') &&
          categoryPage104.contains('ImageViewerPage(') &&
          categoryPage104.contains('SliverGridDelegateWithFixedCrossAxisCount') &&
          categoryPage104.contains('onLongPress: () => _toggle(f.path)'),
      '图片页：自适应相册网格 + 缓存缩略图 + 全屏预览 + 多选');
  check(
      categoryPage104.contains('class _SimpleKindView') &&
          categoryPage104.contains('actions.installApk') &&
          categoryPage104.contains('_showCommonFileMenu') &&
          appState104.contains('VideoCategoryStore.instance.retargetFile(oldPath, nextPath)') &&
          appState104.contains('VideoCategoryStore.instance.retargetFolder(from, to)') &&
          appState104.contains('VideoCategoryStore.instance.removeFolder(from)'),
      '各类型使用贴合内容的卡片布局；文件 / 目录迁移与删除同步视频分类');
  check(
      projectFile('tool/verify_v1004.dart').existsSync() &&
          readme104.contains('v0.10.4') &&
          projectFile('docs/SPECS/v0.10.4-category-pages.md').existsSync(),
      'verify_v1004 / README / 0.10.4 规格就位');

  stdout.writeln('=== 86. 0.10.5 视频页真实封面：原生抽帧 / 版本缓存 / 卡片封面 ===');
  final thumbService105 = read('lib/services/video_thumbnail_service.dart');
  final thumbKey105 = read('lib/services/video_thumbnail_key.dart');
  final thumbCore105 = read('lib/services/thumbnail_key_core.dart');
  final categoryPage105 = read('lib/ui/file_category_page.dart');
  final mainNative105 = read(
      'android/app/src/main/kotlin/com/nerelict/nerelict/MainActivity.kt');
  final readme105 = read('README.md');
  check(
      mainNative105.contains('"thumbnail" ->') &&
          mainNative105.contains('getScaledFrameAtTime') &&
          mainNative105.contains('OPTION_CLOSEST_SYNC') &&
          mainNative105.contains('Bitmap.CompressFormat.JPEG') &&
          mainNative105.contains('tmp.renameTo(out)') &&
          mainNative105.contains('result.success(outPath)'),
      'MEDIA 通道原生抽帧：工作线程 / 缩放取帧 / JPEG 编码 / 原子落盘');
  check(
      thumbKey105.contains('videoThumbnailCacheName') &&
          thumbKey105.contains('thumbnailCacheName') &&
          thumbCore105.contains('0x01000193') &&
          thumbCore105.contains('0x27d4eb2d') &&
          thumbService105.contains('class VideoThumbnailService') &&
          thumbService105.contains("MethodChannel('com.nerelict/media')") &&
          thumbService105.contains('maxConcurrent = 2') &&
          thumbService105.contains('maxDimension = 384') &&
          thumbService105.contains('maxCachedFiles = 500') &&
          thumbService105.contains('getApplicationSupportDirectory()'),
      'Dart 封面服务：版本化双哈希键、2 并发队列、同键去重、500 淘汰与私有目录缓存');
  check(
      categoryPage105.contains('class _VideoThumbnail extends StatefulWidget') &&
          categoryPage105.contains('VideoThumbnailService.instance.thumbnail(widget.file)') &&
          categoryPage105.contains('Image.file(') &&
          categoryPage105.contains('cacheWidth: 320') &&
          categoryPage105.contains('Icons.play_arrow_rounded') &&
          categoryPage105.contains('errorBuilder: (_, __, ___) => _placeholder()') &&
          categoryPage105.contains('_VideoThumbnail(file: f, p: p)'),
      '视频卡片展示真实封面、播放叠标，加载 / 失败时回退类型占位');
  check(
      projectFile('tool/verify_v1005.dart').existsSync() &&
          readme105.contains('v0.10.5') &&
          projectFile('docs/SPECS/v0.10.5-video-thumbnails.md').existsSync(),
      'verify_v1005 / README / 0.10.5 规格就位');

  stdout.writeln('=== 87. 0.10.6 相册 2.0：分组 / 收藏隐藏 / 缩略图缓存 / 批量移动 ===');
  final albumPage106 = read('lib/ui/file_category_page.dart');
  final albumModel106 = read('lib/services/album_state_model.dart');
  final albumStore106 = read('lib/services/album_store.dart');
  final imageThumb106 = read('lib/services/image_thumbnail_service.dart');
  final photoMove106 = read('lib/services/photo_move_manager.dart');
  final mainNative106 = read(
      'android/app/src/main/kotlin/com/nerelict/nerelict/MainActivity.kt');
  final appState106 = read('lib/state/app_state.dart');
  final readme106 = read('README.md');
  check(
      albumModel106.contains('class AlbumState') &&
          albumModel106.contains('encodeAlbumState') &&
          albumModel106.contains('setAlbumFavorite') &&
          albumModel106.contains('setAlbumHidden') &&
          albumModel106.contains('retargetAlbumFolder') &&
          albumStore106.contains('class AlbumStore extends ChangeNotifier') &&
          albumStore106.contains('nerelict_album_state_v1'),
      '相册模型：收藏 / 隐藏 / 分组持久化，文件与目录路径迁移');
  check(
      mainNative106.contains('"imageThumbnail" ->') &&
          mainNative106.contains('inJustDecodeBounds = true') &&
          mainNative106.contains('inSampleSize = sample') &&
          mainNative106.contains('ExifInterface(path)') &&
          mainNative106.contains('Bitmap.CompressFormat.JPEG, 82') &&
          mainNative106.contains('tmp.renameTo(out)'),
      '原生 imageThumbnail：BitmapFactory 边界读取 / 降采样 / EXIF 方向 / JPEG 原子缓存');
  check(
      imageThumb106.contains("invokeMethod<String>(\n        'imageThumbnail'") &&
          imageThumb106.contains('maxConcurrent = 2') &&
          imageThumb106.contains('maxDimension = 384') &&
          imageThumb106.contains('maxCachedFiles = 800') &&
          imageThumb106.contains(r"'thumbnails${Platform.pathSeparator}image'") &&
          imageThumb106.contains('_inflight') &&
          imageThumb106.contains('_failed'),
      '图片缩略图 Dart 服务：私有目录缓存 / 2 并发 / 384 边长 / 800 淘汰');
  check(
      albumPage106.contains('enum _AlbumFilter { all, favorites, hidden }') &&
          albumPage106.contains("label: '收藏'") &&
          albumPage106.contains("label: '已隐藏'") &&
          albumPage106.contains('List<_PhotoGroup> _groups') &&
          albumPage106.contains('CustomScrollView(') &&
          albumPage106.contains('_ImageSelectionBar(') &&
          albumPage106.contains('showPhotoMoveSheet(') &&
          albumPage106.contains('PhotoMoveManager().moveFiles') &&
          albumPage106.contains('class _PhotoThumbnail extends StatefulWidget') &&
          albumPage106.contains('cacheWidth: 360'),
      '相册 UI：全部 / 收藏 / 已隐藏 + 按天 / 按月分组 + 收藏隐藏移动操作 + 磁盘缩略图');
  check(
      photoMove106.contains('class PhotoMoveManager') &&
          photoMove106.contains('.nerelict_filemove_') &&
          photoMove106.contains('renameHook') &&
          appState106.contains('AlbumStore.instance.retargetFolder(from, to)') &&
          appState106.contains('AlbumStore.instance.removeFolder(from)') &&
          appState106.contains('AlbumStore.instance.retargetFile(oldPath, nextPath)') &&
          appState106.contains('Future<void> noteFilesMoved(List<PhotoMovePair> moves)'),
      'PhotoMoveManager 同名后缀 / 复制回退，AppState 同步相册标记与批量移动旁路');
  check(
      projectFile('tool/verify_v1006.dart').existsSync() &&
          projectFile('lib/ui/photo_move_sheet.dart').existsSync() &&
          readme106.contains('v0.10.6') &&
          projectFile('docs/SPECS/v0.10.6-album-v2.md').existsSync(),
      'verify_v1006 / 移动目标选择器 / README / 0.10.6 规格就位');

  stdout.writeln('=== 88. 0.10.7 播放 403 治理：换址 / 按 origin 身份 / 页面中继 ===');
  final refresher107 = read('lib/services/media_url_refresh.dart');
  final player107 = read('lib/ui/player_page.dart');
  final proxy107 = read('lib/services/streaming_proxy.dart');
  final session107 = read('lib/services/browser_session.dart');
  final relay107 = read('lib/services/webview_relay.dart');
  final sniffer107 = read('lib/services/sniffer_js.dart');
  final store107 = read('lib/services/sniff_store.dart');
  final source107 = read('lib/services/media_source.dart');
  final policy107 = read('lib/services/header_policy.dart');
  final rewrite107 = read('lib/services/playlist_rewriter.dart');
  final readme107 = read('README.md');
  check(
      projectFile('tool/verify_media_refresh.dart').existsSync() &&
          projectFile('test/media_refresh_proxy_test.dart').existsSync(),
      '提供换址 / 身份 / 中继纯 Dart 回归与本地 HTTP 代理集成测试');
  check(
      refresher107.contains('class MediaUrlRefresher') &&
          refresher107.contains('class FlashvarsUrlResolver') &&
          refresher107.contains('class IwaraUrlResolver') &&
          refresher107.contains('DateTime? signedUrlExpiry(') &&
          refresher107.contains('class MediaUrlResolver'),
      'P0：通用 MediaUrlRefresher（flashvars / iwara 迁入、可注册适配器、TTL 解析）');
  check(
      player107.contains('MediaUrlRefresher.instance.refresh(') &&
          player107.contains('MediaRefreshReason.beforePlayback') &&
          player107.contains('_refreshSourceThenRetry') &&
          !player107.contains('_refreshExpiredIwara') &&
          !player107.contains('_fetchFlashvarsFromReferer'),
      'P0：播放页起播前 JIT 取址、403 先换址再回退；旧的两段站点专用代码已迁出');
  check(
      proxy107.contains('class _SessionRefresh') &&
          proxy107.contains('_refreshSessionSource(') &&
          proxy107.contains('Future<String?> _freshTargetFor(') &&
          proxy107.contains('Future<String?> _resolveChain(') &&
          proxy107.contains('rewritePlaylistUrisSlotted(') &&
          proxy107.contains('refreshMinInterval') &&
          proxy107.contains('maxRefreshFailureStreak') &&
          proxy107.contains('signedUrlExpiry(source.uri)'),
      'P2：代理内单飞换址、槽位链重解析、限速 / 失败闸门、TTL 预刷新');
  check(
      rewrite107.contains('class PlaylistRewriteResult') &&
          rewrite107.contains('rewritePlaylistUrisSlotted(') &&
          rewrite107.contains('mediaSequence + segOrdinal'),
      'P2：m3u8 槽位改写（seg 按媒体序号、key / map / child 按出现顺序）');
  check(
      source107.contains('headersByOrigin') &&
          source107.contains('Map<String, String> headersFor(Uri target)') &&
          policy107.contains('String originKeyOf(Uri uri)') &&
          policy107.contains('sanitizeByOrigin('),
      'P1：MediaSource 按目标 origin 取身份，origin 规范键与清洗就位');
  check(
      sniffer107.contains('fanoutFrames') &&
          sniffer107.contains('w.__ssSniffSource') &&
          sniffer107.contains('var withOrigin = { Origin: pageOrigin };') &&
          session107.contains('window.__ssSniffSource = ') &&
          store107.contains('_capturedHeadersFor'),
      'P1：同源 iframe 扇出注入取真实 Referer、跨域 fetch/XHR 补 Origin、重定向不再整批丢头');
  check(
      session107.contains("'RelayChannel'") &&
          session107.contains('WebViewRelay(') &&
          relay107.contains('class WebViewRelay') &&
          relay107.contains('kWebViewRelayJs') &&
          relay107.contains('__nerelictRelayAck') &&
          proxy107.contains('_relayFetchers[sessionId]') &&
          player107.contains('final relay = session?.relay') &&
          player107.contains('relay.fetch(') &&
          player107.contains('credentials: mode') &&
          player107.contains('relayFetcher: relayFetcher'),
      'P3：来源标签活 WebView 中继取流（RelayChannel、逐块 ACK、按会话注入代理、仅兜底一次）');
  check(
      readme107.contains('v0.10.7') &&
          readme107.contains('MediaUrlRefresher') &&
          projectFile('docs/SPECS/v0.10.7-media-refresh-and-identity.md')
              .existsSync() &&
          read('docs/SPECS/README.md').contains('| 0.10.7 |'),
      'README 版本历史、0.10.7 规格与 SPECS 索引就位');

  stdout.writeln('=== 89. 0.10.8 中继凭据自适应 / 手动重试 / 静音保活 ===');
  final relay108 = read('lib/services/webview_relay.dart');
  final player108 = read('lib/ui/player_page.dart');
  final proxy108 = read('lib/services/streaming_proxy.dart');
  final session108 = read('lib/services/browser_session.dart');
  final error108 = read('lib/ui/player_error_view.dart');
  final sniffer108 = read('lib/services/sniffer_js.dart');
  final media108 = read('lib/models/sniffed_media.dart');
  final readme108 = read('README.md');
  check(
      relay108.contains("addMode('same-origin')") &&
          relay108.contains("addMode('omit')") &&
          relay108.contains("addMode('include')") &&
          relay108.contains('credentials: mode') &&
          relay108.contains("tried.join('|')") &&
          relay108.contains('lastDiagnostic'),
      '中继 JS：原凭据模式优先，CORS / 401·403 逐个降级重试并记录尝试结果');
  check(
      player108.contains('credentials: mode') &&
          player108.contains('_relayCredentials') &&
          sniffer108.contains('credentials: this.withCredentials ? \'include\' : \'same-origin\'') &&
          sniffer108.contains('init.credentials') &&
          media108.contains('noteCredentialMode(') &&
          media108.contains('credentialsByOriginFor('),
      '嗅探记录 fetch / XHR 原凭据模式，按 origin 落到资源项并传给中继');
  check(
      player108.contains('_retryViaWebViewRelay(') &&
          player108.contains('onRelayRetry: _relayRetryAction') &&
          error108.contains('onRelayRetry') &&
          error108.contains('用网页方式重试') &&
          player108.contains("'native stacks failed, retry via webview relay'") &&
          player108.contains('if (!_relayTried && _canUseWebViewRelay)'),
      '播放页：403 / 超时 / 挑战失败均可自动试一次中继，错误卡可手动再试');
  check(
      player108.contains('_relayDiagnostic()') &&
          player108.contains('中继：') &&
          proxy108.contains('relay upstream') &&
          proxy108.contains('relay unavailable') &&
          relay108.contains('onDiagnostic') &&
          session108.contains("logD('Relay', message)"),
      '中继失败原因进日志与错误卡（host、状态码、失败说明）');
  check(
      player108.contains('await _setRelayKeepAlive(true)') &&
          player108.contains('setRelayKeepAlive(false)') &&
          session108.contains('Future<void> setRelayKeepAlive(bool on)') &&
          session108.contains('relayKeepAliveInvokeJs(on)') &&
          relay108.contains('kRelayKeepAliveJs') &&
          relay108.contains('el.__ssRelayPrevMuted'),
      '中继期间来源页媒体静音保活，失败 / 关播放器 / 手动重试时释放并还原静音');
  check(
      readme108.contains('v0.10.8') &&
          readme108.contains('网页方式重试') &&
          projectFile('docs/SPECS/v0.10.8-relay-credentials-and-retry.md')
              .existsSync() &&
          read('docs/SPECS/README.md').contains('| 0.10.8 |'),
      'README 版本历史、0.10.8 规格与 SPECS 索引就位');

  stdout.writeln('=== 90. 0.10.9 中继诊断补强：WebConsole / 空头重试 / host 冷却 ===');
  final relay109 = read('lib/services/webview_relay.dart');
  final session109 = read('lib/services/browser_session.dart');
  final player109 = read('lib/ui/player_page.dart');
  final console109 = read('lib/services/webview_console_log.dart');
  final readme109 = read('README.md');
  check(
      session109.contains('setOnConsoleMessage(') &&
          session109.contains("logD('WebConsole'") &&
          session109.contains('consoleMessageForLog(') &&
          console109.contains('connect-src') &&
          console109.contains('_longTokenPattern') &&
          console109.contains('<token>') &&
          console109.contains('https?://'),
      'WebView 控制台：error 级与 CORS / CSP / 混合内容关键词入日志，URL 与长 token 脱敏');
  check(
      relay109.contains('var attempts = [];') &&
          relay109.contains("name: '+minimal'") &&
          relay109.contains('hasExtraHeaders') &&
          relay109.contains("'; origin=' + pageOrigin") &&
          relay109.contains('window === window.top') &&
          relay109.contains('tried.join(\'|\')'),
      '中继 JS：凭据模式 × 全量头 / 空头组合逐个尝试，失败带 origin / top / tried');
  check(
      relay109.contains('hostCooldown') &&
          relay109.contains('_unavailableHosts') &&
          relay109.contains('clearUnavailableHosts()') &&
          relay109.contains("中继请求 host=") &&
          player109.contains('clearUnavailableHosts()'),
      '中继按 host 冷却 30s；手动重试清冷却；启动日志只记 host 与头名');
  check(
      readme109.contains('v0.10.9') &&
          readme109.contains('D/WebConsole') &&
          readme109.contains('空头') &&
          projectFile('docs/SPECS/v0.10.9-relay-diagnostics-and-cooldown.md')
              .existsSync() &&
          read('docs/SPECS/README.md').contains('| 0.10.9 |'),
      'README 版本历史、0.10.9 规格与 SPECS 索引就位');

  stdout.writeln('=== 91. 0.10.10 中继定因：逐轮 attempt / 头指纹 / 精确头优先 ===');
  final relay110 = read('lib/services/webview_relay.dart');
  final proxy110 = read('lib/services/streaming_proxy.dart');
  final source110 = read('lib/services/media_source.dart');
  final fingerprint110 = read('lib/services/log_fingerprint.dart');
  final readme110 = read('README.md');
  check(
      fingerprint110.contains('String logFingerprint(String value)') &&
          fingerprint110.contains('0x811c9dc5') &&
          fingerprint110.contains('describeHeadersForLog(') &&
          fingerprint110.contains('len=') &&
          relay110.contains('describeHeadersForLog(headers)'),
      '请求头指纹：自定义头输出长度 + FNV-1a，标准头只列名字，用于比较签名是否变化');
  check(
      relay110.contains('function reportAttempt(') &&
          relay110.contains("k: 'attempt'") &&
          relay110.contains("'HTTP ' + res.status + ' (next)'") &&
          relay110.contains("'HTTP ' + res.status + ' (accepted)'") &&
          relay110.contains('中继尝试 host='),
      '中继每轮组合单独上报 attempt：HTTP 状态 / error 逐条可见，不被最后一轮掩盖');
  check(
      source110.indexOf('out.addAll(observed)') > 0 &&
          source110.indexOf('out.addAll(observed)') <
              source110.indexOf('out.addAll(customHeaders)') &&
          proxy110.contains('byOrigin[primaryOrigin] =') &&
          proxy110.contains('HeaderPolicy.merge(byOrigin[primaryOrigin], clean)') &&
          proxy110.indexOf('byOrigin[entry.key] = Map<String, String>.of(entry.value)') <
              proxy110.indexOf('HeaderPolicy.merge(byOrigin[primaryOrigin], clean)'),
      '精确 URL 头优先于按 origin 聚合的最新头（MediaSource 与代理两处）');
  check(
      proxy110.contains('exact=\$exact') &&
          proxy110.contains('aggregate=\$aggText') &&
          proxy110.contains('merged=') &&
          relay110.contains('中继尝试') &&
          readme110.contains('v0.10.10') &&
          readme110.contains('x-cdn-auth') &&
          projectFile('docs/SPECS/v0.10.10-relay-attempts-and-exact-headers.md')
              .existsSync() &&
          read('docs/SPECS/README.md').contains('| 0.10.10 |'),
      'README 版本历史、0.10.10 规格、SPECS 索引与精确 / 聚合 / 合并指纹日志就位');

  stdout.writeln('=== 92. 0.10.11 文档开始嗅探：捕获 m3u8 自己的精确头 ===');
  final earlyHooks111 = read('lib/services/webview_early_hooks.dart');
  final tabs111 = read('lib/ui/browser_windows_page.dart');
  final activity111 =
      read('android/app/src/main/kotlin/com/nerelict/nerelict/MainActivity.kt');
  final gradle111 = read('android/app/build.gradle.kts');
  final sniffer111 = read('lib/services/sniffer_js.dart');
  final session111 = read('lib/services/browser_session.dart');
  final readme111 = read('README.md');
  check(
      earlyHooks111.contains("MethodChannel('com.nerelict/webview_hooks')") &&
          earlyHooks111.contains("'installDocumentStart'") &&
          earlyHooks111.contains('sniffer_js.dart') &&
          tabs111.contains('WebViewEarlyHooks.install()') &&
          tabs111.contains('addPostFrameCallback'),
      'Dart：BrowserWindowView 首帧后调用 WebViewEarlyHooks，通过 com.nerelict/webview_hooks 注册嗅探脚本');
  check(
      activity111.contains('WebViewCompat.addDocumentStartJavaScript') &&
          activity111.contains('WebViewFeature.DOCUMENT_START_SCRIPT') &&
          activity111.contains('collectWebViews(') &&
          activity111.contains('earlyHookedWebViews') &&
          activity111.contains('WEBVIEW_HOOKS_CHANNEL') &&
          gradle111.contains('androidx.webkit:webkit:1.15.0'),
      '原生：decorView 递归找 WebView，document-start 注册嗅探脚本，WeakHashMap 去重；不支持时返回 supported=false');
  check(
      sniffer111.contains('function currentGen()') &&
          !sniffer111.contains('var GEN = window.__ssGen') &&
          sniffer111.contains('gen: currentGen()') &&
          sniffer111.contains('w.__ssGen = currentGen()') &&
          session111.contains('generation == 0 || generation == pageGeneration'),
      '嗅探代次现读：早期 gen=0 记录与跨域 iframe 记录按当前页接收，Dart 注入后自动带新代次');
  check(
          readme111.contains('v0.10.11') &&
          readme111.contains('addDocumentStartJavaScript') &&
          readme111.contains('精确头') &&
          projectFile('docs/SPECS/v0.10.11-document-start-sniffer.md').existsSync() &&
          read('docs/SPECS/README.md').contains('| 0.10.11 |'),
      'README 版本历史、0.10.11 规格与 SPECS 索引就位');

  stdout.writeln('=== 93. 0.10.12 嗅探请求逐条诊断 ===');
  final sniffLog112 = read('lib/services/sniff_request_log.dart');
  final sniffer112 = read('lib/services/sniffer_js.dart');
  final session112 = read('lib/services/browser_session.dart');
  final player112 = read('lib/ui/player_page.dart');
  final readme112 = read('README.md');
  check(
      sniffLog112.contains('String describeSniffRequestForLog(') &&
          sniffLog112.contains('effHost=') &&
          sniffLog112.contains('reqHost=') &&
          sniffLog112.contains('pageHost=') &&
          sniffLog112.contains('originHost=') &&
          sniffLog112.contains(r'top=${top ? 1 : 0}') &&
          sniffLog112.contains(r'early=${early ? 1 : 0}') &&
          sniffLog112.contains('describeHeadersForLog(headers)'),
      '嗅探请求摘要纯函数：from / kind / 目标与发起 host / page / frame origin / top / early / 重定向 / 头指纹');
  check(
      sniffer112.contains('var EARLY = false') &&
          sniffer112.contains('var IS_TOP = false') &&
          sniffer112.contains('var FRAME_ORIGIN') &&
          sniffer112.contains("t: 'early'") &&
          sniffer112.contains('top: IS_TOP') &&
          sniffer112.contains('origin: FRAME_ORIGIN') &&
          sniffer112.contains('early: EARLY') &&
          session112.contains("type == 'early'") &&
          session112.contains('early document-start script ran'),
      '嗅探脚本回报 document-start 执行 frame；请求 payload 带 top / origin / early');
  check(
      session112.contains('_logRequestRecord(data);') &&
          session112.contains('_sniffReqLogSeen') &&
          session112.contains('_sniffReqLogSeen.length >= 80') &&
          session112.contains("logD('Sniff', 'req \$line')") &&
          player112.contains("'open host=") &&
          player112.contains('origins=[\$originLines]'),
      'BrowserSession 对清单 / 自定义头请求逐条写 Sniff req（去重、上限 80）；播放器开播记 exact / origin 表 / credentials 指纹');
  check(
      readme112.contains('v0.10.12') &&
          readme112.contains('Sniff req') &&
          readme112.contains('early document-start script ran') &&
          projectFile('docs/SPECS/v0.10.12-sniff-request-diagnostics.md')
              .existsSync() &&
          read('docs/SPECS/README.md').contains('| 0.10.12 |'),
      'README 版本历史、0.10.12 规格与 SPECS 索引就位');

  stdout.writeln('=== 94. 0.10.13 候选选择：播放带精确鉴权头的清单变体 ===');
  final media113 = read('lib/models/sniffed_media.dart');
  final store113 = read('lib/services/sniff_store.dart');
  final aggregator113 = read('lib/services/resource_aggregator.dart');
  final page113 = read('lib/ui/browser_windows_page.dart');
  final readme113 = read('README.md');
  check(
      media113.contains('class SniffPlaybackCandidate') &&
          media113.contains('List<SniffPlaybackCandidate> playbackCandidates()') &&
          media113.contains('SniffPlaybackCandidate pickPlaybackSource()') &&
          media113.contains('void noteObservedUrl(') &&
          media113.contains('bool headersHaveCustomAuth(') &&
          media113.contains('debugCandidateSummary()'),
      'SniffedMedia：逐 URL 来源 / 观测序，候选只配自己的精确头，自定义鉴权头优先、同级取最近');
  check(
      aggregator113.contains('item.noteObservedUrl(url, source)') &&
          store113.contains('preferredPlaybackFor(') &&
          store113.contains('preferredPlaybackForUrl(') &&
          store113.contains('item.groupKey != reference.groupKey') &&
          store113.contains('candidate.score > 0'),
      '聚合记录来源；SniffStore 在同 groupKey 的 playlist 条目（含兄弟）里挑带精确头的候选');
  check(
      page113.contains('_pickPlaybackCandidate(') &&
          page113.contains('store.preferredPlaybackFor(media)') &&
          page113.contains('final candidate = picked?.candidate;') &&
          page113.contains('final chosenUrl = candidate?.url ?? decision.url;') &&
          page113.contains('headers: candidate.headers') &&
          page113.contains('candidates=\${item.debugCandidateSummary()}'),
      '面板播放 / 播放全部 / 自动接管 / 浮标均改用选中候选的 URL + 精确头，并输出 Sniff pick 日志');
  check(
      readme113.contains('v0.10.13') &&
          readme113.contains('preferredPlaybackFor') &&
          readme113.contains('exact=(无)') &&
          projectFile('docs/SPECS/v0.10.13-playback-candidate-selection.md')
              .existsSync() &&
          read('docs/SPECS/README.md').contains('| 0.10.13 |'),
      'README 版本历史、0.10.13 规格与 SPECS 索引就位');

  stdout.writeln('=== 95. 0.11.0 批次 0：下载链路复用播放候选身份 ===');
  final downloadTask115 = read('lib/models/download_task.dart');
  final headerPolicy115 = read('lib/services/header_policy.dart');
  final downloader115 = read('lib/services/hls_downloader.dart');
  final sniffSheet115 = read('lib/ui/sniff_sheet.dart');
  final picker115 = read('lib/ui/variant_picker.dart');
  final app115 = read('lib/state/app_state.dart');
  check(
      downloadTask115.contains('Map<String, Map<String, String>> headersByOrigin =') &&
          downloadTask115.contains('Map<String, String> credentialsByOrigin =') &&
          downloadTask115.contains("'headersByOrigin': headersByOrigin") &&
          downloadTask115.contains("'credentialsByOrigin': credentialsByOrigin") &&
          downloadTask115.contains("raw['headersByOrigin']") &&
          downloadTask115.contains("raw['credentialsByOrigin']"),
      'DownloadTask 持久化 headersByOrigin / credentialsByOrigin（旧 JSON 缺字段默认空表）');
  check(
      headerPolicy115.contains('static Map<String, String> authHeadersFor(') &&
          headerPolicy115.contains('headersByOrigin') &&
          headerPolicy115.contains('canonicalOriginKey(primaryUrl)') &&
          headerPolicy115.contains('cleanOrigins.isEmpty') &&
          headerPolicy115.contains('sanitizeCredentialsByOrigin('),
      'HeaderPolicy：同 origin 精确头优先，跨 origin 只用目标 origin 观测头，无 origin 表的旧任务保留原行为；凭据模式表归一');
  check(
      downloader115.contains('Map<String, String> _taskAuthHeaders(DownloadTask task, String url)') &&
          downloader115.contains('HeaderPolicy.authHeadersFor(') &&
          downloader115.contains('_taskAuthHeaders(task, task.url)') &&
          downloader115.contains('_taskAuthHeaders(task, url)') &&
          downloader115.contains('headersByOrigin: task.headersByOrigin') &&
          downloader115.contains('headersByOrigin: headersByOrigin,') &&
          downloader115.contains('_minimalHeaders(referer, extra)') &&
          downloader115.contains('_fetchBytesViaClient(url, referer, range, extra)'),
      'HlsDownloader：直链 / 清单 / 分片 / probeMaster 及原生与 dart:io 兜底都按目标 URL 解析精确头与 origin 表');
  check(
      sniffSheet115.contains('_pickDownloadCandidate(') &&
          sniffSheet115.contains('store.preferredPlaybackFor(media)') &&
          sniffSheet115.contains('headersByOrigin: item.headersByOriginFor(candidate.url)') &&
          sniffSheet115.contains('credentialsByOrigin: item.credentialsByOriginFor(candidate.url)') &&
          sniffSheet115.contains("_pickDownloadCandidate(widget.store, m, 'batch')") &&
          picker115.contains('headersByOrigin: headersByOrigin') &&
          picker115.contains('credentialsByOrigin: credentialsByOrigin') &&
          app115.contains('..headersByOrigin = HeaderPolicy.sanitizeByOrigin') &&
          app115.contains('..credentialsByOrigin ='),
      '嗅探面板单个 / 批量 / 播放全部下载与清晰度探测统一传候选身份；AppState 入队持久化');
  check(
      projectFile('docs/SPECS/v0.11.0-motion-system.md').existsSync() &&
          read('docs/SPECS/v0.11.0-motion-system.md').contains('主线 0：下载链路复用播放候选') &&
          read('docs/SPECS/README.md').contains('| 0.11.0 |'),
      '0.11.0 方向稿与 SPECS 索引就位（批次 0 已并入）');

  stdout.writeln('=== 96. 0.11.1 Motion 基础层：令牌、减少动效三态与全局转场入口 ===');
  final reduceMotionModel = read('lib/models/reduce_motion.dart');
  final motionTokens = read('lib/ui/motion/motion_tokens.dart');
  final motionScope = read('lib/ui/motion/motion_scope.dart');
  final motionWidgets = read('lib/ui/motion/motion_widgets.dart');
  final motionRoute = read('lib/ui/motion/motion_route.dart');
  final motionBarrel = read('lib/ui/motion/motion.dart');
  final settingsState111 = read('lib/state/settings_state.dart');
  final main111 = read('lib/main.dart');
  final theme111 = read('lib/ui/app_theme.dart');
  final settingsTab111 = read('lib/ui/settings_tab.dart');
  check(
      reduceMotionModel.contains('enum ReduceMotionMode { system, always, off }') &&
          reduceMotionModel.contains("'跟随系统'") &&
          reduceMotionModel.contains("'始终减少'") &&
          reduceMotionModel.contains('bool resolveReduceMotion(') &&
          reduceMotionModel.contains('MediaQuery') == false,
      '减少动效三态模型与环境无关（纯枚举 + 解析函数）');
  check(
      motionTokens.contains('enum MotionLevel { micro, component, scene }') &&
          motionTokens.contains('static const Duration micro') &&
          motionTokens.contains('static const Duration component') &&
          motionTokens.contains('static const Duration scene') &&
          motionTokens.contains('static const Duration press') &&
          motionTokens.contains('static const Duration progress') &&
          motionTokens.contains('static const Duration reduced = Duration.zero') &&
          motionTokens.contains('staggerStep') &&
          motionTokens.contains('pressScale = 0.97') &&
          motionTokens.contains('Cubic(0.2, 0, 0, 1)') &&
          motionTokens.contains('Cubic(0.4, 0, 1, 1)') &&
          motionTokens.contains('static Duration forLevel(MotionLevel level)'),
      'MotionTokens：统一时长 / 曲线 / 位移 / 错峰令牌，按层级取时长');
  check(
      motionScope.contains('class MotionScope extends InheritedWidget') &&
          motionScope.contains('static bool resolve(BuildContext context') &&
          motionScope.contains('static bool reduceOf(BuildContext context)') &&
          motionScope.contains('static Duration duration(BuildContext context, MotionLevel level)') &&
          motionScope.contains('static Duration staggerDelay(BuildContext context, int index)') &&
          motionScope.contains('MediaQuery.maybeDisableAnimationsOf(context)') &&
          motionScope.contains('updateShouldNotify(MotionScope oldWidget)'),
      'MotionScope：唯一入口，合成设置三态与系统 disableAnimations，无 Scope 回退系统开关');
  check(
      motionWidgets.contains('class MotionPressable') &&
          motionWidgets.contains('class StaggeredAppear') &&
          motionWidgets.contains('class SmoothProgressBuilder') &&
          motionWidgets.contains('class AnimatedValueText') &&
          motionWidgets.contains('AnimatedScale') &&
          motionWidgets.contains('Transform.translate') &&
          motionWidgets.contains('TweenAnimationBuilder<double>') &&
          motionWidgets.contains('AnimatedSwitcher') &&
          motionWidgets.contains('if (MotionScope.reduceOf(context)) return widget.child;'),
      '通用组件：按压反馈 / 首次错峰入场 / 进度平滑追值 / 文案交叉淡入，减少动效时不包动画层');
  check(
      motionRoute.contains('class MotionPageRoute<T> extends PageRouteBuilder<T>') &&
          motionRoute.contains('class MotionPageTransitionsBuilder extends PageTransitionsBuilder') &&
          motionRoute.contains('kMotionPageTransitionsTheme') &&
          motionRoute.contains('MotionTokens.routeEnter') &&
          motionRoute.contains('MotionTokens.routeExit') &&
          motionRoute.contains('if (reduce) return child;') &&
          motionBarrel.contains("export 'motion_route.dart';") &&
          motionBarrel.contains("export 'motion_widgets.dart';"),
      '路由转场：统一进入 / 退出时长与三平台转场，减少动效时直接返回页面');
  check(
      settingsState111.contains("static const _kReduceMotion = 'reduce_motion'") &&
          settingsState111.contains('ReduceMotionMode _reduceMotion = ReduceMotionMode.system') &&
          settingsState111.contains('ReduceMotionMode get reduceMotion => _reduceMotion') &&
          settingsState111.contains('ReduceMotionModeX.fromStorage(prefs.getString(_kReduceMotion))') &&
          settingsState111.contains('Future<void> setReduceMotion(ReduceMotionMode mode)') &&
          settingsState111.contains('prefs.setString(_kReduceMotion, mode.storageValue)'),
      '设置层：reduceMotion 三态默认跟随系统，修改即时通知并持久化');
  check(
      settingsTab111.contains("title: '减少动效'") &&
          settingsTab111.contains("title: '动效'") &&
          settingsTab111.contains('_motionPage') &&
          settingsTab111.contains('class _ReduceMotionOption') &&
          settingsTab111.contains('settings.setReduceMotion(ReduceMotionMode.values[i])') &&
          settingsTab111.contains('MotionPageRoute<void>') &&
          settingsTab111.contains('reduceMotion: MotionScope.reduceOf(context)') &&
          settingsTab111.contains('MotionPressable('),
      '设置页：动效分类入口、减少动效三态页、二级页路由与分类按压接入');
  final homeSearch111 = read('lib/ui/widgets/home_search_box.dart');
  check(
      homeSearch111.contains('TapRegion(') &&
          homeSearch111.contains('onTapOutside: (_) => _dismissFocus()') &&
          homeSearch111.contains('void _dismissFocus()') &&
          homeSearch111.contains('if (_focus.hasFocus) _focus.unfocus();') &&
          homeSearch111.contains('constraints: const BoxConstraints(maxWidth: 560)'),
      '首页搜索框：TapRegion 只包搜索框，点框外撤销焦点（收键盘、去光标、收下拉）');
  check(
      projectFile('test/home_search_focus_test.dart').existsSync() &&
          read('test/home_search_focus_test.dart').contains('HomeSearchBox') &&
          read('test/home_search_focus_test.dart')
              .contains('tester.testTextInput.isVisible') &&
          read('test/home_search_focus_test.dart')
              .contains('outsideBtn'),
      '首页搜索框框外收起有 widget 回归（框外空白 / 框外按钮 / 框内保持焦点）');
  check(
      main111.contains("import 'ui/motion/motion.dart';") &&
          main111.contains('MotionScope(') &&
          main111.contains('MotionScope.resolve(context, s.reduceMotion)') &&
          main111.contains('Selector<AppState, Object?>(') &&
          theme111.contains("import 'motion/motion_route.dart';") &&
          theme111.contains('pageTransitionsTheme: kMotionPageTransitionsTheme'),
      '根层：MotionScope 在 Navigator 之上；主题挂统一 PageTransitionsTheme；播放层 Selector 不变');
  check(
      projectFile('test/motion_test.dart').existsSync() &&
          read('test/motion_test.dart').contains('resolveReduceMotion') &&
          read('test/motion_test.dart').contains('MotionPressable') &&
          read('test/motion_test.dart').contains('StaggeredAppear') &&
          read('test/motion_test.dart').contains('SmoothProgressBuilder') &&
          read('test/motion_test.dart').contains('MotionPageRoute') &&
          read('docs/SPECS/v0.11.1-motion-foundation.md').contains('减少动效'),
      '0.11.1 规格与 motion 回归脚本就位');

  stdout.writeln('=== 97. 0.11.2 导航与首页动效：首页错峰 / 标签过渡 / 统一路由 / 地址栏展开 ===');
  final homeView112 = read('lib/ui/browser_home_view.dart');
  final windowsPage112 = read('lib/ui/browser_windows_page.dart');
  final motionWidgets112 = read('lib/ui/motion/motion_widgets.dart');
  final motionRoute112 = read('lib/ui/motion/motion_route.dart');
  final filesTab112 = read('lib/ui/files_tab.dart');
  final category112 = read('lib/ui/file_category_page.dart');
  final mainApp112 = read('lib/main.dart');
  check(
      motionWidgets112.contains('class MotionTabSwitcher') &&
          motionWidgets112.contains('didUpdateWidget') &&
          motionWidgets112.contains('MotionTokens.tabShiftX') &&
          motionWidgets112.contains('if (MotionScope.reduceOf(context)) return widget.child;') &&
          motionWidgets112.contains('MotionScope.reduceNow(context)'),
      'MotionTabSwitcher：标签切换淡入 + 方向位移，减少动效直接返回子树');
  check(
      homeView112.contains("import 'motion/motion.dart';") &&
          'StaggeredAppear('.allMatches(homeView112).length >= 8 &&
          homeView112.contains('StaggeredAppear(index: 0, child: actions)') &&
          homeView112.contains('StaggeredAppear(index: 1, child: shortcuts)') &&
          homeView112.contains('StaggeredAppear(index: 2, child: continueCard)') &&
          homeView112.contains('child: HomeContent(onOpen: widget.onOpen)'),
      '首页三段首次入场接入 StaggeredAppear（窄屏 / 宽屏两套布局）');
  check(
      windowsPage112.contains('MotionTabSwitcher(') &&
          windowsPage112.contains('child: IndexedStack(index: stackIndex, children: children),') &&
          windowsPage112.contains('height: editing ? 42 : 38,') &&
          windowsPage112.contains('const Duration(milliseconds: 150)') &&
          windowsPage112.contains('if (reduce) return child;') &&
          windowsPage112.contains('transitionDuration: reduce ? Duration.zero : MotionTokens.component'),
      '标签切换外层 MotionTabSwitcher（不重建 IndexedStack 子树）；切换器路由与地址栏聚焦展开接入减少动效');
  check(
      motionRoute112.contains('MotionPageRoute<T> motionPageRoute<T>(') &&
          windowsPage112.contains('motionPageRoute<void>(context, (_) => const FilesTab())') &&
          windowsPage112.contains('motionPageRoute<void>(context, (_) => const HistoryPage())') &&
          windowsPage112.contains('motionPageRoute<void>(context, (_) => const SettingsTab())') &&
          windowsPage112.contains('motionPageRoute<void>(context, (_) => const DownloadTasksPage())') &&
          !windowsPage112.contains('MaterialPageRoute<void>') &&
          filesTab112.contains('motionPageRoute<void>(context, (_) => const DownloadTasksPage())') &&
          filesTab112.contains('motionPageRoute<void>(context, (_) => const TrashPage())') &&
          filesTab112.contains('(_) => ImageViewerPage(') &&
          filesTab112.contains('(_) => FileCategoryPage(') &&
          filesTab112.contains('(_) => StorageOverviewPage(') &&
          category112.contains('motionPageRoute<void>(') &&
          !filesTab112.contains('MaterialPageRoute') &&
          !category112.contains('MaterialPageRoute') &&
          !homeView112.contains('MaterialPageRoute') &&
          mainApp112.contains(
              'motionPageRoute<void>(context, (_) => const DownloadTasksPage())') &&
          !mainApp112.contains('MaterialPageRoute'),
      '页内路由统一走 motionPageRoute：文件 / 下载 / 设置 / 收藏 / 历史 / 分类页 / 看图 / 概览 / 回收站 / 下载通知入口');
  check(
      projectFile('test/navigation_motion_test.dart').existsSync() &&
          read('test/navigation_motion_test.dart').contains('MotionTabSwitcher') &&
          read('test/navigation_motion_test.dart').contains('motionPageRoute') &&
          read('docs/SPECS/v0.11.2-navigation-motion.md').contains('MotionTabSwitcher'),
      '0.11.2 规格与导航动效回归脚本就位');

  stdout.writeln('=== 98. 0.11.3 清单地址误判直链（.mp4/index.m3u8）修复 ===');
  final dl0113 = read('lib/services/hls_downloader.dart');
  final readme0113 = read('README.md');
  check(
      dl0113.contains('bool isManifestUrl(Uri uri)') &&
          dl0113.contains('if (isManifestUrl(uri)) return false;') &&
          dl0113.contains(
              r"RegExp(r'\.(mp4|m4v|mov|webm|mkv)(?:[?#]|/?$)', caseSensitive: false)"),
      '带 .mp4/ 目录段的 .m3u8 不再被当成直链；.mp4/ 末尾斜杠直链保留');
  check(
      dl0113.contains('Future<String?> _nonMediaPayload(File file)') &&
          dl0113.contains(r'服务器返回的是 $textKind，不是视频文件') &&
          dl0113.contains('下载到的内容不是视频'),
      '直链与合并产物接入文本载荷护栏：清单 / 网页 / JSON 报失败而不是完成');
  check(
      projectFile('tool/verify_v0113.dart').existsSync() &&
          read('tool/verify_v0113.dart').contains('isManifestUrl') &&
          read('tool/verify_v0113.dart').contains('.mp4/index.m3u8') &&
          projectFile('docs/SPECS/v0.11.3-manifest-url-guard.md').existsSync() &&
          read('docs/SPECS/v0.11.3-manifest-url-guard.md').contains('isManifestUrl') &&
          readme0113.contains('v0.11.3'),
      '0.11.3 规格、README 与清单地址回归脚本就位');

  stdout.writeln('=== 99. 0.12.0 原生播放内核 + 共享实例悬浮窗（第一步） ===');
  final engine0120 =
      read('android/app/src/main/kotlin/com/nerelict/nerelict/NativePlayerEngine.kt');
  final floating0120 =
      read('android/app/src/main/kotlin/com/nerelict/nerelict/FloatingPlayer.kt');
  final platform0120 =
      read('android/app/src/main/kotlin/com/nerelict/nerelict/PlayerPlatform.kt');
  final activity0120 =
      read('android/app/src/main/kotlin/com/nerelict/nerelict/MainActivity.kt');
  final core0120 = read('lib/services/player_core.dart');
  final page0120 = read('lib/ui/player_page.dart');
  final spec0120 = read('docs/SPECS/v0.12.0-native-player.md');
  check(
      engine0120.contains('class NativePlayerEngine') &&
          engine0120.contains('createSurfaceProducer()') &&
          engine0120.contains('ExoPlayer.Builder') &&
          engine0120.contains('setVideoSurface(surface)') &&
          engine0120.contains('channel.invokeMethod("state"'),
      'NativePlayerEngine：进程内唯一 ExoPlayer + SurfaceProducer 纹理 + 状态回报');
  check(
      core0120.contains('class NativePlayerCore implements PlayerCore') &&
          core0120.contains("MethodChannel('com.nerelict/native_player')") &&
          core0120.contains('Texture(') &&
          page0120.contains('await NativePlayerCore.create(') &&
          !page0120.contains('VideoPlayerCore.create('),
      'Flutter 播放页改用 NativePlayerCore，不再创建 video_player 控制器');
  check(
      floating0120.contains('fun showShared(') &&
          floating0120.contains('onSharedDetached') &&
          floating0120.contains('buildSharedPlayer(') &&
          floating0120.contains('p?.clearVideoSurface()') &&
          platform0120.contains('engine.beginOverlay()') &&
          platform0120.contains('fp.showShared(') &&
          platform0120.contains('attachNativeEngine(') &&
          activity0120.contains('NativePlayerEngine(this, flutterEngine)'),
      '悬浮窗共享模式：接管同一个 ExoPlayer（不新建、不停止），收窗把画面挂回 Flutter 纹理');
  check(
      page0120.contains('floating shared @') &&
          page0120.contains('if (core is NativePlayerCore)') &&
          page0120.contains('await platform.hideFloating();'),
      '共享实例交接：切后台不暂停不 seek，回前台只收窗（进度与声音连续）');
  check(
      spec0120.contains('## 7. 实施进度') &&
          spec0120.contains('showShared') &&
          spec0120.contains('NativePlayerCore') &&
          read('README.md').contains('v0.12.0'),
      '0.12.0 规格与 README 同步第一步进度');

  stdout.writeln('=== 100. 0.12.1 直链下载 403 收口：原生栈回退 / 诊断事实化 / 精简头重置 ===');
  final dl0121 = read('lib/services/hls_downloader.dart');
  final diag0121 = read('lib/services/download_diagnosis.dart');
  final app0121 = read('lib/state/app_state.dart');
  check(
      dl0121.contains('typedef NativeStreamFetcher') &&
          dl0121.contains('Future<bool> tryNativeStack()') &&
          dl0121.contains('nativeStreamFetch') &&
          dl0121.contains('_minimalHosts.remove(runHost)') &&
          dl0121.contains('_nativeStackTriedHosts') &&
          dl0121.contains(
              'res.status == 200 || (res.status == 206 && offset > 0)'),
      '直链下载：dio 失败后原生栈流式回退（200 / 续传 206），精简头与换栈记录随运行重置');
  check(app0121.contains('nativeStreamFetch: NativeHttp.fetchStream'),
      'AppState 注入原生流式回退');
  check(
      diag0121.contains('该轮按设计不带 Cookie') &&
          diag0121.contains('WebView 上下文代取没拿到 Cookie') &&
          diag0121.contains('bool nativeTried = false') &&
          diag0121.contains('已改用原生栈') &&
          diag0121.contains('最后一次请求未带 Cookie（精简请求头模式；该域读取 0 项）'),
      '403 诊断先讲事实（换原生栈 / 精简头 / 代取结果），不再一律推断 HttpOnly');
  check(
      projectFile('tool/verify_v0121.dart').existsSync() &&
          read('tool/verify_v0121.dart').contains('tryNativeStack') &&
          projectFile('docs/SPECS/v0.12.1-direct-download-auth.md').existsSync() &&
          read('README.md').contains('v0.12.1'),
      '0.12.1 规格、README 与直链 403 回归脚本就位');

  stdout.writeln();
  if (failures.isEmpty) {
    stdout.writeln('全部通过：$passed 项断言');
  } else {
    stdout.writeln('失败 ${failures.length} 项：');
    for (final f in failures) {
      stdout.writeln(' - $f');
    }
    exitCode = 1;
  }
}
