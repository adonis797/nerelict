import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:nerelict/services/playback_fallback.dart';
import 'package:nerelict/services/proxy_diagnostics.dart';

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
  stdout.writeln('=== 1. 代理诊断：状态、内容与传输异常 ===');
  const target = 'https://cdn.example.com/vod/index.m3u8?token=should-not-leak';
  final http403 =
      describeProxyHttpFailure(403, 'text/html; charset=utf-8', target);
  check(http403.contains('403 text/html'), '403 保留状态码与 Content-Type');
  check(http403.contains('cdn.example.com/vod/index.m3u8'), '诊断保留可定位的域名与路径');
  check(!http403.contains('should-not-leak'), '诊断不泄露 URL 查询参数');
  final malformed = describeProxyTransportFailure(
      const SocketException('bad'), 'http://?token=secret');
  check(!malformed.contains('secret'), '地址格式异常时诊断也不泄露查询参数');

  check(
    describeProxyTransportFailure(
      TimeoutException('slow'),
      target,
    ).startsWith('超时'),
    '代理超时会留下明确原因',
  );
  check(
    describeProxyTransportFailure(
      const SocketException('failed'),
      target,
    ).contains('连接失败'),
    'DNS / 连接异常会留下明确原因',
  );
  check(
    describeProxyTransportFailure(
      const HandshakeException('bad certificate'),
      target,
    ).contains('TLS 握手失败'),
    'TLS 握手失败会留下明确原因',
  );
  check(describeProxyHtmlFailure(target).contains('200 HTML'),
      '200 登录 / 防盗链页会被识别为 HTML 响应');
  check(describeProxyEmptyFailure(target).contains('200 空响应'), '200 空响应会留下原因');
  check(
      describeProxySetupFailure(const SocketException('busy')).contains('启动失败'),
      '代理服务启动失败也会留下原因');

  stdout.writeln();
  stdout.writeln('=== 2. HTML 嗅探与详情长度 ===');
  check(proxyResponseLooksLikeHtml('text/html; charset=utf-8', const <int>[]),
      '按 Content-Type 识别 HTML');
  check(
    proxyResponseLooksLikeHtml(
      'application/octet-stream',
      <int>[0xEF, 0xBB, 0xBF, ...'  <!doctype html>'.codeUnits],
    ),
    '无 Content-Type 时按正文前缀识别 HTML（含 BOM 与空白）',
  );
  check(!proxyResponseLooksLikeHtml(null, <int>[0x47, 0x40, 0x11, 0x00]),
      '正常 TS 分片不会被误判为 HTML');
  check(!proxyResponseLooksLikeHtml(null, <int>[0x00, 0x00, 0x00, 0x18]),
      '正常 fMP4 分片不会被误判为 HTML');
  final longReason = cleanProxyReason('x' * 200)!;
  check(longReason.length == kProxyDetailMaxChars && longReason.endsWith('…'),
      '代理详情有稳定长度上限');

  stdout.writeln();
  stdout.writeln('=== 3. 本地代理访问令牌 ===');
  final tokenA = createProxyAccessToken(random: Random(1));
  final tokenB = createProxyAccessToken(random: Random(2));
  check(tokenA.length == 48 && RegExp(r'^[0-9a-f]+$').hasMatch(tokenA),
      '访问令牌为随机十六进制串');
  check(tokenA != tokenB, '不同初始化产生不同访问令牌');
  check(proxyAccessTokenMatches(tokenA, tokenA), '正确令牌可通过代理校验');
  check(!proxyAccessTokenMatches(tokenB, tokenA), '错误令牌不能通过代理校验');
  check(!proxyAccessTokenMatches(null, tokenA), '缺少令牌不能通过代理校验');

  stdout.writeln();
  stdout.writeln('=== 4. 回退、重试与陈旧原因 ===');
  final fallback = PlaybackFallback();
  check(fallback.canUseProxy && !fallback.usingProxy, '初始播放允许代理且尚未标记为使用代理');
  fallback.startProxyAttempt();
  final action = fallback.onFailure(liveProxyError: http403);
  check(action == PlaybackFallbackAction.fallbackDirect, '代理失败只自动回退一次');
  check(!fallback.usingProxy && fallback.proxyDisabled, '自动回退后本次尝试不再走代理');
  check(fallback.proxyFailure == http403, '代理原因随本次回退保存');

  final directFailed = fallback.formatError('视频源打不开');
  check(
    directFailed.startsWith('代理回源 403 text/html') &&
        directFailed.contains('已回退直连仍失败') &&
        directFailed.endsWith('视频源打不开'),
    '直连初始化仍失败时把代理原因放在最前',
  );
  check(fallback.onFailure() == PlaybackFallbackAction.showError,
      '直连失败后不会原地循环重试');
  fallback.manualRetry();
  check(!fallback.proxyDisabled && fallback.proxyFailure == null,
      '用户手动重试会清掉本次回退限制与旧原因');
  fallback.startProxyAttempt();
  fallback.onFailure(liveProxyError: http403);
  fallback.directStartedSuccessfully();
  check(fallback.proxyFailure == null, '回退直连成功起播后清掉旧代理原因');
  check(!fallback.formatError('播放中断：解码器错误').contains('代理回源'),
      '直连起播后的新错误不再错误归因到旧代理失败');

  final setup = PlaybackFallback();
  setup.markProxyStartFailure(const SocketException('busy'));
  check(!setup.canUseProxy && setup.proxyFailure!.startsWith('启动失败'),
      '代理启动失败会进入直连并保留启动原因');
  final otherPlayback = PlaybackFallback();
  check(otherPlayback.canUseProxy, '一次播放失败不会封禁下一次播放的代理');

  final stale = PlaybackFallback();
  stale.startProxyAttempt();
  stale.onFailure(liveProxyError: '403 text/html（/old）');
  final directError = stale.formatError(
    '视频源打不开',
    liveProxyError: '500 text/plain（/new）',
  );
  check(
      directError.contains('403 text/html（/old）') &&
          !directError.contains('500 text/plain（/new）'),
      '直连失败不会拿新请求的无关错误覆盖已保存的代理原因');

  stdout.writeln();
  if (failures.isEmpty) {
    stdout.writeln('全部通过：$passed 项');
  } else {
    stdout.writeln('通过 $passed 项，失败 ${failures.length} 项：');
    for (final f in failures) {
      stdout.writeln('  - $f');
    }
    exitCode = 1;
  }
}
