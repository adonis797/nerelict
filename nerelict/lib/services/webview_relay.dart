import 'dart:async';
import 'dart:convert';

import 'log_fingerprint.dart';

/// P3：在来源标签页的活 WebView 里用页面自己的 `fetch` 取流。
///
/// 为什么需要它：有些站点前面的 WAF 按 **TLS / HTTP2 栈指纹**认客户端，
/// `HttpURLConnection` 与 `dart:io` 都被拒，而真实 Chromium WebView 能过。
/// 这条通道把字节从 WebView 的 `ReadableStream` 分块（base64）经 JS 通道
/// 回传给本地代理，让 ExoPlayer 播放的仍是原生解码器，但数据面用的是已经
/// 通过的浏览器会话（Cookie / Referer / Sec-Fetch / UA-CH / 头顺序全部真实）。
///
/// 0.10.8：凭据模式按原请求自适应。页面里的 hls.js 默认匿名跨域取流
/// （`withCredentials=false` / `fetch` 默认 `same-origin`）；若 CDN 只回
/// `Access-Control-Allow-Origin: *`，强行 `credentials:'include'` 会被浏览器
/// CORS 拒绝。JS 侧按「原模式 → same-origin → omit → include」逐个尝试，
/// 网络拒绝（CORS）或 401/403 都换下一种模式，并在最终失败时带上尝试记录。
///
/// 只做透明转发，不修改页面逻辑；背压靠逐块 ACK：Dart 把块放进流控制器后
/// 才回 ACK，JS 等到 ACK 才继续 `reader.read()`，避免桥接消息堆积。
const String kWebViewRelayJs = r'''
(function () {
  if (window.__nerelictRelayInstalled) return;
  window.__nerelictRelayInstalled = true;
  var jobs = {};
  function post(obj) {
    try { RelayChannel.postMessage(JSON.stringify(obj)); } catch (e) {}
  }
  function encode(bytes) {
    var out = '';
    var step = 0x8000;
    for (var i = 0; i < bytes.length; i += step) {
      out += String.fromCharCode.apply(null, bytes.subarray(i, i + step));
    }
    return btoa(out);
  }
  function maybeResolve(job) {
    for (var i = job.waiters.length - 1; i >= 0; i--) {
      if (job.waiters[i].seq <= job.ack) {
        var w = job.waiters.splice(i, 1)[0];
        try { w.resolve(); } catch (e) {}
      }
    }
  }
  function normalizeMode(m) {
    m = String(m || '').toLowerCase();
    if (m === 'include' || m === 'omit' || m === 'same-origin') return m;
    return '';
  }
  window.__nerelictRelayStart = function (req) {
    var id = String(req.id);
    var job = { ack: -1, waiters: [], aborted: false, controller: null, mode: '' };
    jobs[id] = job;
    var order = [];
    function addMode(m) {
      m = normalizeMode(m);
      if (m && order.indexOf(m) < 0) order.push(m);
    }
    // 原模式优先；其余作为 CORS / 缺凭证时的退路。
    addMode(req.credentials);
    addMode('same-origin');
    addMode('omit');
    addMode('include');
    var fullHeaders = {};
    var src = req.headers || {};
    for (var k in src) {
      if (Object.prototype.hasOwnProperty.call(src, k)) fullHeaders[k] = src[k];
    }
    if (req.range) fullHeaders['Range'] = req.range;
    var method = String(req.method || 'GET').toUpperCase();
    var pageOrigin = '';
    try { pageOrigin = String(location.origin || ''); } catch (e) {}
    var isTop = false;
    try { isTop = (window === window.top); } catch (e) {}
    var ctx = '; origin=' + pageOrigin + '; top=' + (isTop ? '1' : '0');
    // 浏览器自动补的头不送；剩下的是页面自定义的 Authorization / X-* 等。
    // 若存在这类头，它们会触发 CORS 预检，服务端不一定放行原始 fetch 之外的组合。
    var forbidden = {
      'accept': 1, 'accept-encoding': 1, 'accept-language': 1,
      'connection': 1, 'content-length': 1, 'cookie': 1, 'cookie2': 1,
      'date': 1, 'dnt': 1, 'expect': 1, 'host': 1, 'keep-alive': 1,
      'origin': 1, 'referer': 1, 'set-cookie': 1, 'te': 1, 'trailer': 1,
      'transfer-encoding': 1, 'upgrade': 1, 'user-agent': 1, 'via': 1
    };
    var hasExtraHeaders = false;
    for (var hk in fullHeaders) {
      var lk = String(hk).toLowerCase();
      if (lk !== 'range' && !forbidden[lk]) { hasExtraHeaders = true; break; }
    }
    var plans = [{ name: '', headers: fullHeaders }];
    if (hasExtraHeaders) {
      var minimalHeaders = {};
      if (req.range) minimalHeaders['Range'] = req.range;
      plans.push({ name: '+minimal', headers: minimalHeaders });
    }
    var attempts = [];
    for (var pi = 0; pi < plans.length; pi++) {
      for (var mi = 0; mi < order.length; mi++) {
        attempts.push({
          mode: order[mi],
          headers: plans[pi].headers,
          label: order[mi] + plans[pi].name
        });
      }
    }
    var settled = false;
    function reportAttempt(label, outcome) {
      post({
        t: 'relay', id: req.id, k: 'attempt',
        label: String(label), outcome: String(outcome)
      });
    }
    function failAll(err) {
      if (job.aborted || settled) return;
      settled = true;
      var msg = String((err && err.message) || err || 'fetch failed');
      var tried = [];
      for (var ti = 0; ti < attempts.length; ti++) tried.push(attempts[ti].label);
      post({
        t: 'relay', id: req.id, k: 'err',
        message: msg + '; tried=' + tried.join('|') + ctx
      });
      delete jobs[id];
    }
    function readBody(res, mode) {
      job.mode = mode;
      var hs = {};
      try { res.headers.forEach(function (v, k) { hs[String(k).toLowerCase()] = String(v); }); } catch (e) {}
      post({
        t: 'relay', id: req.id, k: 'head', status: res.status,
        url: res.url || req.url, headers: hs, credentials: mode,
        origin: pageOrigin, top: isTop
      });
      if (!res.body || method === 'HEAD') {
        post({ t: 'relay', id: req.id, k: 'end' });
        delete jobs[id];
        return;
      }
      var reader = res.body.getReader();
      var seq = 0;
      function failRead(err) {
        if (job.aborted) return;
        post({ t: 'relay', id: req.id, k: 'err', message: String((err && err.message) || err || 'read failed') + ctx });
        delete jobs[id];
      }
      function pump() {
        if (job.aborted) { try { reader.cancel(); } catch (e) {} return; }
        return reader.read().then(function (part) {
          if (job.aborted) { try { reader.cancel(); } catch (e) {} return; }
          if (part.done) {
            post({ t: 'relay', id: req.id, k: 'end' });
            delete jobs[id];
            return;
          }
          var value = part.value;
          var bytes = value instanceof Uint8Array ? value : new Uint8Array(value);
          var my = seq++;
          var b64;
          try { b64 = encode(bytes); } catch (e) {
            post({ t: 'relay', id: req.id, k: 'err', message: 'encode failed' });
            return;
          }
          post({ t: 'relay', id: req.id, k: 'chunk', seq: my, b: b64 });
          return new Promise(function (resolve) {
            job.waiters.push({ seq: my, resolve: resolve });
            maybeResolve(job);
          }).then(pump);
        }, failRead);
      }
      return pump();
    }
    function attempt(index) {
      if (job.aborted || settled) return;
      if (index >= attempts.length) {
        failAll('all credential modes failed');
        return;
      }
      var current = attempts[index];
      var mode = current.mode;
      var controller = null;
      if (typeof AbortController !== 'undefined') controller = new AbortController();
      job.controller = controller;
      var opts = {
        method: method, headers: current.headers,
        credentials: mode, cache: 'no-store'
      };
      if (controller) opts.signal = controller.signal;
      var p;
      try {
        p = fetch(req.url, opts);
      } catch (e) {
        reportAttempt(current.label, 'error: ' + String(e));
        attempt(index + 1);
        return;
      }
      p.then(function (res) {
        if (job.aborted || settled) return;
        // 401/403 也可能是“换一种凭据模式 / 去掉额外头就过”的信号：
        // 先不交付正文，换下一种组合。
        if ((res.status === 401 || res.status === 403) && index + 1 < attempts.length) {
          reportAttempt(current.label, 'HTTP ' + res.status + ' (next)');
          try { if (res.body && res.body.cancel) res.body.cancel(); } catch (e) {}
          attempt(index + 1);
          return;
        }
        reportAttempt(current.label, 'HTTP ' + res.status + ' (accepted)');
        settled = true;
        return readBody(res, mode);
      }, function (err) {
        if (job.aborted || settled) return;
        // TypeError: Failed to fetch 多为 CORS / CSP / 网络拒绝，换下一种组合。
        reportAttempt(
          current.label,
          'error: ' + String((err && err.message) || err || 'fetch failed')
        );
        if (index + 1 >= attempts.length) {
          failAll(err);
        } else {
          attempt(index + 1);
        }
      });
    }
    attempt(0);
  };
  window.__nerelictRelayAck = function (id, seq) {
    var job = jobs[String(id)];
    if (!job) return;
    if (typeof seq === 'number' && seq > job.ack) job.ack = seq;
    maybeResolve(job);
  };
  window.__nerelictRelayAbort = function (id) {
    var key = String(id);
    var job = jobs[key];
    if (!job) return;
    job.aborted = true;
    try { if (job.controller) job.controller.abort(); } catch (e) {}
    maybeResolve(job);
    delete jobs[key];
  };
})();
''';

