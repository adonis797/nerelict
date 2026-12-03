/// 前后台播放交接的纯逻辑部分。
///
/// 前后台是两套播放内核（前台 `video_player` 纹理、后台原生 ExoPlayer 悬浮窗），
/// 0.5.2 的交接是「先停后起」：本机 `pause()` 之后才等悬浮窗 prepare 完，
/// 于是黑窗 + 断音能到一两秒。0.5.3 改成「先接后放」：
/// 悬浮窗报告**首帧就绪**之后，才对齐进度、恢复音量、淡入，最后本机让位。
///
/// 这里放的是可断言的决策：三态解析、常量、以及两段流程的步骤顺序。
/// 真正的 `Timer`、`Animator`、`seekTo` 在 `player_page.dart` 与 `FloatingPlayer.kt`。
library;

/// 悬浮窗起播的三态。
///
/// 为什么不是布尔：`timeout` 与 `failed` 的处置完全相反——
/// 超时说明窗口已经起来了、只是首帧还没到（大概率弱网），这时必须暂停本机，
/// 否则一旦首帧到齐就是两路声音；失败说明窗口根本没起来（没授权 / 地址空），
/// 这时**绝不能**暂停，本机继续播才是对的。
enum FloatingShowState { ready, timeout, failed }

/// 兼容旧原生层：`showFloating` 过去返回 `Boolean`。
///
/// `true` 当作 `ready`、`false` 当作 `failed`；不是这两种类型的一律按 `failed`，
/// 宁可本机继续播，也不要在拿不准的时候把声音停掉。
FloatingShowState parseFloatingShowState(Object? raw) {
  if (raw is bool) return raw ? FloatingShowState.ready : FloatingShowState.failed;
  if (raw is String) {
    return switch (raw) {
      'ready' => FloatingShowState.ready,
      'timeout' => FloatingShowState.timeout,
      _ => FloatingShowState.failed,
    };
  }
  return FloatingShowState.failed;
}

/// 等首帧的上限。弱网下 prepare 常要 1~2 秒，超过 3 秒还没画面，
/// 继续让本机出声只会把「黑窗 + 断音」拖得更长，不如按超时处理。
const Duration kFloatingReadyTimeout = Duration(seconds: 3);

/// 淡入 / 淡出的时长。短到察觉不到「弹」、长到不像硬切。
const int kFloatingFadeMs = 150;

/// 对齐容差：差得比这还少就不 seek 了——seek 会触发重新缓冲，
/// 为了几十毫秒去打断刚起来的画面不划算。
const int kFloatingAlignToleranceMs = 120;

/// 回前台时等本机缓冲的上限（规格里的 800ms）。
const Duration kFloatingLocalBufferWait = Duration(milliseconds: 800);

/// 切后台的步骤（按顺序执行）。
enum FloatingEnterStep {
  /// 起悬浮窗并等首帧（最多 [kFloatingReadyTimeout]）
  show,

  /// 用**就绪时刻**的本机位置对齐悬浮窗（不是发起时的快照）
  align,

  /// 本机让位
  pauseLocal,
}

/// 切后台的流程随三态而定。
///
/// - `ready`：对齐 → 暂停本机（顺序不能反，反了就是先断音再出画）
/// - `timeout`：直接暂停本机（窗口已在，宁可短暂断音也不能重音）
/// - `failed`：什么都不做，本机继续播
List<FloatingEnterStep> floatingEnterSteps(FloatingShowState state) =>
    switch (state) {
      FloatingShowState.ready => const <FloatingEnterStep>[
          FloatingEnterStep.show,
          FloatingEnterStep.align,
          FloatingEnterStep.pauseLocal,
        ],
      FloatingShowState.timeout => const <FloatingEnterStep>[
          FloatingEnterStep.show,
          FloatingEnterStep.pauseLocal,
        ],
      FloatingShowState.failed => const <FloatingEnterStep>[
          FloatingEnterStep.show,
        ],
    };

/// 回前台的步骤（按顺序执行）。
enum FloatingExitStep {
  /// 取悬浮窗当前进度与播放状态（只读，不关窗）
  readState,

  /// 本机 seek 到该进度
  seekLocal,

  /// 等本机缓冲就位（最多 [kFloatingLocalBufferWait]）
  waitBuffer,

  /// 本机先静音起播，避免与小窗叠音
  playMuted,

  /// 小窗淡出后收窗
  hideWindow,

  /// 恢复本机音量
  restoreVolume,

  /// 落一次播放记忆
  saveMemory,
}

/// 顺序写死：先起本机、再收窗。反过来的话，收窗那一刻到本机出画之间
/// 就是用户说的「黑一下再亮」。
const List<FloatingExitStep> kFloatingExitSteps = <FloatingExitStep>[
  FloatingExitStep.readState,
  FloatingExitStep.seekLocal,
  FloatingExitStep.waitBuffer,
  FloatingExitStep.playMuted,
  FloatingExitStep.hideWindow,
  FloatingExitStep.restoreVolume,
  FloatingExitStep.saveMemory,
];

/// 两个位置差多少才需要对齐。
bool floatingAlignNeeded(
  int localMs,
  int floatingMs, {
  int toleranceMs = kFloatingAlignToleranceMs,
}) =>
    (localMs - floatingMs).abs() > toleranceMs;
