import 'dart:ui' as ui;

import 'package:flutter/material.dart';

import '../models/browser_window.dart';
import '../services/tab_archive.dart';
import '../services/tab_freeze.dart';
import '../services/tab_groups.dart';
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
    this.groups = const <TabGroup>[],
    this.archived = const <BrowserWindow>[],
    this.onSetGroup,
    this.onAddGroup,
    this.onRenameGroup,
    this.onCloseGroup,
    this.onDeleteGroup,
    this.onArchive,
    this.onUnarchive,
    this.onRestoreArchived,
    this.onDeleteArchived,
    this.autoArchive = true,
    this.onToggleAutoArchive,
    this.onShowClosedTabs,
    this.closedTabCount = 0,
    this.onCloseOthers,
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

  // ---- 分组与归档（0.7.3）----

  final List<TabGroup> groups;

  /// 归档区（最近的在前）。
  final List<BrowserWindow> archived;

  /// 把标签移进组；[groupId] 为 null 表示移出分组。
  final void Function(String tabId, String? groupId)? onSetGroup;

  /// 新建组，返回新组的 id。
  final String? Function(String name)? onAddGroup;

  /// 改名。
  final void Function(String groupId, String name)? onRenameGroup;

  /// 整组关闭（连标签一起关）。
  final void Function(String groupId)? onCloseGroup;

  /// 只删分组，标签回到未分组。
  final void Function(String groupId)? onDeleteGroup;

  /// 收进归档 / 从归档取回。
  final void Function(String id)? onArchive;
  final void Function(String id)? onUnarchive;

  /// 归档区整体操作。
  final VoidCallback? onRestoreArchived;
  final VoidCallback? onDeleteArchived;

  /// 自动归档开关（设置里那个）。
  final bool autoArchive;
  final void Function(bool enabled)? onToggleAutoArchive;

  /// 「最近关闭」入口（0.7.9）。
  final VoidCallback? onShowClosedTabs;
  final int closedTabCount;

  /// 「关闭其他标签」（0.7.10）：只留当前活动标签，归档区不动。
  final VoidCallback? onCloseOthers;

  @override
  State<TabGridView> createState() => _TabGridViewState();
}

class _TabGridViewState extends State<TabGridView> {
  final TextEditingController _searchCtrl = TextEditingController();
  String _query = '';
  bool _listMode = false;

  /// 折叠的组（0.7.3）：折叠后只出一张组卡。
  final Set<String> _collapsed = <String>{};

  /// 当前筛的组：null = 全部；'' = 只看未分组。
  String? _groupFilter;

  /// 归档区是否展开。
  bool _archiveOpen = false;

  @override
  void dispose() {
    _searchCtrl.dispose();
    super.dispose();
  }

  List<BrowserWindow> get _visible {
    var list = widget.tabs;
    // 组筛选（0.7.3）：'' 是未分组，null 是全部
    final gf = _groupFilter;
    if (gf != null) {
      list = gf.isEmpty
          ? list.where((t) => !t.hasGroup).toList()
          : list.where((t) => t.groupId == gf).toList();
    }
    final q = _query.trim().toLowerCase();
    if (q.isNotEmpty) {
      list = list.where((w) {
        final host = w.url == null ? '' : (Uri.tryParse(w.url!)?.host ?? '');
        return w.displayTitle.toLowerCase().contains(q) ||
            host.toLowerCase().contains(q);
      }).toList();
    }
    return list;
  }

  /// 按组把可见标签归拢；折叠的组只留一个「组头」标记。
  List<TabGroupBucket> get _buckets {
    final visible = _visible;
    return bucketize(
      tabIds: visible.map((t) => t.id).toList(),
      tabGroupIds: <String, String?>{
        for (final t in visible) t.id: t.groupId,
      },
      groups: widget.groups,
      collapsedGroupIds: _collapsed,
    );
  }

