// 运行：dart run tool/verify_web_load_guard.dart
//
// 覆盖页面加载可靠性护栏（纯 Dart，不依赖 Flutter）：
// 令牌 / URL 双重代次校验、重定向放行、SPA 旧标题丢弃、旧失败回调不盖新页面，
// 自动补 HTTPS 失败后按 host 只回退一次 HTTP，
// 以及主框架错误在 `isForMainFrame == null` 时仍处理的浏览器页接线断言。
import 'dart:io';

import 'package:nerelict/models/browser_window.dart';
import 'package:nerelict/services/web_load_guard.dart';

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
  stdout.writeln('=== 1. 地址归一 ===');
  check(
    sameWebLoadUrl(
      'https://Example.COM:443/path?q=1#old',
      'https://example.com/path?q=1#new',
    ),
    '忽略大小写、默认端口与 fragment',
  );
  check(
    sameWebLoadUrl('https://example.com', 'https://example.com/'),
    '根路径有无斜杠视为同页',
  );
  check(
    !sameWebLoadUrl('https://example.com/a?x=1', 'https://example.com/a?x=2'),
    'query 不同仍是不同页面',
  );
  check(
    !sameWebLoadUrl('https://example.com/a', 'https://example.com/b'),
    '路径不同仍是不同页面',
  );
  check(
    normalizeWebLoadUrl('about:blank') == kBlankWebLoadUrl,
    '空白页保留标准键',
  );
  check(
    normalizeWebLoadUrl('http://[::1]:8080/a') == 'http://[::1]:8080/a',
    'IPv6 地址只保留一层方括号',
  );

  stdout.writeln('=== 2. 令牌与旧页面回调 ===');
  final guard = WebLoadGuard();
  final first = guard.request('https://a.example/');
  check(guard.token == first, '发起加载推进令牌');
  final started = guard.started('https://a.example/');
  check(started > first, 'onPageStarted 再推进一次令牌');
  check(
    !guard.acceptsPageCallback(
      token: first,
      url: 'https://a.example/',
      windowUrl: 'https://a.example/',
    ),
    '旧令牌完成回调被丢弃',
  );
  check(
    guard.acceptsPageCallback(
      token: started,
      url: 'https://a.example/',
      windowUrl: 'https://a.example/',
    ),
    '当前令牌完成回调通过',
  );
  final second = guard.started('https://b.example/');
  check(
    !guard.acceptsPageCallback(
      token: second,
      url: 'https://a.example/',
      windowUrl: 'https://b.example/',
    ),
    '旧页晚到、入口读到新令牌仍被 URL 护栏挡住',
  );
  check(
    guard.acceptsPageCallback(
      token: second,
      url: 'https://b.example/',
      windowUrl: 'https://b.example/',
    ),
    '当前新页完成回调通过',
  );

  stdout.writeln('=== 3. 重定向与 SPA ===');
  final redirect = WebLoadGuard();
  redirect.request('https://short.example/');
  final redirectToken = redirect.started('https://short.example/');
  check(
    redirect.acceptsPageCallback(
      token: redirectToken,
      url: 'https://cdn.example/final',
      windowUrl: 'https://short.example/',
    ),
    '当前加载的未知新地址可作为重定向目标放行',
  );
  check(
    redirect.currentUrl == normalizeWebLoadUrl('https://cdn.example/final'),
    '接受重定向后当前地址跟着更新',
  );
  check(
    redirect.isStillCurrent(
      token: redirectToken,
      url: 'https://cdn.example/final',
      windowUrl: 'https://cdn.example/final',
    ),
    '地址栏同步后异步步骤仍属当前页',
  );
  redirect.urlChanged('https://cdn.example/spa');
  check(
    !redirect.isStillCurrent(
      token: redirectToken,
      url: 'https://cdn.example/final',
      windowUrl: 'https://cdn.example/spa',
    ),
    'SPA 换路由后旧标题回写被丢弃',
  );
  check(
    redirect.isStillCurrent(
      token: redirectToken,
      url: 'https://cdn.example/spa',
      windowUrl: 'https://cdn.example/spa',
    ),
    '新 SPA 路由保持当前身份',
  );

  final spaLoading = WebLoadGuard();
  final loadingToken = spaLoading.started('https://spa.example/start');
  spaLoading.urlChanged('https://spa.example/route');
  check(
    spaLoading.acceptsPageCallback(
      token: loadingToken,
      url: 'https://spa.example/start',
      windowUrl: 'https://spa.example/route',
    ),
    'SPA 在完成回调前换路由：原加载完成仍归本代',
  );
  check(
    spaLoading.currentUrl == normalizeWebLoadUrl('https://spa.example/route'),
    '接受同代旧别名不会把当前地址倒回',
  );
  check(
    !spaLoading.isStillCurrent(
      token: loadingToken,
      url: 'https://spa.example/start',
      windowUrl: 'https://spa.example/route',
    ),
    '异步标题回写仍只认最新路由',
  );
  final nextToken = spaLoading.started('https://spa.example/next');
  check(
    !spaLoading.acceptsPageCallback(
      token: nextToken,
      url: 'https://spa.example/start',
      windowUrl: 'https://spa.example/next',
    ),
    '换代后上一代地址别名失效',
  );

  final rapidSpa = WebLoadGuard();
  final spaToken = rapidSpa.started('https://spa.example/a');
  rapidSpa.urlChanged('https://spa.example/b');
  rapidSpa.urlChanged('https://spa.example/c');
  check(
    !rapidSpa.isStillCurrent(
      token: spaToken,
      url: 'https://spa.example/b',
      windowUrl: 'https://spa.example/c',
    ),
    '连续 SPA 跳转只认最后一次地址',
  );

  stdout.writeln('=== 4. 失败回调与首页卸载 ===');
  final failing = WebLoadGuard();
  failing.request('https://a.example/');
  final failToken = failing.started('https://a.example/');
  check(
    failing.acceptsFailure(
      token: failToken,
      url: 'https://a.example/',
      windowUrl: 'https://a.example/',
    ),
    '当前页面失败回调通过',
  );
  final newer = failing.started('https://b.example/');
  check(
    !failing.acceptsFailure(
      token: newer,
      url: 'https://a.example/',
      windowUrl: 'https://b.example/',
    ),
    '旧页面失败不盖到新页面',
  );
  check(
    failing.acceptsFailure(
      token: newer,
      url: 'https://cdn.example/redirected-error',
      windowUrl: 'https://b.example/',
    ),
    '重定向后的失败地址仍能落到错误卡',
  );

  final home = WebLoadGuard();
  final homeToken = home.started('https://a.example/');
  home.started(kBlankWebLoadUrl);
  check(
    !home.acceptsPageCallback(
      token: homeToken,
      url: 'https://a.example/',
      windowUrl: null,
    ),
    '回首页后旧完成回调被丢弃',
  );
  check(
    !home.acceptsFailure(
      token: homeToken,
      url: 'https://a.example/',
      windowUrl: null,
    ),
    '回首页后旧失败回调被丢弃',
  );

  stdout.writeln('=== 5. 外部改址先于 onPageStarted ===');
  final external = WebLoadGuard();
  final externalToken = external.started('https://a.example/');
  check(
    !external.acceptsPageCallback(
      token: externalToken,
      url: 'https://a.example/',
      windowUrl: 'https://b.example/',
    ),
    '窗口已被地址栏改到新址：旧页完成被丢弃',
  );
  check(
    external.acceptsPageCallback(
      token: externalToken,
      url: 'https://b.example/',
      windowUrl: 'https://b.example/',
    ),
    '新址完成回调可直接接管',
  );
  check(
    external.currentUrl == normalizeWebLoadUrl('https://b.example/'),
    '外部新址完成时同步护栏当前地址',
  );

  stdout.writeln('=== 6. 自动补 HTTPS 的回退资格 ===');
  final retried = <String>{};
  final autoHttps = normalizeWindowInput('a.example/path');
  check(
    autoHttps.autoScheme &&
        canAutoRetryHttp(
          autoScheme: autoHttps.autoScheme,
          failedUrl: autoHttps.url,
          retriedHosts: retried,
        ),
    '没写 scheme 的地址自动补 HTTPS 后，首次失败可回退 HTTP',
  );
  final explicitHttps = normalizeWindowInput('https://explicit.example/path');
  check(
    !explicitHttps.autoScheme &&
        !canAutoRetryHttp(
          autoScheme: explicitHttps.autoScheme,
          failedUrl: explicitHttps.url,
          retriedHosts: retried,
        ) &&
        retried.length == 1,
    '显式写了 scheme 的 HTTPS 不自动回退',
  );
  final localHttp = normalizeWindowInput('127.0.0.1:8080/a');
  check(
    localHttp.url == 'http://127.0.0.1:8080/a' &&
        !localHttp.autoScheme &&
        !canAutoRetryHttp(
          autoScheme: localHttp.autoScheme,
          failedUrl: localHttp.url,
          retriedHosts: retried,
        ) &&
        retried.length == 1,
    '本机地址自动补的 HTTP 不触发回退',
  );
  final searchInput = normalizeWindowInput('hello world');
  check(
    searchInput.isSearch &&
        !searchInput.autoScheme &&
        !canAutoRetryHttp(
          autoScheme: searchInput.autoScheme,
          failedUrl: 'https://search.example/',
          retriedHosts: retried,
        ) &&
        retried.length == 1,
    '搜索词不触发自动回退',
  );
  check(
    !canAutoRetryHttp(
      autoScheme: autoHttps.autoScheme,
      failedUrl: 'https://A.EXAMPLE/other',
      retriedHosts: retried,
    ),
    '同一 host 只自动回退一次，且忽略大小写',
  );
  check(
    canAutoRetryHttp(
          autoScheme: true,
          failedUrl: 'https://b.example/page',
          retriedHosts: retried,
        ) &&
        retried.contains('a.example') &&
        retried.contains('b.example'),
    '不同 host 各自保留一次自动回退名额',
  );
  final rejected = <String>{};
  check(
    !canAutoRetryHttp(
          autoScheme: true,
          failedUrl: 'http://c.example/',
          retriedHosts: rejected,
        ) &&
        !canAutoRetryHttp(
          autoScheme: true,
          failedUrl: 'not a url',
          retriedHosts: rejected,
        ) &&
        !canAutoRetryHttp(
          autoScheme: true,
          failedUrl: 'https://',
          retriedHosts: rejected,
        ) &&
        !canAutoRetryHttp(
          autoScheme: true,
          failedUrl: null,
          retriedHosts: rejected,
        ) &&
        rejected.isEmpty,
    '非 HTTPS、无效或空地址不消耗回退名额',
  );

  stdout.writeln('=== 7. 浏览器页接线护栏 ===');
  final page = File('lib/ui/browser_windows_page.dart').readAsStringSync();
  check(
    page.contains('error.isForMainFrame == false') &&
        !page.contains('error.isForMainFrame != true'),
    '只忽略明确为子资源的错误，null 仍交给主框架处理',
  );
  check(
    page.contains('_loadGuard.acceptsPageCallback(') &&
        page.contains('_loadGuard.isStillCurrent('),
    '完成回调与异步步骤都走护栏复核',
  );
  check(
    page.contains('_loadGuard.acceptsFailure('),
    '主框架失败也走代次与地址护栏',
  );
  check(
    page.contains('canAutoRetryHttp(') &&
        page.contains('autoScheme: _autoScheme') &&
        page.contains('_httpRetried'),
    '主框架失败只对自动补 HTTPS 使用一次回退护栏',
  );
  check(
    page.contains('load(uri, autoScheme: parsed.autoScheme)') &&
        page.contains('Future<void> loadFromHost('),
    '地址栏把自动补 scheme 标记沿窗口加载入口传递',
  );
  check(
    page.contains('final keepAutoScheme = _autoSchemePending;') &&
        page.contains(
            'if (!keepAutoScheme || _isBlank(url)) _autoScheme = false;'),
    '页面内部的新导航会清掉旧的自动回退资格',
  );
  check(
    page.contains('_retryAsHttp') &&
        page.contains('onRetryHttp:') &&
        page.contains('? _httpRetriers[active.id]'),
    '手动“改用 HTTP”入口保留，并按当前 HTTPS 地址决定是否显示',
  );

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