/// 中继取流期间让来源页的播放器“静音保活”。
///
/// 原生接管前会把网页 `<video>` pause 掉；有的站点播放器（hls.js 的
/// MediaSource）一停就释放会话或停止刷新 token，等我们回头用页面中继时
/// 已经没有可用会话。进入中继兜底前把页面媒体静音并重新 play，让站点的
/// 取流 / 续签逻辑继续活着；退出时只暂停自己恢复过的那些并还原静音状态。
/// 只在同源可访问的文档与 iframe 里生效；跨域 iframe 仍读不到。
const String kRelayKeepAliveJs = r'''
(function () {
  if (typeof window.__ssRelayKeepAlive !== 'function') {
    window.__ssRelayKeepAlive = function (on) {
      var count = 0;
      function isMedia(el) {
        try {
          var t = String((el && el.tagName) || '').toUpperCase();
          return t === 'VIDEO' || t === 'AUDIO';
        } catch (e) { return false; }
      }
      function sameOrigin(src) {
        try {
          if (!src || !/^https?:/i.test(src)) return true;
          return new URL(src, location.href).origin === location.origin;
        } catch (e) { return false; }
      }
      function collect(root, depth, out, seen) {
        if (!root || depth > 3 || seen.indexOf(root) >= 0) return;
        seen.push(root);
        var nodes;
        try { nodes = root.querySelectorAll('video,audio,iframe'); } catch (e) { return; }
        for (var i = 0; i < nodes.length; i++) {
          var node = nodes[i];
          if (isMedia(node)) {
            if (out.indexOf(node) < 0) out.push(node);
          } else if (String(node.tagName || '').toUpperCase() === 'IFRAME') {
            var src = '';
            try { src = node.src || node.getAttribute('src') || ''; } catch (e) {}
            if (!sameOrigin(src)) continue;
            var doc = null;
            try { doc = node.contentDocument; } catch (e) { doc = null; }
            if (doc) collect(doc, depth + 1, out, seen);
          }
        }
      }
      var all = [];
      try { collect(document, 0, all, []); } catch (e) {}
      for (var j = 0; j < all.length; j++) {
        var el = all[j];
        try {
          if (on) {
            if (!el.__ssRelayKeep) {
              el.__ssRelayKeep = true;
              el.__ssRelayPrevMuted = !!el.muted;
            }
            el.muted = true;
            var p = el.play();
            if (p && p.catch) p.catch(function () {});
            count++;
          } else if (el.__ssRelayKeep) {
            el.__ssRelayKeep = false;
            try { el.pause(); } catch (e) {}
            try { el.muted = !!el.__ssRelayPrevMuted; } catch (e) {}
            count++;
          }
        } catch (e) {}
      }
      return count;
    };
  }
  return JSON.stringify({ count: window.__ssRelayKeepAlive(%ON%) });
})();
''';

