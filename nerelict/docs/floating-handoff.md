# 前后台播放交接（0.5.3）

专题记录：为什么切后台会「黑一下、断一下」，0.5.3 改成了什么，实测到什么程度。
版本规格见 `docs/SPECS/v0.5.3-floating-handoff.md`。

## 现象与根因

前后台是两套播放内核：

| | 前台 | 后台 |
|---|---|---|
| 渲染 | Flutter `video_player`（Texture） | `FloatingPlayer.kt` 自带 ExoPlayer + `TextureView` |
| 窗口 | Activity 窗口 | `TYPE_APPLICATION_OVERLAY` |
| 谁在出声 | Flutter 内核 | 那个新起的原生实例 |

`PlaybackService.kt` 只负责保活与通知，不持有播放器，所以交接必然是「两个实例接力」。

0.5.2 的交接顺序是**先停后放**：

1. `showFloating` 返回 `true`（此时只是 `prepare()` 被调用，窗口里还没有帧）；
2. Dart 立刻 `core.pause()`；
3. 新实例解析清单、取首片、建解码器，网络差时一两秒；
4. 这期间窗口是一块黑，声音已经断了。

回前台反过来再来一次：`hide()` 直接 `stop()` + `release()`，之后才 `seekTo` → `play`，
`video_player` 要重新定位关键帧并缓冲，于是「黑一下再亮」。

## 改成了什么

**先接后放**（切后台）：

1. 悬浮窗预热：窗口 `alpha = 0`、`player.volume = 0`，本机继续出声；
2. 原生 `Player.Listener.onRenderedFirstFrame` 报告首帧（不是 `STATE_READY`——那时窗口还是黑的）；
3. Dart 用**就绪时刻**的本机位置调 `alignFloating(positionMs)`；
4. 原生在 `align` 里 seek（容差 120ms）、`player.volume = 1`、150ms 淡入；
5. 最后才 `core.pause()`。

`showFloating` 的返回从布尔改成三态：

| 返回 | 含义 | 处置 |
|---|---|---|
| `ready` | 首帧已出 | 对齐 → 淡入 → 本机暂停 |
| `timeout` | 3 秒内没等到首帧（弱网） | **暂停本机**：首帧一到就是两路声音 |
| `failed` | 窗口没起来（没授权 / 地址空） | **什么都不做**：暂停等于直接没声音 |

**先起后收**（回前台）：

`floatingState()`（只读进度，不关窗）→ 本机 `seekTo` → 等缓冲（≤800ms）→
本机静音 `play()` → 小窗淡出 150ms 并收窗 → 恢复本机音量 → 落播放记忆。

悬浮窗解码失败也走这条顺序：原生不再在 `onPlayerError` 里直接 `release()`，
而是把信号交回 Dart，由 Dart 先起本机再收窗。

## 基线（0.5.2）

**没有埋点，只有现象**：切后台瞬间画面变黑、声音中断，网络差时黑窗能持续一两秒；
回前台会「黑一下再亮」。0.5.2 的代码里 `_enterFloating` 在 `showFloating` 返回后
立即 `core.pause()`，`hide()` 里 `stop()+release()` 同步执行，这两处是结构性原因，
不依赖具体机型也能断定空档 ≥ 一次 prepare + 一次首帧解码。

所以这一版把埋点补上了（`D/Player floating state=… after …ms`、`local resumed in …ms`、
`floating window closed in …ms`），以后的回归直接比数字。

## 改后实测

设备：MuMu 实例 2（`127.0.0.1:16448`，1080×1920），正式签名 release 包，`0.5.3+38`；
素材：本地 20 秒 MP4（588 KB，320×184），「后台悬浮小窗」开启、`SYSTEM_ALERT_WINDOW` 已授权。

| 轮次 | 首帧就绪（`showFloating` 返回 `ready`） | 本机恢复起播 | 窗口关闭调用返回 |
|---|---|---|---|
| 1 | 148 ms | 3 ms | 1 ms |
| 2 | 165 ms | 3 ms | 1 ms |
| 3 | 154 ms | 2 ms | 0 ms |

- **切后台黑窗**：0 帧。窗口在预热期 `alpha = 0`，首帧出来才淡入；用户看到的第一帧就是对齐后的画面。
- **切后台断音**：0 ms。本机一直播到 `align` 完成、原生恢复音量并淡入之后才 `pause()`。
- **回前台黑屏**：没有。本机先 `seekTo` + 等缓冲 + 起播（上表 2–3 ms），之后才收窗；
  小窗淡出 150 ms 与本机起播重叠，两路都静音的那一段已由「先静音起播、收窗后恢复音量」消掉。
- **窗口位置与倍率**：沿用 `nerelict_floating` 里的 `x / y / scale`，三轮切换后不变。

复现命令（主机侧）：

```bash
adb connect 127.0.0.1:16448
adb logcat -c
# 应用里播一个视频 → 三次「HOME → 回应用」
adb logcat -d | grep -E "state=|ready @|off @|local resumed|window closed"
```

## 没覆盖到的

- **只测了本地文件**：首帧 148~165ms 属于最好情况。网络流（尤其是要重新握手的 HLS）
  首帧明显更慢，弱网超过 3 秒就会落到 `timeout` 分支——那时仍然「断音但不断画面」，
  这是规格里接受的退化，不是回归。
- **音频缺口没有仪器测量**：`dumpsys audio` 拿不到毫秒级的静音区间，只能从时序推断
  （本机 pause 发生在首帧之后）。要更硬的证据得录屏数波形。
- **真机（非模拟器）未复测**：模拟器上解码器与厂商省电策略都比真机宽松，
  首帧时间只作参考量级。
- 单实例内核（media3 + PlatformView）仍是 0.6 的候选，这一版没有动
  `FloatingStageLayout` 的几何与双指缩放。

## 变更记录

| 日期 | 改动 | 原因 |
|---|---|---|
| 2026-12-03 | 初版：记录根因、先接后放的设计与改后实测 | 0.5.3 实施完成，补上规格要求的基线记录 |
