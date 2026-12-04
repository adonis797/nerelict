/// 浏览器首页（0.7.0 抽出）：主界面与每个标签的首页共用这一张。
///
/// 原来主界面有一张完整首页、多窗口的 `_WindowHomeView` 只有搜索框加四个硬编码站点，
/// 两套实现能力不同——开一个新标签，等于少开一张能通往全部功能的首页。
/// 抽成共用组件后，两处一起改，不会再各改各的。
///
/// 首屏只有一个焦点——搜索框。0.7.4 起内容自上而下是
/// 「搜索 → 继续上次 → **常用功能** → 常用站点 → 收藏 / 历史」：
/// 功能是手段、站点是目标，先给手段更顺手；站点改为从收藏里挑出来的，
/// 不再是写死的四个。
///
/// 间距与圆角只从 [kHomePad] / [kHomeGap] / [kHomeRadius] 取值，
/// 不要在子组件里散落 10 / 14 / 18 / 22 / 24。
library;

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../models/history_item.dart';
import '../models/web_favorite.dart';
import '../services/home_actions.dart';
import '../state/history_state.dart';
import '../state/web_favorites_state.dart';
import 'app_theme.dart';
import 'history_page.dart';
import 'site_icon.dart';
import 'web_favorites_page.dart';
import 'widgets/home_search_box.dart';

/// 首页的间距与圆角基准。全部区块只从这里取值，避免又回到「10/14/18/22/24」混用。
const double kHomePad = 20;
const double kHomeGap = 22;
const double kHomeRadius = 14;

/// 首页卡片：浅色主题加一层很淡的投影把卡片从底色上抬起来；
/// 深色与赛博主题只靠描边区分——深底上的投影看不出来，只会显脏。
BoxDecoration homeCard(AppPalette p, {Color? color, double radius = kHomeRadius}) {
  return BoxDecoration(
    color: color ?? p.surface,
    borderRadius: BorderRadius.circular(p.isCyber ? 4 : radius),
    border: Border.all(
      color: p.isCyber ? p.accent.withValues(alpha: 0.30) : p.border,
    ),
    boxShadow: p.isCyber || p.brightness == Brightness.dark
        ? null
        : <BoxShadow>[
            BoxShadow(
              color: const Color(0xFF16202E).withValues(alpha: 0.05),
              blurRadius: 8,
              offset: const Offset(0, 2),
            ),
          ],
  );
}

/// 段落标题：首页唯一的「标题层」，字重与字号都跟辅助文字拉开。
TextStyle homeSection(AppPalette p) => TextStyle(
      fontSize: 15,
      fontWeight: FontWeight.w600,
      height: 1.35,
      color: p.text,
    );

/// 行标题
TextStyle homeRow(AppPalette p) => TextStyle(
      fontSize: 12.5,
      fontWeight: FontWeight.w500,
      height: 1.35,
      color: p.text,
    );

/// 辅助说明 / 站点域名
TextStyle homeMeta(AppPalette p) => TextStyle(
      fontSize: 11.5,
      height: 1.3,
      color: p.textFaint,
    );

/// 原生起始页：不加载任何远端首页，避免被 App 深链劫持。
/// 主界面与每个标签的首页都是它（0.7.0 起同一份实现）。
///
/// 首屏只有一个焦点——搜索框。地址栏在首页收起（见 `_buildHomeHeader`），
/// 所以这里不再出现第二个输入框；其余内容分成「继续上次 / 常用站点（含文件）/
/// 快速访问·收藏·历史」三段，越往下越低频。
class BrowserHomeView extends StatefulWidget {
  const BrowserHomeView({
    super.key,
    required this.onOpen,
    this.onAction,
    this.onAddSite,
  });

  /// 打开一个地址（搜索词由调用方转成地址）。
  final void Function(String) onOpen;

