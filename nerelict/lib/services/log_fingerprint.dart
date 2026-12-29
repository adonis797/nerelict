/// 请求头日志的安全指纹（纯 Dart，可主机端断言）。
///
/// 诊断“同一个 x-cdn-auth 是否每次请求都变、精确 URL 的头和按 origin
/// 聚合的头是否不同”需要能比较值，但绝不能把值本身写进日志。
/// 这里只输出长度 + 32 位 FNV-1a 指纹；浏览器自动补的标准头只记名字。
library;

import 'dart:convert';

const Set<String> _standardHeaders = <String>{
  'accept',
  'accept-encoding',
  'accept-language',
  'connection',
  'content-length',
  'content-type',
  'cookie',
  'host',
  'origin',
  'range',
  'referer',
  'sec-fetch-dest',
  'sec-fetch-mode',
  'sec-fetch-site',
  'user-agent',
};

/// 32 位 FNV-1a 的 8 位十六进制表示：同一值稳定，不同值基本不同。
String logFingerprint(String value) {
  var hash = 0x811c9dc5;
  for (final byte in utf8.encode(value)) {
    hash ^= byte;
    hash = (hash * 0x01000193) & 0xffffffff;
  }
  return hash.toRadixString(16).padLeft(8, '0');
}

/// 把请求头整理成可写日志的摘要：`名字` 或 `名字(len=..,fp=..)`。
///
/// 标准头只留名字；自定义头（含 Authorization / X-*）额外给出长度与指纹，
/// 用于对比“这次带的值和上次是不是同一个”，不泄露头值。
String describeHeadersForLog(
  Map<String, String> headers, {
  bool withFingerprints = true,
}) {
  if (headers.isEmpty) return '(无)';
  final byLower = <String, MapEntry<String, String>>{};
  for (final entry in headers.entries) {
    byLower[entry.key.toLowerCase()] = entry;
  }
  final names = byLower.keys.toList()..sort();
  final parts = <String>[];
  for (final name in names) {
    final entry = byLower[name]!;
    if (!withFingerprints || _standardHeaders.contains(name)) {
      parts.add(name);
      continue;
    }
    final value = entry.value;
    parts.add('$name(len=${value.length},fp=${logFingerprint(value)})');
  }
  return parts.join(',');
}