  /// 组管理：改名 / 换色 / 整组关闭 / 删组。
  Future<void> _showGroupSheet() async {
    final p = paletteOf(context);
    await showModalBottomSheet<void>(
      context: context,
      backgroundColor: p.surface,
      showDragHandle: true,
      isScrollControlled: true,
      builder: (ctx) => SafeArea(
        child: ConstrainedBox(
          constraints: BoxConstraints(
            maxHeight: MediaQuery.of(ctx).size.height * 0.7,
          ),
          child: StatefulBuilder(
            builder: (ctx2, setSheet) {
              final groups = widget.groups;
              return ListView(
                shrinkWrap: true,
                padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
                children: <Widget>[
                  Row(
                    children: <Widget>[
                      Text('分组', style: TextStyle(
                          fontSize: 15,
                          fontWeight: FontWeight.w700,
                          color: p.text)),
                      const Spacer(),
                      TextButton.icon(
                        onPressed: () async {
                          final name = await _promptText(ctx2, '新建分组', '分组名');
                          if (name == null || name.trim().isEmpty) return;
                          widget.onAddGroup?.call(name.trim());
                          if (ctx2.mounted) setSheet(() {});
                          if (mounted) setState(() {});
                        },
                        icon: const Icon(Icons.add, size: 17),
                        label: const Text('新建', style: TextStyle(fontSize: 12.5)),
                      ),
                    ],
                  ),
                  if (groups.isEmpty)
                    Padding(
                      padding: const EdgeInsets.symmetric(vertical: 24),
                      child: Text('还没有分组 · 点右上角「新建」把标签归拢起来',
                          textAlign: TextAlign.center,
                          style: TextStyle(fontSize: 12.5, color: p.textFaint)),
                    )
                  else
                    for (final g in groups)
                      ListTile(
                        dense: true,
                        contentPadding: EdgeInsets.zero,
                        leading: Container(
                          width: 14,
                          height: 14,
                          decoration: BoxDecoration(
                            color: Color(g.color),
                            shape: BoxShape.circle,
                          ),
                        ),
                        title: Text(g.name,
                            style: TextStyle(fontSize: 13.5, color: p.text)),
                        subtitle: Text(
                          '${widget.tabs.where((t) => t.groupId == g.id).length} 个标签',
                          style: TextStyle(fontSize: 11.5, color: p.textFaint),
                        ),
                        trailing: PopupMenuButton<String>(
                          tooltip: '分组操作',
                          icon: Icon(Icons.more_vert,
                              size: 18, color: p.textFaint),
                          onSelected: (value) async {
                            if (value == 'rename') {
                              final name =
                                  await _promptText(ctx2, '重命名分组', '分组名', initial: g.name);
                              if (name == null || name.trim().isEmpty) return;
                              widget.onRenameGroup?.call(g.id, name.trim());
                            } else if (value == 'close') {
                              final ok = await _confirm(
                                ctx2,
                                '关闭分组「${g.name}」',
                                '组里的标签会一起关闭，页面与进度不保留。',
                              );
                              if (ok != true) return;
                              widget.onCloseGroup?.call(g.id);
                            } else if (value == 'delete') {
                              final ok = await _confirm(
                                ctx2,
                                '删除分组「${g.name}」',
                                '组里的标签会回到「未分组」，标签本身保留。',
                              );
                              if (ok != true) return;
                              widget.onDeleteGroup?.call(g.id);
                            }
                            if (ctx2.mounted) setSheet(() {});
                            if (mounted) setState(() {});
                          },
                          itemBuilder: (_) => const <PopupMenuEntry<String>>[
                            PopupMenuItem<String>(
                                value: 'rename', child: Text('重命名')),
                            PopupMenuItem<String>(
                                value: 'close', child: Text('关闭分组（连标签）')),
                            PopupMenuItem<String>(
                                value: 'delete', child: Text('只删分组')),
                          ],
                        ),
                      ),
                ],
              );
            },
          ),
        ),
      ),
    );
    if (mounted) setState(() {});
  }

