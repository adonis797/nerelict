import 'dart:convert';

import 'media_url_refresh.dart';
import 'native_http.dart';

/// 用原生 HTTP 栈取页面 / 站点 API 文本（原生栈与 WebView 同层 TLS 时更容易过 WAF）。
Future<MediaTextResponse?> nativeTextFetch(
  String url,
  Map<String, String> headers,
) async {
  final response = await NativeHttp.fetch(url, headers);
  if (response == null) return null;
  return MediaTextResponse(
    status: response.status,
    body: utf8.decode(response.bytes, allowMalformed: true),
  );
}

/// 应用启动时注入一次；主机端回归脚本不调用这里，自己注入假 fetcher。
void installNativeMediaRefresh() {
  MediaUrlRefresher.instance.textFetcher ??= nativeTextFetch;
}
