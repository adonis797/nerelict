/// 浏览器多窗口：一个窗口的不可变状态快照，以及地址输入的归一化。
///
/// 刻意不引入 `package:flutter`：窗口的创建、去重、状态隔离与关闭都是纯逻辑，
/// `tool/verify_windows.dart` 可以直接用 `dart run` 验证，不需要 Flutter 引擎。
/// 窗口对应的 `WebViewController` 由 UI 层按 [BrowserWindow.id] 单独持有，
/// 不进模型，避免把平台对象带进可测试的状态层。
library;

/// 标签是否还持有 WebView。
///
/// 0.7.1：标签数上限 20，同时「活」的只有 5 个；其余冻结——快照还在，
/// 但 WebView 被卸载了，点它要重新加载（见 `lib/services/tab_freeze.dart`）。
enum TabState {
  /// 持有 WebView，切换过去是即时的。
  live,

  /// 已冻结：只留快照，唤醒时要 reload。
  frozen,
}

/// 窗口当前所处的阶段。
enum WindowPhase {
  /// 刚创建、还没有加载任何地址。
  blank,

  /// 正在加载。
  loading,

  /// 页面已加载完成。
  ready,

  /// 主框架加载失败。
  error,
}

/// 地址栏输入的种类。
enum WindowInputKind {
  /// 可以直接交给 WebView 的 http(s) 地址。
  url,

  /// 搜索词，由 UI 层按当前搜索引擎转成地址。
  search,

  /// 空输入。
  empty,

  /// 非法地址（例如自定义 scheme）。
  invalid,
}

/// 一次「输入网址」的归一化结果。
class WindowInput {
  const WindowInput._({
    required this.kind,
    this.url,
    this.searchTerm,
    this.message,
    this.autoScheme = false,
  });

  final WindowInputKind kind;

  /// 归一化后的 http(s) 地址，仅 [WindowInputKind.url] 时有值。
  final String? url;

  /// 用户没有写 scheme，且解析时自动补了 `https://`。
  ///
  /// 仅这类加载在失败后可以自动回退一次 HTTP；显式写了 scheme、搜索词与
  /// 本机 / 内网地址自动补的 HTTP 都不算。
  final bool autoScheme;

  /// 原始搜索词，仅 [WindowInputKind.search] 时有值。
  final String? searchTerm;

  /// 面向用户的提示，空输入与非法地址时有值。
  final String? message;

  bool get isUrl => kind == WindowInputKind.url;
  bool get isSearch => kind == WindowInputKind.search;
  bool get isEmpty => kind == WindowInputKind.empty;
  bool get isInvalid => kind == WindowInputKind.invalid;
}

/// 输入里没有 scheme 时，这个 host 该不该默认走 HTTP（0.9.0）。
///
/// 本机与内网地址几乎不可能有有效 TLS：给 `127.0.0.1:8899` 补 `https://` 必然报
/// `ERR_SSL_PROTOCOL_ERROR`，而错误卡那时又没有「改用 HTTP」的出口——用户看到的就是
/// 「打不开」。这类 host 直接按 HTTP 打开。
bool isLocalOrPrivateHost(String host) {
  final h = host.trim().toLowerCase();
  if (h.isEmpty) return false;
  if (h == 'localhost' || h == '::1' || h == '0.0.0.0') return true;
  if (h.endsWith('.local') || h.endsWith('.localhost')) return true;
  // IPv6 字面量（`[::1]` 已被上面的 ::1 覆盖，其余一律按内网处理）
  if (h.contains(':')) return true;
  final parts = h.split('.');
  if (parts.length != 4) return false;
  final nums = <int>[];
  for (final part in parts) {
    final n = int.tryParse(part);
    if (n == null || n < 0 || n > 255) return false;
    nums.add(n);
  }
  if (nums[0] == 127 || nums[0] == 10) return true;
  if (nums[0] == 192 && nums[1] == 168) return true;
  if (nums[0] == 172 && nums[1] >= 16 && nums[1] <= 31) return true;
  return false;
}

