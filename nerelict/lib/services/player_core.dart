import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:video_player/video_player.dart';

import 'media_source.dart';

/// 播放内核能力集合。UI 只按能力显示按钮，避免在不存在的平台上
/// 展示点了没反应的入口（例如 DASH 轨道选择、桌面端画中画）。
@immutable
class PlayerCapabilities {
  const PlayerCapabilities({
    required this.speed,
    required this.volume,
    required this.seek,
    required this.videoTracks,
    required this.audioTracks,
    required this.captions,
    required this.looping,
  });

  final bool speed;
  final bool volume;
  final bool seek;
  final bool videoTracks;
  final bool audioTracks;
  final bool captions;
  final bool looping;
}

/// player_core 抽象层。
///
/// 当前实现是 [VideoPlayerCore]（Android 底层仍是 media3 / ExoPlayer，
/// 复用其 HLS / DASH / Progressive 解码与轨道选择能力）。
/// UI 只依赖这个接口，将来若要换成自己的 Texture / PlatformView 内核，
/// 替换实现即可，不需要改动 player_ui。
abstract class PlayerCore {
  ValueListenable<VideoPlayerValue> get values;
  Widget videoWidget();
  Widget progressWidget({bool allowScrubbing});

  bool get ready;
  String? get error;
  PlayerCapabilities get capabilities;

  bool get isPlaying;
  Duration get position;
  Duration get duration;
  double get aspectRatio;

  Future<void> play();
  Future<void> pause();
  Future<void> seekTo(Duration position);
  Future<void> setSpeed(double speed);
  Future<void> setVolume(double volume);
  Future<void> setLooping(bool value);

  Future<List<VideoTrack>> videoTracks();
  Future<void> selectVideoTrack(VideoTrack? track);
  Future<List<VideoAudioTrack>> audioTracks();
  Future<void> selectAudioTrack(String id);
  Future<void> setSubtitle(String content, String name);
  Future<void> clearSubtitle();

  Future<void> dispose();
}

/// 基于 video_player 的适配实现。
class VideoPlayerCore implements PlayerCore {
  VideoPlayerCore._(this._controller, this.capabilities);

  final VideoPlayerController _controller;

  @override
  final PlayerCapabilities capabilities;

  /// 建立会话：playbackUrl 可指向本地边下边播代理，source.url 仍是原始地址。
  ///
  /// 稳定性处理：初始化整体限时 30s，失败后重建一次控制器再试
  /// （部分流首次握手失败与连接复用有关，重建通常即可恢复）。
  static Future<VideoPlayerCore> create({
    required MediaSource source,
    String? playbackUrl,
    Map<String, String>? extraHeaders,
    double initialSpeed = 1.0,
    Duration? resumeAt,
  }) async {
    final uri = Uri.tryParse(playbackUrl ?? source.url);
    if (uri == null) {
      throw StateError('播放地址无效');
    }
    final headers = <String, String>{
      ...source.headers,
      ...?extraHeaders,
    };

    VideoPlayerController build() => source.local
        ? VideoPlayerController.file(File(source.raw))
        : VideoPlayerController.networkUrl(
            uri,
            httpHeaders: headers,
            videoPlayerOptions: VideoPlayerOptions(
              mixWithOthers: false,
              // 切后台继续播：配合原生 mediaPlayback 前台服务，
              // 音频与解码不被系统冻住；回到前台画面无缝接上。
              allowBackgroundPlayback: true,
            ),
          );

    Object? lastError;
    for (var attempt = 0; attempt < 2; attempt++) {
      final controller = build();
      final core = VideoPlayerCore._(
        controller,
        PlayerCapabilities(
          speed: true,
          volume: true,
          seek: true,
          videoTracks: controller.isVideoTrackSupportAvailable(),
          audioTracks: controller.isAudioTrackSupportAvailable(),
          captions: true,
          looping: true,
        ),
      );
      try {
        await controller
            .initialize()
            .timeout(const Duration(seconds: 30));
        if (initialSpeed != 1.0) {
          await controller.setPlaybackSpeed(initialSpeed);
        }
        if (resumeAt != null && resumeAt > Duration.zero) {
          await controller.seekTo(resumeAt);
        }
        await controller.play();
        return core;
      } catch (e) {
        lastError = e;
        try {
          await controller.dispose();
        } catch (_) {}
        if (attempt == 0) {
          await Future<void>.delayed(const Duration(milliseconds: 350));
        }
      }
    }
    throw lastError is Exception
        ? lastError
        : StateError('播放器初始化失败：${lastError ?? '未知错误'}');
  }

