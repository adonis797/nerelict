import 'dart:convert';

import '../models/media_format_hint.dart';
import '../models/sniffed_media.dart' show kOverlayThreshold;

/// 点击捕获上报的事件类型。
///
/// - [click]：页面某处被点了一下，归因窗口开启（只用于提示与序号）；
/// - [hit]：窗口内捕获到一条媒体地址，可能来自播放列表 / 分片 / 直链；
/// - [overlay]：播放器容器被判定为“点击后浮起的浮层”，带置信分；
/// - [mse]：播放器走 MediaSource（blob 地址），真实地址在 JS 侧不可见；
/// - [iframe]：跨域 iframe 播放器，只能拿到播放器所在地址。
enum ClickEventType {
  down,
  up,
  click,
  confirm,
  cancel,
  nav,
  pagehide,
  hit,
  overlay,
  mse,
  iframe,

  /// 广告防护：清掉遮挡层 / 拒掉点击弹窗（与媒体无关，只用于提示）
  shield,

  /// `target=_blank` / `window.open(url)`：JS 侧不再同页跳转，改成让 App 开新窗口
  blank,

  /// 附件直链（zip / pdf / apk …）：交给下载任务，不在 WebView 里打开
  attach,

  /// 长按链接 / 图片（0.7.10）：与媒体无关，交给宿主弹菜单，不进嗅探列表
  longpress,
}

/// 一条点击捕获事件。
///
/// 解析刻意宽松：页面里任何脚本都能往通道里塞消息，字段缺失或类型不对时
/// 一律返回 null 或空值，绝不让一条脏消息打断嗅探链路。
class ClickSniffEvent {
  const ClickSniffEvent({
    required this.type,
    required this.sessionId,
    this.url = '',
    this.kind = '',
    this.from = '',
    this.delayMs = 0,
    this.overlayScore = 0,
    this.overlayTag = '',
    this.label = '',
    this.page = '',
    this.title = '',
    this.via = '',
    this.reason = '',
    this.accepted = true,
    this.elapsedMs = 0,
    this.distance = 0,
    this.x,
    this.y,
    this.originalPage = '',
    this.targetKeyRaw = '',
    this.formatHint,
    this.requestId,
    this.evidence = '',
    this.visible = true,
    this.targetKey,
    this.generation,
    this.activePlayback = false,
    this.playbackEvidence = false,
    this.newPlayer = false,
    this.quality = 0,
    this.qualityLabel = '',
  });

  final ClickEventType type;

  /// 第几次点击（页面内自增，换页后从 1 重新计）
  final int sessionId;

  /// hit / iframe 才有：媒体地址或播放器地址
  final String url;

  /// playlist / segment / progressive
  final String kind;

  /// fetch / xhr / play / video / dom / iframe / perf
  final String from;

  /// 从点击到捕获的毫秒数
  final int delayMs;

  /// 浮层置信分（0~100），达到 [kOverlayThreshold] 才算浮层播放
  final int overlayScore;

  /// 被判定为浮层的元素标签名
  final String overlayTag;

  /// 点击目标描述，例如 `div.thumb “第 3 集”`
  final String label;

  final String page;
  final String title;
  final String via;
  final String reason;
  final bool accepted;
  final int elapsedMs;
  final double distance;
  final double? x;
  final double? y;
  final String originalPage;

  /// JS 侧元素句柄原值（如 `ss-t-3`）；仲裁器内部使用整数映射。
  final String targetKeyRaw;

  /// 无后缀候选由请求元数据补全后的显式格式提示（缺失时旧后缀回退）。
  final MediaFormatHint? formatHint;

  /// 与 `SnifferJs` 请求元数据表绑定的请求序号。
  final int? requestId;

  /// video-start / video-play / playlist / manifest / dom / url。
  final String evidence;
  final bool visible;
  final int? targetKey;
  final int? generation;
  final bool activePlayback;
  final bool playbackEvidence;
  final bool newPlayer;

  /// flashvars 档位数字（360 / 480 / 720 / 1080），其它来源为 0
  final int quality;

  /// flashvars 档位标签原文（如 `1080p`），其它来源为空
  final String qualityLabel;

  bool get isOverlay => overlayScore >= kOverlayThreshold;
  bool get isMse => type == ClickEventType.mse;

