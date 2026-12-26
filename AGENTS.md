# AGENTS.md

面向在本仓库中工作的 AI 代理与协作者的约定。README 讲“项目是什么”，这里讲“怎么改、怎么验、别踩什么”。

## 仓库布局

Git 仓库根是仓库根目录，Flutter 工程在子目录 `nerelict/`。

```
.
├── LICENSE                  MIT
├── README.md                仓库说明：名字由来、用途边界、环境要求、构建、国内镜像
├── .gitignore / .gitattributes
└── nerelict/                Flutter 工程（pubspec、lib、android、tool、test）
```

- **所有 Flutter / Dart / Gradle 命令都在 `nerelict/` 下执行**，不在仓库根执行。
- 根目录只放仓库级文件；功能文档主要在 `nerelict/README.md`（功能表、结构、分层、已知限制）。
- `.tmp/`、`.workbuddy/`、`android-sdk-inventory.md` 是本机私有数据，已被忽略，**不要提交，也不要当作产品代码修改**。

## 环境

| 工具 | 版本 |
|---|---|
| Flutter | 3.47.x stable（Dart 3.13+） |
| JDK | 17 |
| Android SDK | Platform 36 / Build Tools 36 |
| NDK + CMake | 必需（`webview_flutter_android` 的 jni 模块） |
| Gradle | 9.3.1（wrapper） |

- `flutter` / `dart` / `adb` 不保证在 `PATH` 中；需要时用绝对路径，或先加载本机环境脚本（不入库）。
- 本机工具链固定位置：Flutter `C:\tools\flutter`、JDK 17 `C:\tools\jdk17`、Android SDK `C:\tools\android-sdk`；构建前先设 `JAVA_HOME` 与 `ANDROID_HOME`，否则 Gradle 报“JAVA_HOME is not set”“No Android SDK found”。MuMu 模拟器装在 `C:\Program Files\Netease\MuMu`（adb 在 `nx_main\adb.exe`，RPC 端口 16384）。
- `nerelict/android/local.properties` 由 `flutter pub get` 生成，含本机路径，已忽略，**不要提交、不要手改**。
- `nerelict/android/key.properties` 指向本机 keystore，已忽略，**不要提交**；缺失时自动回退 debug 签名。
- 本机已知问题：`flutter test` 曾因 `flutter_tester` WebSocket 连接失败而不可用；Android 原生改动只能靠真实构建 + 设备验证（真机或 MuMu 模拟器）确认。
- **终端分流约定**（本机实测）：
  - **Git Bash**（`C:\Program Files\Git\bin\bash.exe`）：git 操作、文本处理、curl / GitHub API 调用。默认 UTF-8，中文正文不会像 PowerShell 5.1 那样读成乱码（Release 正文 422 就是这么来的）。注意 Git Bash 会把设备侧 `/sdcard/...` 转成 Windows 路径，涉及 adb 设备路径时改用 PowerShell。
  - **PowerShell**：adb / MuMu 设备操作、flutter / dart / gradle 构建。adb daemon 不跨命令常驻，`connect` 必须和实际操作放在同一条命令里，否则报 `device not found`。
  - **会话沙箱**：workspace-write 模式下 `dart.exe` 起子进程（分析服务器）会被拒（`CreateFile failed 5`），`flutter analyze` / `dart analyze` / `dart run` 挂住不退出——这是沙箱限制不是命令慢；需要子进程的操作保持 danger-full-access 权限。
- **原生侧从工作线程发消息给 Dart 必须切主线程**：`EventChannel.EventSink` /
  `MethodChannel.Result` 背后是 `FlutterJNI.dispatchPlatformMessage`（标了 `@UiThread`）。
  在自建的后台线程里直接 `sink.success(...)` 会抛 `RuntimeException: Methods marked with
  @UiThread must be executed on the main thread`，**整个进程当场死掉**，不是报错降级。
  0.9.10 的 `MainActivity.kt` 原生 HTTP 回源（`streamNativeHttp` 跑在 `nerelict-http-N`
  线程上）就踩了这个坑：点开视频接管必崩，真机与模拟器都复现。修法是统一走
  `EventSink.emit{}`（`Handler(Looper.getMainLooper()).post`），只做线程跳转、不改流式语义。
  **纯 Dart 回归脚本抓不到这类崩溃**，新增原生后台线程回传代码时必须真机/模拟器跑一遍播放链路。

## 常用命令

```bash
cd nerelict

flutter pub get
flutter analyze --no-pub                      # 必须保持 No issues found
dart run tool/verify_v35.dart                 # 主回归脚本，断言最多
flutter build apk --release --no-pub --target-platform android-arm64
adb install -r build/app/outputs/flutter-apk/app-release.apk
```

### 回归脚本（`nerelict/tool/`）

不带 Flutter 引擎依赖，可用 `dart run` 直接跑；改动对应模块后至少跑相关的那些，最后跑 `verify_v35.dart`：

