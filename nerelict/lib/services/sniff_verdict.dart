/// 嗅探列表的展示分类（0.9.14）。
///
/// 只读 [SniffedMedia] 上已有的地址 / 格式 / 点击与播放证据，不访问网络，
/// 也不改自动接管仲裁。分类是给用户看的提示：证据不足时标“视频候选”，
/// 不按列表顺序猜主要视频。
library;

import '../models/sniffed_media.dart';

enum SniffRole {
  mainVideo('主要视频'),
  candidate('视频候选'),
  ad('疑似广告'),
  auxiliary('其他');

  const SniffRole(this.label);
  final String label;
}

class SniffVerdict {
  const SniffVerdict({required this.role, required this.reason});

  final SniffRole role;
  final String reason;

  String get label => role.label;
  bool get isMainVideo => role == SniffRole.mainVideo;
  bool get isCandidate => role == SniffRole.candidate;
  bool get isAd => role == SniffRole.ad;
  bool get isAuxiliary => role == SniffRole.auxiliary;
}

/// 一次列表上下文里的全部判定与计数。
class SniffReport {
  SniffReport({
    required Map<String, SniffVerdict> verdicts,
    required this.mainCount,
    required this.candidateCount,
    required this.adCount,
    required this.otherCount,
  }) : _verdicts = Map<String, SniffVerdict>.unmodifiable(verdicts);

  final Map<String, SniffVerdict> _verdicts;
  final int mainCount;
  final int candidateCount;
  final int adCount;
  final int otherCount;

  int get regularCount => mainCount + candidateCount + otherCount;
  bool get hasMain => mainCount > 0;

  SniffVerdict verdictFor(SniffedMedia media) =>
      _verdicts[media.id] ??
      const SniffVerdict(role: SniffRole.auxiliary, reason: '未分类资源');
}

/// 按当前列表整体分类：同一个条目在不同上下文里可能从候选变成主要视频。
SniffReport buildSniffReport(Iterable<SniffedMedia> items) {
  final all = items.toList(growable: false);
  final candidates = all
      .where((m) => !m.suspectAd && !isAudioResource(m))
      .toList(growable: false);
  final proven = candidates.where(_hasPlaybackProof).toList(growable: false);
  final mainIds = <String>{};
  if (proven.isNotEmpty) {
    mainIds.addAll(proven.map((m) => m.id));
  } else if (candidates.length == 1) {
    mainIds.add(candidates.single.id);
  }

  final verdicts = <String, SniffVerdict>{};
  var mainCount = 0;
  var candidateCount = 0;
  var adCount = 0;
  var otherCount = 0;
  for (final m in all) {
    final SniffVerdict verdict;
    if (m.suspectAd) {
      adCount++;
      verdict = SniffVerdict(
        role: SniffRole.ad,
        reason: m.adReason.isEmpty ? '命中广告地址特征' : '地址命中 ${m.adReason}',
      );
    } else if (isAudioResource(m)) {
      otherCount++;
      verdict = const SniffVerdict(
        role: SniffRole.auxiliary,
        reason: '音频资源，不作为主要视频',
      );
    } else if (mainIds.contains(m.id)) {
      mainCount++;
      final proof = _playbackProof(m);
      verdict = SniffVerdict(
        role: SniffRole.mainVideo,
        reason: proof.isEmpty ? '当前唯一视频候选' : proof,
      );
    } else {
      candidateCount++;
      verdict = SniffVerdict(
        role: SniffRole.candidate,
        reason: candidates.length > 1 ? '存在多个视频候选，尚无播放或点击证据' : '尚无播放或点击证据',
      );
    }
    verdicts[m.id] = verdict;
  }
  return SniffReport(
    verdicts: verdicts,
    mainCount: mainCount,
    candidateCount: candidateCount,
    adCount: adCount,
    otherCount: otherCount,
  );
}

/// 音频资源（按路径扩展名，沿用嗅探面板的既有分组口径）。
bool isAudioResource(SniffedMedia media) {
  if (media.kind == MediaKind.segmentGroup) return false;
  final path = Uri.tryParse(media.url)?.path.toLowerCase() ?? '';
  return _audioPath.hasMatch(path);
}

final RegExp _audioPath = RegExp(r'\.(mp3|m4a|aac|flac|ogg|wav|opus)$');

bool _hasPlaybackProof(SniffedMedia media) => _playbackProof(media).isNotEmpty;

String _playbackProof(SniffedMedia media) {
  if (media.activePlayback) return '检测到正在播放';
  if (media.playbackEvidence) return '页面内视频播放证据';
  if (media.overlayPlay) return '点击后浮层播放';
  if (media.clickCaptured) return '点击后捕获';
  return '';
}
