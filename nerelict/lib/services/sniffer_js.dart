/// 注入到 WebView 的嗅探与请求元数据脚本。
///
/// 0.9.9 起，fetch / XHR 在这里统一建立有界请求元数据：
/// - `requestUrl` 与重定向后的 `effectiveUrl` 分开记录；
/// - 鉴权头只保留白名单字段，并记下来源 `headerOrigin`（请求目标的 origin）；
/// - 跨域 fetch / XHR 会带上浏览器必然发送的 `Origin`，回放时不用猜；
/// - fetch / XHR 的凭据模式（`credentials` / `withCredentials`）随记录上报：
///   中继重放时必须沿用原模式，跨域匿名请求不能强行带 Cookie；
/// - 同源 iframe 里也跑同一支嗅探脚本：不少站点把播放器放在 iframe 里，
///   `page` 必须取子框架自己的 `location.href` 才是真 Referer；
/// - 文本响应最多读取前 4KB，识别 HLS / DASH 清单标记；
/// - 不读取二进制媒体正文，也不为了探测额外发请求。
///
/// 请求元数据通过 `SniffChannel` 的 `t:'request'` 消息上报；播放候选由
/// `PlayerProbeJs` 与 `ClickSniffJs` 从同一份记录派生，避免三处各自解析。
const String kSniffJs = r'''
(function () {
  // 文档开始注入时 Dart 还没写下页面代次；统一在发消息 / 扇出时现读
  // window.__ssGen，后续 BrowserSession 注入更新代次后同一条请求记录也能通过校验。
  function currentGen() {
    try { return window.__ssGen || 0; } catch (e) { return 0; }
  }
  // EARLY=true 只会在原生 document-start 注入（Dart 还没写 __ssGen）时成立；
  // 用于日志确认早期脚本确实在页面脚本之前跑过，并标记记录来自哪个 frame。
  var EARLY = false;
  try { EARLY = !window.__ssGen; } catch (e) { EARLY = false; }
  var IS_TOP = false;
  try { IS_TOP = (window === window.top); } catch (e) {}
  var FRAME_ORIGIN = '';
  try { FRAME_ORIGIN = String(location.origin || ''); } catch (e) {}
  if (window.__ssInjected) {
    try { window.__ssScan && window.__ssScan(); } catch (e) {}
    return;
  }
  window.__ssInjected = true;
  if (EARLY) {
    try {
      SniffChannel.postMessage(JSON.stringify({
        t: 'early', gen: currentGen(), top: IS_TOP, origin: FRAME_ORIGIN
      }));
    } catch (e) {}
  }

  var MAX_META = 200;
  var MAX_BODY = 4096;
  var MAX_PASSIVE_SEG = 240;
  var MAX_BODY_URLS = 8;

  var seen = {};
  var seenHdr = {};
  var segCount = 0;
  var requestSeq = 0;
  var records = [];
  var byId = {};
  var playlists = {};
  var hooks = window.__ssSnifferHooks = window.__ssSnifferHooks || [];
  var fetchRecords = new WeakMap();
  var xhrRecords = new WeakMap();

  // 同源 iframe 扇出：子框架里的 location.href 才是那一帧真实发出的 Referer。
  // 跨域 iframe 受同源策略限制读不到，属于原生侧文档开始注入才能覆盖的范围；
  // 这里只对可访问的同源子框架做幂等注入，失败静默（子框架的 CSP 可能拒绝 eval）。
  function fanoutFrames() {
    try {
      if (!window.__ssSniffSource) return;
      var frames = document.querySelectorAll('iframe, frame');
      for (var i = 0; i < frames.length; i++) {
        try {
          var w = frames[i].contentWindow;
          if (!w) continue;
          try { if (w.__ssInjected) continue; } catch (e) { continue; }
          var d = w.document;
          if (!d) continue;
        w.__ssGen = currentGen();
          try { w.__ssSniffSource = window.__ssSniffSource; } catch (e) {}
          w.eval(window.__ssSniffSource);
        } catch (e) {}
      }
    } catch (e) {}
  }

  var HLS = /\.m3u8(\?|#|$)/i;
  var DASH = /\.mpd(\?|#|$)/i;
  var TS = /\.(ts|m4s)(\?|#|$)/i;
  var PROG = /\.(mp4|m4v|mov|webm|mkv|flv|3gp|m2ts)(\?|#|$)/i;
  var MP4_SEG = /\.(mp4|m4v|webm)(\?|#|$)/i;
  var SEG_HINT = /(^|[\/_\-.])(seg|segment|chunk|fragment|part|init)[\/_\-.]?\d*/i;
  var MEDIA_IN_TEXT =
    /https?:\/\/[^\s"'\\<>]+?\.(?:m3u8|mpd|mp4|m4v|mov|webm|ts|m4s)(?:\?[^\s"'\\<>]*)?/gi;

  function absolute(u) {
    try { return new URL(String(u), location.href).href; } catch (e) { return ''; }
  }

  function noHash(u) {
    try { return String(u).split('#')[0]; } catch (e) { return ''; }
  }

  function originOf(u) {
    try {
      var x = new URL(u);
      if (x.origin && x.origin !== 'null') return x.origin;
      return x.protocol + '//' + x.host;
    } catch (e) { return ''; }
  }

  function sameOrigin(a, b) {
    var oa = originOf(a);
    var ob = originOf(b);
    return !!oa && oa === ob;
  }

  function dirOf(u) {
    try {
      var x = new URL(u);
      return x.origin + x.pathname.replace(/[^/]*$/, '');
    } catch (e) { return ''; }
  }

  function referencePage() {
    try {
      if (typeof window.__ssTakeoverReferencePage === 'function') {
        var p = window.__ssTakeoverReferencePage();
        if (p) return p;
      }
    } catch (e) {}
    return location.href;
  }

  // document.title 可能还是「载入中 | Iwara」「Loading…」这类 SPA 占位（0.9.18）。
  // 占位时尝试 og:title / twitter:title / h1 兜底；找不到就原样返回。
  function isPlaceholderTitle(t) {
    var s = String(t || '').trim();
    if (!s) return true;
    var core = s.split(/\s*[|\-–—·]\s*/)[0].trim();
    if (!core) return false;
    return /^(载入中|加载中|正在加载|Loading|loading|Loading\.{0,3}|Lade|読み込み中|読み込中|読み込み|ローディング|불러오는 중|로딩 중|Chargement|Cargando|Caricamento|Загрузка|Ładowanie)\s*\.{0,3}$/i.test(core);
  }

  function pageTitle() {
    try {
      var t = String(document.title || '').trim();
      if (!isPlaceholderTitle(t)) return t.slice(0, 120);
      try {
        var meta = document.querySelector('meta[property="og:title"]') ||
          document.querySelector('meta[name="og:title"]') ||
          document.querySelector('meta[name="twitter:title"]');
        var c = meta && String(meta.getAttribute('content') || meta.content || '').trim();
        if (c && !isPlaceholderTitle(c)) return c.slice(0, 120);
      } catch (e) {}
      try {
        var h = document.querySelector('h1');
        var ht = h && String(h.textContent || '').replace(/\s+/g, ' ').trim();
        if (ht && ht.length >= 2 && ht.length <= 120 && !isPlaceholderTitle(ht)) {
          return ht.slice(0, 120);
        }
      } catch (e) {}
      return t.slice(0, 120);
    } catch (e) { return ''; }
  }

  function kindOf(u) {
    var clean = String(u || '').split('?')[0].split('#')[0];
    if (HLS.test(u) || DASH.test(u)) return 'playlist';
    if (TS.test(clean)) return 'segment';
    if (MP4_SEG.test(clean) && SEG_HINT.test(clean)) return 'segment';
    if (PROG.test(clean)) return 'progressive';
    return '';
  }

  // ---- 请求头白名单 ----
  // Dart 侧 HeaderPolicy 会再清洗一次；页面脚本不能作为可信输入源。
  var HDR_ALLOW = /^(authorization|x-[a-z0-9!#$%&*+.^_`|~-]+|origin)$/i;
  var HDR_BLOCK = /^(cookie|set-cookie|host|content-length|content-type|content-encoding|transfer-encoding|connection|range|if-[a-z-]+|referer|user-agent|accept|accept-encoding|accept-language|pragma|cache-control|sec-[a-z-]+|te|upgrade|proxy-[a-z-]+)$/i;
  var HDR_MAX = 8;
  var HDR_VAL_MAX = 1024;

  function headersToList(src, out) {
    if (!src || !out) return;
    try {
      if (Array.isArray(src)) {
        for (var i = 0; i < src.length; i++) {
          if (src[i] && src[i].length >= 2) out.push([src[i][0], src[i][1]]);
        }
        return;
      }
      if (typeof src.forEach === 'function') {
        src.forEach(function (v, k) { out.push([k, v]); });
        return;
      }
      if (typeof src === 'object') {
        for (var k in src) out.push([k, src[k]]);
      }
    } catch (e) {}
  }

  function pickHeaders(list) {
    var out = {};
    if (!list || !list.length) return out;
    var lower = {};
    var n = 0;
    for (var i = 0; i < list.length && n < HDR_MAX; i++) {
      var name = String(list[i][0] == null ? '' : list[i][0]).trim();
      var val = String(list[i][1] == null ? '' : list[i][1]);
      if (!name || name.length > 64) continue;
      if (HDR_BLOCK.test(name) || !HDR_ALLOW.test(name)) continue;
      if (val.length > HDR_VAL_MAX) continue;
      if (val.indexOf('\n') >= 0 || val.indexOf('\r') >= 0) continue;
      val = val.trim();
      if (!val) continue;
      var low = name.toLowerCase();
      var key = lower[low] || name;
      if (!(low in lower)) { lower[low] = key; n++; }
      out[key] = val;
    }
    return out;
  }

  function postRequest(record) {
    var payload = {
      t: 'request',
      gen: currentGen(),
      requestId: record.requestId,
      requestUrl: record.requestUrl,
      effectiveUrl: record.effectiveUrl,
      headerOrigin: record.headerOrigin,
      headers: record.headers || {},
      contentType: record.contentType || '',
      manifest: !!record.manifest,
      manifestKind: record.manifestKind || '',
      crossOriginRedirect: !!record.crossOriginRedirect,
      credentials: record.credentials || '',
      top: IS_TOP,
      origin: FRAME_ORIGIN,
      early: EARLY,
      page: record.page || referencePage(),
      title: record.title || pageTitle(),
      from: record.from || 'unknown',
      status: record.status || 0
    };
    try { SniffChannel.postMessage(JSON.stringify(payload)); } catch (e) {}
    var copy = hooks.slice();
    for (var i = 0; i < copy.length; i++) {
      try { copy[i](record, payload); } catch (e) {}
    }
  }

  function storeRecord(record) {
    records.push(record);
    byId[record.requestId] = record;
    while (records.length > MAX_META) {
      var old = records.shift();
      if (old && byId[old.requestId] === old) delete byId[old.requestId];
    }
  }

  function createRecord(raw, from, hdrs, opts) {
    var u = absolute(raw);
    if (!/^https?:/i.test(u)) return null;
    opts = opts || {};
    var record = {
      requestId: ++requestSeq,
      requestUrl: u,
      effectiveUrl: u,
      headerOrigin: opts.headerOrigin || originOf(u),
      headers: pickHeaders(hdrs),
      contentType: opts.contentType || '',
      manifest: !!opts.manifest,
      manifestKind: opts.manifestKind || '',
      crossOriginRedirect: !!opts.crossOriginRedirect,
      credentials: opts.credentials || '',
      page: opts.page || referencePage(),
      title: opts.title || pageTitle(),
      from: from || 'unknown',
      status: opts.status || 0,
      _startedAt: opts.startedAt || Date.now(),
      _completed: false,
      _notified: false,
      _bodySeen: {},
      _takeover: null,
      _passive: !!opts.passive
    };
    if (!record.headers || !Object.keys(record.headers).length) record.headers = {};
    if (opts.withOrigin && record.headers) {
      try {
        var pageOrigin = originOf(location.href);
        var targetOrigin = originOf(u);
        if (pageOrigin && pageOrigin !== 'null' && targetOrigin &&
            targetOrigin !== pageOrigin) {
          var hasOrigin = false;
          for (var oh in record.headers) {
            if (String(oh).toLowerCase() === 'origin') { hasOrigin = true; break; }
          }
          if (!hasOrigin) {
            // 浏览器给跨域 fetch / XHR 自动加 Origin；页面脚本 setRequestHeader
            // 设不了这个禁止头，只能由嗅探器按同一条浏览器规则补记。
            var withOrigin = { Origin: pageOrigin };
            for (var oh2 in record.headers) {
              if (String(oh2).toLowerCase() !== 'origin') withOrigin[oh2] = record.headers[oh2];
            }
            record.headers = withOrigin;
          }
        }
      } catch (e) {}
    }
    if (!opts.passive && !opts.noBind && typeof window.__ssTakeoverRequestStarted === 'function') {
      try { record._takeover = window.__ssTakeoverRequestStarted(record); } catch (e) {}
    }
    storeRecord(record);
    return record;
  }

  function notifyRecord(record, bodyText) {
    if (!record || record._notified) return;
    record._notified = true;
    var info = inspectManifest(bodyText || '');
    if (info.flag) {
      record.manifest = true;
      record.manifestKind = info.kind;
    }
    postRequest(record);
    if (bodyText) scanBody(bodyText, 'body', record);
  }

  function failRecord(record) {
    if (!record || record._notified) return;
    notifyRecord(record, '');
  }

  function inspectManifest(text) {
    if (!text || typeof text !== 'string') return { flag: false, kind: '' };
    var up = text.toUpperCase();
    if (up.indexOf('<MPD') >= 0) return { flag: true, kind: 'dash' };
    if (up.indexOf('#EXTM3U') < 0) return { flag: false, kind: '' };
    if (up.indexOf('#EXT-X-STREAM-INF') >= 0 ||
        up.indexOf('#EXT-X-MEDIA:') >= 0 ||
        up.indexOf('#EXT-X-I-FRAME-STREAM-INF') >= 0) {
      return { flag: true, kind: 'master' };
    }
    if (up.indexOf('#EXTINF') >= 0 ||
        up.indexOf('#EXT-X-TARGETDURATION') >= 0 ||
        up.indexOf('#EXT-X-MEDIA-SEQUENCE') >= 0 ||
        up.indexOf('#EXT-X-ENDLIST') >= 0) {
      return { flag: true, kind: 'media' };
    }
    return { flag: true, kind: 'hls' };
  }

  function textLike(ct) {
    return /json|text|xml|javascript|mpegurl|dash\+xml/i.test(String(ct || ''));
  }

  function decodeBytes(bytes) {
    try {
      if (typeof TextDecoder !== 'undefined') {
        return new TextDecoder('utf-8').decode(bytes);
      }
    } catch (e) {}
    var out = '';
    for (var i = 0; i < bytes.length; i++) out += String.fromCharCode(bytes[i]);
    return out;
  }

  function readBodyPrefix(res) {
    return new Promise(function (resolve) {
      var text = '';
      try {
        var clone = res.clone();
        if (clone && clone.body && typeof clone.body.getReader === 'function') {
          var reader = clone.body.getReader();
          var chunks = [];
          var total = 0;
          var ended = false;
          function finish() {
            try {
              if (!ended && reader && typeof reader.cancel === 'function') reader.cancel();
            } catch (e) {}
            try {
              var joined = new Uint8Array(total);
              var at = 0;
              for (var i = 0; i < chunks.length; i++) {
                joined.set(chunks[i], at);
                at += chunks[i].length;
              }
              resolve(decodeBytes(joined));
            } catch (e) { resolve(''); }
          }
          function pull() {
            try {
              reader.read().then(function (part) {
                try {
                  if (!part || part.done) {
                    ended = true;
                    finish();
                    return;
                  }
                  var value = part.value;
                  if (typeof value === 'string') {
                    var rest = MAX_BODY - total;
                    chunks.push(value.slice(0, rest));
                    total += Math.min(value.length, rest);
                  } else if (value) {
                    var bytes = value instanceof Uint8Array ? value : new Uint8Array(value);
                    var room = MAX_BODY - total;
                    var piece = bytes.length > room ? bytes.slice(0, room) : bytes;
                    if (piece.length) {
                      chunks.push(piece);
                      total += piece.length;
                    }
                  }
                  if (total >= MAX_BODY) {
                    finish();
                    return;
                  }
                  pull();
                } catch (e) { ended = true; finish(); }
              }, function () { ended = true; finish(); });
            } catch (e) { ended = true; finish(); }
          }
          pull();
          return;
        }
        if (clone && typeof clone.text === 'function') {
          var declared = -1;
          try {
            var rawLength = res.headers.get('content-length');
            if (rawLength !== null && rawLength !== undefined &&
                String(rawLength).trim() !== '') {
              var parsedLength = Number(rawLength);
              if (!isNaN(parsedLength)) declared = parsedLength;
            }
          } catch (e) {}
          if (declared >= 0 && declared <= MAX_BODY) {
            clone.text().then(function (value) {
              resolve(String(value || '').slice(0, MAX_BODY));
            }, function () { resolve(''); });
          } else {
            resolve('');
          }
          return;
        }
      } catch (e) {}
      resolve(text);
    });
  }

  function scanBody(text, from, record) {
    try {
      if (!text || typeof text !== 'string') return;
      if (text.length > MAX_BODY) text = text.slice(0, MAX_BODY);
      if (text.indexOf('\\/') >= 0) text = text.replace(/\\\//g, '/');
      var m = text.match(MEDIA_IN_TEXT);
      if (!m) return;
      for (var i = 0; i < m.length && i < MAX_BODY_URLS; i++) {
        var u = absolute(m[i]);
        if (!/^https?:/i.test(u)) continue;
        if (noHash(u) === noHash(record.requestUrl)) continue;
        if (record._bodySeen[u]) continue;
        record._bodySeen[u] = 1;
        var hdrRows = [];
        for (var name in record.headers) {
          try { hdrRows.push([name, record.headers[name]]); } catch (e) {}
        }
        var safeHeaders = sameOrigin(u, record.headerOrigin) ? hdrRows : [];
        var derived = createRecord(u, from || 'body', safeHeaders, {
          headerOrigin: record.headerOrigin,
          page: record.page,
          title: record.title,
          status: record.status,
          startedAt: record._startedAt,
          noBind: true
        });
        if (!derived) continue;
        derived._takeover = record._takeover;
        derived._passive = record._passive;
        notifyRecord(derived, '');
      }
    } catch (e) {}
  }

  function completeFetch(record, res) {
    try {
      if (!record || record._notified) return;
      var effective = res && typeof res.url === 'string' && /^https?:/i.test(res.url)
        ? res.url : record.requestUrl;
      record.effectiveUrl = effective;
      record.crossOriginRedirect =
        originOf(effective) !== originOf(record.requestUrl);
      record.status = res && typeof res.status === 'number' ? res.status : 0;
      try {
        record.contentType =
          String(res.headers.get('content-type') || '');
      } catch (e) { record.contentType = ''; }
      if (textLike(record.contentType) && (!res || res.ok !== false)) {
        readBodyPrefix(res).then(function (text) {
          notifyRecord(record, text);
        }).catch(function () { notifyRecord(record, ''); });
      } else {
        notifyRecord(record, '');
      }
    } catch (e) { notifyRecord(record, ''); }
  }

  window.__ssSnifferRecords = function () {
    return records.map(function (r) {
      return {
        requestId: r.requestId,
        requestUrl: r.requestUrl,
        effectiveUrl: r.effectiveUrl,
        headerOrigin: r.headerOrigin,
        headers: r.headers,
        contentType: r.contentType,
        manifest: r.manifest,
        manifestKind: r.manifestKind,
        crossOriginRedirect: r.crossOriginRedirect,
        credentials: r.credentials,
        top: IS_TOP,
        origin: FRAME_ORIGIN,
        early: EARLY,
        page: r.page,
        title: r.title,
        from: r.from,
        status: r.status
      };
    });
  };

  window.__ssSnifferGet = function (requestId) {
    return byId[requestId] || null;
  };

  window.__ssSnifferFindByUrl = function (raw) {
    var u = noHash(absolute(raw));
    if (!u) return null;
    for (var i = records.length - 1; i >= 0; i--) {
      var r = records[i];
      if (noHash(r.effectiveUrl) === u || noHash(r.requestUrl) === u) return r;
    }
    return null;
  };

  window.__ssSnifferOnRequest = function (fn) {
    if (typeof fn !== 'function') return null;
    hooks.push(fn);
    return fn;
  };

  window.__ssFetchRecord = function (promise) {
    try { return promise ? fetchRecords.get(promise) || null : null; } catch (e) {
      return null;
    }
  };

  window.__ssXhrRecord = function (xhr) {
    try { return xhr ? xhrRecords.get(xhr) || null : null; } catch (e) {
      return null;
    }
  };

  function reportPassive(raw, from, hdrs) {
    try {
      if (!raw || typeof raw !== 'string') return null;
      if (raw.indexOf('blob:') === 0 || raw.indexOf('data:') === 0) return null;
      var u = absolute(raw);
      if (!/^https?:/i.test(u)) return null;
      var k = kindOf(u);
      if (!k) return null;
      var key = noHash(u);
      if (seen[key]) return null;
      if (k === 'segment') {
        if (segCount >= MAX_PASSIVE_SEG) return null;
        segCount++;
      }
      seen[key] = 1;
      seenHdr[key] = 1;
      var rec = createRecord(u, from, hdrs, {
        passive: true,
        startedAt: Date.now()
      });
      if (!rec) return null;
      if (k === 'playlist') {
        var d = dirOf(u);
        if (d && !playlists[d]) playlists[d] = u;
      }
      notifyRecord(rec, '');
      return rec;
    } catch (e) { return null; }
  }

  window.__ssReport = reportPassive;

  // ---- fetch：统一建立请求记录，响应体只读文本前 4KB ----
  try {
    var origFetch = window.fetch;
    if (origFetch) {
      window.fetch = function (input, init) {
        var urls = (typeof input === 'string') ? input : (input && input.url);
        var hs = [];
        var rec = null;
        try {
          headersToList(init && init.headers, hs);
          if (!hs.length && input && typeof input === 'object') {
            headersToList(input.headers, hs);
          }
          var cred = '';
          try {
            if (init && typeof init.credentials === 'string') {
              cred = init.credentials;
            } else if (input && typeof input === 'object' &&
                       typeof input.credentials === 'string') {
              cred = input.credentials;
            }
          } catch (e) {}
          rec = createRecord(urls, 'fetch', hs, {
            withOrigin: true,
            credentials: cred
          });
          if (rec) seen[noHash(rec.requestUrl)] = 1;
        } catch (e) { rec = null; }
        var p;
        try {
          p = origFetch.apply(this, arguments);
        } catch (err) {
          try { failRecord(rec); } catch (e) {}
          throw err;
        }
        try {
          if (rec && p && (typeof p === 'object' || typeof p === 'function')) {
            fetchRecords.set(p, rec);
          }
        } catch (e) {}
        try {
          if (rec && p && typeof p.then === 'function') {
            p.then(function (res) {
              try { completeFetch(rec, res); } catch (e) { failRecord(rec); }
            }, function () {
              try { failRecord(rec); } catch (e) {}
            });
          } else if (rec) {
            failRecord(rec);
          }
        } catch (e) {}
        return p;
      };
    }
  } catch (e) {}

  // ---- XHR：send 时归并 open 与 setRequestHeader 的结果 ----
  try {
    var origSetHeader = XMLHttpRequest.prototype.setRequestHeader;
    XMLHttpRequest.prototype.setRequestHeader = function (name, value) {
      try {
        if (!this.__ssH) this.__ssH = [];
        this.__ssH.push([String(name), String(value)]);
      } catch (e) {}
      return origSetHeader.apply(this, arguments);
    };
  } catch (e) {}

  try {
    var origSend = XMLHttpRequest.prototype.send;
    XMLHttpRequest.prototype.send = function () {
      var rec = null;
      try {
        rec = createRecord(this.__ssUrl, 'xhr', this.__ssH || [], {
          withOrigin: true,
          credentials: this.withCredentials ? 'include' : 'same-origin'
        });
        if (rec) {
          xhrRecords.set(this, rec);
          seen[noHash(rec.requestUrl)] = 1;
        }
        if (rec && !this.__ssMetaBound) {
          this.__ssMetaBound = 1;
          this.addEventListener('load', function () {
            try {
              var current = xhrRecords.get(this);
              if (!current || current._notified) return;
              var responseUrl = '';
              try {
                responseUrl = /^https?:/i.test(String(this.responseURL || ''))
                  ? String(this.responseURL) : '';
              } catch (e) {}
              var effective = responseUrl || current.requestUrl;
              current.effectiveUrl = effective;
              current.crossOriginRedirect =
                originOf(effective) !== originOf(current.requestUrl);
              current.status = typeof this.status === 'number' ? this.status : 0;
              try {
                current.contentType =
                  String(this.getResponseHeader('content-type') || '');
              } catch (e) { current.contentType = ''; }
              var rt = String(this.responseType || '');
              if ((rt === '' || rt === 'text' || rt === 'json') &&
                  textLike(current.contentType) && current.status >= 200 &&
                  current.status < 400) {
                var body = '';
                try {
                  body = rt === 'json'
                    ? JSON.stringify(this.response)
                    : String(this.responseText || '');
                } catch (e) { body = ''; }
                notifyRecord(current, String(body || '').slice(0, MAX_BODY));
              } else {
                notifyRecord(current, '');
              }
            } catch (e) { failRecord(xhrRecords.get(this)); }
          });
          var fail = function () { failRecord(xhrRecords.get(this)); };
          this.addEventListener('error', fail);
          this.addEventListener('abort', fail);
          this.addEventListener('timeout', fail);
        }
      } catch (e) {}
      try {
        return origSend.apply(this, arguments);
      } catch (err) {
        try { failRecord(rec); } catch (e) {}
        throw err;
      }
    };
  } catch (e) {}

  try {
    var origOpen = XMLHttpRequest.prototype.open;
    XMLHttpRequest.prototype.open = function (method, url) {
      try {
        this.__ssH = [];
        this.__ssUrl = absolute(url);
        this.__ssMetaBound = 0;
      } catch (e) {}
      return origOpen.apply(this, arguments);
    };
  } catch (e) {}

  // ---- media src：只记被动清单，不读取任何媒体正文 ----
  try {
    var desc = Object.getOwnPropertyDescriptor(HTMLMediaElement.prototype, 'src');
    if (desc && desc.set) {
      Object.defineProperty(HTMLMediaElement.prototype, 'src', {
        configurable: true,
        enumerable: desc.enumerable,
        get: desc.get,
        set: function (v) {
          try { reportPassive(String(v), 'media', null); } catch (e) {}
          return desc.set.call(this, v);
        }
      });
    }
  } catch (e) {}

  // ---- 周期扫描只更新列表，不开启点击会话 ----
  window.__ssScan = function () {
    try { reportPassive(location.href, 'page', null); } catch (e) {}
    try {
      var entries = performance.getEntriesByType('resource');
      for (var i = 0; i < entries.length; i++) {
        reportPassive(entries[i].name, 'perf', null);
      }
    } catch (e) {}
    try {
      var nodes = document.querySelectorAll('video, source');
      for (var j = 0; j < nodes.length; j++) {
        var s = nodes[j].currentSrc || nodes[j].src;
        if (s) reportPassive(s, 'dom', null);
      }
    } catch (e) {}
  };

  window.__ssRescan = function () {
    seen = {};
    seenHdr = {};
    segCount = 0;
    playlists = {};
    try { window.__ssScan(); } catch (e) {}
    try {
      var nodes = document.querySelectorAll('a[href], source[src], video[src], iframe[src]');
      for (var i = 0; i < nodes.length; i++) {
        reportPassive(nodes[i].getAttribute('href') ||
                      nodes[i].getAttribute('src'), 'manual', null);
      }
    } catch (e) {}
    try {
      var html = document.documentElement.innerHTML || '';
      var re = /https?:[^\s"'<>]+\.m3u8[^\s"'<>]*/gi;
      var m, c = 0;
      while ((m = re.exec(html)) !== null && c < 40) {
        reportPassive(m[0], 'manual', null);
        c++;
      }
    } catch (e) {}
  };

  window.__ssScan();
  try { fanoutFrames(); } catch (e) {}

  if (!window.__ssTimer) {
    window.__ssTimer = setInterval(function () {
      try { window.__ssScan(); } catch (e) {}
      try { fanoutFrames(); } catch (e) {}
    }, 2000);
  }
})();
''';

/// 手动嗅探：由地址栏右上角入口触发，对当前页面主动重新扫描并上报。
/// 与自动嗅探共用同一套请求记录，因此不会产生两条重复资源。
const String kManualSniffJs = r'''
(function () {
  try { window.__ssRescan && window.__ssRescan(); } catch (e) {}
})();
''';