| 脚本 | 覆盖范围 |
|---|---|
| `verify_v35.dart` | 主回归脚本，安装能力、版本号、文案、常量与第 N 节分块断言 |
| `verify_paths.dart` | `app_paths.dart` 路径层边界（配置缺失 / 相对 / 绝对 / 穿越 / 回退 / 端口） |
| `verify_browser_headers.dart` | 回源请求的浏览器等效头（`Sec-Fetch-*` 推导、不覆盖 UA/Cookie/Range）+ 403 诊断三种情况不混 |
| `verify_media_meta.dart` | 文件页数据层：分类宫格覆盖、`.m3u8` 认作清单、清单解析、时长/分辨率文案、元数据缓存序列化 |
| `verify_playback.dart` | 播放代理链路：302 回源、最终 URI、m3u8 改写、MIME、缓存键 |
| `verify_p0.dart` | 重定向 base、直播标记、续传不串片、直链 `If-Range` |
| `verify_p1.dart` | `ss_*` 残留清理、直链背压写盘、中途暂停状态收敛 |
| `verify_v042.dart` | 本地 HTTP 服务跑“选流 / Cookie 鉴权 / 字节区间 / 断点”真实下载（不依赖公网） |
| `verify_windows.dart` | 多窗口：地址归一化、去重键、状态隔离、去重与上限、生命周期与资源释放护栏（纯 Dart） |
| `verify_storage_scan.dart` | 文件类型 MIME 嗅探（魔数）与全盘递归扫描：深度/系统目录/隐藏项/半成品/缓存与分片过滤、`includeNoise` 开关、用户目录优先、取消、上限截断（纯 Dart） |
| `verify_v1000.dart` / `verify_v1001.dart` | 0.10.0 文件管理体验与 0.10.1 目录浏览回归（纯 Dart） |
| `verify_v1002.dart` | 0.10.2 索引引擎：目录树快照、版本化缓存编解码 / 校验 / 原子写、worker 实际走 Isolate 与取消、冷启动恢复 + 后台校验 |
| `verify_v1003.dart` | 0.10.3 目录管理：文件夹创建 / 改名 / 移动 / 冲突 / 防进入子孙 / 跨挂载点日志恢复、目录回收站、目录级索引回写、接管例外规则与仲裁 |
| `verify_v1004.dart` | 0.10.4 分类独立页：视频分类模型编解码 / 成员增删 / 路径迁移、相册与各类型页面源码接线、文件页路由与 AppState 同步 |
| `verify_v1005.dart` | 0.10.5 视频封面：缓存键稳定性 / 变更敏感性、原生 MEDIA 通道 thumbnail 抽帧与原子写、Dart 排队去重 / 上限淘汰、视频卡片封面回退源码断言 |
| `verify_v1006.dart` | 0.10.6 相册 2.0：图片缩略图键、AlbumState 收藏隐藏分组与路径迁移、PhotoMoveManager 真实临时目录批量移动 / 同名后缀 / 强制复制回退、原生与 UI / AppState 接线 |
| `bench_file_index.dart` | 5k / 12k / 30k 索引构建、旧平表对比、缓存编解码与真实磁盘 worker 响应基准（手动运行，不是断言脚本） |
| `verify_mp4_timeline.dart` | 转封装时间轴算法：B 帧重排识别、等间隔网格重建、缺段缺口（纯算法，不依赖设备） |
| `verify_share.dart` | 分享路径判定（声明目录内/外、300MB 确认门槛、副本命名与 MIME）与存储概览聚合、Top N 排序（纯 Dart） |
| `verify_download.dart` | 真实公开测试流跑“解析 → 分片 → 解密 → 合并”（依赖公网，可能超时） |
| `verify_update.dart` | 更新检查与更新面板：版本比较、节流窗口、Release JSON 降级、正文结构化解析（纯 Dart） |
| `smoke_device.dart` | 真机冒烟：冷启动、三页切换、截图、崩溃日志（需要 adb + 设备，**不进常规回归链**） |
| `click_js_test.js` | 点击归因脚本的行为验证：登录弹窗不被误判成遮挡层、`window.open` 收窄并降级成同页跳转、`target=_blank` 接管、深链不被劫持（需要 Node，**不进 Dart 回归链**） |
| `verify_file_manager.dart` / `verify_v2_features.dart` / `verify_v34.dart` / `verify_v334.dart` | 文件管理、直链分流、转换策略、文件类型与主题解析 |
| `serve_test_hls.dart` | 起本地 HLS 服务，配合 `adb reverse` 做真机端到端 |

断言数量会随版本增长，**以脚本自身输出的汇总行为准**，不要在文档里写死数字。

## 版本号规则（用户已定，不要自行发挥）

- 三段式：`pubspec.yaml` 的 `version: 0.4.2+22`，`+22` 是 Android `versionCode`，整数、只增不减，每次发版 +1。
- `versionName` 由 `android/app/build.gradle.kts` 的 `flutter.versionName` 直取三段，**不覆盖第四段**。
- 第三段按整数顺延（`0.4.0` → `0.4.9` → `0.4.10`），**不逢十进一**；提升第二、第一段必须先得到用户明确同意。
- 发版需同步四处：`pubspec.yaml`、`lib/ui/settings_tab.dart` 的 `appVersion`、`README.md`（`nerelict/` 内）的版本历史、`tool/verify_v35.dart` 第 9 节断言。以下路径均相对 `nerelict/`。

## 构建策略（用户已定）

- 发布构建固定 `--target-platform android-arm64`，产物约 21 MB，明确放弃 32 位 `armeabi-v7a` 与 x86_64 模拟器。
- 体积差异来自少打两组 `libflutter.so` / `libapp.so`，不是代码裁剪。**不要为了“对齐历史体积”去掉该参数。**
- 将来需要模拟器时改为 `--target-platform android-arm64,android-x64`，不改源码。
- release 构建在存在 `android/key.properties` 时用正式 keystore 签名，缺失时自动回退 debug 签名（保证他人 clone 后可直接构建）。
  `key.properties` 与 `.jks` 一律放在仓库外或保持忽略状态，**绝不提交**；签名材料丢失会导致已安装用户无法覆盖升级。
