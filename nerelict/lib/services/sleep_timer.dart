/// 播放器「定时关闭」的纯逻辑部分。
///
/// 为什么单独放一个文件：播放器里的计时器、菜单文案、播完判定都能用
/// `dart run` 直接断言，不必起 Flutter 引擎；`player_page` 只负责把
/// 结论落到 `Timer` 与 `core.pause()` 上。
///
/// 两条刻意的约束：
/// - 分钟档按**墙上时钟**（截止时刻）而不是「累加已过秒数」，切到后台、
///   悬浮小窗接手时都照常往前走，不会因为本机内核暂停而停表或回退；
/// - 「播完当前」只认播放位置与总时长，不用起播时记下的时长硬算——
///   直播、可变时长与分段流里那个值都不可靠。
library;

/// 定时关闭的档位。
enum SleepTimerMode {
  off,
  minutes15,
  minutes30,
  minutes60,
  endOfCurrent,
}

extension SleepTimerModeX on SleepTimerMode {
  /// 菜单里可选的分钟档（「播完当前」与「关闭」单独处理）。
  bool get isMinutes =>
      this == SleepTimerMode.minutes15 ||
      this == SleepTimerMode.minutes30 ||
      this == SleepTimerMode.minutes60;

  /// 分钟档的时长；「播完当前」与关闭返回 null。
  Duration? get minutes => switch (this) {
        SleepTimerMode.minutes15 => const Duration(minutes: 15),
        SleepTimerMode.minutes30 => const Duration(minutes: 30),
        SleepTimerMode.minutes60 => const Duration(minutes: 60),
        _ => null,
      };

  /// 档位本身的名字，用于「15 分钟后关闭」这类拼接。
  String get label => switch (this) {
        SleepTimerMode.off => '关闭',
        SleepTimerMode.minutes15 => '15 分钟',
        SleepTimerMode.minutes30 => '30 分钟',
        SleepTimerMode.minutes60 => '60 分钟',
        SleepTimerMode.endOfCurrent => '播完当前',
      };
}

/// 菜单里的可选档位（不含「关闭」）。
const List<SleepTimerMode> kSleepTimerChoices = <SleepTimerMode>[
  SleepTimerMode.minutes15,
  SleepTimerMode.minutes30,
  SleepTimerMode.minutes60,
  SleepTimerMode.endOfCurrent,
];

/// 剩余时间文案。
///
/// 不足一分钟给到秒：最后一分钟若还写「1 分钟后关闭」，用户会以为按错了；
/// 其余向上取整到分钟，宁可说「30 分钟」也不说「29 分钟」。
String sleepRemainingText(Duration left) {
  if (left <= Duration.zero) return '即将关闭';
  if (left.inSeconds < 60) return '${left.inSeconds} 秒后关闭';
  final minutes = (left.inSeconds / 60).ceil();
  return '$minutes 分钟后关闭';
}

/// 三点菜单里那一行的回显：开着定时就把剩余时间挂上去。
String sleepTimerMenuLabel(SleepTimerMode mode, {Duration? remaining}) {
  if (mode == SleepTimerMode.off) return '定时关闭';
  if (mode == SleepTimerMode.endOfCurrent) return '定时关闭 · 播完当前';
  final left = remaining;
  if (left == null) return '定时关闭 · ${mode.label}';
  return '定时关闭 · ${sleepRemainingText(left)}';
}

/// 「播完当前」是否已到尾部。
///
/// 容差 900ms：ExoPlayer 完成时位置常常停在「时长减几百毫秒」，
/// 卡在严格相等上会永远等不到。位置为 0 直接判否，避免时长读成 0 的
/// 直播流刚起播就被判成「播完」。
bool sleepReachedTail(
  Duration position,
  Duration duration, {
  Duration tolerance = const Duration(milliseconds: 900),
}) {
  if (duration <= Duration.zero) return false;
  if (position <= Duration.zero) return false;
  return position >= duration - tolerance;
}
