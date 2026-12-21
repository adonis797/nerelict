/// 返回键的唯一判定表（0.8.1）。
///
/// 0.8.0 之前主界面与标签页各有一条返回逻辑，靠人肉同步；主界面并进标签后，
/// 两个 `PopScope` 同属根路由——框架的 `ModalRoute.onPopInvokedWithResult` 会把
/// 同一次“被拦下的返回”广播给该路由里注册的**每一个** `PopEntry`，于是
/// “网页后退一页”与“再按一次退出”会同时发生（1 秒内再按一次直接退出 App）。
///
/// 这一版只保留一个调度者（根路由 `HomeScreen`），顺序拆成两个纯函数：
/// 壳层（播放器 / 退出）与页面层（总览 / 网页 / 首页）。`HomeScreen` 按
/// “壳层 → 页面层 → 壳层”各问一次，组合起来就是唯一一条链。纯函数不依赖
/// Flutter，可用 `dart run tool/verify_back_router.dart` 直接跑全组合。
library;

/// 壳层看到的一次返回该做什么。
enum ShellBack {
  /// 面板 / 全屏播放器压在最上层：先关掉它（小窗不算，它不抢返回）。
  closePlayer,

  /// 交给页面层：浏览器宿主与文件页各自注册的拦截器。
  askPage,

  /// 小窗代表“这一页的播放”，网页都退完了才收。
  closeMini,

  /// 两秒内第二次：真的退出。
  exitApp,

  /// 第一次：提示“再按一次退出”。
  promptExit,
}

/// 壳层判定：播放器 → 页面层 → 小窗 → 退出。
///
/// 调用方按两趟用：
/// 1. `pageTried: false` —— 拿到 [ShellBack.closePlayer] 就先关播放器，
///    拿到 [ShellBack.askPage] 就去问页面层；
/// 2. 页面层**没有**消费这次返回时，再以 `pageTried: true` 问一次，拿
///    [ShellBack.closeMini] / [ShellBack.exitApp] / [ShellBack.promptExit]。
///
/// 页面层已经消费就直接结束，**不要**再问第二趟——否则“后退一页”之后
/// 还会接着弹退出提示（就是 0.8.0 那个双 PopScope 的病）。
ShellBack resolveShellBack({
  required bool hasPlayer,
  required bool playerIsMini,
  required bool pageTried,
  required bool exitArmed,
}) {
  if (hasPlayer && !playerIsMini) return ShellBack.closePlayer;
  if (!pageTried) return ShellBack.askPage;
  if (hasPlayer) return ShellBack.closeMini;
  return exitArmed ? ShellBack.exitApp : ShellBack.promptExit;
}

/// 页面层（标签宿主）看到的一次返回该做什么。
///
/// 0.8.4：切换器已经是独立路由，“总览盖着页面”那种状态不会再走到这里——
/// 它开着时根路由不是栈顶，系统返回由 `Navigator` 自己 pop 掉那条路由，
/// `closeGrid` 因此整个删掉（判定表少一维，组合从 64 变 32）。
enum PageBack {
  /// 网页还能后退：退一页。
  backInPage,

  /// 这个标签是由另一个标签的链接打开的（`openerId` 还在），且自己没历史（0.9.1）。
  ///
  /// 典型场景：搜索结果里点一条 `target=_blank` 的链接，我们如实开了新标签；
  /// 在新标签里按返回，用户期待的是“回到搜索结果”，不是“回首页”。
  /// 处理方式是关掉这个新标签、回到来源标签——来源标签的 WebView 一直活着，
  /// 关键词、筛选、分页与滚动位置原样保留。
  returnToOpener,

  /// 退无可退：回首页，标签保留。
  goHome,

  /// 首页或没有页面：交回壳层走退出流程。
  notHandled,
}

PageBack resolvePageBack({
  required bool hasPage,
  required bool canGoBack,
  bool hasOpener = false,
}) {
  if (!hasPage) return PageBack.notHandled;
  // 自己还有历史就老实退一页：来源标签只在“这一页是新开的、无路可退”时才有意义
  if (canGoBack) return PageBack.backInPage;
  if (hasOpener) return PageBack.returnToOpener;
  return PageBack.goHome;
}

/// 页面层消费掉这次返回之后，退出武装还剩什么（0.8.2）。
///
/// “再按一次退出”只对**同一种情境**的连续两次有效：中间夹了一次网页后退 /
/// 回首页 / 收总览，用户已经换了个位置，第二次按下的语义就不再是“退出”。
///
/// 0.8.1 只在真正退出时清空武装，于是这条路径会误退出：
/// 首页按一次（弹提示）→ 2 秒内点进网页 → 按返回（无历史，回首页，被页面层消费）
/// → 再按一次，仍在 2 秒窗口里，`exitArmed` 为真，**直接退出 App**，
/// 而用户只看到过一次提示。
DateTime? exitArmAfterPageBack(DateTime? current, bool pageConsumed) =>
    pageConsumed ? null : current;