/// 把地址栏输入解析成可加载的地址。
///
/// 规则与主界面 `_open()` 保持一致：带空格、或不含 `.` 的输入按搜索词处理；
/// 没写 scheme 时补 `https://`——**本机与内网除外**（见 [isLocalOrPrivateHost]）。
/// 只放行 http/https，`intent://`、`javascript:` 这类自定义 scheme 明确拒绝，
/// 免得把深链直接交给 WebView。
WindowInput normalizeWindowInput(String raw) {
  final text = raw.trim();
  if (text.isEmpty) {
    return const WindowInput._(
      kind: WindowInputKind.empty,
      message: '请输入网址',
    );
  }

  // 形如 `intent://` / `ftp://` 的输入，即使带点也不是网页。
  // 只拦带 `//` 的自定义 scheme：`localhost:8080` 这类本机地址仍按主界面规则
  // 处理（无点即搜索词），`javascript:alert(1)` 同理，不会被交给 WebView。
  final schemeWithSlashes = RegExp(r'^[a-zA-Z][a-zA-Z0-9+.\-]*://');
  final lower = text.toLowerCase();
  if (schemeWithSlashes.hasMatch(text) &&
      !lower.startsWith('http://') &&
      !lower.startsWith('https://')) {
    return const WindowInput._(
      kind: WindowInputKind.invalid,
      message: '仅支持 http / https 网址',
    );
  }

  final hasScheme = text.contains('://');
  final looksLikeUrl = !text.contains(' ') && (hasScheme || text.contains('.'));
  if (!looksLikeUrl) {
    return WindowInput._(kind: WindowInputKind.search, searchTerm: text);
  }

  // 补 scheme 前先看 host：本机 / 内网补 http，其余补 https
  final rawHost = text.contains('://')
      ? ''
      : text.split('/').first.split(':').first;
  final preferHttp = !hasScheme && isLocalOrPrivateHost(rawHost);
  final candidate = hasScheme ? text : '${preferHttp ? 'http' : 'https'}://$text';
  final uri = Uri.tryParse(candidate);
  final scheme = uri?.scheme.toLowerCase() ?? '';
  if (uri == null ||
      uri.host.isEmpty ||
      (scheme != 'http' && scheme != 'https')) {
    return const WindowInput._(
      kind: WindowInputKind.invalid,
      message: '仅支持 http / https 网址',
    );
  }
  return WindowInput._(
    kind: WindowInputKind.url,
    url: uri.toString(),
    autoScheme: !hasScheme && !preferHttp,
  );
}

/// 窗口去重用的地址键：忽略协议外的大小写、末尾斜杠与 fragment。
///
/// 保留 query：`?a=1` 与 `?a=2` 是两个不同页面，不该被误判成重复窗口。
String windowUrlKey(String url) {
  final uri = Uri.tryParse(url);
  if (uri == null || uri.host.isEmpty) return url.trim().toLowerCase();
  final path = uri.path.endsWith('/') && uri.path.length > 1
      ? uri.path.substring(0, uri.path.length - 1)
      : uri.path;
  final port = uri.hasPort ? ':${uri.port}' : '';
  final query = uri.query.isEmpty ? '' : '?${uri.query}';
  return '${uri.scheme.toLowerCase()}://${uri.host.toLowerCase()}$port$path$query';
}

/// 一个窗口的状态快照。字段全部 `final`，更新时由 `WindowRegistry` 整体替换，
/// 这样「改一个窗口不会影响另一个窗口」是数据结构层面的保证，而不是约定。
class BrowserWindow {
  const BrowserWindow({
    required this.id,
    required this.createdAt,
    this.url,
    this.title,
    this.phase = WindowPhase.blank,
    this.progress = 0,
    this.loading = false,
    this.canGoBack = false,
    this.canGoForward = false,
    this.error,
    this.iconUrl,
    this.tabState = TabState.live,
    this.scrollY = 0,
    this.groupId,
    this.archivedAt,
    this.lastUsedAt = 0,
    this.openerId,
  });

  final String id;
  final DateTime createdAt;

  /// 这个标签是从哪个标签的链接打开的（0.9.1）。
  ///
  /// 搜索结果点进来经常是 `target=_blank`，我们会如实开一个新标签；新标签本身
  /// 没有任何历史，按「没历史就回首页」处理会把人从搜索结果里甩出去。
  /// 记下来源标签，返回时才知道「回到刚才那一页」。
  ///
  /// 只存在内存里，不进 `toJson`：跨重启的标签是新的起点，来源标签可能已经不在。
  final String? openerId;

  /// 窗口当前地址；也是下次进入多窗口页时恢复加载的依据。
  final String? url;

  /// 页面标题，由 `getTitle()` 与 `document.title` 同步进来。
  final String? title;
  final WindowPhase phase;
  final double progress;
  final bool loading;
  final bool canGoBack;
  final bool canGoForward;

  /// 主框架加载失败时的人话提示；非空即显示错误页。
  final String? error;

  /// 页面声明的站点图标（`<link rel="icon">` 等），标签卡片用；取不到时卡片退化成
  /// 「站点主色 + 首字」。0.7.0 新增。
  final String? iconUrl;

  /// 是否还持有 WebView（0.7.1）。
  final TabState tabState;

  /// 切走时的页面滚动位置，唤醒后滚回去。0 表示顶部或没记过。
  final double scrollY;

  /// 所属分组 id（0.7.3）；null 或空串是「未分组」。
  final String? groupId;

  /// 归档时刻（毫秒，0.7.3）；非空即在归档区。
  final int? archivedAt;

  /// 最后一次被用到的时刻（毫秒，0.7.3）。闲置归档按它算。
  final int lastUsedAt;

  /// 冻结标签：WebView 已卸载，点它要 reload。
  bool get isFrozen => tabState == TabState.frozen;

  /// 归档标签：不在主网格里，收在底部一行。
  bool get isArchived => archivedAt != null;

  bool get hasGroup => groupId != null && groupId!.isNotEmpty;

  /// 是不是停在首页（新窗口，或点了「首页」）。
  ///
  /// 首页由 UI 层画，不加载任何远端页面：地址为空即首页。
  bool get isHome => url == null || url!.isEmpty;