  /// 点了「常用功能」里的一格（文件 / 下载 / 历史 / 收藏 / 标签 / 设置）。
  /// 首页与标签共用这一份，能力不能只在主界面有。
  final void Function(HomeActionId id)? onAction;

  /// 常用站点空状态与「从收藏添加」的入口。
  final VoidCallback? onAddSite;

  @override
  State<BrowserHomeView> createState() => _BrowserHomeViewState();
}

class _BrowserHomeViewState extends State<BrowserHomeView> {
  @override
  Widget build(BuildContext context) {
    final history = context.watch<HistoryState>().items;
    final last = history.isEmpty ? null : history.first;

    return LayoutBuilder(
      builder: (context, c) {
        // 平板 / 分屏：内容定宽居中，宽到一定程度才分两列（不要拉成超宽单列）
        final wide = c.maxWidth >= 700;
        // 矮屏（横屏手机、分屏）：先保搜索与入口，「继续上次」让位给历史列表
        final short = c.maxHeight < 640;

        final continueCard = last == null
            ? const SizedBox.shrink()
            : ContinueCard(
                palette: paletteOf(context),
                url: last.url,
                title: last.displayTitle,
                host: last.displayHost,
                onTap: () => widget.onOpen(last.url),
              );

        final actions = HomeActionsSection(
          onAction: (id) => widget.onAction?.call(id),
        );
        final shortcuts = ShortcutSection(
          onOpen: widget.onOpen,
          onAddSite: widget.onAddSite,
        );

        if (wide) {
          return SingleChildScrollView(
            padding: const EdgeInsets.fromLTRB(kHomePad, 8, kHomePad, 24),
            child: Center(
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 980),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Expanded(
                      flex: 5,
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: <Widget>[
                          HomeSearchBox(onSubmit: widget.onOpen),
                          const SizedBox(height: kHomeGap),
                          actions,
                          const SizedBox(height: kHomeGap),
                          shortcuts,
                        ],
                      ),
                    ),
                    const SizedBox(width: 24),
                    Expanded(
                      flex: 4,
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: <Widget>[
                          if (last != null) ...<Widget>[
                            continueCard,
                            const SizedBox(height: kHomeGap),
                          ],
                          HomeContent(onOpen: widget.onOpen),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
            ),
          );
        }

        return SingleChildScrollView(
          padding: const EdgeInsets.fromLTRB(kHomePad, 8, kHomePad, 24),
          child: Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 560),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  HomeSearchBox(onSubmit: widget.onOpen),
                  if (last != null && !short) ...<Widget>[
                    const SizedBox(height: kHomeGap),
                    continueCard,
                  ],
                  const SizedBox(height: kHomeGap),
                  actions,
                  const SizedBox(height: kHomeGap),
                  shortcuts,
                  const SizedBox(height: kHomeGap),
                  HomeContent(onOpen: widget.onOpen),
                ],
              ),
            ),
          ),
        );
      },
    );
  }
}

/// 「继续上次」：把回访从第三屏提到第一屏。
///
/// 只在有历史时出现——空状态不该占首屏，第一次打开时应一眼看到搜索框。
class ContinueCard extends StatelessWidget {
  const ContinueCard({super.key,
    required this.palette,
    required this.url,
    required this.title,
    required this.host,
    required this.onTap,
  });