  @override
  ValueListenable<VideoPlayerValue> get values => _controller;

  @override
  Widget videoWidget() => VideoPlayer(_controller);

  @override
  Widget progressWidget({bool allowScrubbing = true}) => VideoProgressIndicator(
        _controller,
        allowScrubbing: allowScrubbing,
        colors: const VideoProgressColors(
          playedColor: Color(0xFF4C8DFF),
          bufferedColor: Colors.white38,
          backgroundColor: Colors.white24,
        ),
      );

  @override
  bool get ready => _controller.value.isInitialized;

  @override
  String? get error => _controller.value.errorDescription;

  @override
  bool get isPlaying => _controller.value.isPlaying;

  @override
  Duration get position => _controller.value.position;

  @override
  Duration get duration => _controller.value.duration;

  @override
  double get aspectRatio {
    final ar = _controller.value.aspectRatio;
    return ar > 0 ? ar : 16 / 9;
  }

  @override
  Future<void> play() => _controller.play();

  @override
  Future<void> pause() => _controller.pause();

  /// 拖动进度后可能落在末尾之外，这里夹紧再交给内核，避免部分解码器报错
  @override
  Future<void> seekTo(Duration position) {
    final total = _controller.value.duration;
    var target = position;
    if (target < Duration.zero) target = Duration.zero;
    if (total > Duration.zero && target > total) target = total;
    if (target == _controller.value.position) return Future<void>.value();
    return _controller.seekTo(target);
  }

  @override
  Future<void> setSpeed(double speed) =>
      _controller.setPlaybackSpeed(speed.clamp(0.25, 4.0));

  @override
  Future<void> setVolume(double volume) =>
      _controller.setVolume(volume.clamp(0.0, 1.0));

  @override
  Future<void> setLooping(bool value) => _controller.setLooping(value);

  @override
  Future<List<VideoTrack>> videoTracks() async {
    if (!capabilities.videoTracks) return <VideoTrack>[];
    try {
      return await _controller.getVideoTracks();
    } catch (_) {
      return <VideoTrack>[];
    }
  }

  @override
  Future<void> selectVideoTrack(VideoTrack? track) async {
    if (!capabilities.videoTracks) return;
    try {
      await _controller.selectVideoTrack(track);
    } catch (_) {}
  }

  @override
  Future<List<VideoAudioTrack>> audioTracks() async {
    if (!capabilities.audioTracks) return <VideoAudioTrack>[];
    try {
      return await _controller.getAudioTracks();
    } catch (_) {
      return <VideoAudioTrack>[];
    }
  }

  @override
  Future<void> selectAudioTrack(String id) async {
    if (!capabilities.audioTracks) return;
    try {
      await _controller.selectAudioTrack(id);
    } catch (_) {}
  }

  /// 外挂字幕：SRT / WebVTT 文本，交给 video_player 的 caption 渲染。
  @override
  Future<void> setSubtitle(String content, String name) async {
    final lower = name.toLowerCase();
    final ClosedCaptionFile file = lower.endsWith('.vtt')
        ? WebVTTCaptionFile(content)
        : SubRipCaptionFile(content);
    await _controller.setClosedCaptionFile(Future<ClosedCaptionFile>.value(file));
  }

  @override
  Future<void> clearSubtitle() => _controller.setClosedCaptionFile(null);

  @override
  Future<void> dispose() => _controller.dispose();
}