/// 生成静音保活调用脚本。
String relayKeepAliveInvokeJs(bool on) =>
    kRelayKeepAliveJs.replaceAll('%ON%', on ? 'true' : 'false');

/// 页面中继取流器：一个 [BrowserSession] 持有一个，经 `RelayChannel` 收消息。
class WebViewRelay {
  WebViewRelay(this._runJavaScript, {this.onDiagnostic});

  final Future<void> Function(String javaScript) _runJavaScript;

  /// 诊断回调（不含 Cookie / 令牌值，只报告 host、状态码与尝试的凭据模式）。
  final void Function(String message)? onDiagnostic;

  int _nextId = 0;
  bool _disposed = false;
  String? _lastDiagnostic;
  final Map<int, _RelayJob> _jobs = <int, _RelayJob>{};

  /// 刚在响应头阶段失败的 host：冷却期内直接返回 null，避免 ExoPlayer 每次
  /// 重试都把「凭据模式 × 头组合」重新打一遍。页面换文档 / 手动重试时清空。
  final Map<String, DateTime> _unavailableHosts = <String, DateTime>{};
  final Set<String> _loggedRequestHosts = <String>{};

  /// host 失败冷却时长。
  Duration hostCooldown = const Duration(seconds: 30);

  bool get available => !_disposed;