  final AppPalette palette;
  final String url;
  final String title;
  final String host;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final p = palette;
    return Material(
      color: Colors.transparent,
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(p.isCyber ? 4 : kHomeRadius),
        child: Container(
          padding: const EdgeInsets.fromLTRB(13, 11, 10, 11),
          decoration: homeCard(
            p,
            color: p.accent.withValues(alpha: p.isCyber ? 0.12 : 0.06),
          ),
          child: Row(
            children: <Widget>[
              SiteIcon(url: url, size: 32, radius: 9),
              const SizedBox(width: 11),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Text(title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: homeRow(p)),
                    const SizedBox(height: 3),
                    Text('继续上次 · $host',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: homeMeta(p)),
                  ],
                ),
              ),
              const SizedBox(width: 8),
              Container(
                height: 32,
                padding: const EdgeInsets.symmetric(horizontal: 12),
                alignment: Alignment.center,
                decoration: BoxDecoration(
                  color: p.accent,
                  borderRadius: BorderRadius.circular(16),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: <Widget>[
                    Icon(Icons.play_arrow_rounded, size: 16, color: p.onAccent),
                    const SizedBox(width: 2),
                    Text('继续',
                        style: TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w600,
                          color: p.onAccent,
                        )),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// 常用功能：4 列图标宫格，六格固定（文件 / 下载 / 历史 / 收藏 / 标签 / 设置）。
///
/// 与常用站点的分工：这一格全是应用内功能，不依赖网络，也不会因为某个站点挂了
/// 变成一张破图。站点挪到下一段，由用户从收藏里挑。
class HomeActionsSection extends StatelessWidget {
  const HomeActionsSection({
    super.key,
    required this.onAction,
  });

  /// 点了某一格。UI 层按 [HomeActionId] 派发，常量表里不塞回调。
  final void Function(HomeActionId id) onAction;

  /// 动作 → 图标。常量表里存码点是为了让数据层保持纯 Dart（不引 material），
  /// 这里用查表换成 `IconData`——`IconData.codePoint` 必须是编译期常量，
  /// 不能拿运行时的 int 去构造。
  static const Map<HomeActionId, IconData> _icons = <HomeActionId, IconData>{
    HomeActionId.files: Icons.folder_outlined,
    HomeActionId.downloads: Icons.download_outlined,
    HomeActionId.history: Icons.history,
    HomeActionId.favorites: Icons.bookmarks_outlined,
    HomeActionId.tabs: Icons.tab,
    HomeActionId.settings: Icons.settings_outlined,
  };

  static IconData iconOf(HomeAction action) =>
      _icons[action.id] ?? Icons.circle_outlined;

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        Text('常用功能', style: homeSection(paletteOf(context))),
        const SizedBox(height: 12),
        // 6 格分两行三列？不：一行 3 格太宽，两行 3 列又会让第二行只剩 3 格空一半。
        // 用 3 列 × 2 行等宽，每格约 100dp，拇指够得到。
        for (var row = 0; row < 2; row++) ...<Widget>[
          if (row > 0) const SizedBox(height: 12),
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              for (var col = 0; col < 3; col++) ...<Widget>[
                if (col > 0) const SizedBox(width: 10),
                Expanded(
                  child: Builder(builder: (context) {
                    final index = row * 3 + col;
                    if (index >= kHomeActions.length) {
                      return const SizedBox.shrink();
                    }
                    final action = kHomeActions[index];
                    return _ActionTile(
                      palette: paletteOf(context),
                      action: action,
                      icon: iconOf(action),
                      onTap: () => onAction(action.id),
                    );
                  }),
                ),
              ],
            ],
          ),
        ],
      ],
    );
  }
}

/// 一格常用功能：46dp 图标方块 + 11.5 标签，与站点格同尺寸。
class _ActionTile extends StatelessWidget {
  const _ActionTile({
    required this.palette,
    required this.action,
    required this.icon,
    required this.onTap,
  });

  final AppPalette palette;
  final HomeAction action;
  final IconData icon;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final p = palette;
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(12),
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 2),
        child: Column(
          children: <Widget>[
            Container(
              width: 46,
              height: 46,
              alignment: Alignment.center,
              decoration: homeCard(p, radius: 14),
              child: Icon(icon, size: 24, color: p.accent),
            ),
            const SizedBox(height: 8),
            Text(
              action.label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              textAlign: TextAlign.center,
              style: TextStyle(fontSize: 11.5, color: p.textSub),
            ),
          ],
        ),
      ),
    );
  }
}