/// 0.12.0 原生播放内核：对应原生 `NativePlayerEngine`（媒体3 / ExoPlayer）。
///
/// 与 `video_player` 的关系：App 不再用 video_player 的播放器实例；这里是
/// `PlayerCore` 的正式实现。画面走原生 `SurfaceProducer` 注册的 Flutter 纹理
/// （`Texture(textureId:)`），播放、状态与悬浮窗都在同一个 ExoPlayer 实例上。
class NativePlayerCore implements PlayerCore {
  NativePlayerCore._() : _value = ValueNotifier<VideoPlayerValue>(VideoPlayerValue.uninitialized());

  static const MethodChannel _channel = MethodChannel('com.nerelict/native_player');
  static NativePlayerCore? _active;

  final ValueNotifier<VideoPlayerValue> _value;
  final Completer<void> _firstReady = Completer<void>();
  @override
  final PlayerCapabilities capabilities = const PlayerCapabilities(
    speed: true,
    volume: true,
    seek: true,
    // 原生内核第一版尚未接轨道选择 / 外挂字幕；菜单会显示为空而不是报错
    videoTracks: false,
    audioTracks: false,
    captions: false,
    looping: true,
  );

  int _textureId = 0;
  int? _session;
  String? _initError;
  bool _disposed = false;
  int _bufferedMs = 0;

  int get _bufferedPositionMs => _bufferedMs;

  /// 建立会话：等待原生 ExoPlayer 首次 READY（错误 / 30 秒超时都会抛出）。
  static Future<NativePlayerCore> create({
    required MediaSource source,
    String? playbackUrl,
    Map<String, String>? extraHeaders,
    double initialSpeed = 1.0,
    Duration? resumeAt,
  }) async {
    final String target;
    if (playbackUrl != null && playbackUrl.isNotEmpty) {
      target = playbackUrl;
    } else if (source.local) {
      target = Uri.file(source.raw).toString();
    } else {
      target = source.url;
    }
    if (Uri.tryParse(target) == null) {
      throw StateError('播放地址无效');
    }
    final headers = <String, String>{
      ...source.headers,
      ...?extraHeaders,
    };
    final core = NativePlayerCore._();
    _active = core;
    _channel.setMethodCallHandler(core._onCall);
    try {
      final raw = await _channel.invokeMethod<Object?>('open', <String, dynamic>{
        'url': target,
        'headers': headers,
        'kind': source.kind.name,
        'startPositionMs': resumeAt?.inMilliseconds ?? 0,
        'speed': initialSpeed,
        'playing': true,
      });
      final map = Map<String, dynamic>.from(raw! as Map);
      core._textureId = (map['textureId'] as num?)?.toInt() ?? 0;
      final openedSession = (map['session'] as num?)?.toInt();
      core._session ??= openedSession;
      await core._firstReady.future.timeout(
        const Duration(seconds: 30),
        onTimeout: () => throw TimeoutException('播放器初始化超时'),
      );
      if (core._initError != null) {
        throw Exception(core._initError);
      }
      return core;
    } catch (e) {
      await core._cleanup();
      rethrow;
    }
  }

  Future<dynamic> _onCall(MethodCall call) async {
    if (call.method != 'state') return null;
    final map = Map<String, dynamic>.from(call.arguments as Map);
    _applyState(map);
    return null;
  }

