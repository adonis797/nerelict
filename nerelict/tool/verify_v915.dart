// 0.9.15 回归：界面与交互打磨（下载状态、地址栏、嗅探操作面板 / 多选 / 空态）。
// 纯 Dart，可直接 `dart run tool/verify_v915.dart`，不依赖 Flutter 引擎 / 网络 / 设备。
import 'dart:io';

import 'package:nerelict/models/browser_window.dart';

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

String get projectRoot =>
    File.fromUri(Platform.script).parent.parent.path.replaceAll('\\', '/');

String read(String path) {
  final f = File('$projectRoot/$path');
  return f.existsSync() ? f.readAsStringSync() : '';
}

String bodyOf(String src, String needle, int len) {
  final i = src.indexOf(needle);
  return i < 0 ? '' : src.substring(i, (i + len).clamp(0, src.length));
}

void main() {
  stdout.writeln('=== 1. 地址栏紧凑标签 ===');
  check(
      compactAddressLabel('https://example.com/a/b?x=1#frag') == 'example.com',
      'https 长网址只保留 host');
  check(compactAddressLabel('http://127.0.0.1:8899/video') == '127.0.0.1:8899',
      '本机地址保留端口');
  check(
      compactAddressLabel('https://www.example.com:8443/x') ==
          'www.example.com:8443',
      '显式端口不丢');
  check(
      compactAddressLabel('  https://example.com  ') == 'example.com', '空白被裁掉');
  check(compactAddressLabel('http://[::1]:8080/x') == '[::1]:8080',
      'IPv6 主机补方括号');
  check(compactAddressLabel('') == '', '空串保持空');
  check(compactAddressLabel('about:blank') == 'about:blank', '无 host 的地址回退原串');
  check(compactAddressLabel('搜索词') == '搜索词', '搜索词不被误拆成 host');

  stdout.writeln('=== 2. 地址栏聚焦展开与下载状态 ===');
  final tabs = read('lib/ui/browser_windows_page.dart');
  final addressBar = bodyOf(tabs, 'Widget _buildAddressBar(', 8000);
  final topActions = bodyOf(tabs, 'Widget _buildTopActions(', 3200);
  final appState = read('lib/state/app_state.dart');
  check(
      tabs.contains('bool _editingAddress = false') &&
          tabs.contains('void _beginAddressEdit()') &&
          tabs.contains(
              'setState(() => _editingAddress = _urlFocus.hasFocus)') &&
          tabs.contains('WidgetsBinding.instance.addPostFrameCallback'),
      '紧凑态点开后先切输入态，再下一帧 requestFocus');
  check(
      addressBar.contains("compactAddressLabel(active?.url ?? '')") &&
          addressBar.contains('host.isEmpty') &&
          addressBar.contains('_beginAddressEdit') &&
          addressBar.contains('if (editing)') &&
          addressBar.contains('ValueListenableBuilder<TextEditingValue>'),
      '未聚焦显示紧凑 host，聚焦才构建 TextField / 清除按钮');
  check(
      addressBar.contains('if (!editing) _buildTopActions(p, active)') &&
          addressBar.contains('if (!editing)') &&
          addressBar.contains('TabCountButton(') &&
          addressBar.contains('_buildMoreMenu(p, active)'),
      '聚焦时临时收起收藏 / 下载 / 标签数图标，保留首页与 ⋮');
  check(
      appState.contains('int get unfinishedTaskCount =>') &&
          appState.contains(
              'bool get hasUnfinishedTasks => unfinishedTaskCount > 0'),
      'AppState 提供可 select 的未结束任务数');
  check(
      topActions.contains(
              'context.select<AppState, int>((s) => s.unfinishedTaskCount)') &&
          topActions.contains(
              "unfinished > 0 ? '下载任务 · \$unfinished 个未完成' : '下载任务'") &&
          topActions.contains("unfinished > 9 ? '9+' : '\$unfinished'") &&
          topActions.contains('if (unfinished > 0)'),
      '顶栏下载图标显示未结束任务数量徽标（0 时不显示，>9 显示 9+）');
  check(
      !tabs.contains('_hasActiveDownload') &&
          !tabs.contains('hasActiveDownload:') &&
          tabs.contains('hasActiveDownload: false') == false,
      '标签数按钮不再传下载圆点');

  stdout.writeln('=== 3. 遗留引导与嗅探空态 ===');
  final home = read('lib/ui/browser_home_view.dart');
  final favorites = read('lib/ui/web_favorites_page.dart');
  check(home.contains('点网页顶栏的书签图标即可收藏') && !home.contains('三点菜单里可以“收藏本页”'),
      '首页收藏空态改指顶栏书签图标');
  check(
      favorites.contains('在网页页点顶栏的书签图标即可收藏本页') &&
          !favorites.contains('地址栏右上角“⋮”→ 收藏本页'),
      '全部收藏空态改指顶栏书签图标');
  final sheet = read('lib/ui/sniff_sheet.dart');
  check(
      sheet.contains('if (all.isNotEmpty)') &&
          sheet.contains('_toolbar(') &&
          sheet.contains('_emptyState(p)'),
      '空嗅探只走空态；搜索 / 筛选仅在非空时构建');

  stdout.writeln('=== 4. 嗅探操作面板 / 把手 / 全屏 / 折叠提示 ===');
  check(
      sheet.contains('showDragHandle: true') &&
          sheet.contains('heightFactor: expanded ? 0.95 : 0.82') &&
          sheet.contains("widget.expanded ? '恢复默认高度' : '展开到全屏'") &&
          sheet.contains('onToggleExpanded'),
      '主面板带系统拖动把手并可切 82% / 95% 高度');
  check(
      sheet.contains('bool _hintsExpanded = false') &&
          sheet.contains("'跨域播放器 \${hints.length} 个'") &&
          sheet.contains('if (_hintsExpanded)') &&
          sheet.contains('hints.take(3)'),
      '跨域播放器提示默认折叠成一行，展开仍最多 3 个候选');
  check(
      sheet.contains('enum SniffMediaAction') &&
          sheet.contains('Future<SniffMediaAction?> showSniffMediaActions(') &&
          sheet.contains("'判定依据：\${verdict.reason}'") &&
          sheet.contains("label: const Text('复制地址')") &&
          sheet.contains("'用 Nerelict 播放' : '用已嗅探的分片边下边播'"),
      '点条目弹底部操作面板：判定依据、播放、下载、复制地址');
  check(
      sheet.contains('Clipboard.setData(') &&
          sheet.contains(
              "items.length == 1 ? '已复制资源地址' : '已复制 \${items.length} 个资源地址'"),
      '复制地址走系统剪贴板并区分单条 / 多条提示');
  check(
      !sheet.contains('void showFullMediaUrl(') &&
          !sheet.contains('showFullMediaUrl(context'),
      '不再使用旧的裸 URL 只读弹窗');

  stdout.writeln('=== 5. 多选复制 / 下载 ===');
  check(
      sheet.contains('final Set<String> _selected = <String>{};') &&
          sheet.contains('onLongPress: () => _toggleSelection(m.id)') &&
          sheet.contains('bool selecting') &&
          sheet.contains('if (selecting)') &&
          sheet.contains('if (!selecting) ...<Widget>['),
      '长按进入多选；多选时点击切换选择并隐藏条目内单项操作');
  check(
      sheet.contains("'已选 \${items.length} 项'") &&
          sheet.contains("tooltip: '退出多选'") &&
          sheet.contains("label: const Text('复制所选')") &&
          sheet.contains("label: const Text('下载所选')") &&
          sheet.contains('_copyAddresses(items, exitSelection: true)'),
      '多选底栏有计数、退出、复制所选与下载所选');
  check(
      sheet.contains('_selected.clear();') &&
          bodyOf(sheet, 'void _selectScope(', 420)
              .contains('_selected.clear()') &&
          bodyOf(sheet, 'void _resetFilters(', 420)
              .contains('_selected.clear()'),
      '切换筛选 / 重置时退出多选');
  check(
      sheet.contains('if (exitSelection) setState(_selected.clear)') &&
          sheet.contains('Navigator.of(this.context).pop();') &&
          sheet.contains('widget.onPlay(media)') &&
          sheet.contains(
              'downloadFromMedia(widget.pageContext, widget.state, media)'),
      '复制所选完成后退出多选；下载所选沿用批量下载并先收面板');

  stdout.writeln('=== 6. 版本、文档与测试文件 ===');
  check(read('pubspec.yaml').contains('version: 0.9.15+75'),
      'pubspec 版本为 0.9.15+75');
  check(read('lib/ui/settings_tab.dart').contains("appVersion = '0.9.15'"),
      '设置页版本为 0.9.15');
  final readme = read('README.md');
  check(
      readme.contains('v0.9.15') &&
          readme.contains('地址栏紧凑显示') &&
          readme.contains('复制所选 / 下载所选'),
      'README 版本历史与功能说明已同步 0.9.15');
  final spec = read('docs/SPECS/v0.9.15-ui-interaction-polish.md');
  check(
      spec.contains('0.9.15+75') &&
          spec.contains('## 范围内') &&
          spec.contains('复制所选'),
      '0.9.15 规格存在并写有版本与范围');
  check(read('docs/SPECS/README.md').contains('| 0.9.15 | 界面与交互打磨'),
      'SPECS 索引已加 0.9.15 行');
  check(File('$projectRoot/test/sniff_actions_test.dart').existsSync(),
      '提供空态 / 操作面板 / 多选组件测试');
  check(File('$projectRoot/test/sniff_sheet_layout_test.dart').existsSync(),
      '保留 320dp + 1.3 字号布局测试');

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
