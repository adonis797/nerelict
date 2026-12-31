import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../services/url_suggest.dart';
import '../../state/history_state.dart';
import '../../state/settings_state.dart';
import '../../state/web_favorites_state.dart';
import '../app_theme.dart';
import '../site_icon.dart';

/// 首页搜索框：唯一的输入焦点。
///
/// 主界面起始页与多窗口里的新标签页共用同一个组件：两处的输入语义一致
/// （搜索词走设置里的搜索引擎，网址直接打开），样式也不该各写一套。
///
/// 描边只在聚焦时变成主色（原来是常驻的霓虹渐变环，和其余组件不是一套语言），
/// 右侧按钮是实心主色圆——整页只有一个强调色，注意力才落得住。
///
/// 0.7.9：输入 ≥1 字时在下方列出本地候选（收藏在前、历史在后，最多 8 条）。
/// 候选只读不写——不新增存储、不写历史、不做网络搜索建议。
/// 生成逻辑全在 `url_suggest.dart`（纯 Dart），这里只管展开 / 收起与点击。
class HomeSearchBox extends StatefulWidget {
  const HomeSearchBox({
    super.key,
    required this.onSubmit,
    this.autofocus = false,
    this.hint,
  });

  final void Function(String) onSubmit;

  /// 新标签页里自动聚焦，省掉一次点击（主界面起始页保持不抢焦点）。
  final bool autofocus;

  /// 覆盖默认提示文案。
  final String? hint;

  @override
  State<HomeSearchBox> createState() => _HomeSearchBoxState();
}

class _HomeSearchBoxState extends State<HomeSearchBox> {
  final TextEditingController _ctrl = TextEditingController();
  final FocusNode _focus = FocusNode();
  bool _focused = false;

  /// 当前候选。空表示不展开下拉（不占位）。
  List<UrlSuggestion> _suggestions = const <UrlSuggestion>[];

  /// 下拉是否展开。与“有没有候选”分开：用户点空白处收起后，
  /// 输入框内容没变也不该自己弹回来。
  bool _showSuggestions = false;

  @override
  void initState() {
    super.initState();
    _focus.addListener(() {
      if (!mounted) return;
      setState(() {
        _focused = _focus.hasFocus;
        // 失焦就收起：点空白处、切页面都会走到这里
        if (!_focus.hasFocus) _showSuggestions = false;
      });
    });
    _ctrl.addListener(_refreshSuggestions);
  }

  /// 按当前输入重算候选（纯本地过滤，无网络）。
  void _refreshSuggestions() {
    if (!mounted) return;
    final query = _ctrl.text;
    // 空输入：收起并把候选清掉，避免下次一聚焦就闪出旧结果
    if (query.trim().isEmpty) {
      if (_suggestions.isNotEmpty || _showSuggestions) {
        setState(() {
          _suggestions = const <UrlSuggestion>[];
          _showSuggestions = false;
        });
      }
      return;
    }
    final favorites = context.read<WebFavoritesState>();
    final history = context.read<HistoryState>();
    final next = buildSuggestions(
      query: query,
      favorites: <SuggestionSource>[
        for (final f in favorites.items)
          SuggestionSource(
            url: f.url,
            title: f.title,
            iconUrl: f.iconUrl,
            at: f.addedAt,
            fromFavorite: true,
          ),
      ],
      history: <SuggestionSource>[
        for (final h in history.items)
          SuggestionSource(
            url: h.url,
            title: h.title,
            at: h.visitedAt.millisecondsSinceEpoch,
          ),
      ],
    );
    setState(() {
      _suggestions = next;
      // 没有候选就不显示下拉，不占位
      _showSuggestions = next.isNotEmpty;
    });
  }

  /// 点候选：等于提交该地址，走与手输完全相同的路径。
  void _pick(UrlSuggestion s) {
    _ctrl.text = s.url;
    _ctrl.selection = TextSelection.collapsed(offset: s.url.length);
    setState(() => _showSuggestions = false);
    _focus.unfocus();
    widget.onSubmit(s.url);
  }

  @override
  void dispose() {
    _ctrl.removeListener(_refreshSuggestions);
    _focus.dispose();
    _ctrl.dispose();
    super.dispose();
  }

  void _submit() {
    final text = _ctrl.text.trim();
    if (text.isEmpty) return;
    setState(() => _showSuggestions = false);
    _focus.unfocus();
    widget.onSubmit(text);
  }