  /// 窗口条与标题栏用的显示名：优先页面标题，其次域名，最后「新标签页」。
  String get displayTitle {
    final t = title?.trim();
    if (t != null && t.isNotEmpty) return t;
    if (isHome) return '新标签页';
    final u = url;
    if (u != null && u.isNotEmpty) {
      final host = Uri.tryParse(u)?.host;
      if (host != null && host.isNotEmpty) return host;
      return u;
    }
    return '新标签页';
  }

  BrowserWindow copyWith({
    String? id,
    DateTime? createdAt,
    Object? url = _kUnset,
    Object? title = _kUnset,
    WindowPhase? phase,
    double? progress,
    bool? loading,
    bool? canGoBack,
    bool? canGoForward,
    Object? error = _kUnset,
    Object? iconUrl = _kUnset,
    TabState? tabState,
    double? scrollY,
    Object? groupId = _kUnset,
    Object? archivedAt = _kUnset,
    int? lastUsedAt,
    Object? openerId = _kUnset,
  }) {
    return BrowserWindow(
      id: id ?? this.id,
      createdAt: createdAt ?? this.createdAt,
      url: identical(url, _kUnset) ? this.url : url as String?,
      title: identical(title, _kUnset) ? this.title : title as String?,
      phase: phase ?? this.phase,
      progress: progress ?? this.progress,
      loading: loading ?? this.loading,
      canGoBack: canGoBack ?? this.canGoBack,
      canGoForward: canGoForward ?? this.canGoForward,
      error: identical(error, _kUnset) ? this.error : error as String?,
      iconUrl: identical(iconUrl, _kUnset) ? this.iconUrl : iconUrl as String?,
      tabState: tabState ?? this.tabState,
      scrollY: scrollY ?? this.scrollY,
      groupId: identical(groupId, _kUnset) ? this.groupId : groupId as String?,
      archivedAt:
          identical(archivedAt, _kUnset) ? this.archivedAt : archivedAt as int?,
      lastUsedAt: lastUsedAt ?? this.lastUsedAt,
      openerId: identical(openerId, _kUnset) ? this.openerId : openerId as String?,
    );
  }

  Map<String, Object?> toJson() => <String, Object?>{
        'id': id,
        'createdAt': createdAt.millisecondsSinceEpoch,
        'url': url,
        'title': title,
        'phase': phase.index,
        'progress': progress,
        'loading': loading,
        'canGoBack': canGoBack,
        'canGoForward': canGoForward,
        'error': error,
        'iconUrl': iconUrl,
        'tabState': tabState.index,
        'scrollY': scrollY,
        'group': groupId,
        'archivedAt': archivedAt,
        'lastUsedAt': lastUsedAt,
      };

  factory BrowserWindow.fromJson(Map<String, Object?> json) {
    final phaseIndex = json['phase'];
    return BrowserWindow(
      id: json['id'] as String? ?? '',
      createdAt: DateTime.fromMillisecondsSinceEpoch(
        json['createdAt'] as int? ?? 0,
      ),
      url: json['url'] as String?,
      title: json['title'] as String?,
      phase: phaseIndex is int && phaseIndex >= 0 && phaseIndex < WindowPhase.values.length
          ? WindowPhase.values[phaseIndex]
          : WindowPhase.blank,
      progress: (json['progress'] as num?)?.toDouble() ?? 0,
      loading: json['loading'] as bool? ?? false,
      canGoBack: json['canGoBack'] as bool? ?? false,
      canGoForward: json['canGoForward'] as bool? ?? false,
      error: json['error'] as String?,
      iconUrl: json['iconUrl'] as String?,
      tabState: _tabStateFromJson(json['tabState']),
      scrollY: (json['scrollY'] as num?)?.toDouble() ?? 0,
      groupId: json['group'] as String?,
      archivedAt: (json['archivedAt'] as num?)?.toInt(),
      lastUsedAt: (json['lastUsedAt'] as num?)?.toInt() ?? 0,
    );
  }

  static TabState _tabStateFromJson(Object? raw) {
    if (raw is! int || raw < 0 || raw >= TabState.values.length) {
      return TabState.live;
    }
    return TabState.values[raw];
  }

  /// 区分「不传这个参数」与「传 null 清空该字段」。
  static const Object _kUnset = Object();
}

/// 地址栏未聚焦时的紧凑标签（0.9.15）：只保留 `host[:port]`。
///
/// 不解析 URL 时回退到原串（如 `about:blank`）；IPv6 主机补方括号，
/// 没有主机（空串、搜索词）返回空串，由地址栏显示占位提示。
String compactAddressLabel(String raw) {
  final text = raw.trim();
  if (text.isEmpty) return '';
  final uri = Uri.tryParse(text);
  final host = uri?.host ?? '';
  if (uri == null || host.isEmpty) return text;
  final hostLabel =
      host.contains(':') && !host.startsWith('[') ? '[$host]' : host;
  return uri.hasPort ? '$hostLabel:${uri.port}' : hostLabel;
}