/// 常用站点：4 列图标宫格，数据来自「收藏里加进常用站点的那些」。
///
/// 0.7.4 之前是写死的四个站点；现在与收藏共用 `quickAccess` 字段，
/// 图标沿用收藏时抓到的 `iconUrl`（取不到由 `SiteIcon` 退化成主色首字）。
class ShortcutSection extends StatelessWidget {
  const ShortcutSection({super.key, required this.onOpen, this.onAddSite});

  final void Function(String) onOpen;

  /// 空状态里「从收藏添加」的入口。
  final VoidCallback? onAddSite;

  @override
  Widget build(BuildContext context) {
    final p = paletteOf(context);
    final favorites = context.watch<WebFavoritesState>();
    final sites = favorites.quickAccessItems;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        Row(
          children: <Widget>[
            Text('常用站点', style: homeSection(p)),
            const Spacer(),
            if (sites.isNotEmpty)
              TextButton(
                onPressed: onAddSite,
                style: TextButton.styleFrom(
                  visualDensity: VisualDensity.compact,
                  padding: const EdgeInsets.symmetric(horizontal: 8),
                  minimumSize: const Size(0, 28),
                ),
                child: Text('从收藏添加',
                    style: TextStyle(fontSize: 12, color: p.accent)),
              ),
          ],
        ),
        const SizedBox(height: 12),
        if (sites.isEmpty)
          DashedHint(
            palette: p,
            icon: Icons.bookmark_add_outlined,
            text: '在「全部收藏」里点「加到常用站点」，这里的格子就填上了',
            onTap: onAddSite,
          )
        else
          // 用等宽 Row 而不是 GridView：Grid 会按 childAspectRatio 定出整块视口，
          // 图标在格子里居中后，标题与图标之间会多出一段说不清来源的空白。
          for (var row = 0; row * 4 < sites.length; row++) ...<Widget>[
            if (row > 0) const SizedBox(height: 12),
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                for (var col = 0; col < 4; col++) ...<Widget>[
                  if (col > 0) const SizedBox(width: 10),
                  Expanded(
                    child: Builder(builder: (context) {
                      final index = row * 4 + col;
                      if (index >= sites.length) {
                        return const SizedBox.shrink();
                      }
                      final site = sites[index];
                      return ShortcutTile(
                        palette: p,
                        label: site.displayTitle,
                        url: site.url,
                        iconUrl: site.iconUrl,
                        onTap: () => onOpen(site.url),
                      );
                    }),
                  ),
                ],
              ],
            ),
          ],
      ],
    );
  }
}

/// 宫格里的一个站点：46dp 图标方块 + 11.5 标签，整格可点。
class ShortcutTile extends StatelessWidget {
  const ShortcutTile({super.key,
    required this.palette,
    required this.label,
    required this.url,
    required this.onTap,
    this.iconUrl,
  });

  final AppPalette palette;
  final String label;
  final String url;
  final VoidCallback onTap;

  /// 收藏时抓到的站点图标；取不到由 `SiteIcon` 退化成主色首字。
  final String? iconUrl;

  @override
  Widget build(BuildContext context) {
    final p = palette;
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(12),
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 2),
        child: Column(
          children: <Widget>[
            Container(
              width: 46,
              height: 46,
              alignment: Alignment.center,
              decoration: homeCard(p, radius: 14),
              child: SiteIcon(
                url: url,
                iconUrl: iconUrl,
                size: 28,
                radius: 8,
              ),
            ),
            const SizedBox(height: 8),
            Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              textAlign: TextAlign.center,
              style: TextStyle(fontSize: 11.5, color: p.textSub),
            ),
          ],
        ),
      ),
    );
  }
}

/// 首页内容区：三组并列区块合并成一个分段控件。
///
/// 原来「快速访问 / 网页收藏 / 最近浏览」各占一张同款白卡，三个标题加三个
/// 右侧入口，看完仍然要滚一屏；现在共用一张卡，标题行变成可切换的分段，
/// 右侧入口跟着当前分段走。
class HomeContent extends StatefulWidget {
  const HomeContent({super.key,required this.onOpen});