- **真机验证一律安装正式签名包，模拟器验收等同真机**：保留 `android/key.properties`，`flutter build apk --release` 之后 `adb install -r`，测的就是要发布的那个包。**MuMu 模拟器上装同一份正式签名包完成验收即算通过，不必再在实体手机上重复测试**（用户 2026-12-26 定）。
  **不要**为了装机把 `key.properties` 临时移走、让构建回退 debug 签名——两套签名的包不能互相覆盖，来回切换必须卸载，
  会清空应用数据（播放缓存、收藏、续播、站点登录态），验证结果也不再等于发布包的真实表现。
  设备上若装过 debug 签名的包，卸载一次之后就一直用正式签名覆盖升级。
- `packaging { jniLibs { excludes } }` 剔除了 `armeabi-v7a` / `x86_64` 的插件 so，使不支持的设备在安装阶段即报不兼容，而不是装完启动崩溃。要支持模拟器时同步调整这里与 `--target-platform`。

## 工程标准（用户已定，长期有效）

- **不以“够用”为上限**：后续做功能、修复、优化与重构时，不默认选择最保守的最小改动。凡是成熟、前沿且能实质提升性能、流畅度、资源占用、稳定性、体验或可维护性的技术、架构与优化手段，都可以主动评估并采用，不必等待用户逐项点名。
- **以真实收益为准**：先找瓶颈与约束，再选手段；把收益、代价、风险与回滚写清楚，落地后用基准数据、回归脚本或真机现象验证。可以大胆用新技术，但不为炫技堆复杂度，不牺牲已有正确性、兼容性与用户数据。
- 本条不解除“暂缓与不做”清单；那些事项仍要先得到用户明确同意。

## 代码约定

- **对外品牌统一为 `Nerelict`**：播放器在设置里叫“Nerelict 播放器”，源码注释、
  文案、缓存目录、通知渠道与持久化键一律不用历史代号。旧键只能以“迁移常量”形式出现，
  `verify_v35.dart` 第 23 节会扫描并阻止回归。
- **状态管理用 `provider` + `ChangeNotifier`**（`lib/state/` 下 `AppState` / `SettingsState` / `HistoryState` / `WebFavoritesState`），不引入其他状态库。
- **JS 注入脚本与 Dart 通信走 `JavaScriptChannel`**：`SniffChannel`（嗅探）、`PlayerChannel`（可播放视频探测与接管）、`FloatChannel`（网页 `<video>` 长按浮标）。三个脚本各自包一层 `fetch` / `XHR` / `media src`，链式调用必须互不干扰。
- **原生能力走 `MethodChannel`，两端名字必须同步改**：`com.nerelict/mp4`、`com.nerelict/storage`、`com.nerelict/player`、`com.nerelict/screen`、`com.nerelict/install`、`com.nerelict/network`、`com.nerelict/cookie`、`com.nerelict/external`（含 `open` / `share`）、`com.nerelict/media`、`com.nerelict/notify`。Dart 端在 `lib/services/*.dart`，Kotlin 端在 `MainActivity.kt` 注册。
- **回源请求的身份要一致**：UA 统一读 `UserAgent.current`（WebView 建好后采纳真实 UA），
  浏览器等效头统一走 `lib/services/browser_headers.dart`。下载器与播放代理必须用同一份，
  否则同一个地址在站点眼里是两个客户端——这就是 0.4.4 之前“能播不能下”的根因。
  方案与取舍见 `nerelict/docs/SPECS/v0.4.12-download-auth-recap.md`。
- **路径一律走 `lib/services/app_paths.dart`**：`joinPath` 拼接、环境变量键 `NERELICT_DOWNLOAD_DIR` / `NERELICT_INSTALL_SKILL_DIR` / `NERELICT_PROJECT_ROOT` / `NERELICT_HLS_HOST` / `NERELICT_HLS_PORT`。**禁止硬编码盘符、`Directory.current` 或固定项目位置**；下载目录名统一用 `kDownloadDirName`（`Nerelict`）。
- **MP4 转换只做无重编码转封装**（`MediaExtractor` + `MediaMuxer`，`Mp4Converter.kt`），不引入 FFmpeg；只搬 H.264/HEVC + AAC 样本，其它编码明确报不支持。
- **播放器分层不要打穿**：`media_source` → `player_core`（抽象接口，UI 只依赖它）→ `player_ui`；`download_cache`（本地代理）与 `media_session`（原生通知/音频焦点）是两条可独立关闭的旁路。
- 网络用 `dio`，AES-128 解密用 `pointycastle`，播放用 `video_player`（Android 底层 media3/ExoPlayer）。**新增依赖前先确认能否用现有依赖实现。**
- **活动会话必须跟着可见标签走（0.8.3）**：`BrowserHost.activate` 是唯一入口，
  切标签（`_onActiveWindowChanged`）与会话就绪（`_onSessionReady`）两处都要调，
  否则 `AppState.sniffed` 会一直读第一个建 WebView 的标签——⚡ 面板串台。
  判定在 `lib/state/active_session_rule.dart`（纯 Dart，可 `dart run` 测）。
  面板取数一律用“打开它的那个会话的 `store`”，**不要读 `AppState.sniffed`**。
