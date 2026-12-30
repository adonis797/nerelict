/// 嗅探结果面板（0.8.0 抽出）。
///
/// 0.7.x 时这份完整面板（搜索 / 分类 / 浮层筛选 / 疑似广告折叠 / 批量下载 /
/// 跨域候选）只在主界面的 `browser_tab.dart` 里，标签页用的是一份简化版。
/// 0.8.0 主界面变成标签后，两处共用这一份，标签页不再能力残缺。
library;

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../models/player_request.dart' show PlayerMode;
import '../models/sniffed_media.dart';
import '../services/click_sniff.dart';
import '../services/download_notify.dart';
import '../services/app_log.dart';
import '../services/log_fingerprint.dart';
import '../services/sniff_store.dart';
import '../services/sniff_verdict.dart';

import '../state/app_state.dart';
import 'app_theme.dart';
import 'variant_picker.dart';

enum SniffGroup {
  stream('视频 / M3U8'),
  audio('音频'),
  segments('分片');

  const SniffGroup(this.label);
  final String label;
}

SniffGroup _groupOf(SniffedMedia media) {
  if (media.kind == MediaKind.segmentGroup) return SniffGroup.segments;
  if (isAudioResource(media)) return SniffGroup.audio;
  return SniffGroup.stream;
}

/// 顶部筛选范围：默认只列非广告，广告 / 主要视频各有专属范围。
enum _SniffScope { regular, main, ads }

/// 固定高度的嗅探结果面板：搜索 + 分类筛选 + 批量下载。
///
/// 之前是自由拖动的 DraggableScrollableSheet，高度每次都不一样；
/// 现在固定 82% 高度，头部的搜索与筛选常驻，列表只负责滚动。

/// 下载候选用与播放相同的选择器：优先带精确自定义鉴权头的同组清单候选。
/// 日志只输出 URL 尾段 / 来源 / 头指纹，不写头值。
({SniffedMedia item, SniffPlaybackCandidate candidate}) _pickDownloadCandidate(
  SniffStore store,
  SniffedMedia media,
  String where,
) {
  final picked = store.preferredPlaybackFor(media);
  final item = picked?.item ?? media;
  final candidate = picked?.candidate ?? item.pickPlaybackSource();
  logD(
    'Download',
    'pick[$where] host=${Uri.tryParse(candidate.url)?.host ?? ""} '
        'tail=${candidate.tail} from=${candidate.source} '
        'headers=${describeHeadersForLog(candidate.headers)} '
        'origins=${item.headersByOriginFor(candidate.url).entries.map((e) => '${Uri.tryParse(e.key)?.host ?? e.key}:${describeHeadersForLog(e.value)}').join(' | ')} '
        'candidates=${item.debugCandidateSummary()}'
        '${identical(item, media) ? "" : " crossItem=1"}',
  );
  return (item: item, candidate: candidate);
}

void downloadFromMedia(BuildContext context, AppState state, SniffStore store,
    SniffedMedia media) {
  final pick = _pickDownloadCandidate(store, media, 'sheet');
  final item = pick.item;
  final candidate = pick.candidate;
  // 优先用网页标题命名，URL 尾段通常是一串编号
  final pageTitle = media.pageTitle.trim();
  final title = (pageTitle.isNotEmpty && !pageTitle.startsWith('http'))
      ? pageTitle
      : media.suggestedName;

  state.selectResource(media.id);
  // 交给选流流程：多档清晰度会先让用户挑，单档 / 分片组则直接入队
  unawaited(startDownloadWithChoice(
    context,
    state,
    url: candidate.url,
    title: title,
    referer: item.pageUrl.isNotEmpty
        ? item.pageUrl
        : (media.pageUrl.isEmpty ? null : media.pageUrl),
    segments: media.needsSegmentDownload ? media.segmentUrls : null,
    headers: candidate.headers,
    headersByOrigin: item.headersByOriginFor(candidate.url),
    credentialsByOrigin: item.credentialsByOriginFor(candidate.url),
    doneHint: media.needsSegmentDownload
        ? '已将 ${media.segmentCount} 个分片加入下载'
        : '已加入下载队列',
  ));
}

