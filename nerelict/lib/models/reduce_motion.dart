/// 减少动效设置（0.11.1，三态：跟随系统 / 始终减少 / 关闭）。
///
/// 独立成文件是为了让 `state` 与 `ui` 两层都能引用，避免状态层反向依赖 UI。
enum ReduceMotionMode { system, always, off }

extension ReduceMotionModeX on ReduceMotionMode {
  String get label => switch (this) {
        ReduceMotionMode.system => '跟随系统',
        ReduceMotionMode.always => '始终减少',
        ReduceMotionMode.off => '关闭',
      };

  String get description => switch (this) {
        ReduceMotionMode.system => '系统开启“移除动画”时自动减少动效',
        ReduceMotionMode.always => '所有转场与装饰动画立即切换',
        ReduceMotionMode.off => '始终使用完整动效，忽略系统设置',
      };

  String get storageValue => switch (this) {
        ReduceMotionMode.system => 'system',
        ReduceMotionMode.always => 'always',
        ReduceMotionMode.off => 'off',
      };

  static ReduceMotionMode fromStorage(String? value) => switch (value) {
        'always' => ReduceMotionMode.always,
        'off' => ReduceMotionMode.off,
        _ => ReduceMotionMode.system,
      };
}

/// 把三态设置与系统“减少动画”开关合成一个结果：
/// 只有“始终减少”或“跟随系统且系统要求减少”才真正减少动效。
bool resolveReduceMotion({
  required ReduceMotionMode mode,
  required bool systemDisableAnimations,
}) {
  return switch (mode) {
    ReduceMotionMode.always => true,
    ReduceMotionMode.off => false,
    ReduceMotionMode.system => systemDisableAnimations,
  };
}