- **多窗口与主界面能力对等（0.6.0）**：每个窗口一个 `BrowserSession`
  （`lib/services/browser_session.dart`）：controller + 四个 JS 通道（Sniff / Player / Float / Click）
  + 注入 + 一份 `SniffStore`。**不要再往 `AppState` 塞全局嗅探表**——0.5.3 的
  `_sniffed` 单例会让任一窗口换页清掉别人的列表；主界面现在也走 `BrowserSession`（`id = 'main'`），
  `AppState.sniffed` 只是转发到 `mainSessionStore`。窗口状态走 `window_registry.dart`（纯 Dart，
  可用 `dart run` 测）+ `windows_state.dart`（ChangeNotifier），上限 5 个；
  关闭时先换掉 `NavigationDelegate` 再卸载 `about:blank`，**不要调用 `clearCache()`**。
- **`target=_blank` 与附件都不许同页跳转**：`click_sniff_js.dart` 里 `<a href>` 的三种出口统一在
  捕获阶段接管——附件（`kAttachmentExtensions`，与 JS 的 `SS_ATTACH_RE` 必须同一份清单）post
  `attach` 进下载任务，`target=_blank` / `window.open` post `blank` 交给
  `BrowserHost.decideOpen`（同址复用 / 满 5 个在当前窗口打开并提示）。`ClickChannel` 的
  `blank` / `attach` 在 `BrowserSession` 里就被分走，**不进嗅探状态机**，否则一次开窗会把
  本页资源列表也改掉。
- 切窗口的主路径是“点底部窗口按钮 → 选卡片”；窗口按钮**长按**只是回上一个的快捷方式。
  **不要加边缘横滑**：Android 手势导航会把最外侧 24dp 当“返回”吃掉（实测过），
  6.0 做过一版又按用户意见撤掉了，别再往回加。
- **首页只有一个输入焦点**：地址栏在 `_hasPage == false` 时收起，换成 `_buildHomeHeader`
  （品牌 + 窗口 / 嗅探 / 更多）；**不要再往首屏加第二个输入框**。多窗口入口就是这个标题栏图标
  （`_openWindows`），和三点菜单里的同名项并存，上限文案取 `WindowRegistry.maxWindows`。
- **首页内容分三段**：“继续上次”（`_ContinueCard`，只在有历史时出现）→ 常用站点 4 列宫格
  （`_ShortcutSection`）→ 分段控件内容卡（`_HomeContent`：快速访问 / 收藏 / 历史，各自只列 4 条）。
  间距与圆角只从 `_kHomePad` / `_kHomeGap` / `_kHomeRadius` 取值，**不要再散落 10/14/18/22/24**；
  空状态用 `_DashedHint`（虚线细条），不要给空列表套一张和真实内容同款的白卡。
  响应式靠 `LayoutBuilder`：`maxWidth >= 700` 两列、`maxHeight < 640` 让出继续上次卡。
- **网页加载失败不许只弹 toast**：主框架失败统一走 `_onLoadFailed` + `_LoadErrorCard`
  （重试 / 改用 HTTP / 回到首页），并挂 25 秒看门狗 `_armLoadWatchdog`。
  `onWebResourceError` 只能忽略 `isForMainFrame == false`——**不能写成 `!= true`**，
  部分回调路径里它是 `null`，会把主框架失败静默吞掉（表现就是“白屏 + 进度条一直转”）。
  HTTP 状态错误（4xx/5xx）不走这个回调，靠 `onPageFinished` 读到标题“网页无法打开”后
  经 `_reportErrorPage` 兜底；这类错误页不进浏览历史。异步回调必须带 `_loadToken` 校验，
  否则 https 失败回退 http 时，旧页面的错误卡片会盖在新页面上。
- **补 scheme 的规则**：地址栏输入不带 scheme 时补 `https://` 并记 `_autoScheme`；
  该站只支持 HTTP 导致失败时自动回退 `http://` 再试一次，同一 host 只回退一次
  （`_httpRetried`），不要做成两个 scheme 互跳。
- **下载进度不许直接 `notifyListeners()`**：下载器按网络分片回调，一个任务每秒上百次。
  统一走 `AppState._notifyProgress()`（120ms 合并窗口，≤8 次/秒），状态切换仍即时通知，
  任务收尾时把排队中的那一次并掉。`_schedulePersist()` 也只在没有排队时新建 Timer，
  不要每来一个分片就 cancel + 新建。
- **`AppState` 的订阅要收窄**：它挂在根上，且 `IndexedStack` 会让没显示的页面也参与重建。
  页面级 build 一律 `context.read` + 对真正影响结构的标量 `context.select`
  （如 `filesRevision` / `hasUnfinishedTasks` / `sniffedCount` / `taskCount`），
  **不要再写 `final state = context.watch<AppState>()`**；需要跟着进度刷新的只有
  小块的横幅（`_ActiveDownloadsBanner`）与下载页。为长度而 `List.unmodifiable` 整张表
  也不行——selector 每次通知都执行。
  `MaterialApp.builder` 里的 `_PlayerLayer` 用 `Selector<AppState, Object?>` 只订阅
  播放相关的值（`player` / `playerMode` / `pipActive` / `hint` / `playerOffset`）。
- **别让解密占 UI 线程**：HLS 的 AES-128-CBC 是纯 Dart 分组循环，2MB 分片就是十几万次
  `processBlock`。≥128KB 的分片走 `Isolate.run`（`HlsDownloader._decryptSegment`），
  小分片原地算，别为几 KB 起 isolate。