/// 由 ⋮ 菜单的“嗅探资源”打开（0.9.14 起地址栏不再有 ⚡ 角标）。
///
/// 底部横幅已移除，这里展示全部聚合结果；面板默认占 82% 并上拖到 95%，
/// 头部可在 82% / 95% 间切换；点条目打开操作面板，长按进入多选。
/// [onOpenPage] 用于打开跨域 iframe 播放器地址，继续在那一页里嗅探。
Future<void> showSniffedSheet(
  BuildContext pageContext,
  AppState state,
  SniffStore store,
  Future<void> Function(SniffedMedia media) onPlay, {
  required void Function(String url) onOpenPage,
  required Future<void> Function() onResniff,
  required Listenable ticker,
  required void Function(List<SniffedMedia> items) onPlayAll,
}) {
  final p = paletteOf(pageContext);

  // 播放器浮层始终置顶，会盖住底部弹窗：临时收成迷你小窗，不打断播放。
  final previousMode = state.playerMode;
  final hasPlayer = state.player != null;
  if (hasPlayer) state.setPlayerMode(PlayerMode.mini);
  var expanded = false;

  return showModalBottomSheet<void>(
    context: pageContext,
    backgroundColor: p.surface,
    showDragHandle: true,
    isScrollControlled: true,
    shape: RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(
        top: Radius.circular(p.isCyber ? 4 : 18),
      ),
      side: p.isCyber
          ? BorderSide(color: p.accent.withValues(alpha: 0.45))
          : BorderSide.none,
    ),
    builder: (sheetContext) => StatefulBuilder(
      builder: (context, setSheetState) => FractionallySizedBox(
        heightFactor: expanded ? 0.95 : 0.82,
        child: SniffSheet(
          pageContext: pageContext,
          state: state,
          store: store,
          onPlay: onPlay,
          onOpenPage: onOpenPage,
          hasPlayer: hasPlayer,
          onResniff: onResniff,
          ticker: ticker,
          onPlayAll: onPlayAll,
          expanded: expanded,
          onToggleExpanded: () => setSheetState(() {
            expanded = !expanded;
          }),
        ),
      ),
    ),
  ).whenComplete(() {
    if (hasPlayer && state.player != null) {
      state.setPlayerMode(previousMode);
    }
  });
}

/// 嗅探资源分类：只用于面板分组与筛选，不改变聚合逻辑。
class SniffSheet extends StatefulWidget {
  const SniffSheet({
    super.key,
    required this.pageContext,
    required this.state,
    required this.store,
    required this.onPlay,
    required this.onOpenPage,
    required this.hasPlayer,
    required this.onResniff,
    required this.ticker,
    required this.onPlayAll,
    this.expanded = false,
    this.onToggleExpanded,
  });

  final BuildContext pageContext;
  final AppState state;

  /// 这份面板要展示的嗅探结果（0.8.3）。
  ///
  /// 以前读 `state.sniffed`——那是“活动会话”的 store，而活动会话曾经永远停在
  /// 第一个建 WebView 的标签上，于是切标签后列表串台。现在由打开面板的一方
  /// 直接把当前标签的 store 递进来，数据与“我打开的是哪个标签”强绑定。
  final SniffStore store;
  final Future<void> Function(SniffedMedia media) onPlay;
  final void Function(String url) onOpenPage;
  final bool hasPlayer;

  /// “播放全部”（0.9.3）：按当前筛选顺序建一条播放队列，交给宿主开播。
  final void Function(List<SniffedMedia> items) onPlayAll;

  /// “重新嗅探”：重置点击捕获 + 全量重扫（0.8.5）。由宿主提供，面板只负责触发。
  final Future<void> Function() onResniff;

  /// 嗅探结果存在每个标签自己的 `SniffStore` 里，变化只通知到宿主，
  /// `AppState` 不知道——只监听 `state` 的话面板开着时列表不会动。
  /// 宿主在会话变化时 tick 这个 `Listenable`，面板跟着一起听。
  final Listenable ticker;

  /// 是否处于 95% 全屏态（0.9.15）；由 `showSniffedSheet` 的高度控制传入。
  final bool expanded;
  final VoidCallback? onToggleExpanded;

  @override
  State<SniffSheet> createState() => SniffSheetState();
}

class SniffSheetState extends State<SniffSheet> {
  final TextEditingController _search = TextEditingController();
  String _query = '';

  /// 结果在 `SniffStore`（会话里），生命在宿主里——两边都要听（0.8.5）。
  /// 只监听 `widget.state` 的话，页面继续嗅到资源时列表不会动。
  late final Listenable _listen =
      Listenable.merge(<Listenable>[widget.state, widget.ticker]);

  /// 正在重扫：按钮转圈并挡住连点
  bool _resniffing = false;
  SniffGroup? _group;

  /// 只看“点击后浮层播放”的捕获结果
  bool _overlayOnly = false;

  /// 当前筛选范围：默认只列非广告，疑似广告默认折叠。
  _SniffScope _scope = _SniffScope.regular;

  /// 跨域播放器提示默认收成一行，点开才看候选（0.9.15）。
  bool _hintsExpanded = false;

  /// 多选中的条目 id；非空时列表进入多选态（0.9.15）。
  final Set<String> _selected = <String>{};

  @override
  void dispose() {
    _search.dispose();
    super.dispose();
  }

  bool _matchesScope(SniffVerdict verdict) => switch (_scope) {
        _SniffScope.regular => !verdict.isAd,
        _SniffScope.main => verdict.isMainVideo,
        _SniffScope.ads => verdict.isAd,
      };

  void _selectScope(_SniffScope scope) {
    setState(() {
      _scope = scope;
      // 换范围同时清掉分组 / 浮层筛选，避免旧条件组合出无路可退的空态。
      _group = null;
      _overlayOnly = false;
      _selected.clear();
    });
  }

  void _toggleSelection(String id) {
    setState(() {
      if (!_selected.remove(id)) _selected.add(id);
    });
  }

  Future<void> _copyAddresses(
    List<SniffedMedia> items, {
    bool exitSelection = false,
  }) async {
    if (items.isEmpty) return;
    await Clipboard.setData(
      ClipboardData(text: items.map((m) => m.url).join('\n')),
    );
    if (!mounted) return;
    if (exitSelection) setState(_selected.clear);
    widget.state.showToast(
      items.length == 1 ? '已复制资源地址' : '已复制 ${items.length} 个资源地址',
    );
  }