  final void Function(String) onOpen;

  @override
  State<HomeContent> createState() => _HomeContentState();
}

class _HomeContentState extends State<HomeContent> {
  int _index = 0;

  Future<void> _openPage(Widget page) async {
    final url = await Navigator.of(context).push<String>(
      MaterialPageRoute<String>(builder: (_) => page),
    );
    if (url != null && mounted) widget.onOpen(url);
  }

  @override
  Widget build(BuildContext context) {
    final p = paletteOf(context);
    final favorites = context.watch<WebFavoritesState>();
    final history = context.watch<HistoryState>().items;
    final all = favorites.items;

    // 0.7.4：去掉「快速访问」——它与常用站点重复。收藏条目可以「加到常用站点」。
    const labels = <String>['收藏', '历史'];
    final counts = <int>[all.length, history.length];
    final actions = <IconData>[Icons.bookmarks_outlined, Icons.list_alt];
    final hints = <String>['全部收藏', '全部历史'];

    return Container(
      decoration: homeCard(p),
      clipBehavior: Clip.antiAlias,
      child: Column(
        children: <Widget>[
          Padding(
            padding: const EdgeInsets.fromLTRB(8, 8, 4, 8),
            child: Row(
              children: <Widget>[
                for (var i = 0; i < labels.length; i++) ...<Widget>[
                  if (i > 0) const SizedBox(width: 2),
                  HomeSegment(
                    palette: p,
                    label: labels[i],
                    count: counts[i],
                    selected: _index == i,
                    onTap: () => setState(() => _index = i),
                  ),
                ],
                const Spacer(),
                IconButton(
                  tooltip: hints[_index],
                  visualDensity: VisualDensity.compact,
                  constraints: const BoxConstraints.tightFor(width: 36, height: 36),
                  padding: EdgeInsets.zero,
                  icon: Icon(actions[_index], size: 18, color: p.accent),
                  onPressed: () => _openPage(
                    _index == 1 ? const HistoryPage() : const WebFavoritesPage(),
                  ),
                ),
              ],
            ),
          ),
          Divider(height: 1, color: p.border),
          Padding(
            padding: const EdgeInsets.fromLTRB(6, 6, 6, 6),
            child: switch (_index) {
              0 => FavoritesBody(
                  palette: p,
                  items: all,
                  onOpen: widget.onOpen,
                  onManage: () => _openPage(const WebFavoritesPage()),
                ),
              _ => HistoryBody(
                  palette: p,
                  items: history,
                  onOpen: widget.onOpen,
                  onManage: () => _openPage(const HistoryPage()),
                ),
            },
          ),
        ],
      ),
    );
  }
}

/// 分段控件的一格：选中态用主色淡底 + 主色文字，未选中只留文字。
class HomeSegment extends StatelessWidget {
  const HomeSegment({super.key,
    required this.palette,
    required this.label,
    required this.count,
    required this.selected,
    required this.onTap,
  });

