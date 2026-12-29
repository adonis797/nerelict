import 'dart:async';
import 'dart:io';
import 'dart:math';

const int kProxyDetailMaxChars = 80;
const int kProxyHtmlProbeMaxBytes = 64 * 1024;

enum ProxyHtmlProbe { html, notHtml, needMore }

/// 失败的结构化分类：界面与回退策略不再只靠对错误文本做正则。
enum ProxyFailureKind {
  http,
  html,
  empty,
  transport,
  setup,
  invalidRedirect,
  other
}

/// 一次回源失败的机器可读记录（与给用户看的 [detail] 字符串并存）。
class ProxyFailure {
  const ProxyFailure({
    required this.kind,
    required this.target,
    required this.detail,
    this.statusCode,
    this.contentType,
  });

  final ProxyFailureKind kind;
  final String target;
  final String detail;
  final int? statusCode;
  final String? contentType;

  bool get isForbidden => statusCode == 401 || statusCode == 403;
}

String _targetLabel(String target) {
  final uri = Uri.tryParse(target);
  final path = uri?.path ?? '';
  final host = uri?.host ?? '';
  var raw = host.isEmpty ? path : '$host$path';
  if (raw.isEmpty) {
    raw = target.split('?').first.split('#').first;
  }
  if (raw.isEmpty) raw = '未知上游';
  if (raw.length <= 64) return raw;
  return '…${raw.substring(raw.length - 63)}';
}

String describeProxyHttpFailure(
    int statusCode, String? contentType, String target) {
  final shortType = (contentType ?? '').split(';').first.trim();
  final type = shortType.isEmpty ? '' : ' $shortType';
  return '$statusCode$type（${_targetLabel(target)}）';
}

String _transportReason(Object error) {
  if (error is TimeoutException) return '超时';
  if (error is HandshakeException) return 'TLS 握手失败';
  if (error is SocketException) {
    final detail = error.osError?.message.trim() ?? '';
    return detail.isEmpty ? '连接失败' : '连接失败：$detail';
  }
  if (error is HttpException) return 'HTTP 异常';
  if (error is FormatException) return '响应格式无效';
  return '回源异常（${error.runtimeType}）';
}

String describeProxyTransportFailure(Object error, String target) {
  return '${_transportReason(error)}（${_targetLabel(target)}）';
}

String describeProxySetupFailure(Object error) {
  return '启动失败（${_transportReason(error)}）';
}

String describeProxyHtmlFailure(String target, {int statusCode = 200}) {
  return '$statusCode HTML（${_targetLabel(target)}）';
}

String describeProxyEmptyFailure(String target, {int statusCode = 200}) {
  return '$statusCode 空响应（${_targetLabel(target)}）';
}

bool proxyResponseLooksLikeHtml(String? contentType, List<int> prefix) {
  final type = (contentType ?? '').toLowerCase();
  if (type.contains('text/html') || type.contains('application/xhtml')) {
    return true;
  }
  if (prefix.isEmpty) return false;
  return probeProxyHtmlBytes(prefix) == ProxyHtmlProbe.html;
}

ProxyHtmlProbe probeProxyHtmlBytes(List<int> bytes) {
  var index = 0;
  while (index < bytes.length) {
    final byte = bytes[index];
    if (byte == 0xef) {
      final remaining = bytes.length - index;
      if (remaining < 3) return ProxyHtmlProbe.needMore;
      if (bytes[index + 1] == 0xbb && bytes[index + 2] == 0xbf) {
        index += 3;
        continue;
      }
    }
    if (byte == 0x09 ||
        byte == 0x0a ||
        byte == 0x0b ||
        byte == 0x0c ||
        byte == 0x0d ||
        byte == 0x20) {
      index++;
      continue;
    }
    return byte == 0x3c ? ProxyHtmlProbe.html : ProxyHtmlProbe.notHtml;
  }
  return ProxyHtmlProbe.needMore;
}

String? cleanProxyReason(String? value) {
  final trimmed = value?.trim();
  if (trimmed == null || trimmed.isEmpty) return null;
  if (trimmed.length <= kProxyDetailMaxChars) return trimmed;
  return '${trimmed.substring(0, kProxyDetailMaxChars - 1)}…';
}

String createProxyAccessToken({Random? random}) {
  final source = random ?? Random.secure();
  final bytes = List<int>.generate(24, (_) => source.nextInt(256));
  return bytes.map((byte) => byte.toRadixString(16).padLeft(2, '0')).join();
}

bool proxyAccessTokenMatches(String? supplied, String expected) {
  if (supplied == null || supplied.length != expected.length) return false;
  var difference = 0;
  for (var i = 0; i < expected.length; i++) {
    difference |= supplied.codeUnitAt(i) ^ expected.codeUnitAt(i);
  }
  return difference == 0;
}
