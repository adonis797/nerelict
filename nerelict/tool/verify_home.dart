// 运行：dart run tool/verify_home.dart
// 覆盖 0.7.4 首页数据层（纯 Dart）：常用功能六格的定义与唯一性、常用站点上限、
// 收藏的 quickAccess 往返（「加到常用站点」只改这个字段，不新增结构）。
import 'dart:io';

import 'package:nerelict/models/web_favorite.dart';
import 'package:nerelict/services/home_actions.dart';

int passed = 0;
final List<String> failures = <String>[];

void check(bool ok, String label) {
  if (ok) {
    passed++;
    stdout.writeln('  ✓ $label');
  } else {
    failures.add(label);
    stdout.writeln('  ✗ $label');
  }
}

WebFavorite fav(String url, {String title = '', bool quick = false, String? icon}) =>
    WebFavorite(
      url: url,
      title: title,
      addedAt: 1700000000000,
      quickAccess: quick,
      iconUrl: icon,
    );

void main() {
  stdout.writeln('=== 1. 常用功能三格 ===');
  check(kHomeActions.length == 3, '固定 3 格（只留下面没有入口的）');
  final ids = kHomeActions.map((a) => a.id).toSet();
  check(ids.length == kHomeActions.length, '动作 id 不重复');
  final labels = kHomeActions.map((a) => a.label).toSet();
  check(labels.length == kHomeActions.length, '标题不重复');
  check(kHomeActions.every((a) => a.label.length <= 4), '标题都不超过 4 个字（宫格窄）');
  check(kHomeActions.map((a) => a.id).contains(HomeActionId.files),
      '有「文件」格');
  check(kHomeActions.map((a) => a.id).contains(HomeActionId.downloads),
      '有「下载」格');
  check(kHomeActions.map((a) => a.id).contains(HomeActionId.settings),
      '有「设置」格');
  check(HomeActionId.values.length == 3,
      '动作枚举只剩三格（历史 / 收藏 / 标签 已删除）');
  check(HomeActionId.values.map((e) => e.name).toSet()
          .containsAll(<String>['files', 'downloads', 'settings']),
      '三格正好是文件 / 下载 / 设置');
  check(kHomeActions.first.id == HomeActionId.files,
      '第一格是文件（频率最高）');
  check(kHomeActions.last.id == HomeActionId.settings,
      '最后一格是设置（频率最低）');
  check(kHomeActions.every((a) => a.icon != 0), '每格都有图标码点');

  stdout.writeln('=== 2. 常用站点上限 ===');
  check(kQuickSitesMax == 8, '上限是 8（两行四列）');
  check(canAddQuickSite(0) && canAddQuickSite(7), '没满时可以加');
  check(!canAddQuickSite(8) && !canAddQuickSite(9), '满了不能再加');
  check(quickSitesFullMessage().contains('8'), '提示文案带上限数字');
  check(quickSitesFullMessage().contains('移除'), '提示告诉用户怎么办');
  check(isQuickSite(true) && !isQuickSite(false), '按 quickAccess 判断是否常用站点');

  stdout.writeln('=== 3. 加到 / 移出常用站点只改 quickAccess ===');
  final base = fav('https://a.example/p', title: '站点 A', icon: 'https://a.example/i.png');
  check(!base.quickAccess, '默认不是常用站点');
  final added = base.copyWith(quickAccess: true);
  check(added.quickAccess, '加了之后是');
  check(added.url == base.url && added.title == base.title,
      '地址与标题不变');
  check(added.iconUrl == base.iconUrl, '图标跟着保留（自动解析的结果不丢）');
  final removed = added.copyWith(quickAccess: false);
  check(!removed.quickAccess, '能移出');
  check(removed.iconUrl == base.iconUrl, '移出后图标仍在（下次再加不用重抓）');

  final round = WebFavorite.fromJson(added.toJson());
  check(round != null && round.quickAccess, 'quickAccess 能往返（落盘不丢）');
  check(round!.iconUrl == base.iconUrl, 'iconUrl 也能往返');

  stdout.writeln('=== 4. 旧数据兼容 ===');
  final legacy = WebFavorite.fromJson(<String, Object?>{
    'url': 'https://old.example/',
    'title': '旧的',
    'addedAt': 1,
  });
  check(legacy != null && !legacy.quickAccess,
      '没有 quickAccess 字段的旧收藏默认不是常用站点');
  final legacyQuick = WebFavorite.fromJson(<String, Object?>{
    'url': 'https://old2.example/',
    'title': '旧的常用',
    'addedAt': 1,
    'quickAccess': true,
  });
  check(legacyQuick != null && legacyQuick.quickAccess,
      '0.7.3 之前标过「快速访问」的收藏自动成为常用站点');

  stdout.writeln('=== 5. 站点图标缺失时的降级前提 ===');
  final noIcon = fav('https://noicon.example/', title: '没图标', quick: true);
  check(noIcon.iconUrl == null, '没有 iconUrl 时留空');
  check(noIcon.host == 'noicon.example', '仍能拿到域名（SiteIcon 用首字降级）');
  check(noIcon.displayTitle == '没图标', '标题优先');
  final noTitle = fav('https://bare.example/', quick: true);
  check(noTitle.displayTitle == 'bare.example', '没标题时退回域名');

  stdout.writeln('');
  if (failures.isEmpty) {
    stdout.writeln('全部通过：$passed 项断言');
  } else {
    stdout.writeln('通过 $passed 项，失败 ${failures.length} 项：');
    for (final f in failures) {
      stdout.writeln('  - $f');
    }
    exitCode = 1;
  }
}
