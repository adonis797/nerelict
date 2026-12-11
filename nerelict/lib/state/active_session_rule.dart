/// 「活动会话是谁」的判定（0.8.3）。
///
/// 单独一个文件是为了能用 `dart run` 直接测：`browser_host.dart` 依赖
/// `BrowserSession`，而后者 import 了 `webview_flutter`（间接 `dart:ui`），
/// 纯 Dart 跑不起来。判定本身没有任何依赖，抽出来才能被 `verify_browser_host` 覆盖。
library;

/// 优先级：`preferred`（刚被激活 / 刚就绪的那个）→ 保持 `current` → 列表第一个 → null。
///
/// `preferred` 与 `current` 都必须**已经登记**，否则视为无效——
/// 不能把活动指针指向一个不存在的会话（0.8.3 之前 `activate` 没被调用，
/// 指针永远停在第一个注册的标签上，⚡ 面板因此串台）。
String? resolveActiveSessionId({
  required String? current,
  required String? preferred,
  required Iterable<String> registered,
}) {
  final live = registered.toSet();
  if (preferred != null && live.contains(preferred)) return preferred;
  if (current != null && live.contains(current)) return current;
  return live.isEmpty ? null : live.first;
}
