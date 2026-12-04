/// 首页「常用功能」的定义（0.7.4，纯 Dart）。
///
/// 首页第一段从「常用站点」换成「常用功能」：站点是**目标**，功能是**手段**，
/// 桌面式首页先给手段更顺手。功能格全部指向应用内页面，不依赖网络，
/// 也不会因为某个站点挂了而变成一张破图。
///
/// 与常用站点的分工：
/// - 常用功能：固定几格，指向文件 / 下载 / 历史 / 收藏 / 设置 / 多标签；
/// - 常用站点：用户从收藏里挑出来的网页，最多 [kQuickSitesMax] 个，挪到第二段。
library;

/// 常用站点的上限：两行四列刚好，再多会挤掉后面的内容。
const int kQuickSitesMax = 8;

/// 首页功能格的动作 id。UI 层按它派发，避免把回调塞进常量表。
enum HomeActionId {
  /// 文件管理。
  files,

  /// 下载队列。
  downloads,

  /// 浏览历史。
  history,

  /// 全部网页收藏。
  favorites,

  /// 设置。
  settings,

  /// 标签页。
  tabs,
}

/// 一格常用功能的定义。
class HomeAction {
  const HomeAction({
    required this.id,
    required this.label,
    required this.icon,
  });

  final HomeActionId id;

  /// 格子里显示的名字，四个字以内（宫格窄，长了会截断）。
  final String label;

  /// Material 图标码点。
  ///
  /// 这里存 `int` 而不是 `IconData`：纯 Dart 层不引 `package:flutter`，
  /// `tool/verify_home.dart` 才能 `dart run` 直接验。
  final int icon;

  @override
  String toString() => 'HomeAction(${id.name}, $label)';
}

/// 首页固定六格。顺序按使用频率排：文件与下载最高，设置在最后。
const List<HomeAction> kHomeActions = <HomeAction>[
  HomeAction(id: HomeActionId.files, label: '文件', icon: 0xe2c7),
  HomeAction(id: HomeActionId.downloads, label: '下载', icon: 0xe171),
  HomeAction(id: HomeActionId.history, label: '历史', icon: 0xe889),
  HomeAction(id: HomeActionId.favorites, label: '收藏', icon: 0xe866),
  HomeAction(id: HomeActionId.tabs, label: '标签', icon: 0xe8d4),
  HomeAction(id: HomeActionId.settings, label: '设置', icon: 0xe8b8),
];

/// 还能不能再加一个常用站点。
bool canAddQuickSite(int current) => current < kQuickSitesMax;

/// 常用站点满了时的提示文案。
String quickSitesFullMessage() => '常用站点最多 $kQuickSitesMax 个，请先在收藏里移除一个';

/// 收藏列表里，某个地址是否已经是常用站点（给菜单决定显示「加入」还是「移除」）。
bool isQuickSite(bool quickAccess) => quickAccess;