  /// 最近一次失败的简短说明，供播放错误卡 / 日志展示。
  String? get lastDiagnostic => _lastDiagnostic;

  void _diag(String message) {
    _lastDiagnostic = message;
    try {
      onDiagnostic?.call(message);
    } catch (_) {}
  }

  void _log(String message) {
    try {
      onDiagnostic?.call(message);
    } catch (_) {}
  }

  void _markUnavailable(String host) {
    if (host.isEmpty || host == 'unknown') return;
    _unavailableHosts[host] = DateTime.now();
  }

  /// 手动“用网页方式重试”时清掉冷却，让各组合重新试一遍。
  void clearUnavailableHosts() {
    _unavailableHosts.clear();
  }

  String _hostOf(String url) {
    final host = Uri.tryParse(url)?.host ?? '';
    return host.isEmpty ? 'unknown' : host;
  }

  /// 与 `StreamingProxy.NativeFetcher` 同形：返回响应头 + 字节流或 null。
  ///
  /// [credentials] 是页面原请求的凭据模式（`include` / `omit` / `same-origin`），
  /// 为空时 JS 侧按 `same-origin → omit → include` 逐个尝试。
  ///
  /// null 表示响应头到达前失败（页面已跳走、JS 通道不可用、fetch 被 CORS /
  /// 浏览器拒绝），调用方按“这个栈不可用”处理。
  Future<
      ({
        int status,
        String url,
        Map<String, String> headers,
        Stream<List<int>> body,
      })?> fetch(
    String url,
    Map<String, String> headers, {
    String method = 'GET',
    String? range,
    Duration timeout = const Duration(seconds: 40),
    String? credentials,
  }) async {
    if (_disposed) return null;
    final host = _hostOf(url);
    final failedAt = _unavailableHosts[host];
    if (failedAt != null) {
      final elapsed = DateTime.now().difference(failedAt);
      if (elapsed < hostCooldown) {
        final left = hostCooldown.inSeconds - elapsed.inSeconds;
        _log('中继跳过 host=$host（${left < 1 ? 1 : left}s 内刚失败过，冷却中）');
        return null;
      }
      _unavailableHosts.remove(host);
    }
    if (_loggedRequestHosts.add(host)) {
      _log(
        '中继请求 host=$host '
        'headers=${describeHeadersForLog(headers)} '
        'credentials=${credentials ?? "auto"}',
      );
    }
    final id = ++_nextId;
    final job = _RelayJob(id);
    job.requestedUrl = url;
    job.drain = () => _drainJob(job);
    job.onCancel = () => _abortJob(job);
    _jobs[id] = job;
    final payload = jsonEncode(<String, dynamic>{
      'id': id,
      'url': url,
      'method': method,
      if (range != null) 'range': range,
      if (credentials != null && credentials.isNotEmpty)
        'credentials': credentials,
      // fetch 会忽略 User-Agent / Referer / Cookie 等禁止头，使用 WebView 自己
      // 的那一份；其余可透传的 Authorization / X-* 仍原样交给页面网络栈。
      'headers': headers,
    });
    try {
      await _runJavaScript(
        '$kWebViewRelayJs\n'
        'window.__nerelictRelayStart($payload);',
      );
    } catch (_) {
      _markUnavailable(host);
      _diag('中继脚本无法执行（host=${_hostOf(url)}），页面可能已跳转或关闭');
      _jobs.remove(id);
      job.disposeWithoutError();
      return null;
    }
    try {
      final head = await job.head.future.timeout(timeout);
      if (head.status >= 200 && head.status < 300) {
        _unavailableHosts.remove(host);
      }
      if (head.status == 401 || head.status == 403) {
        _markUnavailable(host);
        _diag(
          '中继返回 ${head.status}（host=${_hostOf(url)}，'
          '凭据模式=${head.credentials ?? "未知"}'
          '${head.origin.isEmpty ? "" : "，页面 origin=${head.origin}"}'
          '，frame=${head.inTop ? "top" : "iframe"}）',
        );
      }
      return (
        status: head.status,
        url: head.url,
        headers: head.headers,
        body: job.body.stream,
      );
    } on TimeoutException {
      _markUnavailable(host);
      _diag('中继超时 ${timeout.inSeconds}s（host=${_hostOf(url)}）');
      _abortJob(job);
      return null;
    } catch (_) {
      _jobs.remove(id);
      job.disposeWithoutError();
      return null;
    }
  }

