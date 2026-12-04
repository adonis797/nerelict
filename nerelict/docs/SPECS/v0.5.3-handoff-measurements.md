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

### 网络流复验（HLS，0.5.3 复核）

上一轮只测了本地文件，这次补上真实链路：`tool/serve_test_hls.dart` 在主机起 HLS 服务
（两段真实 TS、20 秒），模拟器走 `http://10.0.2.2:8899/index.m3u8` 播放后切后台再回前台。

| 环节 | 耗时 |
|---|---|
| 切后台：首帧就绪（`floating state=ready`） | 288 ms |
| 回前台：本机 seek + 等缓冲 + 静音起播 | 157 ms |
| 收窗（`hideFloating` 调用返回） | 1 ms |

- 首帧比本地文件的 148~165 ms 慢约 1.7 倍，量级符合预期（多一次网络取片与容器探测）。
- 回前台从 2~3 ms 涨到 157 ms：网络流要重新取分片才能出帧，这 157 ms 里小窗一直有画面，
  正是「先起本机、再收窗」在起作用；本地文件没有这段。
- 桌面截图确认小窗直接显示视频画面与控制条，不存在「先出黑窗再淡入」的中间态。

### 复现方法（release 包）

**`print` 在 release 包上不进 logcat**（非 debuggable 应用，Android 13+ 丢弃 stdout，
本次实测 `adb logcat -s flutter:*` 全程零行）。现场取时序只能走应用内导出：

1. 「设置 → 关于 → 诊断日志 → 导出诊断日志」；
2. 文件落在应用私有目录 `files/logs/`，`adb root` 后可读：
   `adb shell cat /data/data/com.nerelict.nerelict/files/logs/nerelict-*.log`；
3. 要 `state=` / `ready @` / `local resumed` 这几行，直接 grep 即可。

「导出到私有目录、非 root 取不到」是这一版暴露出来的可维护性缺口，
已列为 0.5.4 的候选之一。

## 复验发现的两处缺陷（发版前已修）

- **快速折返的竞态**：`_enterFloating` 在 `await showFloating` 之后才置 `_floating`。
  若用户在首帧就绪前就切回前台，`resumed` 触发的 `_exitFloating` 会因 `_floating == false`
  直接返回，随后 enter 继续对齐并暂停本机，结果是「前台画面里本机停着、小窗压在应用上」。
  这次用 `input keyevent 3` 紧跟 `am start` 没命中（窗口约 288 ms，`am start` 更慢），
  但更快的设备或双击 Home 有可能踩到。
  **修法**：自己维护一个 `_inBackground`（由 `didChangeAppLifecycleState` 维护，与触发交接的是
  同一个信号），在 `ready` 分支之前复查；已经回到前台就当场走 `_exitFloating()` 把小窗收掉，
  不再暂停本机。
  **复现难度**：模拟器上 `am start` 约 500 ms，比首帧（114~228 ms）慢，构造不出「首帧就绪前就
  已经回到前台」的时序；这条分支目前靠断言与代码评审保证，真机上双击 Home 仍可能命中。
- **恢复音量把 0 顶回 1**：原来写的是 `core.setVolume(volume <= 0 ? 1 : volume)`，
  用户把内核音量按到 0 会被顶回满音量。**修法**：交接期间的静音放进 `try/finally`，
  `finally` 里原样恢复交接前读到的值——只还原「我们临时按下的静音」，不改用户的选择。

两处都在 `0.5.3` 发版前改掉，因此不在遗留清单里；冒烟只覆盖了正常往返，
竞态本身没有构造出稳定复现（窗口只有约 150~300 ms）。

## 没覆盖到的

- **网络流只测了一个 20 秒、两分片的本地 HLS**：真实长视频的首片更大、CDN 更远，
  首帧大概率仍在 1 秒内；弱网超过 3 秒会落到 `timeout` 分支——那时仍然「断音但不断画面」，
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
| 2026-12-03 | 补网络流复验（HLS 首帧 288ms）| 本地文件只代表最好情况 |
| 2026-12-03 | 修快速折返竞态与音量兜底 | 发版前复查发现：前台会停在暂停态、音量 0 被顶回 1 |
| 2026-12-03 | 补网络流（HLS）复验数据、更正复现方法、记录两处残留风险 | 复验时发现 release 包 logcat 无输出，原命令不成立 |
