# 标签缩略图可行性（0.7.0 第 0 步）

结论：**`RepaintBoundary.toImage()` 可用，不需要新增原生 `PixelCopy`**。

## 验证方式

临时在 `browser_tab.dart` 里给 `WebViewWidget` 包一层 `RepaintBoundary`（带 `GlobalKey`），
菜单入口触发一次 `boundary.toImage(pixelRatio: 0.5)`，把 PNG 写到公共 Download 目录后拉出来看。
探针代码已全部撤掉，仓库里不留痕迹。

设备：MuMu 实例 2（`127.0.0.1:16448`，Android 15，`PFGM00`，1080×1920），
`0.6.1+40` 的 release 正式签名包（探针版）。

## 结果

| 场景 | 结果 |
|---|---|
| WebView 在屏内（当前标签） | 截到完整页面，180×250，非黑图、非空白 |
| WebView 整块移到屏幕外 4000px（`Transform.translate`） | 同样截到完整页面，内容与屏内一致 |
| `Offstage(offstage: true)` | 与屏内结果一致（`Offstage` 不参与合成，纹理层仍按缓存绘制） |

三张截图的非透明像素占比都是 100%，图像内容相同（页面为 `cn.bing.com` 首页）。

`webview_flutter_android` 4.14.1 默认走 `initSurfaceAndroidView`（TextureLayer），
`displayWithHybridComposition` 为 `false`，纹理层能进 `toImage()` 的画面。

## 对 0.7.0 的影响

- 标签卡片的内容区可以直接用 `RepaintBoundary.toImage()` 取缩略图，**不动原生**，
  不新增 `MethodChannel`。
- 取图时机：标签切走时截一次（`toImage` 是异步的，快照存内存，按标签 id 缓存）。
  卡片上是快照，不是实时预览——这一点与「PixelCopy 方案」的取舍表一致。
- 降级仍然保留：截图失败（异常 / 尺寸为 0）时退化成「站点主色 + 首字」卡片，
  不会因为一张图把整个标签页搞崩。
- 性能：`pixelRatio` 取 0.5 左右（卡片宽度约 160dp），单张 PNG 约 100KB 以内；
  标签上限仍是 5 个，内存占用可忽略。

## 残留风险

- 只在 MuMu（Android 15，Vulkan + Impeller）上验证过。真机若出现黑图，卡片会走
  降级路径，但**需要真机复验**才能确认降级是否足够——本机没有连真机。
- 页面滚动后不重新截图：标签切回来时卡片仍是切走那一刻的画面。
