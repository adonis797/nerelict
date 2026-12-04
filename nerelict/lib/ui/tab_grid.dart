import 'dart:ui' as ui;

import 'package:flutter/material.dart';

import '../models/browser_window.dart';
import '../services/tab_freeze.dart';
import 'app_theme.dart';
import 'site_icon.dart';

/// 标签页总览（0.7.0）：按 Chrome 的形态重排。
///
/// 自上而下三段：
/// - 顶部动作行：`+` 新建 / `[N]` 标签数 / 网格-列表切换 / `⋮`；
/// - 「搜索标签页」输入框：按标题与域名实时过滤；
/// - 2 列卡片网格（可切成单列列表）。
///
/// 卡片内容区优先显示缩略图（切走标签时 `RepaintBoundary.toImage()` 截的快照，
/// 可行性见 `docs/SPECS/v0.7.0-tab-thumbnails.md`），取不到就退化成「站点主色 + 首字」，
/// 不会因为一张图把整个标签页搞崩。
class TabGridView extends StatefulWidget {
  const TabGridView({
    super.key,
    required this.tabs,
    required this.activeId,
    required this.thumbnails,
    required this.sniffCounts,
    required this.onOpen,
    required this.onClose,
    required this.onNew,
    required this.onCloseAll,
    required this.onOpenDownloads,
    this.onExit,
  });

  final List<BrowserWindow> tabs;
  final String? activeId;

  /// 标签 id → 切走时截下的快照。
  final Map<String, ui.Image> thumbnails;

  /// 标签 id → 本标签捕获到的资源数（0 时不显示角标）。
  final Map<String, int> sniffCounts;

  final void Function(String id) onOpen;
  final void Function(String id) onClose;
  final VoidCallback onNew;
  final VoidCallback onCloseAll;
  final VoidCallback onOpenDownloads;

  /// 回到主界面（标签保留）。
  final VoidCallback? onExit;

  @override
  State<TabGridView> createState() => _TabGridViewState();
}

class _TabGridViewState extends State<TabGridView> {
  final TextEditingController _searchCtrl = TextEditingController();
  String _query = '';
  bool _listMode = false;

  @override
  void dispose() {
    _searchCtrl.dispose();
    super.dispose();
  }

  List<BrowserWindow> get _visible {
    final q = _query.trim().toLowerCase();
    if (q.isEmpty) return widget.tabs;
    return widget.tabs.where((w) {
      final host = w.url == null ? '' : (Uri.tryParse(w.url!)?.host ?? '');
      return w.displayTitle.toLowerCase().contains(q) ||
          host.toLowerCase().contains(q);
    }).toList();
  }

  @override
  Widget build(BuildContext context) {
    final p = paletteOf(context);
    final visible = _visible;
    final full = widget.tabs.length >= maxTabs;

    return Container(
      color: p.bg,
      child: SafeArea(
        child: Column(
          children: <Widget>[
            _TopRow(
              p: p,
              count: widget.tabs.length,
              listMode: _listMode,
              onNew: full ? null : widget.onNew,
              onToggleMode: () => setState(() => _listMode = !_listMode),
              onCloseAll: widget.tabs.isEmpty ? null : widget.onCloseAll,
              onOpenDownloads: widget.onOpenDownloads,
              onExit: widget.onExit,
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 2, 12, 10),
              child: Container(
                height: 40,
                decoration: BoxDecoration(
                  color: p.surfaceAlt,
                  borderRadius: BorderRadius.circular(20),
                  border: Border.all(color: p.border),
                ),
                padding: const EdgeInsets.only(left: 13, right: 4),
                child: Row(
                  children: <Widget>[
                    Icon(Icons.search, size: 16, color: p.textFaint),
                    const SizedBox(width: 8),
                    Expanded(
                      child: TextField(
                        controller: _searchCtrl,
                        style: TextStyle(fontSize: 13, color: p.text),
                        decoration: InputDecoration(
                          isDense: true,
                          isCollapsed: true,
                          border: InputBorder.none,
                          hintText: '搜索标签页',
                          hintStyle:
                              TextStyle(fontSize: 13, color: p.textFaint),
                        ),
                        onChanged: (v) => setState(() => _query = v),
                      ),
                    ),
                    if (_query.isNotEmpty)
                      InkWell(
                        customBorder: const CircleBorder(),
                        onTap: () => setState(() {
                          _query = '';
                          _searchCtrl.clear();
                        }),
                        child: Padding(
                          padding: const EdgeInsets.all(6),
                          child: Icon(Icons.cancel,
                              size: 15, color: p.textDisabled),
                        ),
                      ),
                  ],
                ),
              ),
            ),
            Expanded(
              child: widget.tabs.isEmpty
                  ? _EmptyTabs(p: p, onNew: widget.onNew)
                  : visible.isEmpty
                      ? _NoMatch(p: p, query: _query.trim())
                      : _listMode
                          ? ListView.separated(
                              padding:
                                  const EdgeInsets.fromLTRB(12, 0, 12, 24),
                              itemCount: visible.length,
                              separatorBuilder: (_, __) =>
                                  const SizedBox(height: 8),
                              itemBuilder: (context, i) => _TabRow(
                                window: visible[i],
                                selected: visible[i].id == widget.activeId,
                                thumbnail: widget.thumbnails[visible[i].id],
                                sniffCount:
                                    widget.sniffCounts[visible[i].id] ?? 0,
                                onTap: () => widget.onOpen(visible[i].id),
                                onClose: () => widget.onClose(visible[i].id),
                              ),
                            )
                          : GridView.builder(
                              padding:
                                  const EdgeInsets.fromLTRB(12, 0, 12, 24),
                              gridDelegate:
                                  const SliverGridDelegateWithFixedCrossAxisCount(
                                crossAxisCount: 2,
                                mainAxisSpacing: 10,
                                crossAxisSpacing: 10,
                                childAspectRatio: 0.92,
                              ),
                              itemCount: visible.length,
                              itemBuilder: (context, i) => _TabCard(
                                window: visible[i],
                                selected: visible[i].id == widget.activeId,
                                thumbnail: widget.thumbnails[visible[i].id],
                                sniffCount:
                                    widget.sniffCounts[visible[i].id] ?? 0,
                                onTap: () => widget.onOpen(visible[i].id),
                                onClose: () => widget.onClose(visible[i].id),
                              ),
                            ),
            ),
          ],
        ),
      ),
    );
  }
}

