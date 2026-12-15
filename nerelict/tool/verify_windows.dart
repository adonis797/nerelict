// 运行：dart run tool/verify_windows.dart
// 覆盖：地址归一化与去重键、窗口注册表（创建 / 去重 / 上限 / 状态隔离 / 错误态 /
//       幂等关闭 / 资源释放标记）、窗口模型序列化，以及 UI 层源码护栏。
// 纯 Dart，不依赖 Flutter 引擎与公网。
import 'dart:io';

import 'package:nerelict/models/browser_window.dart';
import 'package:nerelict/state/window_registry.dart';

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

String read(String relative) => File(relative).readAsStringSync();

void main() {
  stdout.writeln('=== 1. 地址归一化 ===');
  final trimmed = normalizeWindowInput('  https://a.example/p  ');
  check(
      trimmed.isUrl &&
          trimmed.url == 'https://a.example/p' &&
          !trimmed.autoScheme,
      '去掉首尾空白，显式 https 不标自动补 scheme');
  final noScheme = normalizeWindowInput('a.example/p');
  check(
      noScheme.isUrl &&
          noScheme.url == 'https://a.example/p' &&
          noScheme.autoScheme,
      '没写 scheme 补 https，并标记自动补了 scheme');
  final upperScheme = normalizeWindowInput('HTTPS://a.example/p');
  check(upperScheme.isUrl && !upperScheme.autoScheme,
      '大写 scheme 也放行，且不标自动补 scheme');
  final explicitHttp = normalizeWindowInput('http://a.example/p');
  check(explicitHttp.isUrl && !explicitHttp.autoScheme,
      '显式 http 不标自动补 scheme');
  final localNoScheme = normalizeWindowInput('127.0.0.1:8080/a');
  check(
      localNoScheme.url == 'http://127.0.0.1:8080/a' &&
          !localNoScheme.autoScheme,
      '本机地址没写 scheme 时补 http，不标自动补 HTTPS');
  final privateNoScheme = normalizeWindowInput('192.168.1.20/');
  check(
      privateNoScheme.url == 'http://192.168.1.20/' &&
          !privateNoScheme.autoScheme,
      '内网地址没写 scheme 时补 http，不标自动补 HTTPS');
  final empty = normalizeWindowInput('');
  check(empty.isEmpty && !empty.autoScheme, '空输入标为空且不标自动 scheme');
  final whitespace = normalizeWindowInput('   ');
  check(whitespace.isEmpty && !whitespace.autoScheme,
      '纯空白标为空且不标自动 scheme');
  final searchBySpace = normalizeWindowInput('hello world');
  check(searchBySpace.isSearch && !searchBySpace.autoScheme,
      '带空格按搜索词，不标自动 scheme');
  final searchByWord = normalizeWindowInput('flutter');
  check(searchByWord.isSearch && !searchByWord.autoScheme,
      '不含点按搜索词，不标自动 scheme');
  final intent = normalizeWindowInput('intent://a.example');
  check(intent.isInvalid && !intent.autoScheme, '拒绝 intent 深链');
  final ftp = normalizeWindowInput('ftp://a.example');
  check(ftp.isInvalid && !ftp.autoScheme, '拒绝非 http(s) 协议');
  check(normalizeWindowInput('javascript:alert(1)').isInvalid == false &&
          normalizeWindowInput('javascript:alert(1)').isSearch,
      '危险脚本不交给 WebView，降级成搜索词');
  final missingHost = normalizeWindowInput('https://');
  check(missingHost.isInvalid && !missingHost.autoScheme, '缺 host 判为非法');
  final explicitLocal = normalizeWindowInput('http://127.0.0.1:8080/a');
  check(explicitLocal.isUrl && !explicitLocal.autoScheme, '本机调试地址可用');

  stdout.writeln('=== 2. 地址去重键 ===');
  check(
    windowUrlKey('https://A.example/p/') == windowUrlKey('https://a.example/p'),
    '忽略 host 大小写与末尾斜杠',
  );
  check(
    windowUrlKey('https://a.example/p#frag') ==
        windowUrlKey('https://a.example/p'),
    '忽略 fragment',
  );
  check(
    windowUrlKey('https://a.example/p?a=1') !=
        windowUrlKey('https://a.example/p?a=2'),
    'query 不同不合并',
  );
  check(
    windowUrlKey('https://a.example:8080/p') !=
        windowUrlKey('https://a.example/p'),
    '端口不同不合并',
  );
  check(
    windowUrlKey('http://a.example/p') != windowUrlKey('https://a.example/p'),
    '协议不同不合并',
  );

  stdout.writeln('=== 3. 创建 / 去重 / 上限 ===');
  final r = WindowRegistry();
  check(r.count == 0 && r.activeId == null && r.activeIndex == -1, '初始为空');
  final first = r.open('https://a.example/a');
  check(first.ok && first.id == 'w1' && !first.reused, '打开第一个窗口');
  final reused = r.open('https://a.example/a/#frag');
  check(reused.ok && reused.reused && reused.id == 'w1', '同地址只激活不新建');
  check(r.count == 1, '去重后窗口数不变');
  final second = r.open('https://b.example/b');
  check(second.ok && r.count == 2 && r.activeIndex == 1, '打开第二个窗口并激活');
  check(r.active?.id == 'w2', '活动窗口指向新窗口');
  final blank = r.openBlank();
  check(blank.ok && r.count == 3, '空白窗口可创建');
  check(r.openBlank().ok, '空白窗口不参与地址去重');

  stdout.writeln('=== 4. 状态隔离 ===');
  final bBefore = r.byId('w2');
  r.markStarted('w1', 'https://a.example/new');
  r.setTitle('w1', '标题一');
  r.setError('w1', '页面加载失败');
  final bAfter = r.byId('w2');
  check(identical(bBefore, bAfter), '改窗口 A 不替换窗口 B 的快照对象');
  check(bAfter?.phase == WindowPhase.loading, '窗口 B 阶段不受影响');
  check(bAfter?.error == null, '窗口 B 错误态不受影响');
  check(bAfter?.title != '标题一', '窗口 B 标题不受影响');
  final a = r.byId('w1')!;
  check(a.phase == WindowPhase.error && a.error == '页面加载失败' && !a.loading,
      '窗口 A 进入错误态且停止 loading');
  r.markStarted('w1', 'https://a.example/new');
  check(r.byId('w1')!.error == null, '重新加载会清掉旧错误');
  r.markFinished('w1', null);
  check(r.byId('w1')!.title == 'a.example', '空标题时保留域名占位标题');
  r.setTitle('w1', '标题一');
  r.markFinished('w1', '  新标题  ');
  final finished = r.byId('w1')!;
  check(finished.title == '新标题', '标题同步去掉首尾空白');
  check(finished.phase == WindowPhase.ready && finished.progress == 1 &&
          !finished.loading, '加载完成收敛到 ready');
  r.setProgress('w1', 1.8);
  check(r.byId('w1')!.progress == 1.0, '进度上限钳到 1.0');
  r.setProgress('w1', -0.3);
  check(r.byId('w1')!.progress == 0.0, '进度下限钳到 0.0');
  r.setNavigation('w1', canGoBack: true, canGoForward: false);
  check(r.byId('w1')!.canGoBack && !r.byId('w1')!.canGoForward,
      '前进后退标志按窗口保存');

  stdout.writeln('=== 5. 关闭 / 生命周期 / 幂等 ===');
  final activeBefore = r.activeId;
  check(r.close('w1'), '关闭非活动窗口返回 true');
  check(r.activeId == activeBefore, '关闭非活动窗口不改变活动窗口');
  check(!r.close('w1'), '重复关闭返回 false');
  check(r.releasedIds.contains('w1'), '被关闭的 id 记入释放集合');
  check(!r.setError('w1', '晚到的回调'), '已关闭窗口拒绝写状态');
  check(!r.markStarted('w1', 'https://a.example'), '已关闭窗口拒绝重新加载');
  check(!r.activate('w1'), '已关闭窗口无法激活');
  check(r.close(r.activeId!), '关闭活动窗口');
  check(r.active != null && r.activeIndex >= 0 && r.active!.id != 'w4',
      '活动窗口自动切到剩余窗口');
  final closed = r.closeAll();
  check(closed.isNotEmpty, 'closeAll 返回被关闭的 id');
  // 0.8.0：「标签数恒 ≥1」——主界面就是标签，全关掉也要留一个首页标签
  check(r.count == 1 && r.activeId != null, '全部关闭后仍有 1 个首页标签');
  check(r.active!.isHome, '留下的那个是首页形态');
  check(r.closeAll().length == 1, '再 closeAll 关掉的就是那一个（幂等）');
  check(r.count == 1, '仍然恒 ≥1');
  check(r.releasedIds.length >= 4, '所有窗口都有释放记录');

  stdout.writeln('=== 6. 标签数量上限 ===');
  final full = WindowRegistry();
  for (var i = 0; i < WindowRegistry.maxWindows; i++) {
    full.open('https://s$i.example/');
  }
  check(full.count == WindowRegistry.maxWindows,
      '可创建 ${WindowRegistry.maxWindows} 个标签');
  check(full.isFull, '达到上限后 isFull 为真');
  final overflow = full.open('https://overflow.example/');
  check(!overflow.ok, '超过上限拒绝创建');
  check((overflow.message ?? '').contains('最多同时打开'), '给出中文上限提示');
  check(full.count == WindowRegistry.maxWindows, '上限检查不新增窗口');
  check(!full.openBlank().ok, '空白窗口同样受上限约束');
  check(full.close('w1') && full.open('https://new.example/').ok,
      '关闭一个后又能新建');

  stdout.writeln('=== 7. 模型 ===');
  final t = DateTime.fromMillisecondsSinceEpoch(1700000000000);
  check(BrowserWindow(id: 'x', createdAt: t, url: 'https://a.example/p')
          .displayTitle ==
      'a.example', '无标题时显示域名');
  check(BrowserWindow(id: 'x', createdAt: t).displayTitle == '新标签页',
      '空白窗口显示「新标签页」');
  check(BrowserWindow(id: 'x', createdAt: t).isHome, '地址为空即首页');
  check(!BrowserWindow(id: 'x', createdAt: t, url: 'https://a.example').isHome,
      '有地址就不是首页');

  stdout.writeln('=== 7b. 回首页 ===');
  final home = WindowRegistry();
  final homeOp = home.open('https://a.example/p');
  home.setTitle(homeOp.id!, '页面标题');
  home.markFinished(homeOp.id!, '页面标题');
  home.setNavigation(homeOp.id!, canGoBack: true, canGoForward: true);
  check(home.goHome(homeOp.id!), '可以把窗口退回首页');
  final homeWindow = home.byId(homeOp.id!)!;
  check(homeWindow.isHome && homeWindow.url == null, '回首页后地址清空');
  check(homeWindow.title == null && !homeWindow.canGoBack && !homeWindow.canGoForward,
      '回首页后标题与前进后退状态一起清空');
  check(homeWindow.displayTitle == '新标签页', '回首页后显示名回到新标签页');
  check(!home.goHome('不存在'), '对不存在的窗口回首页不抛异常');
  check(BrowserWindow(id: 'x', createdAt: t, title: '  页面  ')
          .displayTitle ==
      '页面', '标题优先且去空白');
  final model = BrowserWindow(
    id: 'x',
    createdAt: t,
    url: 'https://a.example',
    title: '标题',
    phase: WindowPhase.error,
    progress: 0.5,
    loading: true,
    canGoBack: true,
    error: '失败',
  );
  final restored = BrowserWindow.fromJson(model.toJson());
  check(
    restored.id == 'x' &&
        restored.title == '标题' &&
        restored.error == '失败' &&
        restored.phase == WindowPhase.error &&
        restored.progress == 0.5 &&
        restored.loading &&
        restored.canGoBack &&
        restored.createdAt.millisecondsSinceEpoch ==
            t.millisecondsSinceEpoch,
    'toJson / fromJson 往返不丢字段',
  );
  check(model.copyWith().error == '失败', 'copyWith 不传参数保留字段');
  check(model.copyWith(error: null).error == null, 'copyWith 传 null 能清空错误');
  check(model.copyWith(url: null).url == null, 'copyWith 传 null 能清空地址');

  stdout.writeln('=== 8. 源码护栏 ===');
  final page = read('lib/ui/browser_windows_page.dart');
  final tab = read('lib/ui/browser_windows_page.dart');
  final registrySrc = read('lib/state/window_registry.dart');
  final modelSrc = read('lib/models/browser_window.dart');
  check(page.contains("ValueKey<String>('browser-window-"),
      'IndexedStack 子项按窗口 id 加 key，避免 State 错配');
  check(page.contains('setNavigationDelegate(NavigationDelegate())'),
      '关闭窗口时断开导航回调');
  check(page.contains("Uri.parse('about:blank')"), '关闭窗口时卸载页面');
  check(!page.contains('controller.clearCache()'),
      '不调用 clearCache，避免清掉其它窗口的共享缓存');
  check(page.contains('bool get _alive'), '平台回调有生命周期守卫');
  check(page.contains('_released.add(controller)'), 'controller 释放按身份去重');
  // 0.8.0 起每个标签都有自己的 BrowserSession + 注入，串扰靠「一标签一份 store」
  // 解决，而不是靠「不注入」；0.8.5 的重新嗅探还会显式再跑一次 kSniffJs。
  check(page.contains('BrowserSession.attach(') && page.contains('store: _store'),
      '每个标签各自注入嗅探，串扰由会话隔离（一份 store + 四个通道）挡住');
  check(page.contains('_windows.openBlank()') && !page.contains('_showNewWindowDialog'),
      '新建窗口直接落在首页，不再先弹「输入网址」对话框');
  check(page.contains('BrowserHomeView('),
      '空白标签显示与主界面同一张首页（0.7.0 抽成共用组件）');
  check(read('lib/ui/tab_grid.dart').contains('class TabGridView') &&
      page.contains('TabGridView('),
      '标签列表是整页网格（0.7.0，不再是底部弹窗）');
  check(page.contains("case 'home':") || page.contains('_goHomeActive'),
      '能把窗口退回首页');
  check(page.contains('_isBlank'), 'about:blank 不写回窗口地址，首页状态不被覆盖');
  // 0.8.0：底部工具条整段删除；后退交给系统返回，前进不做（与 Chrome Android 一致）
  check(!page.contains('_buildBottomBar') && !page.contains('_bottomButton'),
      '底部工具条已整段删除');
  // 0.8.0：主界面就是标签 #1，没有「把地址带进多窗口页」这回事了——
  // 打开地址就是当前标签导航，_blank 则是开一个新标签
  check(page.contains('void _loadInWindow(String id, String raw)'),
      '打开地址就是当前标签导航');
  check(
      page.contains('load(uri, autoScheme: parsed.autoScheme)') &&
          page.contains('Future<void> loadFromHost('),
      '地址栏把自动补 HTTPS 标记交给当前窗口加载入口');
  check(page.contains('_newWindow(url: url)'),
      '点 _blank 开一个新标签');
  check(page.contains('TabCountButton') && page.contains('onTap: _openGrid'),
      '右上角标签数按钮进切换器（不再有首页专属入口）');
  check(
      tab.contains('maxTabs') && !tab.contains('_WindowsEntryCard'),
      '标题栏提示的上限取自 tab_freeze（0.7.1 放到 20），首页不再有第二张入口卡');
  check(!registrySrc.contains("import 'package:flutter") &&
          !modelSrc.contains("import 'package:flutter"),
      '状态层与模型层保持纯 Dart，可被 dart run 直接测试');

  stdout.writeln('=== closeOthers（0.7.10）===');
  final co = WindowRegistry();
  final keep = co.openBlank();
  final t2 = co.open('https://b.example/');
  final t3 = co.open('https://c.example/');
  final t4 = co.open('https://d.example/');
  // 归档一个：closeOthers 不该动归档区
  co.archive(t4.id!);
  check(co.count == 3 && co.archivedCount == 1, '准备：3 个活动 + 1 个归档');

  final closedByOthers = co.closeOthers(keep.id!);
  check(closedByOthers.length == 2, '关掉 2 个活动标签');
  check(closedByOthers.contains(t2.id) && closedByOthers.contains(t3.id), '关的正是其余两个');
  check(!closedByOthers.contains(t4.id), '归档的那个不在关闭列表里');
  check(co.count == 1, '活动标签只剩 1 个');
  check(co.archivedCount == 1, '归档区原样保留');
  check(co.activeId == keep.id, '保留的那个仍是活动标签');
  check(co.byId(t2.id!) == null, '被关的标签确实不在了');

  // 幂等：再调一次什么都不该变
  final again = co.closeOthers(keep.id!);
  check(again.isEmpty, '重复调用幂等（返回空）');
  check(co.count == 1, '重复调用后数量不变');

  // 保留 id 不存在 / 是归档标签：不动列表
  check(co.closeOthers('不存在的 id').isEmpty, '保留 id 不存在时不动列表');
  check(co.count == 1, '不存在的 id 之后列表不变');
  check(co.closeOthers(t4.id!).isEmpty, '保留 id 是归档标签时也不动');
  check(co.count == 1 && co.archivedCount == 1, '归档 id 之后列表与归档都不变');

  // 只剩一个活动标签时调用
  final single = WindowRegistry();
  final only = single.openBlank();
  check(single.closeOthers(only.id!).isEmpty, '只有一个活动标签时返回空');
  check(single.count == 1, '只有一个时列表不变');

  // 状态层转发
  check(File('lib/state/windows_state.dart').readAsStringSync()
          .contains('List<String> closeOthers(String keepId)'),
      'WindowsState 转发 closeOthers');
  check(File('lib/state/window_registry.dart').readAsStringSync()
          .contains('List<String> closeOthers(String keepId)'),
      '注册表有 closeOthers');

  stdout.writeln('');
  if (failures.isEmpty) {
    stdout.writeln('全部通过：$passed 项断言');
  } else {
    stdout.writeln('通过 $passed 项，失败 ${failures.length} 项：');
    for (final f in failures) {
      stdout.writeln('  - $f');
    }
    exitCode = 1;
  }
}