  /// 适合放进提示语的一行描述
  String get summary {
    switch (type) {
      case ClickEventType.down:
        return '按下事件 #$sessionId';
      case ClickEventType.up:
        return accepted ? '抬起确认 #$sessionId' : '抬起取消 #$sessionId';
      case ClickEventType.click:
        return '已记录点击 #$sessionId${label.isEmpty ? '' : ' · $label'}';
      case ClickEventType.confirm:
        return '已确认点击 #$sessionId${label.isEmpty ? '' : ' · $label'}';
      case ClickEventType.cancel:
        return '点击取消 #$sessionId${reason.isEmpty ? '' : ' · $reason'}';
      case ClickEventType.nav:
        return '页面内导航${kind.isEmpty ? '' : ' · $kind'}';
      case ClickEventType.pagehide:
        return '页面隐藏 #$sessionId';
      case ClickEventType.hit:
        return '#$sessionId 捕获${isOverlay ? '浮层' : ''}视频（${delayMs}ms）';
      case ClickEventType.overlay:
        return '#$sessionId 浮层置信 $overlayScore';
      case ClickEventType.mse:
        return '#$sessionId 使用 MSE 播放';
      case ClickEventType.iframe:
        return '#$sessionId 跨域播放器';
      case ClickEventType.shield:
        return kind == 'popup' ? '已拦截点击弹窗' : '已移除广告遮挡层';
      case ClickEventType.blank:
        return '新窗口：$url';
      case ClickEventType.longpress:
        return '长按：$url';
      case ClickEventType.attach:
        return '下载附件：${title.isEmpty ? url : title}';
    }
  }

  static ClickSniffEvent? parse(String raw) {
    Object? decoded;
    try {
      decoded = jsonDecode(raw);
    } catch (_) {
      return null;
    }
    if (decoded is! Map) return null;

    final type = switch (_str(decoded['t'])) {
      'down' => ClickEventType.down,
      'up' => ClickEventType.up,
      'click' => ClickEventType.click,
      'confirm' => ClickEventType.confirm,
      'cancel' => ClickEventType.cancel,
      'nav' => ClickEventType.nav,
      'pagehide' => ClickEventType.pagehide,
      'hit' => ClickEventType.hit,
      'overlay' => ClickEventType.overlay,
      'mse' => ClickEventType.mse,
      'iframe' => ClickEventType.iframe,
      'shield' => ClickEventType.shield,
      'blank' => ClickEventType.blank,
      'attach' => ClickEventType.attach,
      'longpress' => ClickEventType.longpress,
      _ => null,
    };
    if (type == null) return null;

    final url = _str(decoded['url']);
    // 需要地址的类型：缺地址或不是 http(s) 一律丢掉
    const needUrl = <ClickEventType>{
      ClickEventType.hit,
      ClickEventType.iframe,
      ClickEventType.blank,
      ClickEventType.attach,
    };
    if (needUrl.contains(type) && !url.startsWith('http')) return null;

    return ClickSniffEvent(
      type: type,
      sessionId: _int(decoded['id']),
      url: url,
      kind: _str(decoded['kind']),
      from: _str(decoded['from']),
      delayMs: _int(decoded['delay']),
      overlayScore: _int(decoded['score']).clamp(0, 100),
      overlayTag: _str(decoded['tag']).toLowerCase(),
      label: _str(decoded['label']),
      page: _str(decoded['page']),
      title: _str(decoded['title']),
      via: _str(decoded['via']),
      reason: _str(decoded['reason']),
      accepted:
          decoded['accepted'] is bool ? decoded['accepted'] as bool : true,
      elapsedMs: _int(decoded['elapsed']),
      distance: _double(decoded['distance']) ?? 0,
      x: _double(decoded['x']),
      y: _double(decoded['y']),
      originalPage: _str(decoded['originalPage']),
      targetKeyRaw: _str(decoded['targetKey'] ?? decoded['target'] ?? ''),
      formatHint: MediaFormatHint.fromWire(
        decoded['formatHint'] ?? decoded['format'],
      ),
      requestId: _nullableInt(decoded['requestId'] ?? decoded['rid']),
      evidence: _str(decoded['evidence']),
      visible: decoded['visible'] is bool ? decoded['visible'] as bool : true,
      targetKey: _nullableInt(decoded['targetKey'] ?? decoded['target']),
      generation: _nullableInt(decoded['gen'] ?? decoded['generation']),
      activePlayback: decoded['activePlayback'] is bool &&
          decoded['activePlayback'] as bool,
      playbackEvidence: decoded['playbackEvidence'] is bool
          ? decoded['playbackEvidence'] as bool
          : false,
      newPlayer: decoded['newPlayer'] is bool && decoded['newPlayer'] as bool,
      quality: _int(decoded['quality']),
      qualityLabel: _str(decoded['qualityLabel']),
    );
  }

  static String _str(Object? v) => v is String ? v.trim() : '';

  static int _int(Object? v) {
    if (v is int) return v;
    if (v is double) return v.round();
    if (v is String) return int.tryParse(v) ?? 0;
    return 0;
  }

  static int? _nullableInt(Object? v) {
    if (v == null) return null;
    if (v is int) return v;
    if (v is double) return v.round();
    if (v is String) return int.tryParse(v);
    return null;
  }

  static double? _double(Object? v) {
    if (v is num) return v.toDouble();
    if (v is String) return double.tryParse(v);
    return null;
  }
}