  Future<String?> _promptText(
    BuildContext ctx,
    String title,
    String hint, {
    String initial = '',
  }) async {
    final ctrl = TextEditingController(text: initial);
    final result = await showDialog<String>(
      context: ctx,
      builder: (dctx) => AlertDialog(
        title: Text(title, style: const TextStyle(fontSize: 16)),
        content: TextField(
          controller: ctrl,
          autofocus: true,
          decoration: InputDecoration(hintText: hint),
          onSubmitted: (v) => Navigator.of(dctx).pop(v),
        ),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(dctx).pop(),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(dctx).pop(ctrl.text),
            child: const Text('确定'),
          ),
        ],
      ),
    );
    ctrl.dispose();
    return result;
  }

  Future<bool?> _confirm(BuildContext ctx, String title, String body) {
    return showDialog<bool>(
      context: ctx,
      builder: (dctx) => AlertDialog(
        title: Text(title, style: const TextStyle(fontSize: 16)),
        content: Text(body, style: const TextStyle(fontSize: 13)),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(dctx).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(dctx).pop(true),
            child: const Text('确定'),
          ),
        ],
      ),
    );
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
              onShowClosed: widget.onShowClosedTabs,
              closedCount: widget.closedTabCount,
              onCloseOthers: widget.onCloseOthers,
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
            // 分组条（只在有组或正在筛组时出现）：一排可点的组标签
            if (widget.groups.isNotEmpty || _groupFilter != null)
              _GroupBar(
                p: p,
                groups: widget.groups,
                selected: _groupFilter,
                ungroupedCount:
                    widget.tabs.where((t) => !t.hasGroup).length,
                onSelect: (gid) => setState(() {
                  _groupFilter = _groupFilter == gid ? null : gid;
                }),
                onManage: _showGroupSheet,
              ),
            Expanded(
              child: widget.tabs.isEmpty
                  ? _EmptyTabs(p: p, onNew: widget.onNew)
                  : visible.isEmpty
                      ? _NoMatch(p: p, query: _query.trim())
                      : _buildBody(visible),
            ),
            // 归档区（0.7.3）：有归档才出现，默认折叠成一行
            ArchiveSection(
              p: p,
              items: widget.archived,
              open: _archiveOpen,
              onToggle: () => setState(() => _archiveOpen = !_archiveOpen),
              onRestore: () {
                widget.onRestoreArchived?.call();
                setState(() => _archiveOpen = false);
              },
              onDelete: () => widget.onDeleteArchived?.call(),
              onUnarchive: (id) => widget.onUnarchive?.call(id),
              autoArchive: widget.autoArchive,
              onToggleAuto: widget.onToggleAutoArchive,
            ),
          ],
        ),
      ),
    );
  }

  /// 主体：有分组时按组分段（折叠的组只出一张组头），没有分组时沿用原来的平铺。
  /// 同标题标签的区分说明（0.9.2）：标题归一后重复的才给，值形如「3 分钟前」。
  ///
  /// `lastUsedAt` 早就落盘了，这里只改显示层——加新字段要动持久化与回滚，不值。
  Map<String, String> _titleNotes() {
    final count = <String, int>{};
    for (final t in widget.tabs) {
      final k = t.displayTitle.trim();
      if (k.isEmpty) continue;
      count[k] = (count[k] ?? 0) + 1;
    }
    return <String, String>{
      for (final t in widget.tabs)
        if ((count[t.displayTitle.trim()] ?? 0) > 1) t.id: _ageNote(t),
    };
  }

  Widget _buildBody(List<BrowserWindow> visible) {
    final p = paletteOf(context);
    final buckets = _buckets;
    final notes = _titleNotes();
    final grouped = buckets.any((b) => !b.isUngrouped);
    if (!grouped) {
      return _listMode
          ? _buildList(visible, notes)
          : _buildGrid(visible, notes);
    }
    // 分组模式：一段一段往下排，组头下面跟这个组的卡片
    final rows = <Widget>[];
    for (final b in buckets) {
      final inGroup = visible
          .where((t) => b.tabIds.contains(t.id))
          .toList(growable: false);
      rows.add(_GroupHeader(
        p: p,
        bucket: b,
        collapsed: b.isCollapsed,
        onToggle: () => setState(() {
          if (_collapsed.contains(b.groupId)) {
            _collapsed.remove(b.groupId);
          } else {
            _collapsed.add(b.groupId);
          }
        }),
        onCloseGroup:
            b.isUngrouped ? null : () => widget.onCloseGroup?.call(b.groupId),
      ));
      if (!b.isCollapsed) {
        rows.add(inGroup.isEmpty
            ? const SizedBox.shrink()
            : (_listMode
                ? _buildList(inGroup, notes)
                : _buildGrid(inGroup, notes)));
      }
    }
    return ListView(
      padding: const EdgeInsets.fromLTRB(12, 0, 12, 24),
      children: rows,
    );
  }

  Widget _buildGrid(List<BrowserWindow> items, Map<String, String> notes) {
    return GridView.builder(
      shrinkWrap: true,
      physics: const NeverScrollableScrollPhysics(),
      padding: const EdgeInsets.only(bottom: 10),
      gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
        crossAxisCount: 2,
        mainAxisSpacing: 10,
        crossAxisSpacing: 10,
        childAspectRatio: 0.92,
      ),
      itemCount: items.length,
      itemBuilder: (context, i) => _TabCard(
        window: items[i],
        selected: items[i].id == widget.activeId,
        thumbnail: widget.thumbnails[items[i].id],
        sniffCount: widget.sniffCounts[items[i].id] ?? 0,
        note: notes[items[i].id],
        groups: widget.groups,
        onTap: () => widget.onOpen(items[i].id),
        onClose: () => widget.onClose(items[i].id),
        onSetGroup: widget.onSetGroup == null
            ? null
            : (gid) => widget.onSetGroup!(items[i].id, gid),
        onArchive:
            widget.onArchive == null ? null : () => widget.onArchive!(items[i].id),
        onAddGroup: widget.onAddGroup,
      ),
    );
  }

  Widget _buildList(List<BrowserWindow> items, Map<String, String> notes) {
    return Column(
      children: <Widget>[
        for (var i = 0; i < items.length; i++) ...<Widget>[
          if (i > 0) const SizedBox(height: 8),
          _TabRow(
            window: items[i],
            selected: items[i].id == widget.activeId,
            thumbnail: widget.thumbnails[items[i].id],
            sniffCount: widget.sniffCounts[items[i].id] ?? 0,
            note: notes[items[i].id],
            // 0.9.2：列表行补「⋯」——同一对象在两种视图下能力要一致
            groups: widget.groups,
            onSetGroup: widget.onSetGroup == null
                ? null
                : (gid) => widget.onSetGroup!(items[i].id, gid),
            onArchive: widget.onArchive == null
                ? null
                : () => widget.onArchive!(items[i].id),
            onAddGroup: widget.onAddGroup,
            onTap: () => widget.onOpen(items[i].id),
            onClose: () => widget.onClose(items[i].id),
          ),
        ],
      ],
    );
  }
}

