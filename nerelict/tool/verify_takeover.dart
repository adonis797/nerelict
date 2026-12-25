import 'dart:io';

import 'package:nerelict/models/media_format_hint.dart';
import 'package:nerelict/services/playback_identity.dart';
import 'package:nerelict/services/player_probe_js.dart';
import 'package:nerelict/services/takeover_arbiter.dart';

int _passed = 0;
final List<String> _failures = <String>[];

void check(bool ok, String label) {
  if (ok) {
    _passed++;
    stdout.writeln('  ✓ $label');
  } else {
    _failures.add(label);
    stdout.writeln('  ✗ $label');
  }
}

class FakeClock implements TakeoverTimerScheduler {
  Duration current = Duration.zero;
  final List<_FakeTimer> _timers = <_FakeTimer>[];
  int _seq = 0;

  @override
  Object schedule(Duration delay, void Function() callback) {
    final timer = _FakeTimer(
      id: ++_seq,
      due: current + (delay.isNegative ? Duration.zero : delay),
      callback: callback,
    );
    _timers.add(timer);
    return timer;
  }

  @override
  void cancel(Object handle) {
    if (handle is _FakeTimer) handle.cancelled = true;
    _timers.remove(handle);
  }

  void advance(Duration delta) {
    final target = current + delta;
    while (true) {
      _FakeTimer? next;
      for (final timer in _timers) {
        if (timer.cancelled || timer.due > target) continue;
        if (next == null ||
            timer.due < next.due ||
            (timer.due == next.due && timer.id < next.id)) {
          next = timer;
        }
      }
      if (next == null) break;
      _timers.remove(next);
      current = next.due;
      if (!next.cancelled) next.callback();
    }
    current = target;
  }
}

class _FakeTimer {
  _FakeTimer({
    required this.id,
    required this.due,
    required this.callback,
  });

  final int id;
  final Duration due;
  final void Function() callback;
  bool cancelled = false;
}

class Harness {
  Harness() {
    arbiter = TakeoverArbiter(
      windowId: 'main',
      now: () => clock.current,
      timers: clock,
      onEffect: effects.add,
    );
  }

  final FakeClock clock = FakeClock();
  final List<TakeoverEffect> effects = <TakeoverEffect>[];
  late final TakeoverArbiter arbiter;

  int gen() => arbiter.beginDocument('https://site.test/watch');

  void down(
    int id, {
    double x = 100,
    double y = 120,
    String page = 'https://site.test/watch',
    String title = '测试视频',
    bool trusted = true,
  }) {
    arbiter.pointerDown(
      TakeoverPointerDown(
        sessionId: id,
        x: x,
        y: y,
        pageUrl: page,
        title: title,
        trusted: trusted,
        generation: arbiter.pageGeneration,
      ),
    );
  }

  void up(
    int id, {
    double x = 100,
    double y = 120,
    bool trusted = true,
  }) {
    arbiter.pointerUp(
      TakeoverPointerUp(
        sessionId: id,
        x: x,
        y: y,
        trusted: trusted,
        generation: arbiter.pageGeneration,
      ),
    );
  }

  void click(
    int id, {
    String page = 'https://site.test/watch',
    String title = '测试视频',
    bool trusted = true,
  }) {
    arbiter.trustedClick(
      TakeoverClick(
        sessionId: id,
        x: 100,
        y: 120,
        pageUrl: page,
        title: title,
        trusted: trusted,
        generation: arbiter.pageGeneration,
      ),
    );
  }

  void confirm(int id) {
    down(id);
    clock.advance(const Duration(milliseconds: 80));
    up(id);
  }

  void meta({
    int seq = 1,
    String request = 'https://cdn.test/stream',
    String? effective,
    String origin = '',
    Map<String, String> headers = const <String, String>{},
    String contentType = '',
    ManifestEvidence manifest = ManifestEvidence.none,
    bool crossOriginRedirect = false,
  }) {
    arbiter.observeRequest(
      TakeoverRequestMeta(
        requestSeq: seq,
        requestUrl: request,
        effectiveUrl: effective ?? request,
        headerOrigin: origin,
        headers: headers,
        contentType: contentType,
        manifest: manifest,
        crossOriginRedirect: crossOriginRedirect,
        generation: arbiter.pageGeneration,
      ),
    );
  }

  void candidate({
    required String url,
    int? sid,
    int? seq,
    MediaFormatHint? hint,
    bool visible = true,
    bool active = false,
    bool playback = false,
    bool newPlayer = false,
    bool overlay = false,
    int score = 0,
    int? targetKey,
    String title = '',
    String from = '',
    int quality = 0,
  }) {
    arbiter.observeCandidate(
      TakeoverCandidate(
        url: url,
        sessionId: sid,
        requestSeq: seq,
        formatHint: hint,
        visible: visible,
        activePlayback: active,
        playbackEvidence: playback,
        newPlayer: newPlayer,
        overlay: overlay,
        overlayScore: score,
        targetKey: targetKey,
        title: title,
        from: from,
        quality: quality,
        generation: arbiter.pageGeneration,
      ),
    );
  }

  List<T> effectsOf<T extends TakeoverEffect>() =>
      effects.whereType<T>().toList(growable: false);
}