  Future<void> _onTileTap(
    BuildContext context,
    AppPalette p,
    SniffedMedia media,
    SniffVerdict verdict,
    bool selecting,
  ) async {
    if (selecting) {
      _toggleSelection(media.id);
      return;
    }
    final action = await showSniffMediaActions(
      context: context,
      palette: p,
      media: media,
      verdict: verdict,
    );
    if (!mounted || action == null) return;
    switch (action) {
      case SniffMediaAction.play:
        Navigator.of(this.context).pop();
        widget.onPlay(media);
        break;
      case SniffMediaAction.download:
        Navigator.of(this.context).pop();
        if (!widget.pageContext.mounted) return;
        downloadFromMedia(
            widget.pageContext, widget.state, widget.store, media);
        break;
      case SniffMediaAction.copy:
        await _copyAddresses(<SniffedMedia>[media]);
        break;
    }
  }

  void _clearSniffed() {
    if (_selected.isNotEmpty) setState(_selected.clear);
    widget.state.clearSniffed();
  }

  List<SniffedMedia> _visible(
    List<SniffedMedia> all,
    SniffReport report,
  ) {
    final q = _query.trim().toLowerCase();
    return all.where((m) {
      final verdict = report.verdictFor(m);
      if (!_matchesScope(verdict)) return false;
      if (_overlayOnly && !m.overlayPlay) return false;
      if (_group != null && _groupOf(m) != _group) return false;
      if (q.isEmpty) return true;
      return verdict.label.toLowerCase().contains(q) ||
          verdict.reason.toLowerCase().contains(q) ||
          m.label.toLowerCase().contains(q) ||
          m.url.toLowerCase().contains(q) ||
          m.kindLabel.toLowerCase().contains(q) ||
          m.captureNote.toLowerCase().contains(q);
    }).toList();
  }

  /// 播放全部：按当前可见（含筛选）的顺序交给宿主建队，然后收起面板——
  /// 播放器是浮层，面板不关就看不见画面。
  void _playAll(List<SniffedMedia> items) {
    if (items.isEmpty) {
      widget.state.showToast('没有可播放的条目');
      return;
    }
    widget.onPlayAll(items);
    Navigator.of(context).pop();
  }

  /// 重新嗅探：宿主负责重置点击捕获 + 全量重扫，这里只挡连点、管转圈。
  Future<void> _resniff() async {
    if (_resniffing) return;
    setState(() => _resniffing = true);
    try {
      await widget.onResniff();
    } finally {
      if (mounted) setState(() => _resniffing = false);
    }
  }

  void _downloadAll(List<SniffedMedia> items) {
    for (final m in items) {
      final pick = _pickDownloadCandidate(widget.store, m, 'batch');
      final item = pick.item;
      final candidate = pick.candidate;
      final pageTitle = m.pageTitle.trim();
      final title = (pageTitle.isNotEmpty && !pageTitle.startsWith('http'))
          ? pageTitle
          : m.suggestedName;
      widget.state.startDownload(
        url: candidate.url,
        title: title,
        referer: item.pageUrl.isNotEmpty
            ? item.pageUrl
            : (m.pageUrl.isEmpty ? null : m.pageUrl),
        segments: m.needsSegmentDownload ? m.segmentUrls : null,
        headers: candidate.headers,
        headersByOrigin: item.headersByOriginFor(candidate.url),
        credentialsByOrigin: item.credentialsByOriginFor(candidate.url),
      );
    }
    Navigator.of(context).pop();
    // 0.9.0：批量下载是“做完就离开现场”的动作，给一个回下载页的出口
    widget.state.showToast(
      '已加入 ${items.length} 个下载任务',
      actionLabel: '查看任务',
      onAction: DownloadNotify.instance.onOpenDownloads,
    );
  }