/// 顶部动作行：`+` / `[N]` / 网格-列表切换 / `⋮`。
class _TopRow extends StatelessWidget {
  const _TopRow({
    required this.p,
    required this.count,
    required this.listMode,
    required this.onNew,
    required this.onToggleMode,
    required this.onCloseAll,
    required this.onOpenDownloads,
    this.onExit,
  });

  final AppPalette p;
  final int count;
  final bool listMode;

  /// 达到上限时为 null：`+` 禁用并由调用方提示，不静默失败。
  final VoidCallback? onNew;
  final VoidCallback onToggleMode;
  final VoidCallback? onCloseAll;
  final VoidCallback onOpenDownloads;
  final VoidCallback? onExit;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(6, 6, 6, 8),
      child: Row(
        children: <Widget>[
          IconButton(
            tooltip: onNew == null
                ? tabLimitMessage()
                : '新建标签',
            constraints: const BoxConstraints.tightFor(width: 40, height: 40),
            padding: EdgeInsets.zero,
            icon: Icon(
              Icons.add,
              size: 22,
              // 满额时置灰：只靠 tooltip 说不清「点了没反应」是为什么
              color: onNew == null ? p.textDisabled : p.textSub,
            ),
            onPressed: onNew,
          ),
          const SizedBox(width: 4),
          // Chrome 的 `[N]`：标签数永远与实际一致
          Container(
            constraints: const BoxConstraints(minWidth: 28),
            height: 28,
            padding: const EdgeInsets.symmetric(horizontal: 9),
            alignment: Alignment.center,
            decoration: BoxDecoration(
              color: p.accent,
              borderRadius: BorderRadius.circular(14),
            ),
            child: Text(
              '$count',
              style: TextStyle(
                fontSize: 13,
                fontWeight: FontWeight.w700,
                color: p.onAccent,
              ),
            ),
          ),
          const Spacer(),
          IconButton(
            tooltip: listMode ? '切换为网格' : '切换为列表',
            constraints: const BoxConstraints.tightFor(width: 40, height: 40),
            padding: EdgeInsets.zero,
            icon: Icon(
              listMode ? Icons.grid_view_outlined : Icons.view_agenda_outlined,
              size: 20,
              color: p.textSub,
            ),
            onPressed: onToggleMode,
          ),
          PopupMenuButton<String>(
            tooltip: '更多',
            icon: Icon(Icons.more_vert, size: 20, color: p.textSub),
            onSelected: (value) {
              switch (value) {
                case 'downloads':
                  onOpenDownloads();
                  break;
                case 'close_all':
                  onCloseAll?.call();
                  break;
                case 'exit':
                  onExit?.call();
                  break;
              }
            },
            itemBuilder: (_) => <PopupMenuEntry<String>>[
              const PopupMenuItem<String>(
                  value: 'downloads', child: Text('下载任务')),
              PopupMenuItem<String>(
                value: 'close_all',
                enabled: onCloseAll != null,
                child: const Text('关闭全部标签'),
              ),
              if (onExit != null)
                const PopupMenuItem<String>(
                    value: 'exit', child: Text('回到浏览器')),
            ],
          ),
        ],
      ),
    );
  }
}