  /// `RelayChannel` 消息入口；非本协议消息直接忽略。
  void onMessage(String raw) {
    if (_disposed) return;
    Object? decoded;
    try {
      decoded = jsonDecode(raw);
    } catch (_) {
      return;
    }
    if (decoded is! Map) return;
    if (decoded['t'] != 'relay') return;
    final rawId = decoded['id'];
    final id = rawId is int ? rawId : int.tryParse('$rawId');
    if (id == null) return;
    final job = _jobs[id];
    if (job == null) return;
    final kind = decoded['k'];
    if (kind == 'head') {
      final status = decoded['status'];
      final statusCode = status is int ? status : int.tryParse('$status') ?? 0;
      if (statusCode < 100 || statusCode > 599) {
        // opaque 响应（no-cors）状态为 0、正文不可读：按这个栈不可用处理
        _failJob(job, 'relay status $statusCode');
        return;
      }
      final rawHeaders = decoded['headers'];
      final headers = <String, String>{};
      if (rawHeaders is Map) {
        rawHeaders.forEach((key, value) {
          if (key is String && value != null) headers[key] = '$value';
        });
      }
      if (!job.head.isCompleted) {
        job.head.complete(
          _RelayHead(
            status: statusCode,
            url: decoded['url'] is String
                ? decoded['url'] as String
                : job.requestedUrl,
            headers: headers,
            credentials: decoded['credentials'] is String
                ? decoded['credentials'] as String
                : null,
            origin:
                decoded['origin'] is String ? decoded['origin'] as String : '',
            inTop: decoded['top'] == true,
          ),
        );
      }
      return;
    }
    if (kind == 'chunk') {
      final data = decoded['b'];
      final seqRaw = decoded['seq'];
      final seq = seqRaw is int ? seqRaw : int.tryParse('$seqRaw');
      if (data is! String || seq == null) return;
      List<int> bytes;
      try {
        bytes = base64Decode(data);
      } catch (_) {
        _failJob(job, 'relay chunk decode failed');
        return;
      }
      job.pending.add((seq: seq, bytes: bytes));
      _drainJob(job);
      return;
    }
    if (kind == 'attempt') {
      final label =
          decoded['label'] is String ? decoded['label'] as String : '';
      final outcome =
          decoded['outcome'] is String ? decoded['outcome'] as String : '';
      _log('中继尝试 host=${_hostOf(job.requestedUrl)} $label => $outcome');
      return;
    }
    if (kind == 'end') {
      job.ended = true;
      _drainJob(job);
      return;
    }
    if (kind == 'err') {
      _failJob(job, '${decoded['message'] ?? 'relay error'}');
    }
  }