- **播放代理复用连接池**：`StreamingProxy._upstreamClient()` 是长连接，HLS 每 4~10 秒一个
  分片，**不要每次 `HttpClient()` 再 `close(force: true)`**——那等于每片重做一次 TCP + TLS
  握手，边下载边播放时和下载器抢 CPU。空闲回收交给 `idleTimeout`，进程级关闭走 `stop()`。
- **后台播放 = `mediaPlayback` 前台服务，不是画中画**：只要播放器活着就开
  `PlaybackService`（`PlayerPlatform.setKeepAlive` ← Dart 侧 `keepAlive(true)` 在
  `_preparePlatform`、`dispose` 里 `keepAlive(false)`）。切后台不改变界面形态，
  回来时小窗与进度原样接上；后台看不到画面是系统限制。
  **不要在 `onUserLeaveHint` 里进 PiP**：那会让“去登录 / 去安装”这类切走动作被锁成小窗。
  PiP 只保留播放器菜单里的手动入口，`AppState.pipActive` 仍由 `onPictureInPictureModeChanged`
  回报并在 `closePlayer()` 复位；PiP 里 `_PlayerLayer` 用 `Offstage` 收起页面（**保留 State**）、
  `PlayerPanel(pip: true)` 只画画面，**不要加标题栏或控制条**。
  通知 ID 必须与 `PlaybackService.NOTIFICATION_ID` 一致（8801），`publishState()` 里
  `if (!sessionEnabled) return` 不能去掉，否则关闭播放器会留下一条滑不掉的残影通知。
- **后台看得见画面 = `TYPE_APPLICATION_OVERLAY` 悬浮窗**（`FloatingPlayer.kt`），它和前台
  播放器是**两个 ExoPlayer**：靠 `showFloating` / `hideFloating` 按当前位置交接，两边必须
  指着同一个地址（`_activeUrl` = 代理地址或 `file://`）与同一份请求头。交接点在
  `_PlayerPanelState.didChangeAppLifecycleState`（`paused` 进、`resumed` 出），
  **不要改成 `onUserLeaveHint` 自动 PiP**；悬浮窗起来后本机内核必须 `pause()`，否则重音。
  0.5.3 起是**先接后放**：预热期窗口 `alpha = 0`、`player.volume = 0`，等
  `onRenderedFirstFrame` 之后才 `align` → 恢复音量 → 150ms 淡入，最后本机 `pause()`；
  `showFloating` 返回 `ready` / `timeout` / `failed` 三态，**timeout 要暂停本机、failed 绝不能暂停**；
  回前台反过来：`floatingState()` 取进度 → 本机 seek 并等缓冲（≤800ms）→ 静音起播 →
  小窗淡出收窗 → 恢复本机音量。顺序写死在 `lib/services/floating_handoff.dart`，
  改反了就是用户说的“黑一下再亮”。悬浮窗解码失败同样走这条顺序，不要在原生里直接 `release()`。
  `SYSTEM_ALERT_WINDOW` 只能用户手动授予：`showFloating` 前**每次**都要 `hasOverlayPermission()`，
  不许缓存结果；没授权就当后台出声，不要弹任何提示。悬浮窗期间 Dart 侧的
  `updateSession` 由原生丢弃（`_publishSession` 里 `if (_floating) return`），媒体按键走
  `PlayerPlatform.route()` 分流到正在播的那一侧，**不要再直连 `emit()`**。
- **悬浮窗外框恒 16:9 横屏**（`FloatingStageLayout.kt`）：窗口宽度只由屏幕与缩放倍率决定，
  **不要再按视频比例算窗口高**——竖屏视频按自身比例开窗会变成一条细长竖条，和横屏视频
  在同一个角落出现时尺寸来回跳。画面在台面里 `onLayout` 等比居中补黑边（不裁切、不拉伸），
  真实比例来自 `onVideoSizeChanged`（`unappliedRotationDegrees` 为 90/270 时先换宽高）。
  双指缩放只改窗口宽高（`applyWidth`，0.5×～2.6×），孩子靠台面自己重排、**不要重建视图**；
  抬起一根手指必须把 `downX/downY` 重新按剩下那根手指起算，否则窗口会被甩出去；
  倍率与位置存 `nerelict_floating` 的 `scale` / `x` / `y`。