  void _applyState(Map<String, dynamic> m) {
    if (_disposed) return;
    final s = (m['session'] as num?)?.toInt() ?? 0;
    if (_session != null && s != _session) return;
    _session ??= s;
    final ready = m['ready'] == true;
    final ended = m['ended'] == true;
    final error = m['error'] as String?;
    final durationMs = (m['durationMs'] as num?)?.toInt() ?? 0;
    final width = (m['videoWidth'] as num?)?.toDouble() ?? 0;
    final height = (m['videoHeight'] as num?)?.toDouble() ?? 0;
    _bufferedMs = (m['bufferedMs'] as num?)?.toInt() ?? 0;
    final next = VideoPlayerValue(
      duration: Duration(milliseconds: durationMs),
      size: Size(width, height),
      position: Duration(milliseconds: (m['positionMs'] as num?)?.toInt() ?? 0),
      isInitialized: ready,
      isPlaying: m['playing'] == true,
      isLooping: m['looping'] == true,
      isBuffering: m['buffering'] == true && !ended,
      volume: (m['volume'] as num?)?.toDouble() ?? 1.0,
      playbackSpeed: (m['speed'] as num?)?.toDouble() ?? 1.0,
      rotationCorrection: 0,
      errorDescription: error,
      isCompleted: ended,
    );
    if (error != null && !_firstReady.isCompleted) {
      _initError = error;
    }
    if (!_firstReady.isCompleted &&
        (ready || (error != null && error.isNotEmpty))) {
      _firstReady.complete();
    }
    final cur = _value.value;
    final same = cur.duration == next.duration &&
        cur.position == next.position &&
        cur.size == next.size &&
        cur.isInitialized == next.isInitialized &&
        cur.isPlaying == next.isPlaying &&
        cur.isLooping == next.isLooping &&
        cur.isBuffering == next.isBuffering &&
        cur.volume == next.volume &&
        cur.playbackSpeed == next.playbackSpeed &&
        cur.errorDescription == next.errorDescription &&
        cur.isCompleted == next.isCompleted;
    if (!same) _value.value = next;
  }

  Future<void> _call(String method, [Map<String, dynamic>? args]) async {
    if (_disposed && method != 'release') return;
    try {
      await _channel.invokeMethod<void>(method, <String, dynamic>{
        if (_session != null) 'session': _session,
        ...?args,
      });
    } catch (_) {}
  }

  Future<void> _cleanup() async {
    if (_disposed) return;
    _disposed = true;
    try {
      await _channel.invokeMethod<void>('release', <String, dynamic>{
        if (_session != null) 'session': _session,
      });
    } catch (_) {}
    if (identical(_active, this)) {
      _active = null;
      try {
        _channel.setMethodCallHandler(null);
      } catch (_) {}
    }
  }

  @override
  ValueListenable<VideoPlayerValue> get values => _value;

  @override
  Widget videoWidget() => Texture(
        textureId: _textureId,
        filterQuality: FilterQuality.low,
      );

  @override
  Widget progressWidget({bool allowScrubbing = true}) => _NativeProgressBar(
        core: this,
        allowScrubbing: allowScrubbing,
      );

  @override
  bool get ready => _value.value.isInitialized;

  @override
  String? get error => _value.value.errorDescription;

  @override
  bool get isPlaying => _value.value.isPlaying;

  @override
  Duration get position => _value.value.position;

  @override
  Duration get duration => _value.value.duration;

  @override
  double get aspectRatio {
    final ar = _value.value.aspectRatio;
    return ar > 0 && ar.isFinite ? ar : 16 / 9;
  }

  @override
  Future<void> play() => _call('play');

  @override
  Future<void> pause() => _call('pause');

  @override
  Future<void> seekTo(Duration position) {
    final total = _value.value.duration;
    var target = position;
    if (target < Duration.zero) target = Duration.zero;
    if (total > Duration.zero && target > total) target = total;
    if (target == _value.value.position) return Future<void>.value();
    return _call('seekTo', <String, dynamic>{'positionMs': target.inMilliseconds});
  }

  @override
  Future<void> setSpeed(double speed) =>
      _call('setSpeed', <String, dynamic>{'speed': speed.clamp(0.25, 4.0)});

  @override
  Future<void> setVolume(double volume) =>
      _call('setVolume', <String, dynamic>{'volume': volume.clamp(0.0, 1.0)});

  @override
  Future<void> setLooping(bool value) =>
      _call('setLooping', <String, dynamic>{'looping': value});

  @override
  Future<List<VideoTrack>> videoTracks() async => const <VideoTrack>[];

  @override
  Future<void> selectVideoTrack(VideoTrack? track) async {}

  @override
  Future<List<VideoAudioTrack>> audioTracks() async => const <VideoAudioTrack>[];

  @override
  Future<void> selectAudioTrack(String id) async {}

  @override
  Future<void> setSubtitle(String content, String name) async {}

  @override
  Future<void> clearSubtitle() async {}

  @override
  Future<void> dispose() => _cleanup();
}