  void _drainJob(_RelayJob job) {
    if (job.pumping || job.finished) return;
    job.pumping = true;
    Future<void>.microtask(() {
      job.pumping = false;
      if (job.finished) return;
      if (job.failed != null) {
        _finishJob(job);
        return;
      }
      if (job.pending.isEmpty) {
        if (job.ended) _finishJob(job);
        return;
      }
      if (job.body.isPaused) return; // 等 onResume 再继续放行并 ACK
      final item = job.pending.removeAt(0);
      job.body.add(item.bytes);
      _ack(job.id, item.seq);
      _drainJob(job);
    });
  }

  void _ack(int id, int seq) {
    try {
      unawaited(
        _runJavaScript(
          'window.__nerelictRelayAck && '
          'window.__nerelictRelayAck($id, $seq);',
        ).catchError((Object _) {}),
      );
    } catch (_) {}
  }

  void _finishJob(_RelayJob job) {
    if (job.finished) return;
    job.finished = true;
    _jobs.remove(job.id);
    if (!job.body.isClosed) {
      final error = job.failed;
      if (error != null) {
        job.body.addError(StateError(error));
      }
      job.body.close();
    }
  }

  void _failJob(_RelayJob job, String message) {
    job.failed = message;
    final host = _hostOf(job.requestedUrl);
    _markUnavailable(host);
    if (!job.head.isCompleted) {
      _diag('中继失败（host=$host）：$message');
      job.head.completeError(StateError(message));
      job.finished = true;
      _jobs.remove(job.id);
      job.disposeWithoutError();
      return;
    }
    _diag('中继正文失败（host=$host）：$message');
    _finishJob(job);
  }

  void _abortJob(_RelayJob job) {
    if (job.finished) return;
    job.finished = true;
    _jobs.remove(job.id);
    try {
      unawaited(
        _runJavaScript(
          'window.__nerelictRelayAbort && '
          'window.__nerelictRelayAbort(${job.id});',
        ).catchError((Object _) {}),
      );
    } catch (_) {}
    job.disposeWithoutError();
  }

  /// 页面换文档 / 标签关闭：在途中继全部按失败收口，不再向旧页面发 ACK。
  void reset() {
    for (final job in _jobs.values.toList()) {
      job.finished = true;
      final error = 'WebView 页面已切换';
      if (!job.head.isCompleted) {
        job.head.completeError(StateError(error));
      } else if (!job.body.isClosed) {
        job.body.addError(StateError(error));
        job.body.close();
      }
    }
    _jobs.clear();
    _unavailableHosts.clear();
    _loggedRequestHosts.clear();
  }

  void dispose() {
    reset();
    _disposed = true;
  }
}

class _RelayHead {
  const _RelayHead({
    required this.status,
    required this.url,
    required this.headers,
    this.credentials,
    this.origin = '',
    this.inTop = false,
  });

  final int status;
  final String url;
  final Map<String, String> headers;
  final String? credentials;
  final String origin;
  final bool inTop;
}

class _RelayJob {
  _RelayJob(this.id) {
    body = StreamController<List<int>>(
      onResume: () => drain?.call(),
      onCancel: () => onCancel?.call(),
    );
  }

  final int id;
  String requestedUrl = '';
  final Completer<_RelayHead> head = Completer<_RelayHead>();
  late final StreamController<List<int>> body;
  final List<({int seq, List<int> bytes})> pending = [];
  bool ended = false;
  bool pumping = false;
  bool finished = false;
  String? failed;
  void Function()? drain;
  void Function()? onCancel;

  void disposeWithoutError() {
    finished = true;
    // 不在这里给 head 补错误：调用方可能已经放弃等待（runJavaScript 抛错 /
    // 超时），对一个没有监听者的 Future 调用 completeError 会变成未捕获异常。
    if (!body.isClosed) body.close();
  }
}