- **标签页交互**（0.8.0：对齐 Chrome Android）：**主界面就是标签 #1**——根路由不再自建
  WebView，直接渲染当前活动标签（`TabBrowserHost(showGridInitially: false)`）。
  **顶部只有一条地址栏，右上角固定是“方框数字 + ⋮”，没有底部工具条、顶栏也没有 `+`**：
  后退交给系统返回；前进不做（Chrome 也没有）；新建标签只在切换器顶栏（`tab_grid.dart` 的
  `_TopRow`）；下载进行中的小圆点挂在标签数按钮上（`TabCountButton.hasActiveDownload`）。
  **标签数恒 ≥1**：关到 0 会自动补一个首页标签（`WindowRegistry._ensureOne`），
  因此**根路由里绝不能 `Navigator.pop()`**——会把整个页面弹掉、界面变黑（踩过）。
  新建标签直接 `openBlank()` 落到首页（`BrowserHomeView`），不要退回“弹对话框要网址”。
  首页由 UI 层画，`BrowserWindow.isHome` 即 `url == null`；回首页 / 关闭标签都会载
  `about:blank`，导航回调必须对 `about:blank` 短路（`_isBlank`），否则标签会被写成
  “正在加载 about:blank”，首页状态被覆盖。
  **页面能力只有一份实现**（`browser_windows_page.dart` 的 `BrowserWindowView` +
  `sniff_sheet.dart` + `tab_page_view.dart`）：广告跳转拦截、https 失败自动回退 HTTP、
  25 秒加载看门狗、HTTP 状态错误兜底、播放期弹窗守卫、完整嗅探面板都在这里，
  `browser_tab.dart` 已在 0.8.0 删除——**不要为了“主界面”再写第二套**。
  **返回键只有一个调度者**（0.8.1）：顺序写在 `lib/services/back_router.dart` 的两个纯函数里
  （壳层 `resolveShellBack` / 页面层 `resolvePageBack`），标签宿主用
  `AppState.addBackInterceptor` 登记、在 `dispose` 里注销，由 `HomeScreen` 统一调用。
  **同一路由里绝不能再挂第二个 `PopScope`**：框架把“被拦下的返回”广播给该路由注册的
  每一个 `PopEntry`，两处都会执行（0.8.0 就是这样出现“后退一页 + 再按一次退出”，
  连按两次直接退出 App）。**切换器是独立路由**（0.8.4）：`Navigator.push` 一条
  `PageRouteBuilder(opaque: false)`，页面作为下层路由继续存活，返回由 `Navigator` 自己 pop
  ——所以判定表里**没有**“总览”这一维，不要再把 `gridShown` 加回来。
  两条底线：**不要写回 `body: _showGrid ? grid : page`**（那会把活的 WebView 整棵下树，
  回页面必然 reload）；**`_closeGrid()` 必须先判 `_gridOpen` 与 `canPop`**，
  它被点卡片 / 新建 / 关闭其他 / 关闭全部多处调用，判错一次就把根路由弹掉（整屏黑）。
  路由的 `builder` 只跑一次，内容重建靠 `_gridListenable`
  （`Listenable.merge([_windows, _app, _settings, _gridTicker])`），
  缩略图这类宿主内部变化要 `_gridTicker.tick()`，否则切换器停在打开那一刻的图。
  **但“一条链”只覆盖根路由**（0.8.2）：`Navigator.maybePop` 只问栈顶路由的
  `popDisposition`（`navigator.dart` 里的 `lastEntry`），根路由的 `PopScope`
  在 push 出来的页面上**根本不参与**——所以 `AppState` 拦截器只对“根路由是栈顶”时有效。
  **push 出来的页面有子状态要退，就自己挂 `PopScope(canPop: !hasSubState)`**，
  不要指望 `addBackInterceptor`（`FilesTab` 就这么白挂了一条自 0.7.0 起的死代码，
  而 `verify_v35` 的 `contains('_handleSystemBack')` 一直绿着——源码断言防不了这个）。
- **页面层消费返回之后，退出武装作废**（0.8.2）：`exitArmAfterPageBack` 是纯函数。
  “再按一次退出”只对同一种情境的连续两次有效，中间夹了一次后退 / 回首页 / 收总览，
  第二次按下的语义就不是退出。
- **文件页默认全盘、下载目录进菜单**：`lib/ui/files_tab.dart` 默认递归扫描整个内部存储
  （`_view == _FilesView.storage`，走 `lib/services/storage_scanner.dart`），下载目录是“更多”
  菜单里的入口（`_view == _FilesView.downloads` → `AppState.localFiles`）。
  **全盘与下载目录都可以重命名 / 删除**：两者共用 `showFileManagerSheet`（`onMoved` 把结果回写
  全盘快照，避免改个名字就重扫整个存储）；删除先进回收站，`FileTrash` 用 `.origin` 旁注记下原路径，
  撤销时回到删除前的目录。类型识别分两级：扩展名映射 `kExtKinds` 优先，无/未知扩展名
  读文件头魔数 `sniffKind` 兜底；`file_kinds.dart` 与 `storage_scanner.dart` 都保持纯 Dart
  （`LocalFile` 已挪进 `file_kinds.dart`），能被 `dart run` 直接断言。全盘扫描需
  `MANAGE_EXTERNAL_STORAGE`（“所有文件访问权限”），未授权显示引导卡。
- **全盘扫描必须过滤缓存与分片**（对齐系统 MediaStore，也是夸克 / 迅雷文件管理“识别正常”的原因）：
  - 任意层级跳过 `kStorageSkipDirs`（`Android`、`LOST.DIR` 等）与 `kNoiseDirNames`
    （`cache` / `thumbnails` / `tmp` / `logs` / `trash` 等），带 `.nomedia` 标记的目录整体跳过；
  - 同一目录内“纯数字段号 + 媒体扩展名”（`253.ts`、`0012.m4s`）达到 `kSegmentGroupMin = 3`
    个，才整组判为 HLS 缓存分片；**不要改成单文件判定**，否则 `2024.mp4` 这类正常命名会被误杀；
  - `seg_<hash>.bin` / `*.part` / `*.tmp` 是下载半成品，任何情况都不列；
  - 用户目录（`kStoragePriorityDirs`：Download / DCIM / Movies / Pictures / Music …）优先扫描，
    避免文件数上限（`kStorageScanMaxFiles`）先被冷门目录吃光；
  - 过滤是固定策略：**界面上不再有“显示缓存与视频分片”开关，也不弹“忽略了 N 个”横幅**；
    `scanAllStorage` 的 `includeNoise` 只留给回归脚本验证过滤本身。