/// 原生内核的进度条：数据来自 `NativePlayerCore.values`，外观沿用原来的三色条。
class _NativeProgressBar extends StatelessWidget {
  const _NativeProgressBar({required this.core, required this.allowScrubbing});

  final NativePlayerCore core;
  final bool allowScrubbing;

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<VideoPlayerValue>(
      valueListenable: core.values,
      builder: (context, v, _) {
        final total = v.duration.inMilliseconds;
        final pos = total > 0
            ? (v.position.inMilliseconds / total).clamp(0.0, 1.0).toDouble()
            : 0.0;
        final buf = total > 0
            ? (core._bufferedPositionMs / total).clamp(0.0, 1.0).toDouble()
            : 0.0;
        final bar = SizedBox(
          height: 18,
          child: Stack(
            alignment: Alignment.centerLeft,
            children: <Widget>[
              Container(
                height: 4,
                decoration: BoxDecoration(
                  color: Colors.white24,
                  borderRadius: BorderRadius.circular(2),
                ),
              ),
              FractionallySizedBox(
                widthFactor: buf,
                child: Container(
                  height: 4,
                  decoration: BoxDecoration(
                    color: Colors.white38,
                    borderRadius: BorderRadius.circular(2),
                  ),
                ),
              ),
              FractionallySizedBox(
                widthFactor: pos,
                child: Container(
                  height: 4,
                  decoration: BoxDecoration(
                    color: const Color(0xFF4C8DFF),
                    borderRadius: BorderRadius.circular(2),
                  ),
                ),
              ),
              if (allowScrubbing)
                Align(
                  alignment: Alignment(pos * 2 - 1, 0),
                  child: Container(
                    width: 12,
                    height: 12,
                    decoration: const BoxDecoration(
                      color: Color(0xFF4C8DFF),
                      shape: BoxShape.circle,
                    ),
                  ),
                ),
            ],
          ),
        );
        if (!allowScrubbing || total <= 0) return bar;
        return LayoutBuilder(
          builder: (context, constraints) {
            void seekAt(double dx) {
              final width = constraints.maxWidth;
              if (width <= 0) return;
              final ratio = (dx / width).clamp(0.0, 1.0);
              core.seekTo(Duration(milliseconds: (total * ratio).round()));
            }

            return GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTapDown: (d) => seekAt(d.localPosition.dx),
              onHorizontalDragUpdate: (d) => seekAt(d.localPosition.dx),
              child: bar,
            );
          },
        );
      },
    );
  }
}

/// 播放器内可选的倍速档位。
const List<double> kPlaybackSpeeds = <double>[
  0.5,
  0.75,
  1.0,
  1.25,
  1.5,
  2.0,
  3.0,
];

String formatSpeed(double speed) =>
    speed == speed.roundToDouble() ? '${speed.toInt()}x' : '${speed}x';

String formatDuration(Duration d) {
  final h = d.inHours;
  final m = d.inMinutes.remainder(60).toString().padLeft(2, '0');
  final s = d.inSeconds.remainder(60).toString().padLeft(2, '0');
  return h > 0 ? '$h:$m:$s' : '$m:$s';
}

String videoTrackLabel(VideoTrack t) {
  if (t.width != null && t.height != null && t.height! > 0) {
    return '${t.height}p';
  }
  if (t.label != null && t.label!.trim().isNotEmpty) return t.label!.trim();
  if (t.bitrate != null && t.bitrate! > 0) {
    return '${(t.bitrate! / 1000).round()} kbps';
  }
  return '画质 ${t.id}';
}

String audioTrackLabel(VideoAudioTrack t) {
  final parts = <String>[
    if (t.label != null && t.label!.trim().isNotEmpty) t.label!.trim(),
    if (t.language != null && t.language!.trim().isNotEmpty) t.language!.trim(),
    if (t.channelCount != null) '${t.channelCount}ch',
    if (t.codec != null && t.codec!.trim().isNotEmpty) t.codec!.trim(),
  ];
  return parts.isEmpty ? '音轨 ${t.id}' : parts.join(' · ');
}
