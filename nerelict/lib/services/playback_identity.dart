/// 生成播放进度与探测缓存使用的稳定身份键。
///
/// 同一站点往往用同一个路径承载不同视频（`/video?id=1` / `id=2`），
/// 不同端口也代表不同服务；因此键里必须保留 scheme、host、port、path
/// 与有语义的 query。只丢掉常见的签名 / 过期参数，避免 CDN 每次换令牌
/// 后同一视频无法继续续播。
String playbackMemoryKeyForUri(Uri uri) {
  final scheme = uri.scheme.toLowerCase();
  final host = uri.host.toLowerCase();
  final port = _effectivePort(uri, scheme);
  final path = uri.path.isEmpty ? '/' : uri.path;
  final query = _stableQuery(uri);
  final authority = host.contains(':') ? '[$host]' : host;
  return '$scheme://$authority:$port$path${query.isEmpty ? '' : '?$query'}';
}

/// 0.9.6 及更早版本使用的宽泛键，只用于读取旧记录作为兜底。
String legacyPlaybackMemoryKeyForUri(Uri uri) {
  final path = uri.path.isEmpty ? '/' : uri.path;
  return '${uri.host}$path';
}

int _effectivePort(Uri uri, String scheme) {
  if (uri.hasPort) return uri.port;
  if (scheme == 'https') return 443;
  if (scheme == 'http') return 80;
  return uri.port;
}

const Set<String> _volatileQueryKeys = <String>{
  'access_token',
  'auth_key',
  'auth_token',
  'authkey',
  'deadline',
  'exp',
  'expire',
  'expires',
  'expiry',
  'hdnea',
  'hdnts',
  'key-pair-id',
  'nonce',
  'policy',
  'sig',
  'signature',
  'timestamp',
  'token',
  'ttl',
  'txsecret',
  'txtime',
  'v-acctoken',
  'vkey',
  'wssecret',
  'wstime',
};

const List<String> _volatileQueryPrefixes = <String>[
  'x-amz-',
  'x-goog-',
  'x-oss-',
];

bool _isVolatileQueryKey(String key) {
  final lower = key.toLowerCase();
  if (_volatileQueryKeys.contains(lower)) return true;
  for (final prefix in _volatileQueryPrefixes) {
    if (lower.startsWith(prefix)) return true;
  }
  return false;
}

String _stableQuery(Uri uri) {
  if (!uri.hasQuery) return '';
  final keys = uri.queryParametersAll.keys
      .where((key) => !_isVolatileQueryKey(key))
      .toList()
    ..sort();
  final pairs = <String>[];
  for (final key in keys) {
    final values = uri.queryParametersAll[key] ?? const <String>[];
    for (final value in values) {
      pairs.add(
        '${Uri.encodeQueryComponent(key)}=${Uri.encodeQueryComponent(value)}',
      );
    }
  }
  return pairs.join('&');
}