/// 2 列网格里的一张标签卡片：图标 + 标题 + `×` / 缩略图 / 域名。
class _TabCard extends StatelessWidget {
  const _TabCard({
    required this.window,
    required this.selected,
    required this.thumbnail,
    required this.sniffCount,
    required this.onTap,
    required this.onClose,
  });

  final BrowserWindow window;
  final bool selected;
  final ui.Image? thumbnail;
  final int sniffCount;
  final VoidCallback onTap;
  final VoidCallback onClose;

  @override
  Widget build(BuildContext context) {
    final p = paletteOf(context);
    final host = _hostOf(window);
    return GestureDetector(
      onTap: onTap,
      child: Container(
        clipBehavior: Clip.antiAlias,
        decoration: BoxDecoration(
          color: p.surfaceAlt,
          borderRadius: BorderRadius.circular(12),
          border: Border.all(
            color: selected ? kAccent : p.border,
            width: selected ? 1.4 : 1,
          ),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            Padding(
              padding: const EdgeInsets.fromLTRB(9, 6, 4, 6),
              child: Row(
                children: <Widget>[
                  if (window.url != null) ...<Widget>[
                    SiteIcon(
                      url: window.url!,
                      iconUrl: window.iconUrl,
                      size: 18,
                      radius: 5,
                    ),
                    const SizedBox(width: 7),
                  ],
                  Expanded(
                    child: Text(
                      window.displayTitle,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 12.5,
                        color: p.text,
                        fontWeight:
                            selected ? FontWeight.w600 : FontWeight.w400,
                      ),
                    ),
                  ),
                  InkWell(
                    customBorder: const CircleBorder(),
                    onTap: onClose,
                    child: Padding(
                      padding: const EdgeInsets.all(5),
                      child:
                          Icon(Icons.close, size: 15, color: p.textFaint),
                    ),
                  ),
                ],
              ),
            ),
            Expanded(
              // 冻结的标签降饱和：一眼能看出「点它要等一下」
              child: window.isFrozen
                  ? Opacity(
                      opacity: 0.45,
                      child: _TabPreview(
                        window: window,
                        thumbnail: thumbnail,
                      ),
                    )
                  : _TabPreview(
                      window: window,
                      thumbnail: thumbnail,
                    ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(9, 5, 9, 6),
              child: Row(
                children: <Widget>[
                  Expanded(
                    child: Text(
                      host.isEmpty ? '首页' : host,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 11, color: p.textFaint),
                    ),
                  ),
                  if (window.isFrozen)
                    Row(
                      mainAxisSize: MainAxisSize.min,
                      children: <Widget>[
                        Icon(Icons.pause_circle_outline,
                            size: 12, color: p.textFaint),
                        const SizedBox(width: 3),
                        Text(kFrozenLabel,
                            style: TextStyle(
                                fontSize: 10.5, color: p.textFaint)),
                      ],
                    )
                  else if (sniffCount > 0)
                    Row(
                      mainAxisSize: MainAxisSize.min,
                      children: <Widget>[
                        Icon(Icons.bolt, size: 11, color: p.accent),
                        Text('$sniffCount',
                            style:
                                TextStyle(fontSize: 10.5, color: p.textSub)),
                      ],
                    ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// 列表模式的一行：小缩略图 + 标题 + 域名 + `×`。
class _TabRow extends StatelessWidget {
  const _TabRow({
    required this.window,
    required this.selected,
    required this.thumbnail,
    required this.sniffCount,
    required this.onTap,
    required this.onClose,
  });

  final BrowserWindow window;
  final bool selected;
  final ui.Image? thumbnail;
  final int sniffCount;
  final VoidCallback onTap;
  final VoidCallback onClose;

  @override
  Widget build(BuildContext context) {
    final p = paletteOf(context);
    final host = _hostOf(window);
    return GestureDetector(
      onTap: onTap,
      child: Container(
        height: 64,
        clipBehavior: Clip.antiAlias,
        decoration: BoxDecoration(
          color: p.surfaceAlt,
          borderRadius: BorderRadius.circular(12),
          border: Border.all(
            color: selected ? kAccent : p.border,
            width: selected ? 1.4 : 1,
          ),
        ),
        child: Row(
          children: <Widget>[
            SizedBox(
              width: 84,
              height: double.infinity,
              child: window.isFrozen
                  ? Opacity(
                      opacity: 0.45,
                      child:
                          _TabPreview(window: window, thumbnail: thumbnail),
                    )
                  : _TabPreview(window: window, thumbnail: thumbnail),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: Column(
                mainAxisAlignment: MainAxisAlignment.center,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Text(
                    window.displayTitle,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 13,
                      color: p.text,
                      fontWeight:
                          selected ? FontWeight.w600 : FontWeight.w400,
                    ),
                  ),
                  const SizedBox(height: 3),
                  Row(
                    children: <Widget>[
                      if (window.url != null) ...<Widget>[
                        SiteIcon(
                          url: window.url!,
                          iconUrl: window.iconUrl,
                          size: 13,
                          radius: 4,
                        ),
                        const SizedBox(width: 5),
                      ],
                      Expanded(
                        child: Text(
                          host.isEmpty ? '首页' : host,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style:
                              TextStyle(fontSize: 11.5, color: p.textFaint),
                        ),
                      ),
                      if (window.isFrozen) ...<Widget>[
                        const SizedBox(width: 6),
                        Icon(Icons.pause_circle_outline,
                            size: 12, color: p.textFaint),
                        const SizedBox(width: 3),
                        Text(kFrozenLabel,
                            style: TextStyle(
                                fontSize: 10.5, color: p.textFaint)),
                      ] else if (sniffCount > 0) ...<Widget>[
                        const SizedBox(width: 6),
                        Icon(Icons.bolt, size: 11, color: p.accent),
                        Text('$sniffCount',
                            style:
                                TextStyle(fontSize: 10.5, color: p.textSub)),
                      ],
                    ],
                  ),
                ],
              ),
            ),
            InkWell(
              customBorder: const CircleBorder(),
              onTap: onClose,
              child: Padding(
                padding: const EdgeInsets.all(10),
                child: Icon(Icons.close, size: 16, color: p.textFaint),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// 卡片内容区：优先缩略图，取不到退化成「站点主色 + 首字」。
class _TabPreview extends StatelessWidget {
  const _TabPreview({required this.window, this.thumbnail});

  final BrowserWindow window;
  final ui.Image? thumbnail;

  @override
  Widget build(BuildContext context) {
    final p = paletteOf(context);
    final image = thumbnail;
    if (image != null) {
      return RawImage(
        image: image,
        fit: BoxFit.cover,
        alignment: Alignment.topCenter,
      );
    }
    final host = _hostOf(window);
    if (host.isEmpty) {
      // 首页标签：没有页面可截，画一块带搜索图标的底
      return ColoredBox(
        color: p.surface,
        child: Center(
          child: Icon(Icons.travel_explore, size: 26, color: p.textDisabled),
        ),
      );
    }
    final color = _siteColor(host);
    final letter = host.replaceFirst(RegExp(r'^www\.'), '');
    return ColoredBox(
      color: color.withValues(alpha: p.isCyber ? 0.18 : 0.14),
      child: Center(
        child: Text(
          letter.isEmpty ? '?' : letter.substring(0, 1).toUpperCase(),
          style: TextStyle(
            fontSize: 30,
            fontWeight: FontWeight.w700,
            color: color,
          ),
        ),
      ),
    );
  }
}

class _EmptyTabs extends StatelessWidget {
  const _EmptyTabs({required this.p, required this.onNew});

  final AppPalette p;
  final VoidCallback onNew;

  @override
  Widget build(BuildContext context) {
    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          Icon(Icons.tab, size: 48, color: p.textFaint),
          const SizedBox(height: 16),
          Text('没有打开的标签',
              style: TextStyle(color: p.textSub, fontSize: 14)),
          const SizedBox(height: 8),
          Text('每个标签独立加载网址，互不干扰',
              style: TextStyle(color: p.textFaint, fontSize: 12)),
          const SizedBox(height: 20),
          FilledButton.icon(
            onPressed: onNew,
            icon: const Icon(Icons.add),
            label: const Text('新建标签'),
          ),
        ],
      ),
    );
  }
}

class _NoMatch extends StatelessWidget {
  const _NoMatch({required this.p, required this.query});

  final AppPalette p;
  final String query;

  @override
  Widget build(BuildContext context) {
    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          Icon(Icons.search_off, size: 40, color: p.textFaint),
          const SizedBox(height: 12),
          Text('没有匹配「$query」的标签',
              style: TextStyle(color: p.textSub, fontSize: 13.5)),
          const SizedBox(height: 6),
          Text('标题和域名都找不到，清空搜索框即可恢复',
              style: TextStyle(color: p.textFaint, fontSize: 12)),
        ],
      ),
    );
  }
}

String _hostOf(BrowserWindow w) =>
    w.url == null ? '' : (Uri.tryParse(w.url!)?.host ?? '');

/// 站点主色：按域名哈希取色，同一个站每次都是同一个颜色。
Color _siteColor(String host) {
  const palette = <Color>[
    kAccent,
    Color(0xFF7C5CFF),
    Color(0xFF3DDC97),
    Color(0xFFF5A524),
    Color(0xFFEE5A9B),
  ];
  final hash = host.codeUnits.fold<int>(0, (a, b) => (a * 31 + b) & 0x7fffffff);
  return palette[hash % palette.length];
}
