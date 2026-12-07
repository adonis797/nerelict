// 运行：dart run tool/verify_tab_groups.dart
// 覆盖 0.7.3 的分组与闲置归档（纯 Dart，不依赖 Flutter 引擎与设备）：
// 按组聚合、折叠、整组关闭、组增删改、归档判定（7 天）、归档不占名额、
// 归档上限裁剪、旧数据缺字段的回落。
import 'dart:io';

import 'package:nerelict/models/browser_window.dart';
import 'package:nerelict/services/tab_archive.dart';
import 'package:nerelict/services/tab_freeze.dart';
import 'package:nerelict/services/tab_groups.dart';
import 'package:nerelict/state/window_registry.dart';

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

void main() {
  stdout.writeln('=== 1. 组模型 ===');
  final g = TabGroup.fromJson(<String, Object?>{
    'id': 'g1',
    'name': '工作',
    'color': 0xFF4C8DFF,
  });
  check(g != null && g.id == 'g1' && g.name == '工作', '组能往返');
  check(TabGroup.fromJson(<String, Object?>{'name': '没有 id'}) == null,
      '缺 id 的组被跳过');
  check(TabGroup.fromJson(<String, Object?>{'id': 'g2', 'name': ''})!.name ==
      '未命名分组', '空名字回落成「未命名分组」');
  check(TabGroup.fromJson(<String, Object?>{'id': 'g3'})!.color ==
      kTabGroupColors.first, '缺颜色时取第一个预设色');
  check(kTabGroupColors.length >= 4, '至少 4 个可选组色');
  final renamed = g!.copyWith(name: '项目');
  check(renamed.name == '项目' && renamed.id == g.id, '改名不改 id');
  final existing = <String>{'g1', 'g3'};
  final next = nextGroupId(existing);
  check(!existing.contains(next), '新组 id 不与已有冲突（$next）');

  stdout.writeln('=== 2. 按组聚合 ===');
  final groups = <TabGroup>[
    const TabGroup(id: 'g1', name: '工作', color: 0xFF4C8DFF),
    const TabGroup(id: 'g2', name: '资料', color: 0xFF7C5CFF),
    const TabGroup(id: 'g3', name: '空组', color: 0xFF3DDC97),
  ];
  final tabIds = <String>['a', 'b', 'c', 'd'];
  final mapping = <String, String?>{'a': 'g1', 'b': 'g1', 'c': 'g2'};
  final buckets = bucketize(
    tabIds: tabIds,
    tabGroupIds: mapping,
    groups: groups,
  );
  check(buckets.length == 3, '有标签的组 + 未分组，空组不出现在网格里');
  check(buckets[0].groupId == 'g1' && buckets[0].tabIds.length == 2,
      'g1 有两个标签');
  check(buckets[1].groupId == 'g2' && buckets[1].tabIds.length == 1,
      'g2 有一个标签');
  check(buckets[2].isUngrouped && buckets[2].tabIds.length == 1,
      '未分组收到 d');
  check(buckets[2].name == kUngroupedLabel, '未分组有固定展示名');
  check(!buckets.any((b) => b.groupId == 'g3'), '没标签的组不出现');

  final collapsed = bucketize(
    tabIds: tabIds,
    tabGroupIds: mapping,
    groups: groups,
    collapsedGroupIds: <String>{'g1'},
  );
  check(collapsed.first.isCollapsed, '折叠的组标记为 collapsed');
  check(collapsed.first.count == 2, '折叠后仍知道组里有几个');
  check(!collapsed[1].isCollapsed, '别的组不受影响');

  final orphan = bucketize(
    tabIds: <String>['x'],
    tabGroupIds: <String, String?>{'x': '不存在的组'},
    groups: groups,
  );
  check(orphan.length == 1 && orphan.first.isUngrouped,
      '指向不存在的组时回落到未分组');

  check(
      groupNameOf('a', mapping, groups) == '工作' &&
          groupNameOf('d', mapping, groups) == null,
      'groupNameOf 对未分组返回 null');

  stdout.writeln('=== 3. 注册表：组的增删改 ===');
  final reg = WindowRegistry();
  final g1 = reg.addGroup('工作');
  check(reg.groups.length == 1 && g1.name == '工作', '能建组');
  check(reg.addGroup('工作').id != g1.id, '同名组允许，但 id 不同');
  check(reg.renameGroup(g1.id, '项目'), '能改名');
  check(reg.groups.first.name == '项目', '名字改过来了');
  check(!reg.renameGroup(g1.id, '   '), '空名字被拒绝');
  check(reg.recolorGroup(g1.id, 0xFFEE5A9B), '能换色');

  final tab1 = reg.open('https://a.example/1');
  final tab2 = reg.open('https://b.example/2');
  check(reg.moveToGroup(tab1.id!, g1.id), '能把标签移进组');
  check(reg.byId(tab1.id!)!.groupId == g1.id, '标签记住了组');
  check(!reg.moveToGroup(tab2.id!, '不存在的组'), '不能移进不存在的组');
  check(reg.moveToGroup(tab2.id!, null), '能移出分组');
  check(reg.byId(tab2.id!)!.groupId == null, '移出后 group 为 null');

  reg.moveToGroup(tab2.id!, g1.id);
  // 再开一个空组，验证「关闭分组」连空组一起删掉
  final emptyGroup = reg.addGroup('空组');
  check(reg.closeGroup(emptyGroup.id).isEmpty, '关闭一个空组不关任何标签');
  check(!reg.groups.any((g) => g.id == emptyGroup.id), '空组也被删掉了');
  final closed = reg.closeGroup(g1.id);
  check(closed.length == 2, '整组关闭关掉两个标签');
  check(!reg.groups.any((g) => g.id == g1.id), '整组关闭时那个组被删掉');
  // 0.8.0：「标签数恒 ≥1」——整组关完也要留一个首页标签
  check(reg.count == 1 && reg.active!.isHome, '整组关闭后仍有 1 个首页标签');
  stdout.writeln('=== 4. 归档判定 ===');
  final now = DateTime(2026, 12, 5, 12);
  int daysAgo(int n) =>
      now.subtract(Duration(days: n)).millisecondsSinceEpoch;

  check(kArchiveIdleFor.inDays == 7, '闲置阈值是 7 天');
  final candidates = <ArchiveCandidate>[
    const ArchiveCandidate(id: 'old8', lastUsedAt: 0), // 下面会覆盖
  ];
  // 直接构造，避免 const 限制
  final list = <ArchiveCandidate>[
    ArchiveCandidate(id: 'old8', lastUsedAt: daysAgo(8)),
    ArchiveCandidate(id: 'old30', lastUsedAt: daysAgo(30)),
    ArchiveCandidate(id: 'fresh', lastUsedAt: daysAgo(1)),
    ArchiveCandidate(id: 'active', lastUsedAt: daysAgo(30), isActive: true),
    ArchiveCandidate(id: 'archived', lastUsedAt: daysAgo(30), archived: true),
    ArchiveCandidate(id: 'home', lastUsedAt: daysAgo(30), isHome: true),
    ArchiveCandidate(id: 'grouped', lastUsedAt: daysAgo(30), hasGroup: true),
    const ArchiveCandidate(id: 'unknown', lastUsedAt: 0),
  ];
  check(candidates.length == 1, '（占位）');
  final picked = pickArchivable(list, now: now);
  check(picked.contains('old8') && picked.contains('old30'),
      '超过 7 天没用的会归档');
  check(!picked.contains('fresh'), '刚用过的（1 天）不归档');
  check(!picked.contains('active'), '当前标签不归档');
  check(!picked.contains('archived'), '已归档的不重复处理');
  check(!picked.contains('home'), '空白首页不归档');
  check(!picked.contains('grouped'), '用户分过组的不自动归档');
  check(!picked.contains('unknown'), '没记录过时间的当作刚用过');
  check(pickArchivable(list, now: now, autoEnabled: false).isEmpty,
      '关掉自动归档时一个都不动');

  stdout.writeln('=== 5. 注册表：归档不占名额 ===');
  final arch = WindowRegistry();
  for (var i = 0; i < 5; i++) {
    arch.open('https://z$i.example/');
  }
  check(arch.count == 5, '开满 5 个活动标签');
  // isFull 判的是 20 个标签上限，不是 5 个活的：5 个是内存预算（冻结负责），
  // 20 个是标签总数（归档负责）。两者别混。
  check(!arch.isFull, '5 个还没到 20 个标签上限');
  check(arch.isLiveFull, '5 个活的已到内存预算（isLiveFull）');
  final first = arch.windows.first.id;
  check(arch.archive(first), '能把一个收进归档');
  check(arch.count == 4, '活动标签数少一个（[N] 只算活动的）');
  check(arch.archivedCount == 1, '归档数单独算');
  check(!arch.isFull, '归档后腾出了名额');
  check(arch.open('https://znew.example/').ok, '归档不占名额，能再开一个');
  check(arch.byId(first)!.isArchived, '归档状态写进快照');
  check(arch.byId(first)!.isFrozen, '归档的标签同时是冻结的（不占活的预算）',
      );
  check(arch.unarchive(first), '能取回');
  check(arch.byId(first)!.archivedAt == null, '取回后不在归档区');
  check(arch.archivedCount == 0, '归档清空');

  stdout.writeln('=== 6. 归档上限裁剪 ===');
  final order = <String>['a', 'b', 'c', 'd'];
  final used = <String, int>{'a': 1, 'b': 4, 'c': 2, 'd': 3};
  final trim = trimArchive(order, lastUsedAt: used, limit: 2);
  check(trim.length == 2, '超过上限时返回该丢的');
  check(trim.contains('a') && trim.contains('c'), '丢的是最久没用的那两个');
  check(trimArchive(order, lastUsedAt: used, limit: 4).isEmpty,
      '没超上限时不丢');
  check(archiveSummary(0) == '没有归档的标签', '空归档的文案');
  check(archiveSummary(3).contains('3'), '归档标题带数量');

  stdout.writeln('=== 7. 模型与旧数据 ===');
  final t = DateTime.fromMillisecondsSinceEpoch(1700000000000);
  final base = BrowserWindow(id: 'x', createdAt: t, url: 'https://a.example/');
  check(!base.hasGroup && !base.isArchived && base.lastUsedAt == 0,
      '旧字段默认：未分组、未归档、没使用时间');
  final withGroup = base.copyWith(groupId: 'g1', archivedAt: 123, lastUsedAt: 456);
  check(withGroup.hasGroup && withGroup.isArchived && withGroup.lastUsedAt == 456,
      '分组 / 归档 / 使用时间能写进快照');
  final round = BrowserWindow.fromJson(withGroup.toJson());
  check(round.groupId == 'g1' && round.archivedAt == 123 && round.lastUsedAt == 456,
      '三个字段都能往返');
  final legacy = BrowserWindow.fromJson(<String, Object?>{
    'id': 'old',
    'url': 'https://old.example/',
  });
  check(!legacy.hasGroup && !legacy.isArchived,
      '0.7.2 落盘的旧数据缺字段时回落到未分组 / 未归档');

  stdout.writeln('=== 8. 归档与冻结口径不混 ===');
  final liveBudget = maxLive;
  check(liveBudget == 5 && maxTabs == 20, '冻结按 5 个活，归档不占 20 个名额');
  final mixed = WindowRegistry();
  for (var i = 0; i < 3; i++) {
    mixed.open('https://m$i.example/');
  }
  mixed.archive(mixed.windows[2].id);
  check(mixed.totalCount == 3, '标签总数包含归档');
  check(mixed.count == 2, '活动数是 2');
  check(mixed.archivedCount == 1, '归档数是 1');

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