  @override
  Widget build(BuildContext context) {
    final p = paletteOf(context);
    final engine = context.watch<SettingsState>().searchEngine;

    // 输入框 + 可能的联想下拉：两者在同一个定宽列里，
    // 下拉浮在下面而不是插进首页的三段节奏（插进去会把“继续上次”推走）。
    //
    // 0.11.1：点搜索框之外的任何地方都撤销焦点——键盘收起、光标消失，
    // 联动候选下拉一并收起。TapRegion 只包住真正的搜索框（含下拉），
    // 首页空白、卡片、顶部按钮都算“框外”；框内的提交 / 候选仍走各自逻辑。
    return Center(
      child: TapRegion(
        onTapOutside: (_) => _dismissFocus(),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 560),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              _buildBox(p, engine),
              if (_showSuggestions && _suggestions.isNotEmpty) ...<Widget>[
                const SizedBox(height: 8),
                _SuggestionList(
                  palette: p,
                  items: _suggestions,
                  onPick: _pick,
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }

  /// 点搜索框之外：撤销焦点（键盘随之收起、光标消失、联想下拉收起）。
  void _dismissFocus() {
    if (_focus.hasFocus) _focus.unfocus();
  }

  /// 输入框本体（与 0.7.0 的样式一致，未改动）。
  Widget _buildBox(AppPalette p, SearchEngine engine) {
    return AnimatedContainer(
          duration: const Duration(milliseconds: 180),
          curve: Curves.easeOut,
          height: 52,
          padding: const EdgeInsets.all(1.2),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(26),
            color: _focused
                ? p.accent.withValues(alpha: p.isCyber ? 0.85 : 0.55)
                : p.border,
            boxShadow: _focused
                ? <BoxShadow>[
                    BoxShadow(
                      color: p.accent.withValues(alpha: 0.22),
                      blurRadius: 14,
                      spreadRadius: 1,
                    ),
                  ]
                : null,
          ),
          child: Container(
            padding: const EdgeInsets.only(left: 15, right: 6),
            decoration: BoxDecoration(
              color: p.surface,
              borderRadius: BorderRadius.circular(25),
            ),
            child: Row(
              children: [
                Icon(
                  Icons.search,
                  size: 19,
                  color: _focused ? p.accent : p.textFaint,
                ),
                const SizedBox(width: 9),
                Expanded(
                  child: TextField(
                    controller: _ctrl,
                    focusNode: _focus,
                    autofocus: widget.autofocus,
                    textInputAction: TextInputAction.search,
                    textAlignVertical: TextAlignVertical.center,
                    autocorrect: false,
                    style: TextStyle(fontSize: 14, color: p.text),
                    decoration: InputDecoration(
                      isDense: true,
                      border: InputBorder.none,
                      hintText: widget.hint ?? '搜索或输入网址 · ${engine.label}',
                      hintStyle: TextStyle(fontSize: 13.5, color: p.textFaint),
                    ),
                    onSubmitted: (_) => _submit(),
                  ),
                ),
                InkWell(
                  onTap: _submit,
                  customBorder: const CircleBorder(),
                  child: Container(
                    width: 40,
                    height: 40,
                    decoration: BoxDecoration(
                      color: p.accent,
                      shape: BoxShape.circle,
                    ),
                    child: Icon(Icons.arrow_forward,
                        size: 19, color: p.onAccent),
                  ),
                ),
              ],
            ),
          ),
    );
  }
}

/// 联想候选列表：站点图标 + 标题 + 域名。
///
/// 圆角与描边跟首页卡片同一套语言；最多 8 条，超出由 `url_suggest` 截断。
class _SuggestionList extends StatelessWidget {
  const _SuggestionList({
    required this.palette,
    required this.items,
    required this.onPick,
  });

  final AppPalette palette;
  final List<UrlSuggestion> items;
  final void Function(UrlSuggestion) onPick;

  @override
  Widget build(BuildContext context) {
    final p = palette;
    return Container(
      clipBehavior: Clip.antiAlias,
      decoration: BoxDecoration(
        color: p.surface,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: p.border),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          for (var i = 0; i < items.length; i++) ...<Widget>[
            if (i > 0) Divider(height: 1, color: p.border),
            InkWell(
              onTap: () => onPick(items[i]),
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                child: Row(
                  children: <Widget>[
                    SiteIcon(
                      url: items[i].url,
                      iconUrl: items[i].iconUrl,
                      size: 22,
                      radius: 6,
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: <Widget>[
                          Text(
                            items[i].title,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(fontSize: 13, color: p.text),
                          ),
                          const SizedBox(height: 1),
                          Text(
                            items[i].host,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(fontSize: 10.5, color: p.textFaint),
                          ),
                        ],
                      ),
                    ),
                    if (items[i].fromFavorite)
                      Padding(
                        padding: const EdgeInsets.only(left: 6),
                        child: Icon(Icons.star, size: 13, color: p.accent),
                      ),
                  ],
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }
}