- **文件索引走快照 / worker / 版本缓存（0.10.2）**：文件页用 `FileIndexSnapshot` 的 `directDirsOf` / `directFilesOf` / `countsFor` / `scopeFilesOf` / `scopeDirsOf` 取数，**不要退回在 build 里线性扫 `FileIndex.files`**；扫描只经 `StorageScanWorker`（不可用时回退当前 isolate）；缓存格式变化必须递增 `FileIndexCache.schemaVersion` 并保留 `NERIDX01` 魔数 + FNV-1a 校验 + 原子替换；就地改名 / 删除走 `applyMove` 重建快照并清理空目录项。
- **目录写操作先校验再落盘（0.10.3）**：只允许操作主根之下目录，禁止改根；重命名 / 移动不覆盖同名目标（冲突只给 `_2` 建议名）；禁止移入自身或子孙；跨挂载点必须走操作日志 + 隐藏 staging + 文件数 / 字节校验 + rename + 删源，**校验不通过绝不删源**；目录回收站与文件共用 `.trash` + `.origin`，还原冲突追加 `_恢复_<时间戳>`；真正空目录显示、只剩噪音 / 分片的目录仍隐藏。按站点自动接管例外只在仲裁器跳过自动接管 / 停声，嗅探、下载与手动入口必须保留，不要改成全局关闭。
- **分类宫格走独立类型路由（0.10.4）**：`FilesTab` 的宫格 / 概览入口只 `push FileCategoryPage`，不要再写回原地 `_filter`；类型页复用同一套文件动作回调，索引 / AppState 变化自动刷新；存储视图按当前目录子树取数，下载视图只取 `AppState.localFiles`。视频用户分类以完整路径存 JSON，绝不存文件名；文件 / 目录改名、移动、删除必须同步 `VideoCategoryStore`。图片相册缩略图必须带 `cacheWidth` 与错误占位；安装包卡片保留下载确认后走原生 `ApkInstaller`，不要在 UI 里绕过安装流程。
- **视频封面走原生抽帧 + 版本化缓存（0.10.5）**：`com.nerelict/media` 的 `thumbnail` 只放在工作线程解码，输出 JPEG 必须 `.tmp` 原子 rename 并释放 bitmap / retriever；缓存键必须包含路径、大小、修改时间与生成版本，禁止只按文件名；Dart 侧最多 2 个并发生成、同键去重、坏文件会话失败记忆；视频卡片用 `cacheWidth` 读取封面，任何失败回退类型色块，不许让封面解码阻塞或拖垮列表。
- **相册 2.0（0.10.6）**：图片页时间分组用 `CustomScrollView` + 每组独立 `SliverGrid`，不要退回全量嵌套 GridView；“全部 / 收藏”必须排除隐藏，隐藏只在“已隐藏”视图出现，文案明示文件页仍可见、不是保险箱；收藏 / 隐藏 / 分组存 `AlbumStore`，文件与目录改名移动删除必须同步。相册网格先读 `ImageThumbnailService` 磁盘缩略图（原生 `inSampleSize` + EXIF 方向 + 384 边长 JPEG），失败才退回原图降采样。批量移动不得覆盖同名文件（自动 `_2` 后缀），复制退路必须校验字节并清理 `.tmp`，删源失败回滚新副本；移动后逐条 `applyMove` 并调 `AppState.noteFilesMoved` 同步任务 / 续播 / 收藏 / 视频分类 / 相册标记。
- 注释与文档用简体中文，全角标点，引号用“”，不用直角引号；代码标识符用反引号。
- 换行符按 `.gitattributes`：文本 LF，`*.bat` CRLF。`gradlew` 必须保持 LF，否则 Linux/CI 无法执行。

### 0.5.2 起要守住的四条

- **定时关闭按截止时刻计时**（`lib/services/sleep_timer.dart` + `player_page.dart`）：分钟档存 `DateTime`
  截止时刻，不累加播放时间——切后台、悬浮小窗接手时本机内核会 `pause`，按播放时间累加等于定时器也停了。
  `Timer` 必须在 `dispose` 里 `cancel`，否则会在别的页面把播放暂停掉；“播完当前”只看播放位置与时长
  （`sleepReachedTail`，容差 900ms），不要用起播时记下的时长硬算。到点时若悬浮窗在播，
  先 `hideFloating()` 把画面收回来再 `pause()`。
- **分享只走 FileProvider 声明目录**：`file_paths.xml` 只有 `cache/shared` 与 `external-files-path Nerelict/`，
  **不许改成 `root-path` / `external-path` 指向整棵目录**；声明之外的文件先复制到 `cache/shared`
  （`share_policy.dart` 判定，复制前达到 300MB 要确认体积），分享完在回到前台时清理副本。
- **存储概览只读 `FileIndex`**：`storage_overview_page.dart` 不许调 `scanAllStorage` / `ensureFresh`，
  入口只有文件页筛选行右侧一个（不要再往设置页加第二个）；删除走 `AppState.deleteDownloadedFile`
  （→ `FileTrash`，保留 Android 11+ 跨挂载点的“复制 + 删源”退路）。
- **下载完成通知要合并**：`AppState` 把一批完成 / 失败在 1.5 秒窗口里合并成一次
  `DownloadNotify.notifyBatch`（渠道 `nerelict_downloads`、ID 8802，与播放器媒体通知分开）；
  全部完成且应用在前台时不发；文案只给数量，不写路径与地址。