void main() {
  stdout.writeln('=== 1. 格式提示兼容 ===');
  check(MediaFormatHint.fromWire('hls') == MediaFormatHint.hls, 'hls 可解析');
  check(MediaFormatHint.fromWire('mp4') == MediaFormatHint.unknown,
      '未知非空值收敛为 unknown');
  check(MediaFormatHint.fromWire(null) == null, '缺失字段返回 null');
  check(
      MediaFormatHint.inferFromUrl('https://a/x.m3u8?t=1') ==
          MediaFormatHint.hls,
      '后缀回退识别 HLS');
  check(MediaFormatHint.inferFromUrl('https://a/noext') == null, '无后缀不猜');

  stdout.writeln('=== 2. 确认点击：700ms / 12px / isTrusted ===');
  {
    final h = Harness();
    h.gen();
    h.down(1);
    h.clock.advance(const Duration(milliseconds: 699));
    h.up(1);
    check(h.arbiter.activeSession?.sessionId == 1, '699ms 抬起确认点击');
  }
  {
    final h = Harness();
    h.gen();
    h.down(1);
    h.clock.advance(const Duration(milliseconds: 701));
    h.up(1);
    check(h.arbiter.activeSession == null, '超过 700ms 的长按不算');
    h.click(1);
    check(h.arbiter.activeSession == null, '长按之后的同一次可信 click 也被事务抑制');
  }
  {
    final h = Harness();
    h.gen();
    h.down(1);
    h.clock.advance(const Duration(milliseconds: 20));
    h.arbiter.pointerMove(
      1,
      112,
      120,
      generation: h.arbiter.pageGeneration,
    );
    h.up(1, x: 112);
    check(h.arbiter.activeSession?.sessionId == 1, '恰好 12px 位移仍确认');
  }
  {
    final h = Harness();
    h.gen();
    h.down(1);
    h.arbiter.pointerMove(
      1,
      113,
      120,
      generation: h.arbiter.pageGeneration,
    );
    check(h.arbiter.activeSession == null, '超过 12px 立即取消暂定会话');
  }
  {
    final h = Harness();
    h.gen();
    h.click(1, trusted: false);
    h.down(2, trusted: false);
    check(
        h.arbiter.activeSession == null &&
            h.arbiter.phase == TakeoverPhase.idle,
        '脚本 .click() 等不可信事件不建会话');
  }
  {
    final h = Harness();
    h.gen();
    h.click(1);
    check(h.arbiter.activeSession?.sessionId == 1,
        '键盘 / TalkBack 的直接可信 click 立即确认');
  }
  {
    final h = Harness();
    h.gen();
    h.down(1);
    h.clock.advance(const Duration(milliseconds: 80));
    h.click(1);
    check(h.arbiter.activeSession?.sessionId == 1,
        '仅 pointerdown 后同一会话的可信 click 也能确认');
  }
  {
    final h = Harness();
    h.gen();
    h.down(1);
    h.up(1);
    h.click(1);
    final count = h.arbiter.activeSession;
    check(count?.sessionId == 1, 'pointerup + click 只确认同一会话');
  }

  stdout.writeln('=== 3. 确认前缓存与双开关真值表 ===');
  {
    final h = Harness();
    h.gen();
    h.down(1);
    h.candidate(url: 'https://cdn.test/a.m3u8', sid: 1);
    h.clock.advance(const Duration(milliseconds: 100));
    check(h.effects.isEmpty && h.arbiter.phase == TakeoverPhase.provisional,
        '确认前候选只缓存，不启动仲裁');
    h.up(1);
    h.clock.advance(const Duration(milliseconds: 499));
    check(h.effectsOf<StopSoundEffect>().isEmpty, '确认后 500ms 内仍观察');
    h.clock.advance(const Duration(milliseconds: 1));
    check(h.effectsOf<StopSoundEffect>().length == 1, '确认前候选在确认后 500ms 落定');
  }
  {
    final h = Harness();
    h.gen();
    h.arbiter.setAutoTakeover(false);
    h.click(1);
    h.candidate(
      url: 'https://cdn.test/overlay.m3u8',
      sid: 1,
      overlay: true,
      score: 80,
    );
    h.clock.advance(const Duration(milliseconds: 600));
    check(
        h.effectsOf<ManualFloatEffect>().length == 1 &&
            h.effectsOf<StopSoundEffect>().isEmpty,
        '自动接管关：浮层只给手动浮标，不自动打开');
  }
  {
    final h = Harness();
    h.gen();
    h.arbiter.setClickCapture(false);
    h.click(1);
    h.candidate(url: 'https://cdn.test/a.mp4', active: true);
    final direct = h.arbiter.startDirectMedia(
      url: 'https://cdn.test/page.m3u8',
      title: '直链',
    );
    check(
        h.arbiter.activeSession?.sessionId != 1 &&
            h.arbiter.activeSession?.sessionId == 0,
        '点击捕获关：普通页不接管，仍允许当前页媒体直链');
    check(direct, '点击捕获关时媒体直链隐式会话可启动');
  }
  {
    final h = Harness();
    h.gen();
    h.arbiter.setAutoTakeover(false);
    h.arbiter.setClickCapture(false);
    h.click(1);
    check(
      !h.arbiter.startDirectMedia(url: 'https://cdn.test/page.m3u8'),
      '两项都关：媒体直链也不自动打开',
    );
  }

  stdout.writeln('=== 4. 固定 500ms / 16s 窗口与分片 ===');
  {
    final h = Harness();
    h.gen();
    h.confirm(1);
    h.clock.advance(const Duration(milliseconds: 300));
    h.candidate(url: 'https://cdn.test/a.m3u8', sid: 1);
    h.clock.advance(const Duration(milliseconds: 300));
    h.candidate(url: 'https://cdn.test/a.m3u8', sid: 1);
    h.clock.advance(const Duration(milliseconds: 199));
    check(h.effectsOf<StopSoundEffect>().isEmpty, '后续候选不重置 500ms 窗口');
    h.clock.advance(const Duration(milliseconds: 1));
    check(h.effectsOf<StopSoundEffect>().length == 1, '从首个强候选起满 500ms 落定');
  }
  {
    final h = Harness();
    h.gen();
    h.confirm(1);
    h.candidate(
        url: 'https://cdn.test/a.ts', sid: 1, hint: MediaFormatHint.hls);
    h.clock.advance(const Duration(seconds: 2));
    h.candidate(url: 'https://cdn.test/a.m3u8', sid: 1);
    h.clock.advance(const Duration(milliseconds: 500));
    check(h.effectsOf<StopSoundEffect>().length == 1, '分片不启动也不延长计时');
  }
  {
    final h = Harness();
    h.gen();
    h.confirm(1);
    h.clock.advance(const Duration(seconds: 10));
    h.candidate(url: 'https://cdn.test/late.m3u8', sid: 1);
    h.clock.advance(const Duration(milliseconds: 500));
    check(h.effectsOf<StopSoundEffect>().length == 1, '10 秒出现的首个强候选仍可落定');
  }
  {
    final h = Harness();
    h.gen();
    h.confirm(1);
    h.clock.advance(const Duration(milliseconds: 15999));
    h.candidate(url: 'https://cdn.test/late.m3u8', sid: 1);
    h.clock.advance(const Duration(milliseconds: 1));
    check(h.effectsOf<StopSoundEffect>().length == 1, '16 秒边界内的强候选不被丢弃');
  }
  {
    final h = Harness();
    h.gen();
    h.confirm(1);
    h.clock.advance(const Duration(milliseconds: 16001));
    h.candidate(url: 'https://cdn.test/too-late.m3u8', sid: 1);
    h.clock.advance(const Duration(milliseconds: 600));
    check(h.effectsOf<StopSoundEffect>().isEmpty, '超过 16 秒的候选不自动接管');
  }

  stdout.writeln('=== 5. 固定优先级与同级歧义 ===');
  {
    final h = Harness();
    h.gen();
    h.confirm(1);
    h.candidate(
      url: 'https://cdn.test/video.mp4',
      sid: 1,
      active: true,
      playback: true,
    );
    h.candidate(
      url: 'https://cdn.test/player.m3u8',
      sid: 1,
      newPlayer: true,
      overlay: true,
    );
    h.meta(
      seq: 5,
      request: 'https://cdn.test/master',
      contentType: 'application/vnd.apple.mpegurl',
      manifest: ManifestEvidence.master,
    );
    h.candidate(url: 'https://cdn.test/master', sid: 1, seq: 5);
    h.clock.advance(const Duration(milliseconds: 500));
    final stop = h.effectsOf<StopSoundEffect>().singleOrNull;
    h.arbiter.completeStopSound(stop!.token, success: true);
    final open = h.effectsOf<OpenPlayerEffect>().single;
    check(
        open.decision.url == 'https://cdn.test/video.mp4' &&
            open.decision.tier == TakeoverCandidateTier.activeVideo,
        '活动视频压过新播放器播放列表与已验证 master');
  }
  {
    final h = Harness();
    h.gen();
    h.confirm(1);
    h.candidate(
      url: 'https://cdn.test/new.m3u8',
      sid: 1,
      newPlayer: true,
    );
    h.meta(
      seq: 2,
      request: 'https://cdn.test/master',
      contentType: 'application/vnd.apple.mpegurl',
      manifest: ManifestEvidence.master,
    );
    h.candidate(url: 'https://cdn.test/master', sid: 1, seq: 2);
    h.clock.advance(const Duration(milliseconds: 500));
    final stop = h.effectsOf<StopSoundEffect>().single;
    h.arbiter.completeStopSound(stop.token, success: true);
    check(
        h.effectsOf<OpenPlayerEffect>().single.decision.url ==
            'https://cdn.test/new.m3u8',
        '同次点击新播放器列表压过已有 master 文本');
  }
  {
    final h = Harness();
    h.gen();
    h.confirm(1);
    h.meta(
      seq: 1,
      request: 'https://cdn.test/a',
      contentType: 'application/vnd.apple.mpegurl',
      manifest: ManifestEvidence.master,
    );
    h.meta(
      seq: 2,
      request: 'https://cdn.test/b',
      contentType: 'application/vnd.apple.mpegurl',
      manifest: ManifestEvidence.master,
    );
    h.candidate(url: 'https://cdn.test/a', sid: 1, seq: 1);
    h.candidate(url: 'https://cdn.test/b', sid: 1, seq: 2);
    h.clock.advance(const Duration(milliseconds: 500));
    check(
        h.effectsOf<UnresolvedTakeoverEffect>().single.reason ==
                TakeoverUnresolvedReason.ambiguousCandidates &&
            h.effectsOf<StopSoundEffect>().isEmpty,
        '同级两个不同资源且无主播放器证据不猜');
  }
  {
    final h = Harness();
    h.gen();
    h.confirm(1);
    h.meta(
      seq: 1,
      request: 'https://cdn.test/a',
      contentType: 'application/vnd.apple.mpegurl',
      manifest: ManifestEvidence.master,
    );
    h.meta(
      seq: 2,
      request: 'https://cdn.test/b',
      contentType: 'application/vnd.apple.mpegurl',
      manifest: ManifestEvidence.master,
    );
    h.candidate(url: 'https://cdn.test/a', sid: 1, seq: 1);
    h.candidate(url: 'https://cdn.test/b', sid: 1, seq: 2);
    h.candidate(
      url: 'https://cdn.test/a',
      sid: 1,
      active: true,
      playback: true,
    );
    h.clock.advance(const Duration(milliseconds: 500));
    final stop = h.effectsOf<StopSoundEffect>().single;
    h.arbiter.completeStopSound(stop.token, success: true);
    check(
        h.effectsOf<OpenPlayerEffect>().single.decision.url ==
            'https://cdn.test/a',
        '活动主播放器证据消除同级歧义');
  }
  {
    final h = Harness();
    h.gen();
    h.confirm(1);
    h.candidate(
      url: 'https://cdn.test/preload.mp4',
      sid: 1,
      visible: false,
    );
    h.candidate(
      url: 'https://cdn.test/ad/preroll.m3u8',
      sid: 1,
    );
    h.candidate(url: 'blob:abc', sid: 1);
    h.candidate(url: 'data:video/mp4;base64,AA', sid: 1);
    h.clock.advance(const Duration(seconds: 16));
    check(h.effects.isEmpty, '隐藏预载、广告、blob/data 均不参与');
  }

  stdout.writeln('=== 6. 无后缀证据链与格式限制 ===');
  {
    final h = Harness();
    h.gen();
    h.confirm(1);
    h.meta(
      seq: 1,
      request: 'https://cdn.test/stream',
      contentType: 'application/vnd.apple.mpegurl',
      manifest: ManifestEvidence.master,
    );
    h.candidate(url: 'https://cdn.test/stream', sid: 1, seq: 1);
    h.clock.advance(const Duration(milliseconds: 500));
    final stop = h.effectsOf<StopSoundEffect>().single;
    h.arbiter.completeStopSound(stop.token, success: true);
    check(
      h.effectsOf<OpenPlayerEffect>().single.decision.formatHint ==
          MediaFormatHint.hls,
      '无后缀响应 MIME + master 证据识别为 HLS',
    );
  }
  {
    final h = Harness();
    h.gen();
    h.confirm(1);
    h.meta(
      seq: 1,
      request: 'https://cdn.test/stream',
      contentType: 'video/mp4',
    );
    h.candidate(url: 'https://cdn.test/stream', sid: 1, seq: 1);
    h.clock.advance(const Duration(seconds: 16));
    check(
        h.effectsOf<UnresolvedTakeoverEffect>().single.reason ==
                TakeoverUnresolvedReason.noStrongCandidate &&
            h.effectsOf<StopSoundEffect>().isEmpty,
        'video/mp4 只有 MIME 不足以认定主视频');
  }
  {
    final h = Harness();
    h.gen();
    h.confirm(1);
    h.meta(
      seq: 1,
      request: 'https://cdn.test/stream',
      contentType: 'video/mp4',
    );
    h.candidate(
      url: 'https://cdn.test/stream',
      sid: 1,
      seq: 1,
      playback: true,
      active: true,
    );
    h.clock.advance(const Duration(milliseconds: 500));
    final stop = h.effectsOf<StopSoundEffect>().single;
    h.arbiter.completeStopSound(stop.token, success: true);
    check(
      h.effectsOf<OpenPlayerEffect>().single.decision.formatHint ==
          MediaFormatHint.progressive,
      'video/mp4 加活动播放证据识别为渐进式',
    );
  }
  {
    final h = Harness();
    h.gen();
    h.confirm(1);
    h.candidate(
      url: 'https://cdn.test/unknown',
      sid: 1,
      hint: MediaFormatHint.unknown,
      newPlayer: true,
    );
    h.clock.advance(const Duration(seconds: 16));
    check(
        h.effectsOf<StopSoundEffect>().isEmpty &&
            h.effectsOf<UnresolvedTakeoverEffect>().isNotEmpty,
        '显式 unknown 不再用后缀/上下文猜测');
  }

  stdout.writeln('=== 7. 身份、Referer、跳源头与请求序号 ===');
  {
    final h = Harness();
    h.gen();
    h.down(1, page: 'https://site.test/old');
    h.clock.advance(const Duration(milliseconds: 50));
    h.arbiter.noteSpaUrlChanged('https://site.test/new');
    h.up(1);
    h.candidate(
      url: 'https://cdn.test/a.m3u8',
      sid: 1,
      newPlayer: true,
    );
    h.clock.advance(const Duration(milliseconds: 500));
    final stop = h.effectsOf<StopSoundEffect>().single;
    h.arbiter.completeStopSound(stop.token, success: true);
    final d = h.effectsOf<OpenPlayerEffect>().single.decision;
    check(
        d.referer == 'https://site.test/old', 'pushState 不取消且 Referer 保持点击前页面');
  }
  {
    final h = Harness();
    h.gen();
    h.meta(
      seq: 7,
      request: 'https://cdn.test/stream',
      origin: 'https://cdn.test',
      headers: <String, String>{
        'X-Token': 'secret',
        'Cookie': 'nope',
        'Authorization': 'Bearer good',
      },
      contentType: 'application/vnd.apple.mpegurl',
    );
    h.confirm(1);
    h.candidate(url: 'https://cdn.test/stream', sid: 1, seq: 7);
    h.clock.advance(const Duration(milliseconds: 500));
    final stop = h.effectsOf<StopSoundEffect>().single;
    h.arbiter.completeStopSound(stop.token, success: true);
    final d = h.effectsOf<OpenPlayerEffect>().single.decision;
    check(
        d.headers.length == 2 &&
            d.headers['X-Token'] == 'secret' &&
            d.headers['Authorization'] == 'Bearer good',
        '同源 HLS 保留白名单头并由 HeaderPolicy 二次清洗');
    check(d.requiresProxy && d.ephemeralHeaders && d.requestSeq == 7,
        '带自动头要求本地代理、标记临时并保留请求序号');
  }
  {
    final h = Harness();
    h.gen();
    h.meta(
      seq: 1,
      request: 'https://api.test/play',
      effective: 'https://cdn.other.test/video.m3u8',
      headers: <String, String>{'X-Token': 'secret'},
      contentType: 'application/vnd.apple.mpegurl',
    );
    h.confirm(1);
    h.candidate(
      url: 'https://cdn.other.test/video.m3u8',
      sid: 1,
      seq: 1,
    );
    h.clock.advance(const Duration(milliseconds: 500));
    final stop = h.effectsOf<StopSoundEffect>().single;
    h.arbiter.completeStopSound(stop.token, success: true);
    final d = h.effectsOf<OpenPlayerEffect>().single.decision;
    check(d.headers.isEmpty, '跨源重定向剥离鉴权头');
  }
  {
    final h = Harness();
    h.gen();
    h.meta(
      seq: 1,
      request: 'https://api.test/play',
      origin: 'https://api.test',
      headers: <String, String>{'X-Token': 'secret'},
      contentType: 'application/json',
    );
    h.confirm(1);
    h.candidate(
      url: 'https://cdn.other.test/video.mp4',
      sid: 1,
      seq: 1,
      playback: true,
      active: true,
    );
    h.clock.advance(const Duration(milliseconds: 500));
    final stop = h.effectsOf<StopSoundEffect>().single;
    h.arbiter.completeStopSound(stop.token, success: true);
    final d = h.effectsOf<OpenPlayerEffect>().single.decision;
    check(
      d.headers.isEmpty && d.requestSeq == null,
      '正文发现的跨域地址不继承请求头或请求序号',
    );
  }
  {
    final h = Harness();
    h.gen();
    h.meta(
      seq: 8,
      request: 'https://cdn.test/same',
      origin: 'https://cdn.test',
      headers: <String, String>{'X-Token': 'seq8'},
      contentType: 'application/vnd.apple.mpegurl',
    );
    h.meta(
      seq: 9,
      request: 'https://cdn.test/same',
      origin: 'https://cdn.test',
      headers: <String, String>{'X-Token': 'seq9'},
      contentType: 'application/vnd.apple.mpegurl',
    );
    h.confirm(1);
    h.candidate(url: 'https://cdn.test/same', sid: 1, seq: 8);
    h.clock.advance(const Duration(milliseconds: 500));
    final stop = h.effectsOf<StopSoundEffect>().single;
    h.arbiter.completeStopSound(stop.token, success: true);
    check(
      h.effectsOf<OpenPlayerEffect>().single.decision.headers['X-Token'] ==
          'seq8',
      '同 URL 两条请求按请求序号绑定，不串头',
    );
  }
  {
    final h = Harness();
    h.gen();
    h.meta(
      seq: 1,
      request: 'https://cdn.test/a',
      contentType: 'application/dash+xml',
      headers: <String, String>{'X-Token': 'secret'},
    );
    h.confirm(1);
    h.candidate(url: 'https://cdn.test/a', sid: 1, seq: 1);
    h.clock.advance(const Duration(seconds: 16));
    check(h.effectsOf<StopSoundEffect>().isEmpty, 'DASH 带自动鉴权头不自动打开');
  }

  stdout.writeln('=== 8. 300ms 停声与一次性消费 ===');
  {
    final h = Harness();
    h.gen();
    h.confirm(1);
    h.candidate(
      url: 'https://cdn.test/a.mp4',
      sid: 1,
      active: true,
      targetKey: 42,
    );
    h.clock.advance(const Duration(milliseconds: 500));
    final stop = h.effectsOf<StopSoundEffect>().single;
    check(
        stop.command.targetKey == 42 &&
            h.arbiter.phase == TakeoverPhase.stoppingSound,
        '落定后进入停声中并携带目标元素 key');
    h.arbiter.completeStopSound(stop.token, success: true);
    h.arbiter.completeStopSound(stop.token, success: true);
    check(
        h.effectsOf<OpenPlayerEffect>().length == 1 &&
            h.arbiter.phase == TakeoverPhase.consumed,
        '停声成功后只打开一次');
    h.clock.advance(const Duration(milliseconds: 300));
    check(h.effectsOf<OpenPlayerEffect>().length == 1, '消费后计时器不重复打开');
  }
  {
    final h = Harness();
    h.gen();
    h.confirm(1);
    h.candidate(url: 'https://cdn.test/a.mp4', sid: 1, active: true);
    h.clock.advance(const Duration(milliseconds: 500));
    final stop = h.effectsOf<StopSoundEffect>().single;
    h.arbiter.completeStopSound(stop.token, success: false);
    h.clock.advance(const Duration(milliseconds: 300));
    check(h.effectsOf<OpenPlayerEffect>().isEmpty, '停声失败立即取消且不打开');
  }
  {
    final h = Harness();
    h.gen();
    h.confirm(1);
    h.candidate(url: 'https://cdn.test/a.mp4', sid: 1, active: true);
    h.clock.advance(const Duration(milliseconds: 500));
    final stop = h.effectsOf<StopSoundEffect>().single;
    h.clock.advance(const Duration(milliseconds: 300));
    h.arbiter.completeStopSound(stop.token, success: true);
    check(h.effectsOf<OpenPlayerEffect>().isEmpty, '停声 300ms 超时后迟到成功不得再打开');
  }
  {
    final h = Harness();
    h.gen();
    h.confirm(1);
    h.candidate(url: 'https://cdn.test/a.mp4', sid: 1, active: true);
    h.clock.advance(const Duration(milliseconds: 500));
    final stop = h.effectsOf<StopSoundEffect>().single;
    h.clock.advance(const Duration(milliseconds: 299));
    h.arbiter.completeStopSound(stop.token, success: true);
    h.clock.advance(const Duration(milliseconds: 1));
    check(
        h.effectsOf<OpenPlayerEffect>().length == 1, '299ms 成功仍在 300ms 截止前放行');
  }

  stdout.writeln('=== 9. 生命周期、页面代次与新点击 ===');
  {
    final h = Harness();
    h.gen();
    h.confirm(1);
    h.candidate(url: 'https://cdn.test/a.m3u8', sid: 1);
    h.clock.advance(const Duration(milliseconds: 200));
    h.arbiter.spaPop();
    h.clock.advance(const Duration(milliseconds: 500));
    check(h.effectsOf<StopSoundEffect>().isEmpty, 'SPA popstate 取消待决任务');
  }
  {
    final h = Harness();
    h.gen();
    h.confirm(1);
    h.candidate(url: 'https://cdn.test/a.m3u8', sid: 1);
    h.clock.advance(const Duration(milliseconds: 200));
    h.arbiter.pageHide();
    h.clock.advance(const Duration(milliseconds: 500));
    check(h.effectsOf<StopSoundEffect>().isEmpty, 'pagehide 取消待决任务');
  }
  {
    final h = Harness();
    h.gen();
    h.confirm(1);
    h.candidate(url: 'https://cdn.test/a.m3u8', sid: 1);
    h.clock.advance(const Duration(milliseconds: 200));
    h.arbiter.setVisible(false);
    h.clock.advance(const Duration(milliseconds: 500));
    check(h.effectsOf<StopSoundEffect>().isEmpty, '标签切走 / 隐藏取消待决任务');
  }
  {
    final h = Harness();
    h.gen();
    h.confirm(1);
    h.candidate(url: 'https://cdn.test/a.m3u8', sid: 1);
    h.clock.advance(const Duration(milliseconds: 200));
    h.arbiter.setAutoTakeover(false);
    h.clock.advance(const Duration(milliseconds: 500));
    check(h.effectsOf<StopSoundEffect>().isEmpty, '开关变化取消待决任务');
  }
  {
    final h = Harness();
    h.gen();
    h.confirm(1);
    h.candidate(url: 'https://cdn.test/a.m3u8', sid: 1);
    h.clock.advance(const Duration(milliseconds: 200));
    h.confirm(2);
    h.clock.advance(const Duration(milliseconds: 500));
    check(h.effectsOf<StopSoundEffect>().isEmpty, '新点击取消旧待决任务，不延迟回弹');
    h.candidate(url: 'https://cdn.test/a.m3u8', sid: 2);
    h.clock.advance(const Duration(milliseconds: 500));
    check(h.effectsOf<StopSoundEffect>().length == 1, '新点击可立即重开同一地址');
  }
  {
    final h = Harness();
    h.gen();
    h.confirm(1);
    h.candidate(url: 'https://cdn.test/a.m3u8', sid: 1);
    h.clock.advance(const Duration(milliseconds: 480));
    h.down(2);
    h.clock.advance(const Duration(milliseconds: 100));
    check(
      h.effectsOf<StopSoundEffect>().isEmpty,
      '新 pointerdown 立即取消快到点的旧会话',
    );
  }
  {
    final h = Harness();
    final first = h.gen();
    h.confirm(1);
    h.candidate(url: 'https://cdn.test/a.m3u8', sid: 1);
    h.clock.advance(const Duration(milliseconds: 200));
    final second = h.arbiter.beginDocument('https://site.test/reload');
    check(second == first + 1, '主文档重载递增页面代次');
    h.candidate(url: 'https://cdn.test/a.m3u8', sid: 1);
    h.clock.advance(const Duration(milliseconds: 500));
    check(h.effectsOf<StopSoundEffect>().isEmpty, '重载后旧代次迟到消息不再生效');
  }
  {
    final h = Harness();
    h.gen();
    h.confirm(1);
    h.candidate(url: 'https://cdn.test/a.m3u8', sid: 1);
    h.clock.advance(const Duration(milliseconds: 200));
    h.arbiter.dispose();
    h.clock.advance(const Duration(seconds: 20));
    check(h.effects.isEmpty, 'dispose 取消所有计时器且不再产出效果');
  }
  {
    final h = Harness();
    h.gen();
    check(
      h.arbiter.startDirectMedia(url: 'https://cdn.test/direct.m3u8'),
      '媒体直链建立隐式会话',
    );
    check(
      !h.arbiter.startDirectMedia(url: 'https://cdn.test/direct.m3u8'),
      '媒体直链每代次最多一次',
    );
    h.clock.advance(const Duration(milliseconds: 500));
    final stop = h.effectsOf<StopSoundEffect>().single;
    h.arbiter.completeStopSound(stop.token, success: true);
    check(h.effectsOf<OpenPlayerEffect>().length == 1, '媒体直链经过同一停声流程后打开');
  }

  stdout.writeln('=== 10. 0.9.9 会话绑定与规范化边界 ===');
  {
    final h = Harness();
    h.gen();
    h.confirm(1);
    h.candidate(url: 'https://cdn.test/no-session.m3u8');
    h.clock.advance(const Duration(seconds: 17));
    check(
      h.effects.isEmpty && h.arbiter.activeSession == null,
      '没有 sessionId 的候选不会进入仲裁',
    );
  }
  {
    final h = Harness();
    h.gen();
    h.down(1);
    h.clock.advance(const Duration(milliseconds: 700));
    h.click(1);
    check(
      h.arbiter.activeSession == null,
      '长按结束后 1.2 秒内的迟到 click 被抑制',
    );
    h.gen();
    h.click(1);
    check(
      h.arbiter.activeSession?.sessionId == 1,
      '主文档重载会清掉点击抑制与旧会话号',
    );
  }
  {
    final h = Harness();
    h.gen();
    h.confirm(1);
    h.meta(
      seq: 1,
      request: 'https://cdn.test/same-url',
      contentType: 'application/vnd.apple.mpegurl',
    );
    h.meta(
      seq: 2,
      request: 'https://cdn.test/same-url',
      contentType: 'application/vnd.apple.mpegurl',
    );
    h.candidate(url: 'https://cdn.test/same-url', sid: 1);
    h.clock.advance(const Duration(milliseconds: 500));
    final stop = h.effectsOf<StopSoundEffect>().singleOrNull;
    if (stop != null) {
      h.arbiter.completeStopSound(stop.token, success: true);
    }
    final open = h.effectsOf<OpenPlayerEffect>().singleOrNull;
    check(
      open?.decision.formatHint == MediaFormatHint.hls,
      '同 URL 多条请求格式一致时可据元数据落定为 HLS',
    );
  }
  {
    final h = Harness();
    h.gen();
    h.confirm(1);
    h.meta(
      seq: 1,
      request: 'https://origin.test/redirect',
      effective: 'https://CDN.test:443/a/../video.m3u8?token=one#part',
      contentType: 'application/vnd.apple.mpegurl',
    );
    h.candidate(
      url: 'https://origin.test/redirect',
      sid: 1,
      seq: 1,
      active: true,
      playback: true,
    );
    h.candidate(
      url: 'https://cdn.test/video.m3u8?token=two',
      sid: 1,
      hint: MediaFormatHint.hls,
      active: true,
      playback: true,
    );
    h.clock.advance(const Duration(milliseconds: 500));
    final stop = h.effectsOf<StopSoundEffect>().singleOrNull;
    if (stop != null) {
      h.arbiter.completeStopSound(stop.token, success: true);
    }
    final open = h.effectsOf<OpenPlayerEffect>().singleOrNull;
    check(
      open?.decision.url == 'https://cdn.test/video.m3u8?token=one',
      '跨源重定向与路径规范化后同一资源归入同一活动组',
    );
  }
  {
    final h = Harness();
    h.gen();
    h.confirm(1);
    h.candidate(url: 'https://cdn.test/a.m3u8', sid: 1);
    h.clock.advance(const Duration(milliseconds: 500));
    final stop = h.effectsOf<StopSoundEffect>().single;
    h.arbiter.dispose();
    h.arbiter.completeStopSound(stop.token, success: true);
    h.clock.advance(const Duration(seconds: 2));
    check(
      h.effectsOf<OpenPlayerEffect>().isEmpty &&
          h.arbiter.phase == TakeoverPhase.idle,
      'dispose 后迟到的停声成功回调不再打开播放器',
    );
  }

  stdout.writeln('=== 11. 0.9.16 flashvars 档、质量代表与解析 ===');
  {
    final h = Harness();
    h.gen();
    h.confirm(1);
    h.candidate(
      url: 'https://cdn.test/video.mp4',
      sid: 1,
      hint: MediaFormatHint.progressive,
      active: true,
      playback: true,
    );
    h.candidate(
      url: 'https://rule34video.com/get_file/54/h/4789916_1080p.mp4/?v-acctoken=a',
      sid: 1,
      hint: MediaFormatHint.progressive,
      from: 'flashvars',
      quality: 1080,
      title: 'video_title 标题',
    );
    h.clock.advance(const Duration(milliseconds: 500));
    final stop = h.effectsOf<StopSoundEffect>().singleOrNull;
    if (stop != null) {
      h.arbiter.completeStopSound(stop.token, success: true);
    }
    final open = h.effectsOf<OpenPlayerEffect>().singleOrNull;
    check(
      open?.decision.tier == TakeoverCandidateTier.activeVideo &&
          open?.decision.url == 'https://cdn.test/video.mp4',
      '活动视频仍压过 flashvars 档',
    );
  }
  {
    final h = Harness();
    h.gen();
    h.confirm(1);
    h.candidate(
      url: 'https://cdn.test/new.m3u8',
      sid: 1,
      newPlayer: true,
    );
    h.candidate(
      url: 'https://rule34video.com/get_file/54/h/4789916_1080p.mp4/?v-acctoken=a',
      sid: 1,
      hint: MediaFormatHint.progressive,
      from: 'flashvars',
      quality: 1080,
      title: 'video_title 标题',
    );
    h.clock.advance(const Duration(milliseconds: 500));
    final stop = h.effectsOf<StopSoundEffect>().singleOrNull;
    if (stop != null) {
      h.arbiter.completeStopSound(stop.token, success: true);
    }
    final open = h.effectsOf<OpenPlayerEffect>().singleOrNull;
    check(
      open?.decision.tier == TakeoverCandidateTier.flashvars &&
          open?.decision.url.contains('1080p.mp4') == true &&
          open?.decision.title == 'video_title 标题' &&
          open?.decision.requiresProxy == false,
      'flashvars 档压过新播放器列表，标题取 video_title 且直连不代理',
    );
  }
  {
    final h = Harness();
    h.gen();
    h.confirm(1);
    h.candidate(
      url: 'https://rule34video.com/get_file/54/h/4789916_1080p.mp4/?v-acctoken=a',
      sid: 1,
      hint: MediaFormatHint.progressive,
      from: 'flashvars',
      quality: 720,
      title: 'video_title 标题',
    );
    h.candidate(
      url: 'https://rule34video.com/get_file/54/h/4789916_1080p.mp4/?v-acctoken=b',
      sid: 1,
      hint: MediaFormatHint.progressive,
      from: 'flashvars',
      quality: 1080,
      title: 'video_title 标题',
    );
    h.clock.advance(const Duration(milliseconds: 500));
    final stop = h.effectsOf<StopSoundEffect>().singleOrNull;
    if (stop != null) {
      h.arbiter.completeStopSound(stop.token, success: true);
    }
    final open = h.effectsOf<OpenPlayerEffect>().singleOrNull;
    check(
      open?.decision.tier == TakeoverCandidateTier.flashvars &&
          open?.decision.url.endsWith('v-acctoken=b') == true,
      '同组代表先按 quality 取最高（1080 压过 720）',
    );
  }
  {
    const html = r'''
<html><head><script>
  var flashvars = {
    'video_title': 'Sample Video Title',
    video_url: 'https://rule34video.com/get_file/54/old360/4789000/4789916/4789916_360.mp4/?v-acctoken=old',
    video_url_text: '360p',
    video_alt_url: "https://rule34video.com/get_file/54/old480/4789000/4789916/4789916_480p.mp4/?v-acctoken=old",
    video_alt_url_text: '480p',
    video_alt_url2: 'https://rule34video.com/get_file/54/old720/4789000/4789916/4789916_720p.mp4/?v-acctoken=old',
    video_alt_url2_text: '720p',
    video_alt_url3: 'https://rule34video.com/get_file/54/old1080/4789000/4789916/4789916_1080p.mp4/?v-acctoken=old',
    video_alt_url3_text: '1080p',
    event_reporting2: 'https://rule34video.com/get_file/54/oldmaster/4789916.mp4/?v-acctoken=old',
    adv_pre_duration_text: 'This ad will end in %time seconds',
    nested: { close: '}' }
  };
</script></head></html>
''';
    final parsed = parseFlashvarsHtml(html);
    check(
      parsed != null &&
          parsed.title == 'Sample Video Title' &&
          parsed.tracks.length == 4 &&
          parsed.tracks.map((t) => t.label).join(',') == '360p,480p,720p,1080p' &&
          parsed.tracks.map((t) => t.quality).join(',') == '360,480,720,1080' &&
          parsed.best?.url.contains('4789916_1080p.mp4') == true,
      'parseFlashvarsHtml 取四档直链与白名单档位标签，忽略其它 *_text 与非视频键',
    );
    final stale =
        'https://rule34video.com/get_file/54/old1080/4789000/4789916/4789916_1080p.mp4/?v-acctoken=expired';
    final refreshed = parsed == null
        ? null
        : refreshedFlashvarsUrl(staleUrl: stale, fresh: parsed);
    check(
      refreshed != null &&
          refreshed.contains('4789916_1080p.mp4') &&
          refreshed.contains('v-acctoken=old'),
      'refreshedFlashvarsUrl 按文件名匹配同分辨率新地址',
    );
    check(
      refreshedFlashvarsUrl(
            staleUrl:
                'https://rule34video.com/get_file/54/old1080/4789000/4789916/4789916_2160p.mp4/?v-acctoken=expired',
            fresh: parsed!,
          ) ==
          null,
      'refreshedFlashvarsUrl 找不到同分辨率档位时返回 null',
    );
    check(
      refreshedFlashvarsUrl(
            staleUrl: parsed.tracks.last.url,
            fresh: parsed,
          ) ==
          null,
      'refreshedFlashvarsUrl 新地址与旧地址相同返回 null',
    );
    check(parseFlashvarsHtml('<html>no flashvars here</html>') == null,
        '页面没有 flashvars 时返回 null');
  }
  {
    final a = playbackMemoryKeyForUri(Uri.parse(
        'https://rule34video.com/get_file/54/h/4789916/4789916_1080p.mp4/?v-acctoken=aaa'));
    final b = playbackMemoryKeyForUri(Uri.parse(
        'https://rule34video.com/get_file/54/h/4789916/4789916_1080p.mp4/?v-acctoken=bbb'));
    check(
      a == b && !a.contains('v-acctoken'),
      '续播键忽略 v-acctoken，换 token 后仍是同一视频',
    );
  }

  stdout.writeln('');
  if (_failures.isEmpty) {
    stdout.writeln('全部通过：$_passed 项断言');
  } else {
    stdout.writeln('通过 $_passed 项，失败 ${_failures.length} 项：');
    for (final failure in _failures) {
      stdout.writeln('  - $failure');
    }
    exitCode = 1;
  }
}
