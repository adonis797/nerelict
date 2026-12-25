// 0.9.18 回归：标题识别增强 + 下载进度（百分比 + 网速）。
// 纯 Dart，可 `dart run tool/verify_v918.dart`，不依赖 Flutter 引擎 / 网络 / 设备。
import 'dart:io';

import 'package:nerelict/models/download_task.dart';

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

String get projectRoot =>
    File.fromUri(Platform.script).parent.parent.path.replaceAll('\\', '/');

String read(String path) {
  final f = File('$projectRoot/$path');
  return f.existsSync() ? f.readAsStringSync() : '';
}

DownloadTask _task() => DownloadTask(id: 't', url: 'https://x.test/v.mp4', title: 't');

void main() {
  stdout.writeln('=== 1. DownloadSpeedMeter 速度计 ===');
  {
    final m = DownloadSpeedMeter();
    m.note(0, at: 1000);
    m.note(100000, at: 1500);
    m.note(200000, at: 2000);
    final bps = m.bytesPerSecondAt(2000);
    // 1.0s 内 200KB → 200000 字节/秒
    check(bps == 200000, 'note 采样后 bytesPerSecondAt 给出字节/秒（$bps）');
  }
  {
    final m = DownloadSpeedMeter();
    m.note(0, at: 1000);
    m.note(500, at: 1100);
    check(m.bytesPerSecondAt(1100) == 0, '窗口不满 500ms 不报虚高速度');
  }
  {
    final m = DownloadSpeedMeter();
    m.note(0, at: 1000);
    m.note(1000, at: 2000);
    final v = m.bytesPerSecondAt(2000);
    check(v > 0, '窗口满 500ms 后有速度（$v）');
    // 停止下载 3 秒后速度归 0
    check(m.bytesPerSecondAt(6000) == 0, '停止下载超过窗口后速度归 0');
  }
  {
    final m = DownloadSpeedMeter();
    m.note(1000, at: 1000); // seed 基线（第一次只记基线）
    m.note(1000, at: 1500); // 无增量
    check(m.bytesPerSecondAt(1500) == 0, '无增量不出速度');
  }
  {
    final m = DownloadSpeedMeter();
    m.note(0, at: 1000);
    m.note(1000, at: 1500);
    m.reset();
    check(m.bytesPerSecondAt(1500) == 0, 'reset 清空基线');
  }

  stdout.writeln('=== 2. formatSpeedBps ===');
  check(formatSpeedBps(0) == '', '0 不显示');
  check(formatSpeedBps(512) == '512 B/s', 'B/s：${formatSpeedBps(512)}');
  check(formatSpeedBps(1536) == '1.5 KB/s', '1.5 KB/s：${formatSpeedBps(1536)}');
  check(formatSpeedBps(2411724) == '2.3 MB/s', 'MB/s：${formatSpeedBps(2411724)}');
  check(formatSpeedBps(5 * 1024 * 1024).endsWith(' MB/s'), 'MB/s 后缀');

  stdout.writeln('=== 3. progressText：百分比 + 网速（不再列分片）===');
  {
    final t = _task()
      ..status = TaskStatus.downloading
      ..progress = 0.36
      ..speedBps = 2411724; // 2.3 MB/s
    check(t.progressText == '36% · 2.3 MB/s', '下载中显示 百分比 · 网速：${t.progressText}');
    check(!t.progressText.contains('分片'), '下载中不再出现「分片」');
  }
  {
    final t = _task()
      ..status = TaskStatus.downloading
      ..progress = 0.36
      ..speedBps = 0;
    check(t.progressText == '36%', '还没测到速度就只显示百分比：${t.progressText}');
  }
  {
    final t = _task()
      ..status = TaskStatus.paused
      ..progress = 0.36
      ..totalSegments = 4
      ..doneSegments = 1;
    check(t.progressText == '已暂停 · 36%', '暂停显示 已暂停 · 百分比：${t.progressText}');
  }
  {
    final t = _task()
      ..status = TaskStatus.paused
      ..progress = 0;
    check(t.progressText == '已暂停 · 可继续', '没有进度时仍显示 已暂停 · 可继续：${t.progressText}');
  }
  {
    final t = _task()
      ..status = TaskStatus.done
      ..bytes = 1024 * 1024;
    check(t.progressText == '1.0 MB', '完成仍显示大小：${t.progressText}');
  }
  {
    final t = _task()..status = TaskStatus.downloading;
    check(t.progressText == '—', '还没进度时显示 —：${t.progressText}');
  }
  {
    final t = _task()
      ..status = TaskStatus.downloading
      ..progress = 1.0
      ..speedBps = 1024 * 1024;
    check(t.progressText.startsWith('100%'), '100% 显示 100%：${t.progressText}');
  }

  stdout.writeln('=== 4. 源码层面：速度计接进下载器 + 标题兜底 ===');
  final dl = read('lib/services/hls_downloader.dart');
  check(dl.contains('DownloadSpeedMeter()'), 'hls_downloader 建了速度计');
  check(dl.contains('task.speedBps = bps'), 'tick 里把速度写回 task.speedBps');
  check(dl.contains('task.speedBps = 0'), 'run 开始清 0');
  final probe = read('lib/services/player_probe_js.dart');
  check(probe.contains('function pageTitleBest()'), 'player_probe_js 有占位标题兜底 pageTitleBest');
  check(probe.contains('isPlaceholderTitle'), '有占位标题判定 isPlaceholderTitle');
  check(probe.contains('pageTitleBest()'), 'buildCandidate 的 title 走 pageTitleBest()');
  check(probe.contains('iwaraVideoTitle'), 'iwara 用 api 的 video.title 取真标题');
  check(probe.contains('og:title') && probe.contains('twitter:title') && probe.contains('h1'),
      '占位兜底链：og:title / twitter:title / h1');
  final sniff = read('lib/services/sniffer_js.dart');
  check(sniff.contains('isPlaceholderTitle'), 'sniffer_js 的 pageTitle 也认占位标题');
  final click = read('lib/services/click_sniff_js.dart');
  check(click.contains('isPlaceholderTitle'), 'click_sniff_js 的 docTitle 也认占位标题');
  final float = read('lib/services/video_float_js.dart');
  check(float.contains('floatTitle'), 'video_float_js 也走占位标题兜底');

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