  final AppPalette palette;
  final String label;
  final int count;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final p = palette;
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(9),
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 160),
        curve: Curves.easeOut,
        height: 30,
        padding: const EdgeInsets.symmetric(horizontal: 10),
        decoration: BoxDecoration(
          color: selected
              ? p.accent.withValues(alpha: p.isCyber ? 0.20 : 0.12)
              : Colors.transparent,
          borderRadius: BorderRadius.circular(9),
          border: selected
              ? Border.all(color: p.accent.withValues(alpha: 0.28))
              : null,
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            Text(
              label,
              style: TextStyle(
                fontSize: 12.5,
                fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
                color: selected ? p.accent : p.textSub,
              ),
            ),
            if (count > 0) ...<Widget>[
              const SizedBox(width: 4),
              Text(
                '$count',
                style: TextStyle(
                  fontSize: 11,
                  color: selected ? p.accent : p.textDisabled,
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

/// 收藏：只列最近 4 条，删除与排序都在「全部收藏」里做。
class FavoritesBody extends StatelessWidget {
  const FavoritesBody({super.key,
    required this.palette,
    required this.items,
    required this.onOpen,
    required this.onManage,
  });

  final AppPalette palette;
  final List<WebFavorite> items;
  final void Function(String) onOpen;
  final VoidCallback onManage;

  @override
  Widget build(BuildContext context) {
    final p = palette;
    if (items.isEmpty) {
      return Padding(
        padding: const EdgeInsets.symmetric(horizontal: 2, vertical: 2),
        child: DashedHint(
          palette: p,
          icon: Icons.star_border,
          text: '还没有收藏网页 · 网页页三点菜单里可以「收藏本页」',
          onTap: onManage,
        ),
      );
    }
    final shown = items.take(4).toList();
    return Column(
      children: <Widget>[
        for (var i = 0; i < shown.length; i++) ...<Widget>[
          if (i > 0) Divider(height: 1, color: p.border),
          InkWell(
            onTap: () => onOpen(shown[i].url),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 9),
              child: Row(
                children: <Widget>[
                  SiteIcon(
                    url: shown[i].url,
                    iconUrl: shown[i].iconUrl,
                    size: 22,
                    radius: 6,
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: <Widget>[
                        Text(shown[i].displayTitle,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: homeRow(p)),
                        const SizedBox(height: 2),
                        Text(
                          shown[i].isUncategorized
                              ? shown[i].host
                              : '${shown[i].host} · ${shown[i].categoryLabel}',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: homeMeta(p),
                        ),
                      ],
                    ),
                  ),
                  if (shown[i].quickAccess)
                    Padding(
                      padding: const EdgeInsets.only(left: 6),
                      child: Icon(Icons.bookmark, size: 14, color: p.accent),
                    ),
                ],
              ),
            ),
          ),
        ],
        if (items.length > shown.length)
          MoreRow(
            palette: p,
            icon: Icons.bookmarks_outlined,
            label: '查看全部 ${items.length} 个收藏',
            onTap: onManage,
          ),
      ],
    );
  }
}

/// 浏览历史：只列最近 4 条，批量删除在独立历史页。
class HistoryBody extends StatelessWidget {
  const HistoryBody({super.key,
    required this.palette,
    required this.items,
    required this.onOpen,
    required this.onManage,
  });

  final AppPalette palette;
  final List<HistoryItem> items;
  final void Function(String) onOpen;
  final VoidCallback onManage;

  static String _time(DateTime t) {
    final now = DateTime.now();
    final hm = '${t.hour.toString().padLeft(2, '0')}:'
        '${t.minute.toString().padLeft(2, '0')}';
    if (now.year == t.year && now.month == t.month && now.day == t.day) {
      return '今天 $hm';
    }
    return '${t.month.toString().padLeft(2, '0')}-'
        '${t.day.toString().padLeft(2, '0')} $hm';
  }

  @override
  Widget build(BuildContext context) {
    final p = palette;
    if (items.isEmpty) {
      return Padding(
        padding: const EdgeInsets.symmetric(horizontal: 2, vertical: 2),
        child: DashedHint(
          palette: p,
          icon: Icons.history,
          text: '还没有浏览记录 · 打开过的网页会按时间出现在这里',
          onTap: onManage,
        ),
      );
    }
    final shown = items.take(4).toList();
    return Column(
      children: <Widget>[
        for (var i = 0; i < shown.length; i++) ...<Widget>[
          if (i > 0) Divider(height: 1, color: p.border),
          InkWell(
            onTap: () => onOpen(shown[i].url),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 9),
              child: Row(
                children: <Widget>[
                  Icon(Icons.history, size: 15, color: p.textFaint),
                  const SizedBox(width: 9),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: <Widget>[
                        Text(shown[i].displayTitle,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: homeRow(p)),
                        const SizedBox(height: 2),
                        Text(shown[i].displayHost,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: homeMeta(p)),
                      ],
                    ),
                  ),
                  const SizedBox(width: 8),
                  Text(
                    _time(shown[i].visitedAt),
                    style: TextStyle(fontSize: 11, color: p.textDisabled),
                  ),
                ],
              ),
            ),
          ),
        ],
        if (items.length > shown.length)
          MoreRow(
            palette: p,
            icon: Icons.unfold_more,
            label: '查看全部 ${items.length} 条浏览记录',
            onTap: onManage,
          ),
      ],
    );
  }
}

