// 运行：dart run tool/verify_back_router.dart
//
// 覆盖 0.8.1“返回只算一次”的判定表（纯 Dart，不依赖 Flutter）：
// 壳层顺序（播放器 → 页面层 → 小窗 → 退出）、页面层顺序（总览 → 后退 → 回首页 → 交回），
// 以及两者组合起来一次返回只产出一个动作。
import 'dart:io';

import 'package:nerelict/services/back_router.dart';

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

ShellBack shell({
  bool hasPlayer = false,
  bool mini = false,
  bool pageTried = false,
  bool exitArmed = false,
}) =>
    resolveShellBack(
      hasPlayer: hasPlayer,
      playerIsMini: mini,
      pageTried: pageTried,
      exitArmed: exitArmed,
    );

PageBack page({
  bool hasPage = false,
  bool canGoBack = false,
  bool hasOpener = false,
}) =>
    resolvePageBack(
      hasPage: hasPage,
      canGoBack: canGoBack,
      hasOpener: hasOpener,
    );

void main() {
  stdout.writeln('=== 1. 壳层：播放器永远第一 ===');
  check(shell(hasPlayer: true) == ShellBack.closePlayer,
      '面板播放器：先关播放器');
  check(shell(hasPlayer: true, pageTried: true) == ShellBack.closePlayer,
      '非小窗播放器永远优先（两趟都先关它）');
  check(shell(hasPlayer: true, mini: true) == ShellBack.askPage,
      '小窗不抢返回：先问页面层');

  stdout.writeln('=== 2. 壳层：问页面层 ===');
  check(shell() == ShellBack.askPage, '没有播放器时先问页面层');
  check(shell(exitArmed: true) == ShellBack.askPage,
      '退出已武装也要先问页面层（否则第二下会跳过后退）');

  stdout.writeln('=== 3. 壳层：页面层处理完之后的收尾 ===');
  check(shell(hasPlayer: true, mini: true, pageTried: true) ==
          ShellBack.closeMini,
      '网页退无可退才收小窗');
  check(shell(pageTried: true) == ShellBack.promptExit,
      '第一次回到首页：提示再按一次');
  check(shell(pageTried: true, exitArmed: true) == ShellBack.exitApp,
      '两秒内第二次：真的退出');
  check(shell(hasPlayer: true, mini: true, pageTried: true, exitArmed: true) ==
          ShellBack.closeMini,
      '小窗还在时先收窗，不直接退出');

  stdout.writeln('=== 4a. 页面层：从链接打开的新标签退回来源页（0.9.1）===');
  check(page(hasPage: true, hasOpener: true) == PageBack.returnToOpener,
      '没有历史但有来源：回到来源标签（而不是回首页）');
  check(page(hasPage: true, canGoBack: true, hasOpener: true) == PageBack.backInPage,
      '自己还有历史时优先退一页，来源只在无路可退时才用');
  check(page(hasPage: true, hasOpener: false) == PageBack.goHome,
      '没有来源也没有历史：仍然回首页（保持原行为）');
  check(page(hasPage: false, hasOpener: true) == PageBack.notHandled,
      '在首页时来源不影响判定');

  stdout.writeln('=== 4. 页面层：切换器不再是这一维（0.8.4）===');
  check(PageBack.values.length == 4,
      '页面层 4 个动作（后退 / 退回来源 / 回首页 / 交回）；closeGrid 已随路由化删除');
  check(!PageBack.values.any((v) => v.name == 'closeGrid'),
      '总览的“收起”不再由返回判定处理——它自己的路由被 Navigator pop');

  stdout.writeln('=== 5. 页面层：网页 → 首页 ===');
  check(page(hasPage: true, canGoBack: true) == PageBack.backInPage,
      '网页还能后退：退一页');
  check(page(hasPage: true) == PageBack.goHome, '退无可退：回首页');
  check(page() == PageBack.notHandled, '首页：交回壳层走退出流程');
  check(page(canGoBack: true) == PageBack.notHandled,
      '首页上没有“后退”这回事（canGoBack 不作数）');

  stdout.writeln('=== 6. 全组合：一次返回只产出一个动作 ===');
  var combos = 0;
  var multi = 0;
  var stuck = 0;
  for (final hasPlayer in <bool>[false, true]) {
    for (final mini in <bool>[false, true]) {
      for (final hasOpener in <bool>[false, true]) {
        for (final hasPage in <bool>[false, true]) {
          for (final canGoBack in <bool>[false, true]) {
            for (final armed in <bool>[false, true]) {
              combos++;
              // 复刻 HomeScreen 的调用顺序：壳层 → 页面层（消费就结束）→ 壳层
              var executesPage = false;
              var executesShell = false;
              final first = shell(hasPlayer: hasPlayer, mini: mini);
              if (first == ShellBack.closePlayer) {
                executesShell = true;
              } else {
                final pageAction = page(
                  hasPage: hasPage,
                  canGoBack: canGoBack,
                  hasOpener: hasOpener,
                );
                if (pageAction != PageBack.notHandled) {
                  executesPage = true;
                } else {
                  final last = shell(
                    hasPlayer: hasPlayer,
                    mini: mini,
                    pageTried: true,
                    exitArmed: armed,
                  );
                  executesShell = last != ShellBack.askPage;
                }
              }
              // 一个组合只能落一个动作：0.8.0 的双 PopScope 就是两个都执行
              final total = (executesPage ? 1 : 0) + (executesShell ? 1 : 0);
              if (total > 1) multi++;
              if (total == 0) stuck++;
            }
          }
        }
      }
    }
  }
  check(combos == 64,
      '穷举了 64 种组合（播放器 × 小窗 × 来源标签 × 网页 × 能后退 × 退出武装；总览维已随路由化删除）');
  check(multi == 0, '没有任何组合会同时执行页面层与壳层动作');
  check(stuck == 0, '每个组合恰好有一个动作，不会卡在“没人做”');

  stdout.writeln('=== 6.5 消费即清武装（0.8.2）===');
  final armed0 = DateTime(2026, 12, 11, 0, 0, 0);
  check(exitArmAfterPageBack(armed0, true) == null,
      '页面层消费了这次返回：武装作废（否则下一按就误退出）');
  check(exitArmAfterPageBack(armed0, false) == armed0,
      '页面层没消费：武装保留，两秒内的下一次仍然算“再按一次”');
  check(exitArmAfterPageBack(null, false) == null, '本来就没武装：保持 null');
  check(exitArmAfterPageBack(null, true) == null, '没武装时消费：仍是 null');
  // 复刻误退出路径：首页提示 → 进网页按返回（回首页，被消费）→ 再按一次
  final firstOk = shell(pageTried: true) == ShellBack.promptExit;
  final consumedNow =
      exitArmAfterPageBack(armed0, page(hasPage: true) == PageBack.goHome);
  final second = shell(pageTried: true, exitArmed: consumedNow != null);
  check(firstOk && consumedNow == null && second == ShellBack.promptExit,
      '“首页提示 → 回首页 → 再按一次”只再提示一次，不会直接退出');

  stdout.writeln('=== 7. 关键路径串起来 ===');
  // 网页里连按两次返回：第一下退一页，第二下再退一页，都不能触发退出
  final firstPress = page(hasPage: true, canGoBack: true);
  check(firstPress == PageBack.backInPage,
      '第一次返回只退一页（不同时弹退出提示）');
  // 退到底之后再按：回首页，仍然不是退出
  check(page(hasPage: true) == PageBack.goHome,
      '退到底：回首页（不是跳切换器）');
  // 首页再按两次才退出
  check(shell(pageTried: page() == PageBack.notHandled) ==
          ShellBack.promptExit,
      '首页第一下只提示');
  check(shell(pageTried: page() == PageBack.notHandled, exitArmed: true) ==
          ShellBack.exitApp,
      '首页第二下才退出');
  // 小窗在网页里不抢返回
  check(shell(hasPlayer: true, mini: true) == ShellBack.askPage &&
      page(hasPage: true, canGoBack: true) == PageBack.backInPage,
      '小窗开着也能先退网页');
  // 切换器是独立路由：它开着时根路由不是栈顶，系统返回由 Navigator 直接 pop，
  // 根本走不到这里——所以判定表里不再有它（0.8.4）
  check(!PageBack.values.any((v) => v.name == 'closeGrid'),
      '切换器开着时的返回不在判定表里（路由自己 pop）');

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