/// 分组头：色点 + 组名 + 数量 + 折叠箭头 + 整组关闭。
class _GroupHeader extends StatelessWidget {
  const _GroupHeader({
    required this.p,
    required this.bucket,
    required this.collapsed,
    required this.onToggle,
    this.onCloseGroup,
  });

  final AppPalette p;
  final TabGroupBucket bucket;
  final bool collapsed;
  final VoidCallback onToggle;
  final VoidCallback? onCloseGroup;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(top: 4, bottom: 8),
      child: Row(
        children: <Widget>[
          InkWell(
            onTap: onToggle,
            borderRadius: BorderRadius.circular(8),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: <Widget>[
                  Icon(
                    collapsed
                        ? Icons.chevron_right
                        : Icons.keyboard_arrow_down,
                    size: 18,
                    color: p.textFaint,
                  ),
                  Container(
                    width: 8,
                    height: 8,
                    decoration: BoxDecoration(
                      color: Color(bucket.color),
                      shape: BoxShape.circle,
                    ),
                  ),
                  const SizedBox(width: 6),
                  Text(
                    bucket.name,
                    style: TextStyle(
                      fontSize: 12.5,
                      fontWeight: FontWeight.w600,
                      color: p.textSub,
                    ),
                  ),
                  const SizedBox(width: 5),
                  Text(
                    '${bucket.count}',
                    style: TextStyle(fontSize: 11.5, color: p.textDisabled),
                  ),
                ],
              ),
            ),
          ),
          const Spacer(),
          if (onCloseGroup != null)
            InkWell(
              onTap: onCloseGroup,
              borderRadius: BorderRadius.circular(8),
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                child: Icon(Icons.close, size: 15, color: p.textDisabled),
              ),
            ),
        ],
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
    this.onShowClosed,
    this.closedCount = 0,
    this.onCloseOthers,
  });

  final AppPalette p;
  final int count;
  final bool listMode;

  /// 「最近关闭」入口（0.7.9）。为 null 时不显示这一项。
  final VoidCallback? onShowClosed;

  /// 最近关闭有几条：显示在菜单文案里，0 条时置灰。
  final int closedCount;

  /// 「关闭其他标签」（0.7.10）。
  final VoidCallback? onCloseOthers;

  /// 达到上限时为 null：`+` 禁用并由调用方提示，不静默失败。
  final VoidCallback? onNew;
  final VoidCallback onToggleMode;
  final VoidCallback? onCloseAll;
  final VoidCallback onOpenDownloads;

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
                case 'closed':
                  onShowClosed?.call();
                  break;
                case 'close_others':
                  onCloseOthers?.call();
                  break;
                case 'close_all':
                  onCloseAll?.call();
                  break;
              }
            },
            itemBuilder: (_) => <PopupMenuEntry<String>>[
              const PopupMenuItem<String>(
                  value: 'downloads', child: Text('下载任务')),
              // 0.7.9：总览是进标签页看到的默认视图（0.7.8 起），
              // 恢复入口必须在这里也有——只在页面里加，用户根本看不到
              if (onShowClosed != null)
                PopupMenuItem<String>(
                  value: 'closed',
                  enabled: closedCount > 0,
                  child: Text(
                    closedCount > 0 ? '最近关闭 ($closedCount)' : '最近关闭',
                  ),
                ),
              // 0.7.10：只留当前标签；归档区不动
              if (onCloseOthers != null)
                const PopupMenuItem<String>(
                    value: 'close_others', child: Text('关闭其他标签')),
              PopupMenuItem<String>(
                value: 'close_all',
                enabled: onCloseAll != null,
                child: const Text('关闭全部标签'),
              ),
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
    this.note,
    this.groups = const <TabGroup>[],
    this.onSetGroup,
    this.onArchive,
    this.onAddGroup,
  });

  final BrowserWindow window;
  final bool selected;
  final ui.Image? thumbnail;
  final int sniffCount;
  final VoidCallback onTap;
  final VoidCallback onClose;

  /// 同标题时的区分说明（相对时间 / id 尾号），0.9.2。
  final String? note;

  /// 可选的组（0.7.3）。
  final List<TabGroup> groups;

  /// 移到分组；`null` 是移出分组。
  final void Function(String? groupId)? onSetGroup;
  final VoidCallback? onArchive;
  final String? Function(String name)? onAddGroup;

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
                  if (onSetGroup != null || onArchive != null)
                    _CardMenu(
                      p: p,
                      window: window,
                      groups: groups,
                      onSetGroup: onSetGroup,
                      onArchive: onArchive,
                      onAddGroup: onAddGroup,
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
                      _hostLabel(host, note),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 11, color: p.textFaint),
                    ),
                  ),
                  if (window.hasGroup && groupNameOf(window.id, <String, String?>{
                    window.id: window.groupId,
                  }, groups) != null) ...<Widget>[
                    Text(
                      groupNameOf(window.id, <String, String?>{
                            window.id: window.groupId,
                          }, groups)!,
                      style: TextStyle(fontSize: 10.5, color: p.accent),
                    ),
                    const SizedBox(width: 5),
                  ],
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
    this.note,
    this.groups = const <TabGroup>[],
    this.onSetGroup,
    this.onArchive,
    this.onAddGroup,
  });

  final BrowserWindow window;
  final bool selected;
  final ui.Image? thumbnail;
  final int sniffCount;
  final VoidCallback onTap;
  final VoidCallback onClose;

  /// 同标题时的区分说明（0.9.2）。
  final String? note;

  // 分组菜单（0.9.2）：与网格卡片共用同一个 `_CardMenu`，不另写一份。
  final List<TabGroup> groups;
  final void Function(String? groupId)? onSetGroup;
  final VoidCallback? onArchive;
  final String? Function(String name)? onAddGroup;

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
                          _hostLabel(host, note),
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
            if (onSetGroup != null || onArchive != null)
              _CardMenu(
                p: p,
                window: window,
                groups: groups,
                onSetGroup: onSetGroup,
                onArchive: onArchive,
                onAddGroup: onAddGroup,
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

/// 域名行：同标题时补「· 3 分钟前」这类区分说明（0.9.2）。
String _hostLabel(String host, String? note) {
  final base = host.isEmpty ? '首页' : host;
  return note == null ? base : '$base · $note';
}

/// 同标题标签的区分说明：优先「最近使用」，没有记录时退回 id 尾号。
String _ageNote(BrowserWindow w) {
  final ms = w.lastUsedAt;
  if (ms <= 0) {
    final id = w.id;
    return '#${id.length <= 4 ? id : id.substring(id.length - 4)}';
  }
  final d = DateTime.now().difference(DateTime.fromMillisecondsSinceEpoch(ms));
  if (d.inMinutes < 1) return '刚刚';
  if (d.inHours < 1) return '${d.inMinutes} 分钟前';
  if (d.inDays < 1) return '${d.inHours} 小时前';
  return '${d.inDays} 天前';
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

/// 分组条：一排可点的组（含「未分组」「全部」），最右是组管理入口。
class _GroupBar extends StatelessWidget {
  const _GroupBar({
    required this.p,
    required this.groups,
    required this.selected,
    required this.ungroupedCount,
    required this.onSelect,
    required this.onManage,
  });

  final AppPalette p;
  final List<TabGroup> groups;
  final String? selected;
  final int ungroupedCount;
  final void Function(String? gid) onSelect;
  final VoidCallback onManage;

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      height: 40,
      child: ListView(
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.fromLTRB(12, 0, 6, 8),
        children: <Widget>[
          _groupChip(
            label: '全部',
            color: p.textSub,
            active: selected == null,
            onTap: () => onSelect(null),
          ),
          for (final g in groups)
            _groupChip(
              label: g.name,
              color: Color(g.color),
              active: selected == g.id,
              onTap: () => onSelect(g.id),
            ),
          if (ungroupedCount > 0)
            _groupChip(
              label: '$kUngroupedLabel $ungroupedCount',
              color: p.textFaint,
              active: selected == '',
              onTap: () => onSelect(''),
            ),
          Padding(
            padding: const EdgeInsets.only(left: 2),
            child: TextButton.icon(
              onPressed: onManage,
              icon: Icon(Icons.tune, size: 15, color: p.accent),
              label: Text('管理', style: TextStyle(fontSize: 12, color: p.accent)),
              style: TextButton.styleFrom(
                visualDensity: VisualDensity.compact,
                padding: const EdgeInsets.symmetric(horizontal: 8),
                minimumSize: const Size(0, 30),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _groupChip({
    required String label,
    required Color color,
    required bool active,
    required VoidCallback onTap,
  }) {
    return Padding(
      padding: const EdgeInsets.only(right: 6),
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(15),
        child: Container(
          height: 30,
          padding: const EdgeInsets.symmetric(horizontal: 11),
          alignment: Alignment.center,
          decoration: BoxDecoration(
            color: active
                ? color.withValues(alpha: 0.16)
                : p.surfaceAlt,
            borderRadius: BorderRadius.circular(15),
            border: Border.all(
              color: active ? color.withValues(alpha: 0.5) : p.border,
            ),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              Container(
                width: 7,
                height: 7,
                decoration: BoxDecoration(color: color, shape: BoxShape.circle),
              ),
              const SizedBox(width: 5),
              Text(
                label,
                style: TextStyle(
                  fontSize: 12,
                  color: active ? color : p.textSub,
                  fontWeight: active ? FontWeight.w600 : FontWeight.w400,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// 归档区：底部一行，展开后是紧凑列表（0.7.3）。
class ArchiveSection extends StatelessWidget {
  const ArchiveSection({
    super.key,
    required this.p,
    required this.items,
    required this.open,
    required this.onToggle,
    required this.onRestore,
    required this.onDelete,
    required this.onUnarchive,
    this.autoArchive = true,
    this.onToggleAuto,
  });

  final AppPalette p;
  final List<BrowserWindow> items;
  final bool open;
  final VoidCallback onToggle;
  final VoidCallback onRestore;
  final VoidCallback onDelete;
  final void Function(String id) onUnarchive;
  final bool autoArchive;
  final void Function(bool enabled)? onToggleAuto;

  @override
  Widget build(BuildContext context) {
    if (items.isEmpty) return const SizedBox.shrink();
    return Container(
      decoration: BoxDecoration(
        color: p.surfaceAlt,
        border: Border(top: BorderSide(color: p.border)),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          InkWell(
            onTap: onToggle,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(14, 10, 10, 10),
              child: Row(
                children: <Widget>[
                  Icon(Icons.inventory_2_outlined,
                      size: 16, color: p.textFaint),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      archiveSummary(items.length),
                      style: TextStyle(fontSize: 12.5, color: p.textSub),
                    ),
                  ),
                  Icon(
                    open ? Icons.expand_more : Icons.chevron_right,
                    size: 18,
                    color: p.textFaint,
                  ),
                ],
              ),
            ),
          ),
          if (open) ...<Widget>[
            Row(
              children: <Widget>[
                const Spacer(),
                TextButton(
                  onPressed: onRestore,
                  child: const Text('全部恢复', style: TextStyle(fontSize: 12)),
                ),
                TextButton(
                  onPressed: onDelete,
                  child: Text('删除全部',
                      style: TextStyle(fontSize: 12, color: p.textFaint)),
                ),
                const SizedBox(width: 6),
              ],
            ),
            ConstrainedBox(
              constraints: const BoxConstraints(maxHeight: 220),
              child: ListView.builder(
                shrinkWrap: true,
                padding: const EdgeInsets.fromLTRB(8, 0, 8, 10),
                itemCount: items.length,
                itemBuilder: (context, i) {
                  final w = items[i];
                  final host = w.url == null
                      ? ''
                      : (Uri.tryParse(w.url!)?.host ?? '');
                  return InkWell(
                    onTap: () => onUnarchive(w.id),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(
                          horizontal: 6, vertical: 8),
                      child: Row(
                        children: <Widget>[
                          Icon(Icons.tab, size: 15, color: p.textFaint),
                          const SizedBox(width: 8),
                          Expanded(
                            child: Text(
                              w.displayTitle,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(fontSize: 12.5, color: p.textSub),
                            ),
                          ),
                          const SizedBox(width: 8),
                          Text(
                            host.isEmpty ? '首页' : host,
                            style: TextStyle(fontSize: 11, color: p.textDisabled),
                          ),
                          const SizedBox(width: 6),
                          Icon(Icons.restore, size: 15, color: p.accent),
                        ],
                      ),
                    ),
                  );
                },
              ),
            ),
          ],
        ],
      ),
    );
  }
}

/// 卡片右上角的「更多」：移到分组 / 收进归档（0.7.3）。
class _CardMenu extends StatelessWidget {
  const _CardMenu({
    required this.p,
    required this.window,
    required this.groups,
    this.onSetGroup,
    this.onArchive,
    this.onAddGroup,
  });

  final AppPalette p;
  final BrowserWindow window;
  final List<TabGroup> groups;
  final void Function(String? groupId)? onSetGroup;
  final VoidCallback? onArchive;
  final String? Function(String name)? onAddGroup;

  Future<void> _open(BuildContext context) async {
    final anchor = context;
    final action = await showModalBottomSheet<String>(
      context: context,
      backgroundColor: p.surface,
      showDragHandle: true,
      builder: (ctx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            Padding(
              padding: const EdgeInsets.fromLTRB(18, 0, 12, 8),
              child: Row(
                children: <Widget>[
                  Expanded(
                    child: Text(
                      window.displayTitle,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 14, color: p.text),
                    ),
                  ),
                ],
              ),
            ),
            for (final g in groups)
              ListTile(
                dense: true,
                leading: Container(
                  width: 12,
                  height: 12,
                  decoration: BoxDecoration(
                    color: Color(g.color),
                    shape: BoxShape.circle,
                  ),
                ),
                title: Text('移到「${g.name}」',
                    style: TextStyle(fontSize: 13, color: p.text)),
                trailing: window.groupId == g.id
                    ? Icon(Icons.check, size: 16, color: p.accent)
                    : null,
                onTap: () => Navigator.of(ctx).pop('g:${g.id}'),
              ),
            ListTile(
              dense: true,
              leading: Icon(Icons.add, size: 18, color: p.accent),
              title: Text('新建分组并移入',
                  style: TextStyle(fontSize: 13, color: p.text)),
              onTap: () => Navigator.of(ctx).pop('new'),
            ),
            if (window.hasGroup)
              ListTile(
                dense: true,
                leading: Icon(Icons.remove_circle_outline,
                    size: 18, color: p.textFaint),
                title: Text('移出分组',
                    style: TextStyle(fontSize: 13, color: p.textSub)),
                onTap: () => Navigator.of(ctx).pop('g:'),
              ),
            if (onArchive != null)
              ListTile(
                dense: true,
                leading: Icon(Icons.inventory_2_outlined,
                    size: 18, color: p.textFaint),
                title: Text('收进归档',
                    style: TextStyle(fontSize: 13, color: p.textSub)),
                onTap: () => Navigator.of(ctx).pop('archive'),
              ),
            const SizedBox(height: 8),
          ],
        ),
      ),
    );
    if (action == null) return;
    if (action == 'archive') {
      onArchive?.call();
      return;
    }
    if (action == 'new') {
      // 弹第二个对话框前先确认这个卡片还在树上
      if (!anchor.mounted) return;
      final ctrl = TextEditingController();
      final name = await showDialog<String>(
        context: anchor,
        builder: (dctx) => AlertDialog(
          title: const Text('新建分组', style: TextStyle(fontSize: 16)),
          content: TextField(controller: ctrl, autofocus: true),
          actions: <Widget>[
            TextButton(
              onPressed: () => Navigator.of(dctx).pop(),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () => Navigator.of(dctx).pop(ctrl.text),
              child: const Text('确定'),
            ),
          ],
        ),
      );
      ctrl.dispose();
      final trimmed = name?.trim();
      if (trimmed == null || trimmed.isEmpty) return;
      final gid = onAddGroup?.call(trimmed);
      if (gid != null) onSetGroup?.call(gid);
      return;
    }
    if (action.startsWith('g:')) {
      final gid = action.substring(2);
      onSetGroup?.call(gid.isEmpty ? null : gid);
    }
  }

  @override
  Widget build(BuildContext context) {
    return InkWell(
      customBorder: const CircleBorder(),
      onTap: () => _open(context),
      child: Padding(
        padding: const EdgeInsets.all(5),
        child: Icon(Icons.more_horiz, size: 15, color: p.textFaint),
      ),
    );
  }
}