/// 「还有更多」的浅底一行：只在条目超过 4 条时出现。
class MoreRow extends StatelessWidget {
  const MoreRow({super.key,
    required this.palette,
    required this.icon,
    required this.label,
    required this.onTap,
  });

  final AppPalette palette;
  final IconData icon;
  final String label;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final p = palette;
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(10),
      child: Container(
        margin: const EdgeInsets.fromLTRB(4, 6, 4, 2),
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 9),
        decoration: BoxDecoration(
          color: p.surfaceAlt,
          borderRadius: BorderRadius.circular(10),
        ),
        child: Row(
          children: <Widget>[
            Icon(icon, size: 15, color: p.accent),
            const SizedBox(width: 8),
            Expanded(
              child: Text(label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: 12, color: p.textSub)),
            ),
            Icon(Icons.chevron_right, size: 16, color: p.textFaint),
          ],
        ),
      ),
    );
  }
}

/// 空状态：虚线细条而不是一张白卡。
///
/// 白卡空状态和真实内容卡长得一样，用户得点进去才知道是空的；
/// 虚线框一眼就能看出「这里还能放东西」。
class DashedHint extends StatelessWidget {
  const DashedHint({super.key,
    required this.palette,
    required this.icon,
    required this.text,
    this.onTap,
  });

  final AppPalette palette;
  final IconData icon;
  final String text;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final p = palette;
    final box = Container(
      height: 48,
      padding: const EdgeInsets.symmetric(horizontal: 12),
      decoration: BoxDecoration(
        color: p.surfaceAlt.withValues(alpha: p.isCyber ? 0.35 : 0.55),
        borderRadius: BorderRadius.circular(10),
      ),
      child: CustomPaint(
        painter: DashedBorderPainter(color: p.border, radius: 10),
        child: Row(
          children: <Widget>[
            Icon(icon, size: 15, color: p.textDisabled),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                text,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 11.5,
                  height: 1.3,
                  color: p.textFaint,
                ),
              ),
            ),
          ],
        ),
      ),
    );
    if (onTap == null) return box;
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(10),
      child: box,
    );
  }
}

/// 圆角虚线描边。Flutter 的 `Border` 只支持实线，这里按路径长度自己切段。
class DashedBorderPainter extends CustomPainter {
  const DashedBorderPainter({required this.color, required this.radius});

  final Color color;
  final double radius;

  @override
  void paint(Canvas canvas, Size size) {
    if (size.isEmpty) return;
    final path = Path()
      ..addRRect(RRect.fromRectAndRadius(
        Offset.zero & size,
        Radius.circular(radius),
      ));
    final paint = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1;
    const dash = 5.0;
    const gap = 4.0;
    for (final metric in path.computeMetrics()) {
      var at = 0.0;
      while (at < metric.length) {
        final next = at + dash > metric.length ? metric.length : at + dash;
        canvas.drawPath(metric.extractPath(at, next), paint);
        at = next + gap;
      }
    }
  }

  @override
  bool shouldRepaint(covariant DashedBorderPainter old) =>
      old.color != color || old.radius != radius;
}