  /// 多选底栏（0.9.15）：复制 / 下载都只作用于已选项。
  Widget _selectionBar(AppPalette p, List<SniffedMedia> items) {
    return Container(
      decoration: BoxDecoration(
        color: p.surfaceAlt,
        border: Border(top: BorderSide(color: p.border)),
      ),
      padding: const EdgeInsets.fromLTRB(16, 4, 8, 8),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Row(
            children: <Widget>[
              Expanded(
                child: Text(
                  '已选 ${items.length} 项',
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                    color: p.textSub,
                  ),
                ),
              ),
              IconButton(
                tooltip: '退出多选',
                visualDensity: VisualDensity.compact,
                padding: EdgeInsets.zero,
                constraints:
                    const BoxConstraints.tightFor(width: 36, height: 36),
                icon: Icon(Icons.close, size: 18, color: p.textFaint),
                onPressed: () => setState(_selected.clear),
              ),
            ],
          ),
          Wrap(
            alignment: WrapAlignment.end,
            spacing: 8,
            runSpacing: 4,
            children: <Widget>[
              OutlinedButton.icon(
                onPressed: () => _copyAddresses(items, exitSelection: true),
                icon: const Icon(Icons.copy_rounded, size: 16),
                label: const Text('复制所选'),
                style: OutlinedButton.styleFrom(
                  foregroundColor: p.accent,
                  visualDensity: VisualDensity.compact,
                  padding:
                      const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
                  minimumSize: const Size(0, 36),
                ),
              ),
              FilledButton.tonalIcon(
                onPressed: () => _downloadAll(items),
                icon: const Icon(Icons.download_outlined, size: 16),
                label: const Text('下载所选'),
                style: FilledButton.styleFrom(
                  visualDensity: VisualDensity.compact,
                  padding:
                      const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
                  minimumSize: const Size(0, 36),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final p = paletteOf(context);
    return ListenableBuilder(
      listenable: _listen,
      builder: (context, _) {
        final all = widget.store.items;
        final report = buildSniffReport(all);
        final items = _visible(all, report);
        final scoped = all
            .where((m) => _matchesScope(report.verdictFor(m)))
            .toList(growable: false);
        final hints = widget.store.hints;
        final overlayCount = scoped.where((m) => m.overlayPlay).length;
        final counts = <SniffGroup, int>{
          for (final g in SniffGroup.values)
            g: scoped.where((m) => _groupOf(m) == g).length,
        };
        final groups =
            SniffGroup.values.where((g) => (counts[g] ?? 0) > 0).toList();
        final selectedItems =
            all.where((m) => _selected.contains(m.id)).toList(growable: false);
        final selecting = selectedItems.isNotEmpty;

        return SafeArea(
          top: false,
          child: Column(
            children: <Widget>[
              _header(p, all, items, report),
              if (all.isNotEmpty)
                _toolbar(
                  p,
                  groups,
                  counts,
                  report,
                  overlayCount,
                ),
              Expanded(
                child: Column(
                  children: <Widget>[
                    if (hints.isNotEmpty) _hintCard(p, hints),
                    Expanded(
                      child: all.isEmpty
                          ? _emptyState(p)
                          : items.isEmpty
                              ? _filteredEmpty(p, report)
                              : ListView.separated(
                                  padding: EdgeInsets.only(
                                      bottom: widget.hasPlayer ? 140 : 20),
                                  itemCount: items.length,
                                  separatorBuilder: (_, __) =>
                                      Divider(height: 1, color: p.border),
                                  itemBuilder: (context, i) => _tile(
                                    context,
                                    p,
                                    items[i],
                                    report.verdictFor(items[i]),
                                    selecting,
                                  ),
                                ),
                    ),
                  ],
                ),
              ),
              if (selecting) _selectionBar(p, selectedItems),
            ],
          ),
        );
      },
    );
  }

  Widget _emptyState(AppPalette p) {
    return Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.symmetric(horizontal: 32),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            Icon(Icons.radar_outlined, size: 40, color: p.textDisabled),
            const SizedBox(height: 12),
            Text(
              '还没有嗅探到视频资源',
              style: TextStyle(fontSize: 13, color: p.textFaint),
            ),
            const SizedBox(height: 4),
            Text(
              '先点一下页面里的视频封面，或在这里重新嗅探一次',
              textAlign: TextAlign.center,
              style: TextStyle(fontSize: 11.5, color: p.textDisabled),
            ),
            const SizedBox(height: 12),
            TextButton.icon(
              onPressed: _resniffing ? null : _resniff,
              icon: _resniffing
                  ? const SizedBox(
                      width: 14,
                      height: 14,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : const Icon(Icons.refresh, size: 16),
              label: Text(_resniffing ? '正在重新嗅探' : '重新嗅探'),
            ),
          ],
        ),
      ),
    );
  }

  Widget _filteredEmpty(AppPalette p, SniffReport report) {
    final onlyAdsHidden = _scope == _SniffScope.regular &&
        report.regularCount == 0 &&
        report.adCount > 0;
    final message = onlyAdsHidden
        ? '没有发现主要视频，只嗅探到 ${report.adCount} 个疑似广告，点“疑似广告”可查看'
        : (_overlayOnly ? '还没有捕获到浮层播放的视频' : '没有符合当前筛选条件的资源');
    final resettable = _scope != _SniffScope.regular ||
        _group != null ||
        _overlayOnly ||
        _query.isNotEmpty;
    return Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.symmetric(horizontal: 32),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            Text(
              message,
              textAlign: TextAlign.center,
              style: TextStyle(fontSize: 12.5, color: p.textFaint),
            ),
            if (onlyAdsHidden) ...<Widget>[
              const SizedBox(height: 6),
              TextButton.icon(
                onPressed: () => _selectScope(_SniffScope.ads),
                icon: const Icon(Icons.report_gmailerrorred, size: 16),
                label: Text('查看疑似广告 ${report.adCount}'),
              ),
            ],
            if (resettable && !onlyAdsHidden) ...<Widget>[
              const SizedBox(height: 6),
              TextButton(
                onPressed: _resetFilters,
                child: const Text('清除筛选'),
              ),
            ],
          ],
        ),
      ),
    );
  }

  void _resetFilters() {
    _search.clear();
    setState(() {
      _query = '';
      _group = null;
      _overlayOnly = false;
      _scope = _SniffScope.regular;
      _selected.clear();
    });
  }

  String _summaryText(SniffReport report) {
    final parts = <String>[
      if (report.mainCount > 0) '主要视频 ${report.mainCount}' else '未确认主要视频',
      if (report.candidateCount > 0) '视频候选 ${report.candidateCount}',
      if (report.adCount > 0) '疑似广告 ${report.adCount}',
      if (report.otherCount > 0) '其他 ${report.otherCount}',
    ];
    return parts.join(' · ');
  }

  Widget _header(
    AppPalette p,
    List<SniffedMedia> all,
    List<SniffedMedia> items,
    SniffReport report,
  ) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 8, 8, 4),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Row(
            children: <Widget>[
              Icon(Icons.bolt, color: p.accent, size: 19),
              const SizedBox(width: 7),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Text(
                      all.isEmpty ? '嗅探资源' : '共 ${all.length} 个资源',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 15,
                        fontWeight: FontWeight.w600,
                        color: p.text,
                      ),
                    ),
                    if (all.isNotEmpty) ...<Widget>[
                      const SizedBox(height: 2),
                      Text(
                        _summaryText(report),
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(fontSize: 10.5, color: p.textFaint),
                      ),
                    ],
                  ],
                ),
              ),
              if (all.isNotEmpty) ...<Widget>[
                IconButton(
                  tooltip: _resniffing ? '正在重新嗅探' : '重新嗅探（同时重置点击捕获）',
                  visualDensity: VisualDensity.compact,
                  padding: EdgeInsets.zero,
                  constraints:
                      const BoxConstraints.tightFor(width: 36, height: 36),
                  icon: _resniffing
                      ? SizedBox(
                          width: 16,
                          height: 16,
                          child: CircularProgressIndicator(
                            strokeWidth: 2,
                            valueColor: AlwaysStoppedAnimation<Color>(p.accent),
                          ),
                        )
                      : Icon(Icons.refresh, size: 18, color: p.accent),
                  onPressed: _resniffing ? null : _resniff,
                ),
                if (widget.onToggleExpanded != null)
                  IconButton(
                    tooltip: widget.expanded ? '恢复默认高度' : '展开到全屏',
                    visualDensity: VisualDensity.compact,
                    padding: EdgeInsets.zero,
                    constraints:
                        const BoxConstraints.tightFor(width: 36, height: 36),
                    icon: Icon(
                      widget.expanded
                          ? Icons.close_fullscreen_rounded
                          : Icons.open_in_full_rounded,
                      size: 17,
                      color: p.textFaint,
                    ),
                    onPressed: widget.onToggleExpanded,
                  ),
                IconButton(
                  tooltip: '清空嗅探结果',
                  visualDensity: VisualDensity.compact,
                  padding: EdgeInsets.zero,
                  constraints:
                      const BoxConstraints.tightFor(width: 36, height: 36),
                  icon:
                      Icon(Icons.delete_outline, size: 18, color: p.textFaint),
                  onPressed: _clearSniffed,
                ),
              ],
            ],
          ),
          if (items.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(top: 6, right: 4),
              child: Wrap(
                alignment: WrapAlignment.end,
                spacing: 8,
                runSpacing: 6,
                children: <Widget>[
                  FilledButton.tonalIcon(
                    onPressed: () => _downloadAll(items),
                    icon: const Icon(Icons.download, size: 16),
                    label: Text('全部下载 ${items.length}'),
                    style: FilledButton.styleFrom(
                      visualDensity: VisualDensity.compact,
                      padding: const EdgeInsets.symmetric(
                          horizontal: 12, vertical: 8),
                      minimumSize: const Size(0, 38),
                    ),
                  ),
                  // 0.9.3：一次把当前筛选结果按顺序播完
                  OutlinedButton.icon(
                    onPressed: () => _playAll(items),
                    icon: const Icon(Icons.playlist_play, size: 18),
                    label: Text('播放全部 ${items.length} 个'),
                    style: OutlinedButton.styleFrom(
                      foregroundColor: p.accent,
                      visualDensity: VisualDensity.compact,
                      padding: const EdgeInsets.symmetric(
                          horizontal: 12, vertical: 8),
                      minimumSize: const Size(0, 38),
                    ),
                  ),
                ],
              ),
            ),
        ],
      ),
    );
  }

  Widget _toolbar(
    AppPalette p,
    List<SniffGroup> groups,
    Map<SniffGroup, int> counts,
    SniffReport report,
    int overlayCount,
  ) {
    return Column(
      children: <Widget>[
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 6),
          child: Container(
            height: 36,
            padding: const EdgeInsets.symmetric(horizontal: 11),
            decoration: BoxDecoration(
              color: p.surfaceAlt,
              borderRadius: BorderRadius.circular(p.isCyber ? 3 : 18),
              border: Border.all(color: p.border),
            ),
            child: Row(
              children: <Widget>[
                Icon(Icons.search, size: 16, color: p.textFaint),
                const SizedBox(width: 7),
                Expanded(
                  child: TextField(
                    controller: _search,
                    onChanged: (v) => setState(() {
                      _query = v;
                      _selected.clear();
                    }),
                    style: TextStyle(fontSize: 12.5, color: p.text),
                    decoration: InputDecoration(
                      isDense: true,
                      border: InputBorder.none,
                      hintText: '搜索资源名称或地址',
                      hintStyle: TextStyle(fontSize: 12, color: p.textDisabled),
                    ),
                  ),
                ),
                if (_query.isNotEmpty)
                  InkWell(
                    onTap: () {
                      _search.clear();
                      setState(() {
                        _query = '';
                        _selected.clear();
                      });
                    },
                    child: Icon(Icons.cancel, size: 14, color: p.textDisabled),
                  ),
              ],
            ),
          ),
        ),
        SizedBox(
          height: 36,
          child: ListView(
            scrollDirection: Axis.horizontal,
            padding: const EdgeInsets.symmetric(horizontal: 16),
            children: <Widget>[
              _chip(p, '全部', report.regularCount, _scope == _SniffScope.regular,
                  () => _selectScope(_SniffScope.regular)),
              if (report.mainCount > 0)
                _chip(
                  p,
                  '主要视频',
                  report.mainCount,
                  _scope == _SniffScope.main,
                  () => _selectScope(_SniffScope.main),
                  icon: Icons.play_circle_outline,
                ),
              if (report.adCount > 0)
                _chip(
                  p,
                  '疑似广告',
                  report.adCount,
                  _scope == _SniffScope.ads,
                  () => _selectScope(_SniffScope.ads),
                  icon: Icons.report_gmailerrorred,
                ),
              for (final g in groups)
                _chip(
                    p,
                    g.label,
                    counts[g] ?? 0,
                    _group == g,
                    () => setState(() {
                          _group = _group == g ? null : g;
                          _selected.clear();
                        })),
              if (overlayCount > 0)
                _chip(
                  p,
                  '浮层捕获',
                  overlayCount,
                  _overlayOnly,
                  () => setState(() {
                    _overlayOnly = !_overlayOnly;
                    _selected.clear();
                  }),
                  icon: Icons.picture_in_picture_alt,
                ),
            ],
          ),
        ),
        const SizedBox(height: 4),
      ],
    );
  }

  Widget _chip(
    AppPalette p,
    String label,
    int count,
    bool active,
    VoidCallback onTap, {
    IconData? icon,
  }) {
    return Padding(
      padding: const EdgeInsets.only(right: 8),
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(14),
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 150),
          padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 5),
          decoration: BoxDecoration(
            color: active ? p.accent.withValues(alpha: 0.16) : p.surfaceAlt,
            borderRadius: BorderRadius.circular(14),
            border: Border.all(
              color: active ? p.accent.withValues(alpha: 0.55) : p.border,
            ),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              if (icon != null) ...[
                Icon(icon, size: 12, color: active ? p.accent : p.textFaint),
                const SizedBox(width: 4),
              ],
              Text(
                label,
                style: TextStyle(
                  fontSize: 11.5,
                  fontWeight: active ? FontWeight.w700 : FontWeight.w500,
                  color: active ? p.accent : p.textSub,
                ),
              ),
              const SizedBox(width: 5),
              Text(
                '$count',
                style: TextStyle(
                  fontSize: 10,
                  color: active ? p.accent : p.textDisabled,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  /// 跨域 iframe 播放器：拿不到里面的视频地址，只能提供“打开它继续嗅探”。
  Widget _hintCard(AppPalette p, List<ClickSniffEvent> hints) {
    return Container(
      margin: const EdgeInsets.fromLTRB(16, 0, 16, 8),
      decoration: BoxDecoration(
        color: p.surfaceAlt,
        borderRadius: BorderRadius.circular(p.isCyber ? 3 : 10),
        border: Border.all(color: p.border),
      ),
      clipBehavior: Clip.antiAlias,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          InkWell(
            onTap: () => setState(() => _hintsExpanded = !_hintsExpanded),
            child: Padding(
              padding: const EdgeInsets.fromLTRB(12, 9, 8, 9),
              child: Row(
                children: <Widget>[
                  Icon(Icons.open_in_new, size: 14, color: p.accent),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      '跨域播放器 ${hints.length} 个',
                      style: TextStyle(fontSize: 11.5, color: p.textSub),
                    ),
                  ),
                  Text(
                    _hintsExpanded ? '收起' : '展开',
                    style: TextStyle(fontSize: 10.5, color: p.textFaint),
                  ),
                  const SizedBox(width: 2),
                  Icon(
                    _hintsExpanded ? Icons.expand_less : Icons.expand_more,
                    size: 18,
                    color: p.textFaint,
                  ),
                ],
              ),
            ),
          ),
          if (_hintsExpanded)
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 0, 12, 6),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Text(
                    '打开后可在那一页继续嗅探',
                    style: TextStyle(fontSize: 10.5, color: p.textFaint),
                  ),
                  for (final h in hints.take(3))
                    InkWell(
                      onTap: () {
                        Navigator.of(context).pop();
                        widget.onOpenPage(h.url);
                      },
                      child: Padding(
                        padding: const EdgeInsets.symmetric(vertical: 5),
                        child: Row(
                          children: <Widget>[
                            Expanded(
                              child: Text(
                                h.url,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                    fontSize: 10.5, color: p.textFaint),
                              ),
                            ),
                            Icon(Icons.chevron_right,
                                size: 16, color: p.textDisabled),
                          ],
                        ),
                      ),
                    ),
                ],
              ),
            ),
        ],
      ),
    );
  }

  Widget _tile(
    BuildContext context,
    AppPalette p,
    SniffedMedia m,
    SniffVerdict verdict,
    bool selecting,
  ) {
    final agg = <String>[
      if (m.variantCount > 0) '${m.variantCount + 1} 个地址',
      if (m.segmentCount > 0) '${m.segmentCount} 个分片',
    ].join(' · ');
    // 判定依据放最前：窄屏下说明会被省略号截断，主要视频 / 广告必须第一眼看到。
    final meta = <String>[
      verdict.reason,
      if (m.clickLabel.isNotEmpty) m.clickLabel,
      if (m.clickHits > 1) '捕获 ${m.clickHits} 次',
      // 鉴权头只在内存里、不落盘，这里只提示“带了头”，不暴露名字之外的内容
      if (m.requestHeaders.isNotEmpty) '已带鉴权头',
      m.kindLabel,
      m.source,
      if (agg.isNotEmpty) agg,
    ].where((e) => e.isNotEmpty).join(' · ');
    final roleColor = _sniffRoleColor(p, verdict.role);
    final selected = _selected.contains(m.id);
    return Material(
      color: selected ? p.accent.withValues(alpha: 0.09) : Colors.transparent,
      child: InkWell(
        onTap: () => _onTileTap(context, p, m, verdict, selecting),
        onLongPress: () => _toggleSelection(m.id),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 10, 10, 8),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Container(
                    width: 34,
                    height: 34,
                    alignment: Alignment.center,
                    decoration: BoxDecoration(
                      color: roleColor.withValues(alpha: 0.10),
                      borderRadius: BorderRadius.circular(p.isCyber ? 3 : 9),
                    ),
                    child: Icon(
                      verdict.isAd
                          ? Icons.report_gmailerrorred
                          : (m.overlayPlay
                              ? Icons.picture_in_picture_alt
                              : ((m.isPlayable || m.needsSegmentDownload)
                                  ? Icons.playlist_play
                                  : Icons.view_list_outlined)),
                      size: 19,
                      color: verdict.isAd ? p.textFaint : roleColor,
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: <Widget>[
                        Row(
                          children: <Widget>[
                            _SniffRoleBadge(palette: p, verdict: verdict),
                            const SizedBox(width: 6),
                            Expanded(
                              child: Text(
                                m.label,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(fontSize: 13, color: p.text),
                              ),
                            ),
                            if (selecting)
                              Padding(
                                padding: const EdgeInsets.only(left: 4),
                                child: Icon(
                                  selected
                                      ? Icons.check_circle_rounded
                                      : Icons.radio_button_unchecked,
                                  size: 18,
                                  color: selected ? p.accent : p.textDisabled,
                                ),
                              ),
                          ],
                        ),
                        const SizedBox(height: 4),
                        Text(
                          meta,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 11,
                            height: 1.35,
                            color: verdict.isMainVideo ? p.accent : p.textFaint,
                          ),
                        ),
                        const SizedBox(height: 2),
                        Text(
                          m.url,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(fontSize: 10, color: p.textDisabled),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
              if (!selecting) ...<Widget>[
                const SizedBox(height: 2),
                Row(
                  mainAxisAlignment: MainAxisAlignment.end,
                  children: <Widget>[
                    if (m.isPlayable || m.needsSegmentDownload)
                      Tooltip(
                        message: m.isPlayable ? '用 Nerelict 打开' : '用已嗅探的分片边下边播',
                        child: TextButton.icon(
                          onPressed: () {
                            Navigator.of(context).pop();
                            widget.onPlay(m);
                          },
                          icon: const Icon(Icons.play_arrow_rounded, size: 18),
                          label: Text(m.isPlayable ? '播放' : '边下边播'),
                          style: TextButton.styleFrom(
                            foregroundColor: p.accent,
                            visualDensity: VisualDensity.compact,
                            padding: const EdgeInsets.symmetric(
                                horizontal: 10, vertical: 6),
                            minimumSize: const Size(0, 36),
                            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                          ),
                        ),
                      ),
                    Tooltip(
                      message: '加入下载',
                      child: TextButton.icon(
                        onPressed: () {
                          Navigator.of(context).pop();
                          downloadFromMedia(widget.pageContext, widget.state,
                              widget.store, m);
                        },
                        icon: const Icon(Icons.download_outlined, size: 17),
                        label: const Text('下载'),
                        style: TextButton.styleFrom(
                          foregroundColor: p.accent,
                          visualDensity: VisualDensity.compact,
                          padding: const EdgeInsets.symmetric(
                              horizontal: 10, vertical: 6),
                          minimumSize: const Size(0, 36),
                          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                        ),
                      ),
                    ),
                  ],
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

Color _sniffRoleColor(AppPalette p, SniffRole role) => switch (role) {
      SniffRole.mainVideo => p.accent,
      SniffRole.candidate => p.textSub,
      SniffRole.ad => kDanger,
      SniffRole.auxiliary => p.textFaint,
    };

IconData _sniffRoleIcon(SniffRole role) => switch (role) {
      SniffRole.mainVideo => Icons.play_circle_outline,
      SniffRole.candidate => Icons.video_library_outlined,
      SniffRole.ad => Icons.report_gmailerrorred,
      SniffRole.auxiliary => Icons.audiotrack,
    };

class _SniffRoleBadge extends StatelessWidget {
  const _SniffRoleBadge({required this.palette, required this.verdict});

  final AppPalette palette;
  final SniffVerdict verdict;

  @override
  Widget build(BuildContext context) {
    final color = _sniffRoleColor(palette, verdict.role);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.13),
        borderRadius: BorderRadius.circular(palette.isCyber ? 2 : 5),
        border: Border.all(color: color.withValues(alpha: 0.45)),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          Icon(_sniffRoleIcon(verdict.role), size: 12, color: color),
          const SizedBox(width: 3),
          Text(
            verdict.label,
            style: TextStyle(
              fontSize: 10.5,
              height: 1.2,
              fontWeight: FontWeight.w700,
              color: color,
            ),
          ),
        ],
      ),
    );
  }
}

/// 嗅探条目操作面板的出口（0.9.15）。
enum SniffMediaAction { play, download, copy }

/// 点嗅探条目弹出的底部操作面板：看判定依据与完整地址，再播放 / 下载 / 复制。
Future<SniffMediaAction?> showSniffMediaActions({
  required BuildContext context,
  required AppPalette palette,
  required SniffedMedia media,
  required SniffVerdict verdict,
}) {
  final p = palette;
  final canPlay = media.isPlayable || media.needsSegmentDownload;
  final meta = <String>[
    media.kindLabel,
    media.source,
    if (media.variantCount > 0) '${media.variantCount + 1} 个地址',
    if (media.segmentCount > 0) '${media.segmentCount} 个分片',
    if (media.requestHeaders.isNotEmpty) '已带鉴权头',
  ].where((e) => e.isNotEmpty).join(' · ');
  return showModalBottomSheet<SniffMediaAction>(
    context: context,
    backgroundColor: p.surface,
    showDragHandle: true,
    isScrollControlled: true,
    shape: RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(
        top: Radius.circular(p.isCyber ? 4 : 18),
      ),
      side: p.isCyber
          ? BorderSide(color: p.accent.withValues(alpha: 0.45))
          : BorderSide.none,
    ),
    builder: (sheetContext) {
      void choose(SniffMediaAction action) =>
          Navigator.of(sheetContext).pop(action);
      return SafeArea(
        top: false,
        child: SingleChildScrollView(
          padding: const EdgeInsets.fromLTRB(20, 0, 20, 16),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              Row(
                children: <Widget>[
                  _SniffRoleBadge(palette: p, verdict: verdict),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      '资源操作',
                      style: TextStyle(
                        fontSize: 15,
                        fontWeight: FontWeight.w600,
                        color: p.text,
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              Text(
                media.label,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.w600,
                  color: p.text,
                ),
              ),
              const SizedBox(height: 6),
              Text(
                '判定依据：${verdict.reason}',
                style: TextStyle(
                  fontSize: 12,
                  height: 1.4,
                  color: verdict.isAd ? kDanger : p.textSub,
                ),
              ),
              if (meta.isNotEmpty) ...<Widget>[
                const SizedBox(height: 4),
                Text(
                  meta,
                  style: TextStyle(
                    fontSize: 10.5,
                    height: 1.35,
                    color: p.textFaint,
                  ),
                ),
              ],
              const SizedBox(height: 10),
              Container(
                padding:
                    const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                decoration: BoxDecoration(
                  color: p.surfaceAlt,
                  borderRadius: BorderRadius.circular(p.isCyber ? 4 : 10),
                  border: Border.all(color: p.border),
                ),
                child: SelectableText(
                  media.url,
                  style: TextStyle(
                    fontSize: 12,
                    color: p.textSub,
                    height: 1.45,
                  ),
                ),
              ),
              const SizedBox(height: 12),
              if (canPlay) ...<Widget>[
                FilledButton.icon(
                  onPressed: () => choose(SniffMediaAction.play),
                  icon: const Icon(Icons.play_arrow_rounded),
                  label: Text(
                    media.isPlayable ? '用 Nerelict 播放' : '用已嗅探的分片边下边播',
                  ),
                  style: FilledButton.styleFrom(
                    minimumSize: const Size.fromHeight(44),
                  ),
                ),
                const SizedBox(height: 8),
              ],
              FilledButton.tonalIcon(
                onPressed: () => choose(SniffMediaAction.download),
                icon: const Icon(Icons.download_outlined),
                label: const Text('加入下载'),
                style: FilledButton.styleFrom(
                  minimumSize: const Size.fromHeight(44),
                ),
              ),
              const SizedBox(height: 8),
              OutlinedButton.icon(
                onPressed: () => choose(SniffMediaAction.copy),
                icon: const Icon(Icons.copy_rounded),
                label: const Text('复制地址'),
                style: OutlinedButton.styleFrom(
                  foregroundColor: p.accent,
                  minimumSize: const Size.fromHeight(44),
                ),
              ),
            ],
          ),
        ),
      );
    },
  );
}