## 文档同步

改动用户可见行为时，同步更新：

- `nerelict/README.md`：功能与开关表、结构树、分层说明、版本历史段落；
- 根 `README.md`：环境要求、构建参数、路径与环境变量；
- 两者都不写本机路径与镜像配置，镜像只作为“本机可选配置”说明。

版本规格统一放 `nerelict/docs/SPECS/`，命名、状态与章节结构见该目录的 `README.md`；
新版本开工前先加索引行再写规格文件，发版后回填 tag 与 commit。

## Git

- 远端 `origin` = `git@github.com:adonis797/nerelict.git`，主分支 `main`。
- 提交身份 `adonis797 <150109247+adonis797@users.noreply.github.com>`（已全局配置）。
- 常规流程：改动 → `flutter analyze --no-pub` + 相关 verify 脚本 → 必要时构建装机验证 → `git add . && git commit && git push`。
- 不要提交：`build/`、`.dart_tool/`、`.gradle/`、`.idea/`、`*.iml`、`local.properties`、`.env*`、`*.apk`、`*.log`、签名与密钥文件、`.tmp/`、`.workbuddy/`、`android-sdk-inventory.md`。

## 用途边界（不可协商）

本项目仅用于个人学习与技术研究，只对自己拥有合法访问权限的内容使用；**不提供、也不打算提供绕过付费、账号鉴权或 DRM 保护的能力**。`INSTALL_PACKAGES` 属系统级权限，普通安装包不会获得，只能自动回退到系统安装器。

## 暂缓与不做（用户已定，不要自行开工）

以下事项用户已明确决定不做或暂缓，**不要在没有再次确认的情况下动手**，也不要在计划文档里把它们排进版本。

- **直播追片 / 边播边录**（2026-12-03 决定暂缓）：实现要改三处相互牵连的链路——进度口径（无法按字节百分比，得改成“已录 N 分钟”）、录制期间保活、停止后立即转封装，风险与本版收益不匹配。现状保持“直播流只保存当前 playlist 窗口的分片，下载完成时给出提示”。要重启必须先问用户。
- **播放器内切音轨**（同上）：`video_player` 不暴露轨道选择，要切轨就得接原生 media3 `TrackSelector` 或自换播放内核，回归面覆盖后台保活、悬浮窗、截帧、进度记忆。下载侧选音轨（`preferredAudioFor`）已满足需求；若只是“记住上次选的音轨语言”，属于可单列的小改动，不与切轨混谈。
- **字幕闭环**（0.5.0 时决定不做）：字幕只做识别与展示，不随视频下载、不做同名自动匹配。
- **文档内置预览**：不做。将来若要补，只走系统 `ACTION_VIEW` 把文件外派给别的 App，不自研渲染。
- **页内查找（find in page）**（2026-12-26 决定暂缓）：`WebViewController` 没有原生 find 接口，只能注入 JS 高亮 + 自绘计数条，是独立一版的工作量；用户暂不做。要重启必须先问用户。

## 已知限制与踩坑记录

- 真机截图在预览里是缩放图（1080x2400 设备截图显示为 483x1080），**不要靠目测换算坐标**：
  一律先 `adb shell uiautomator dump /sdcard/ui.xml` 拉下来读 `bounds`，再点。
  目测换算会偏几十到上百像素，轻则点空，重则点到相邻控件——本项目曾因此误删用户的一个成品视频。
- vivo 百度输入法会把 `adb shell input text` 的 ASCII 当拼音；可临时 `ime disable` / `ime enable` 恢复，用完必须还原。
- **`shouldInterceptRequest` 的 `requestHeaders` 里没有 `Cookie`**（Android 安全设计，cookie 在网络栈注入）。
  “用隐藏 WebView 抓真实出站头拿 HttpOnly 凭证”这条路从根上不成立；`CookieManager.getCookie()`
  又能读到该域的一部分 cookie，所以“读不到”和“没下发”是两件事，别混。
- **`evaluateJavascript` 对 Promise 只回 `{}`**。要拿异步结果必须让 JS 写进 `window.xxx`，下一轮再读。
  诊断写了却不生效时，先怀疑测量工具本身。
- **Cloudflare 这类站点按 TLS / HTTP 栈识别客户端，不按请求头**：同一个地址、同样只剩 UA + Referer，
  ExoPlayer 直连能过，Dart 的 `dart:io` 一律被拒。排查“能播不能下”时，**先确认播放走的是直连还是代理**
  ——`playerStreamingCache` 打开时 HLS 会改走 `StreamingProxy`（dart:io），关掉才是 ExoPlayer 直连。
  下载同理：优先用 `com.nerelict/nativehttp` 的 `HttpURLConnection`，别在请求头上继续加东西。
- `adb reverse` 不跨命令持久，需与设备操作放在同一条命令里；PC 侧访问 `adb forward` 端口要加 `--noproxy '*'`。
- Git Bash 会把设备侧 `/sdcard/...` 转成 Windows 路径，涉及设备路径的操作改用 PowerShell。
- Gradle wrapper 可能因 hash 目录只有 `.part` 而卡住；**不要改仓库里的 `distributionUrl`**，改为补齐本机缓存。
- 直播流（无 `#EXT-X-ENDLIST`）只下载当前列表分片；后台播放靠 mediaPlayback 前台服务保活，长时间仍受厂商省电策略影响。
