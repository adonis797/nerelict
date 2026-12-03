import 'dart:io';

import 'package:nerelict/services/floating_handoff.dart';

/// 前后台播放交接的纯逻辑断言（`dart run tool/verify_floating_handoff.dart`）。
///
/// 这条链路在真机上要看「黑窗几帧、断音几毫秒」，主机上能钉住的是决策本身：
/// 三态怎么解析、各档走哪几步、常量是多少、顺序有没有被改反。
int _pass = 0;
int _fail = 0;

void check(bool ok, String label) {
  if (ok) {
    _pass++;
    stdout.writeln('  ✓ $label');
  } else {
    _fail++;
    stdout.writeln('  ✗ $label');
  }
}

void main() {
  stdout.writeln('=== 1. showFloating 三态解析 ===');
  check(parseFloatingShowState('ready') == FloatingShowState.ready,
      'ready 解析为 ready');
  check(parseFloatingShowState('timeout') == FloatingShowState.timeout,
      'timeout 解析为 timeout');
  check(parseFloatingShowState('failed') == FloatingShowState.failed,
      'failed 解析为 failed');
  check(parseFloatingShowState(null) == FloatingShowState.failed,
      '拿不到结果（旧原生层 / 通道异常）按失败处理');
  check(parseFloatingShowState('weird') == FloatingShowState.failed,
      '未知字符串按失败处理');
  check(parseFloatingShowState(42) == FloatingShowState.failed,
      '非字符串非布尔按失败处理');

  stdout.writeln('=== 2. 兼容 0.5.2 的布尔返回 ===');
  check(parseFloatingShowState(true) == FloatingShowState.ready,
      '旧原生层 true 当作 ready');
  check(parseFloatingShowState(false) == FloatingShowState.failed,
      '旧原生层 false 当作 failed（不能暂停本机）');
  check(FloatingShowState.timeout != FloatingShowState.failed,
      'timeout 与 failed 是两个状态');

  stdout.writeln('=== 3. 切后台的步骤顺序 ===');
  final ready = floatingEnterSteps(FloatingShowState.ready);
  check(ready.join(',') == 'FloatingEnterStep.show,FloatingEnterStep.align,'
          'FloatingEnterStep.pauseLocal',
      'ready：起窗 → 对齐 → 暂停本机（先接后放）');
  check(ready.indexOf(FloatingEnterStep.align) <
          ready.indexOf(FloatingEnterStep.pauseLocal),
      '对齐一定在暂停之前');
  final timeout = floatingEnterSteps(FloatingShowState.timeout);
  check(timeout.contains(FloatingEnterStep.pauseLocal),
      'timeout 必须暂停本机（防两路同时出声）');
  check(!timeout.contains(FloatingEnterStep.align),
      'timeout 没有首帧可对齐，不做 align');
  final failed = floatingEnterSteps(FloatingShowState.failed);
  check(!failed.contains(FloatingEnterStep.pauseLocal),
      'failed 绝不暂停本机（否则直接没声音）');

  stdout.writeln('=== 4. 回前台的步骤顺序 ===');
  check(kFloatingExitSteps.first == FloatingExitStep.readState,
      '第一步是取小窗进度（只读，不关窗）');
  check(
      kFloatingExitSteps.indexOf(FloatingExitStep.playMuted) <
          kFloatingExitSteps.indexOf(FloatingExitStep.hideWindow),
      '先起本机、再收窗（反过来就是黑一下再亮）');
  check(
      kFloatingExitSteps.indexOf(FloatingExitStep.hideWindow) <
          kFloatingExitSteps.indexOf(FloatingExitStep.restoreVolume),
      '收窗之后才恢复本机音量，淡出期间不叠音');
  check(
      kFloatingExitSteps.indexOf(FloatingExitStep.seekLocal) <
          kFloatingExitSteps.indexOf(FloatingExitStep.playMuted),
      '先 seek 再 play');
  check(
      kFloatingExitSteps.indexOf(FloatingExitStep.waitBuffer) <
          kFloatingExitSteps.indexOf(FloatingExitStep.playMuted),
      '等缓冲就位之后才起播');
  check(kFloatingExitSteps.length == 7, '七个步骤一个不少');

  stdout.writeln('=== 5. 常量与容差 ===');
  check(kFloatingReadyTimeout == const Duration(seconds: 3),
      '首帧等待上限 3 秒');
  check(kFloatingFadeMs == 150, '淡入 / 淡出 150ms');
  check(kFloatingLocalBufferWait == const Duration(milliseconds: 800),
      '回前台等本机缓冲 800ms');
  check(kFloatingAlignToleranceMs == 120, '对齐容差 120ms');
  check(!floatingAlignNeeded(10000, 10050), '差 50ms 不 seek');
  check(!floatingAlignNeeded(10000, 9880), '差 120ms 正好在容差内，不 seek');
  check(floatingAlignNeeded(10000, 10300), '差 300ms 要 seek');
  check(floatingAlignNeeded(10000, 9500), '反向偏差同样要 seek');

  stdout.writeln('');
  if (_fail == 0) {
    stdout.writeln('全部通过：$_pass 项断言');
  } else {
    stdout.writeln('失败 $_fail 项 / 共 ${_pass + _fail} 项');
    exitCode = 1;
  }
}
