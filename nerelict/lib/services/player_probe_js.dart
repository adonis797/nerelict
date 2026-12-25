/// 注入到 WebView 的“可播放视频”探测脚本。
///
/// 0.9.9 起只上报候选与证据，不再由周期扫描直接触发自动打开：
/// - 周期扫描、自动播放只更新列表；
/// - `video/mp4` 的 MIME 不能单独证明是主视频，还需活动 `<video>` 或播放证据；
/// - 无后缀 HLS / DASH 由 `SnifferJs` 的清单与 MIME 元数据补全；
/// - 候选统一通过 `PlayerChannel` 的 `t:'candidate'` 上报，`isTrusted` 仅在
///   点击门控里排除误触，不承担安全边界。
library;

import 'dart:convert';

const String kPlayerProbeJs = r'''
(function () {
  if (window.__ssPlayerInjected) {
    try { window.__ssPlayerScan && window.__ssPlayerScan(); } catch (e) {}
    return;
  }
  window.__ssPlayerInjected = true;

  var GEN = window.__ssGen || 0;
  var MAX_SEEN = 400;
  var seen = {};
  var seenOrder = [];
  var hooks = window.__ssSnifferHooks = window.__ssSnifferHooks || [];
  var HLS = /\.m3u8(\?|#|$)/i;
  var DASH = /\.mpd(\?|#|$)/i;
  var SEG = /\.(ts|m4s)(\?|#|$)/i;
  var PROG = /\.(mp4|m4v|mov|webm|mkv|flv|3gp|m2ts)(\?|#|$)/i;
  var VIDEO_EXT = /\.(m3u8|mpd|mp4|m4v|mov|webm|mkv|flv|3gp|m2ts)(\?|#|$)/i;
  var MIME_PROG = /^video\/(mp4|webm|quicktime|matroska|x-matroska|3gpp|mpeg|mp2t)/i;
  // rule34video 的 kt_player：四档直链与档位标签的 flashvars 键名（顺序从低到高）
  var FLASHVARS = [
    ['video_url', 'video_url_text'],
    ['video_alt_url', 'video_alt_url_text'],
    ['video_alt_url2', 'video_alt_url2_text'],
    ['video_alt_url3', 'video_alt_url3_text']
  ];

  function absolute(u) {
    try { return new URL(String(u), location.href).href; } catch (e) { return ''; }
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

  function pageNow() {
    try {
      if (typeof window.__ssTakeoverReferencePage === 'function') {
        var p = window.__ssTakeoverReferencePage();
        if (p) return p;
      }
    } catch (e) {}
    return location.href;
  }

  function context() {
    try {
      if (typeof window.__ssTakeoverContext === 'function') {
        return window.__ssTakeoverContext() || null;
      }
    } catch (e) {}
    return null;
  }

  function formatOfUrl(u) {
    var raw = String(u || '');
    var path = raw.split('?')[0].split('#')[0];
    if (HLS.test(raw)) return 'hls';
    if (DASH.test(raw)) return 'dash';
    if (SEG.test(path)) return 'segment';
    if (PROG.test(path)) return 'progressive';
    return 'unknown';
  }

  function formatFromRecord(record, evidence) {
    if (!record) return 'unknown';
    var ct = String(record.contentType || '').toLowerCase();
    if (record.manifest) {
      var kind = String(record.manifestKind || '').toLowerCase();
      if (/dash|mpd/.test(ct) || /dash|mpd/.test(kind) ||
          /<MPD/i.test(record.manifestKind || '')) {
        return 'dash';
      }
      if (kind === 'master' || kind === 'media' || /mpegurl/.test(ct)) {
        return 'hls';
      }
      return 'unknown';
    }
    if (/mpegurl/.test(ct)) return 'hls';
    if (/dash\+xml/.test(ct)) return 'dash';
    var byUrl = formatOfUrl(record.effectiveUrl || record.requestUrl);
    if (byUrl !== 'unknown') return byUrl;
    if (MIME_PROG.test(ct) &&
        (evidence === 'video-start' || evidence === 'video-play' || evidence === 'dom')) {
      return 'progressive';
    }
    return 'unknown';
  }

  function registerTarget(el) {
    if (!el) return '';
    try {
      if (typeof window.__ssRegisterTarget === 'function') {
        return window.__ssRegisterTarget(el);
      }
    } catch (e) {}
    try {
      if (el.__ssTargetKey) {
        var map0 = window.__ssTargetMap = window.__ssTargetMap || {};
        map0[el.__ssTargetKey] = el;
        return el.__ssTargetKey;
      }
      window.__ssTargetSeq = (window.__ssTargetSeq || 0) + 1;
      el.__ssTargetKey = 'ss-t-' + window.__ssTargetSeq;
      var map = window.__ssTargetMap = window.__ssTargetMap || {};
      map[el.__ssTargetKey] = el;
      return el.__ssTargetKey;
    } catch (e) { return ''; }
  }

  // ---- 占位标题的兜底（0.9.18）----
  // SPA 页在数据回来之前，document.title 常常是「载入中 | Iwara」「Loading...」这类
  // 占位（站点 i18n 的 loading.title）。只读它就会把假标题填进嗅探列表和播放器。
  // 这里识别占位，并依次从 og:title / twitter:title / <h1> 找真标题兜底；
  // 找不到就原样返回 document.title（不猜）。
  function isPlaceholderTitle(t) {
    var s = String(t || '').trim();
    if (!s) return true;
    // 「载入中 | Iwara」「Loading… - Site」：占位词可带站点后缀
    var core = s.split(/\s*[|\-–—·]\s*/)[0].trim();
    if (!core) return false;
    return /^(载入中|加载中|正在加载|Loading|loading|Loading\.{0,3}|Lade|読み込み中|読み込中|読み込み|ローディング|불러오는 중|로딩 중|Chargement|Cargando|Caricamento|Загрузка|Ładowanie)\s*\.{0,3}$/i.test(core);
  }

  function pageTitleBest() {
    var doc = '';
    try { doc = String(document.title || '').trim(); } catch (e) {}
    if (!isPlaceholderTitle(doc)) return doc.slice(0, 120);
    // 占位：先从页面元信息找真标题（站点常写 og:title / twitter:title）
    try {
      var meta = document.querySelector('meta[property="og:title"]') ||
        document.querySelector('meta[name="og:title"]') ||
        document.querySelector('meta[name="twitter:title"]');
      var c = meta && (meta.getAttribute('content') || meta.content || '');
      c = String(c || '').trim();
      if (c && !isPlaceholderTitle(c)) return c.slice(0, 120);
    } catch (e) {}
    try {
      var h = document.querySelector('h1');
      var ht = h && String(h.textContent || '').replace(/\s+/g, ' ').trim();
      if (ht && ht.length >= 2 && ht.length <= 120 && !isPlaceholderTitle(ht)) {
        return ht.slice(0, 120);
      }
    } catch (e) {}
    return doc.slice(0, 120);
  }

  function isVisible(el) {
    if (!el) return false;
    try {
      if (el.hidden) return false;
      var r = el.getBoundingClientRect();
      var vw = window.innerWidth || 360;
      var vh = window.innerHeight || 640;
      if (!r || r.width <= 0 || r.height <= 0) return false;
      if (r.right <= 0 || r.bottom <= 0 || r.left >= vw || r.top >= vh) return false;
      var node = el;
      for (var i = 0; node && i < 6; i++) {
        if (node.hidden || node.getAttribute && node.getAttribute('aria-hidden') === 'true') {
          return false;
        }
        var st = null;
        try { st = getComputedStyle(node); } catch (e) { st = null; }
        if (st) {
          if (st.display === 'none' || st.visibility === 'hidden') return false;
          var op = parseFloat(st.opacity);
          if (!isNaN(op) && op <= 0) return false;
        }
        node = node.parentElement;
      }
      return true;
    } catch (e) { return false; }
  }

  function findRecordByUrl(raw) {
    try {
      if (typeof window.__ssSnifferFindByUrl === 'function') {
        return window.__ssSnifferFindByUrl(raw);
      }
    } catch (e) {}
    return null;
  }

  function mediaUrlOf(el) {
    if (!el) return '';
    try {
      var u = el.currentSrc || el.src || '';
      if (u) return u;
      var ss = el.querySelectorAll ? el.querySelectorAll('source') : [];
      for (var i = 0; i < ss.length; i++) {
        if (ss[i] && ss[i].src) return ss[i].src;
      }
    } catch (e) {}
    return '';
  }

  function isSegmentUrl(u) {
    var clean = String(u || '').split('?')[0].split('#')[0];
    return SEG.test(clean);
  }

  function evidenceRank(e) {
    switch (e) {
      case 'video-start': return 6;
      case 'video-play': return 5;
      case 'manifest': return 4;
      case 'playlist': return 3;
      case 'dom': return 2;
      case 'url': return 1;
      default: return 0;
    }
  }

  function buildCandidate(input) {
    var record = input.record || findRecordByUrl(input.url);
    var rawUrl = input.url || (record &&
      (record.effectiveUrl || record.requestUrl));
    var u = absolute(rawUrl);
    if (!u || !/^https?:/i.test(u)) return null;
    var effective = record && record.effectiveUrl
      ? record.effectiveUrl : u;
    var evidence = input.evidence || 'url';
    var format = input.format || formatFromRecord(record, evidence);
    if (format === 'unknown') {
      var f = formatOfUrl(effective);
      if (f !== 'segment') format = f;
    }
    if (format === 'segment' || isSegmentUrl(effective)) return null;
    if (format === 'unknown') return null;

    // 只有 MIME、没有活动 video / play 证据的 video/mp4 不构成主视频候选。
    var ct = String(record && record.contentType || '').toLowerCase();
    if (MIME_PROG.test(ct) && formatOfUrl(effective) === 'unknown' &&
        evidence !== 'video-start' && evidence !== 'video-play' &&
        evidence !== 'dom') {
      return null;
    }

    var el = input.el || null;
    var targetKey = el ? registerTarget(el) : (input.targetKey || '');
    var visible = input.visible !== undefined
      ? !!input.visible : (el ? isVisible(el) : true);
    var ctx = context();
    var bind = record && record._takeover;
    var clickBound = !!(bind && ctx && bind.id === ctx.id);
    var headerOrigin = record ? record.headerOrigin : originOf(u);
    var headers = null;
    if (record && record.headers && sameOrigin(effective, headerOrigin) &&
        (!record.crossOriginRedirect || sameOrigin(effective, record.requestUrl))) {
      var count = 0;
      for (var key in record.headers) {
        if (Object.prototype.hasOwnProperty.call(record.headers, key)) count++;
      }
      if (count) headers = record.headers;
    }
    var title = input.title ||
      (record && record.title) ||
      pageTitleBest();
    var page = input.page || (record && record.page) ||
      (clickBound && ctx.page) || pageNow();
    var cand = {
      t: 'candidate',
      gen: GEN,
      url: effective,
      kind: format === 'progressive' ? 'progressive' : 'playlist',
      format: format,
      from: input.from || (record && record.from) || 'unknown',
      page: page,
      title: title,
      isHls: format === 'hls' ? 1 : 0,
      requestId: record ? record.requestId : (input.requestId || null),
      requestUrl: record ? record.requestUrl : u,
      effectiveUrl: effective,
      headerOrigin: headerOrigin,
      contentType: record ? record.contentType : (input.contentType || ''),
      manifest: !!(record && record.manifest),
      manifestKind: record ? (record.manifestKind || '') : '',
      crossOriginRedirect: !!(record && record.crossOriginRedirect),
      status: record ? (record.status || 0) : (input.status || 0),
      evidence: evidence,
      quality: typeof input.quality === 'number' && isFinite(input.quality)
        ? input.quality : 0,
      qualityLabel: input.qualityLabel
        ? String(input.qualityLabel).slice(0, 24) : '',
      visible: visible,
      targetKey: targetKey
    };
    if (headers) cand.headers = headers;
    if (clickBound) {
      cand.id = ctx.id;
      cand.takeover = true;
      cand.label = ctx.label || '';
      cand.score = ctx.score || 0;
      cand.delay = Math.max(0, Date.now() - (ctx.downAt || Date.now()));
      if (!targetKey && ctx.targetKey) cand.targetKey = ctx.targetKey;
    }
    return cand;
  }

  // 从源码里找对象字面量的右花括号：跳过字符串与转义，允许对象里嵌套花括号
  function findObjectEnd(text, start) {
    var depth = 0;
    var quote = '';
    var esc = false;
    for (var i = start; i < text.length; i++) {
      var ch = text.charAt(i);
      if (quote) {
        if (esc) { esc = false; continue; }
        if (ch === '\\') { esc = true; continue; }
        if (ch === quote) quote = '';
        continue;
      }
      if (ch === '"' || ch === "'" || ch === '`') { quote = ch; continue; }
      if (ch === '{') depth++;
      else if (ch === '}') {
        depth--;
        if (depth === 0) return i;
      }
    }
    return -1;
  }

  function unescapeJs(raw) {
    return String(raw).replace(/\\(u[0-9a-fA-F]{4}|x[0-9a-fA-F]{2}|[\s\S])/g,
      function (_, e) {
        if (e.charAt(0) === 'u' || e.charAt(0) === 'x') {
          return String.fromCharCode(parseInt(e.slice(1), 16));
        }
        switch (e) {
          case 'n': return '\n';
          case 'r': return '\r';
          case 't': return '\t';
          case 'b': return '\b';
          case 'f': return '\f';
          default: return e;
        }
      });
  }

  // 手写取值，不 eval、不 new Function：站点 CSP 禁 eval 时也能读字面量
  function flashvarsField(literal, key) {
    var re = new RegExp('(?:^|[{,\\s])[\'"]?' + key + '[\'"]?\\s*:\\s*');
    var m = re.exec(literal);
    if (!m) return '';
    var i = m.index + m[0].length;
    if (i >= literal.length) return '';
    var q = literal.charAt(i);
    if (q !== '"' && q !== "'") {
      var j = i;
      while (j < literal.length && literal.charAt(j) !== ',' &&
             literal.charAt(j) !== '}') j++;
      return literal.slice(i, j).trim();
    }
    i++;
    var out = '';
    while (i < literal.length) {
      var ch = literal.charAt(i);
      if (ch === '\\' && i + 1 < literal.length) {
        out += ch + literal.charAt(i + 1);
        i += 2;
        continue;
      }
      if (ch === q) break;
      out += ch;
      i++;
    }
    return unescapeJs(out);
  }

  // 找 flashvars 的对象字面量（0.9.19 起放宽写法）：
  //   原来是 `var flashvars = {`；现在也认 `let/const flashvars = {`、`window.flashvars = {`、
  //   `flashvars = {`，以及 `"flashvars": {` / `'flashvars': {` / `flashvars: {` 这类键值形。
  // 认不出来的写法照旧返回 ''，不猜。
  var FLASHVARS_HEAD = /(?:\b(?:var|let|const)\s+)?(?:window\.)?flashvars['"]?\s*[:=]\s*\{/i;

  function readFlashvarsLiteral() {
    var scripts = [];
    try { scripts = document.querySelectorAll('script'); } catch (e) { scripts = []; }
    for (var i = 0; i < scripts.length; i++) {
      var text = '';
      try { text = scripts[i].textContent || scripts[i].innerHTML || ''; } catch (e) { text = ''; }
      if (!text || text.indexOf('flashvars') < 0) continue;
      // 引号包着的键另有前缀：`"flashvars":`。允许可选引号。
      var m = /"flashvars"\s*:\s*\{|'flashvars'\s*:\s*\{/.exec(text);
      if (!m) m = FLASHVARS_HEAD.exec(text);
      if (!m) continue;
      var start = text.indexOf('{', m.index);
      if (start < 0) continue;
      var end = findObjectEnd(text, start);
      if (end < 0) continue;
      return text.slice(start, end + 1);
    }
    return '';
  }

  function parseFlashvars() {
    var literal = readFlashvarsLiteral();
    if (!literal) return;
    var title = flashvarsField(literal, 'video_title').slice(0, 120);
    var items = [];
    for (var i = 0; i < FLASHVARS.length; i++) {
      var key = FLASHVARS[i][0];
      var url = flashvarsField(literal, key).trim();
      if (!url) continue;
      var label = flashvarsField(literal, FLASHVARS[i][1]).trim();
      var qm = /(\d+)/.exec(label);
      var cand = reportCandidate({
        url: url,
        from: 'flashvars',
        evidence: 'url',
        format: 'progressive',
        title: title,
        quality: qm ? parseInt(qm[1], 10) : 0,
        qualityLabel: label,
        visible: true
      }, false);
      if (cand) items.push(cand);
    }
    if (!items.length) return;
    window.__ssFlashvars = { page: location.href, items: items };
  }

  // ---- iwara 站点适配（0.9.17）----
  // iwara 是 React SPA：视频地址来自 api.iwara.tv/video/<id> 的 fileUrl →
  // filesq.iwara.tv/file/<id>?expires=… 返回一份 sources 数组，每档的 src.view 是
  // 协议相对、无扩展名的 //<cdn>.iwara.tv/view?hash=…&filename=…_360.mp4&…。
  // 后缀嗅探不认这种地址，只在本站按来源补一条「progressive、evidence:url」的候选。
  function isIwaraHost() {
    try { return /(^|\.)iwara\.tv$/i.test(String(location.hostname || '')); } catch (e) { return false; }
  }

  function iwaraVideoId() {
    try {
      var m = /^\/video\/([A-Za-z0-9]+)/.exec(String(location.pathname || ''));
      return m ? m[1] : '';
    } catch (e) { return ''; }
  }

  function iwaraAbsView(u) {
    var s = String(u || '').trim();
    if (!s) return '';
    if (s.indexOf('//') === 0) s = 'https:' + s;
    return absolute(s);
  }

  // sources 数组里 name 是清晰度（如 '360'），preview 是预览不是主视频。
  function iwaraSourceList(list) {
    var out = [];
    if (!list || !list.length) return out;
    for (var i = 0; i < list.length; i++) {
      var it = list[i] || null;
      if (!it) continue;
      var name = String(it.name || '');
      if (!name || name.toLowerCase() === 'preview') continue;
      var view = it.src && it.src.view ? iwaraAbsView(it.src.view) : '';
      if (!view) continue;
      var qm = /(\d+)/.exec(name);
      out.push({
        url: view,
        name: name,
        quality: qm ? parseInt(qm[1], 10) : 0
      });
    }
    return out;
  }

  var iwaraSeenPage = '';
  var iwaraLoading = '';
  var iwaraTried = {};

  function iwaraReport(list, title) {
    for (var i = 0; i < list.length; i++) {
      var it = list[i];
      var label = it.quality > 0 ? it.quality + 'p' : it.name;
      reportCandidate({
        url: it.url,
        from: 'iwara',
        evidence: 'url',
        format: 'progressive',
        title: title,
        quality: it.quality,
        qualityLabel: label,
        visible: true
      }, false);
    }
  }

  function iwaraFetchJson(url) {
    try {
      if (typeof window.fetch !== 'function') return null;
      return window.fetch(url, {
        credentials: 'include',
        headers: { 'Accept': 'application/json' }
      }).then(function (res) {
        if (!res || !res.ok) return null;
        return res.json();
      }).catch(function () { return null; });
    } catch (e) { return null; }
  }

  // iwara 的 document.title 在 SPA 加载完成前是「载入中 | Iwara」（loading.title 的
  // 本地化文案）——只读 document.title 拿到的是假标题。真标题在 api.iwara.tv/video/<id>
  // 的 title 字段里，与视频页 H1 一致。0.9.18 起优先用它。
  function iwaraVideoTitle(video) {
    var t = '';
    try { t = String((video && video.title) || '').trim(); } catch (e) {}
    if (t) return t.slice(0, 120);
    try { return String(document.title || '').slice(0, 120); } catch (e) { return ''; }
  }

  function scanIwara() {
    try {
      if (!isIwaraHost()) return;
      var id = iwaraVideoId();
      if (!id) return;
      if (iwaraSeenPage === id) return;
      if (iwaraLoading === id) return;
      iwaraLoading = id;
      var finish = function (sources, title) {
        if (iwaraLoading === id) iwaraLoading = '';
        if (!sources || !sources.length) return;
        iwaraSeenPage = id;
        iwaraReport(sources, title);
      };
      iwaraFetchJson('https://api.iwara.tv/video/' + id).then(function (video) {
        try {
          var fileUrl = video && video.fileUrl ? String(video.fileUrl) : '';
          if (!fileUrl) { finish(null, ''); return; }
          iwaraFetchJson(fileUrl).then(function (list) {
            finish(iwaraSourceList(list), iwaraVideoTitle(video));
          });
        } catch (e) { finish(null, ''); }
      });
    } catch (e) {}
  }

  function rememberSeen(key) {
    if (seen[key]) return false;
    seen[key] = 1;
    seenOrder.push(key);
    while (seenOrder.length > MAX_SEEN) {
      var old = seenOrder.shift();
      delete seen[old];
    }
    return true;
  }

  function reportCandidate(input, notifyClick) {
    try {
      var cand = buildCandidate(input);
      if (!cand) return null;
      var key = [
        cand.url,
        cand.evidence,
        cand.requestId == null ? '' : cand.requestId,
        cand.targetKey || ''
      ].join('|');
      if (!rememberSeen(key)) return cand;
      try {
        PlayerChannel.postMessage(JSON.stringify(cand));
      } catch (e) {}
      if (notifyClick && cand.takeover === true &&
          typeof window.__ssTakeoverObserve === 'function') {
        try { window.__ssTakeoverObserve(cand); } catch (e) {}
      }
      return cand;
    } catch (e) { return null; }
  }

  function onSnifferRecord(record) {
    try {
      if (!record) return;
      var eff = record.effectiveUrl || record.requestUrl || '';
      if (!/^https?:/i.test(eff) || isSegmentUrl(eff)) return;
      var ct = String(record.contentType || '').toLowerCase();
      var byUrl = formatOfUrl(eff);
      var evidence = '';
      var format = '';
      if (record.manifest) {
        format = formatFromRecord(record, 'manifest');
        evidence = 'manifest';
      } else if (/mpegurl/.test(ct)) {
        format = 'hls';
        evidence = 'playlist';
      } else if (/dash\+xml/.test(ct)) {
        format = 'dash';
        evidence = 'playlist';
      } else if (byUrl === 'hls' || byUrl === 'dash') {
        format = byUrl;
        evidence = 'playlist';
      } else if (byUrl === 'progressive') {
        format = 'progressive';
        evidence = 'url';
      } else if (MIME_PROG.test(ct)) {
        // 无后缀 MIME 必须落到可见/活动媒体元素上才升级为候选。
        var media = findMediaByUrl(eff);
        if (!media) return;
        format = 'progressive';
        evidence = media.paused ? 'dom' : 'video-play';
        reportCandidate({
          record: record,
          url: eff,
          format: format,
          evidence: evidence,
          el: media,
          from: record.from
        }, false);
        return;
      } else {
        return;
      }
      var match = findMediaByUrl(eff);
      reportCandidate({
        record: record,
        url: eff,
        format: format,
        evidence: evidence,
        el: match || null,
        targetKey: match ? '' : (context() && context().targetKey) || '',
        visible: match ? isVisible(match) : true,
        from: record.from
      }, false);
    } catch (e) {}
  }

  function findMediaByUrl(raw) {
    var target = absolute(raw);
    if (!target) return null;
    var nodes = [];
    try { nodes = document.querySelectorAll('video,source'); } catch (e) {}
    for (var i = 0; i < nodes.length; i++) {
      var el = nodes[i];
      var media = String(el.tagName || '').toUpperCase() === 'SOURCE'
        ? el.parentElement : el;
      if (!media) continue;
      var u = mediaUrlOf(media);
      if (String(el.src || '') === target || u === target) return media;
    }
    return null;
  }

  function bindMedia(el) {
    if (!el || el.__ssPlayerBound) return;
    try { el.__ssPlayerBound = 1; } catch (e) { return; }
    try {
      if (typeof el.addEventListener === 'function') {
        var onPlay = function () {
          var u = mediaUrlOf(el);
          if (u) {
            reportCandidate({
              url: u,
              from: 'play',
              evidence: 'video-play',
              el: el
            }, true);
          }
        };
        el.addEventListener('play', onPlay);
        el.addEventListener('playing', onPlay);
      }
    } catch (e) {}
  }

  function reportElement(el, from, evidence) {
    if (!el) return;
    bindMedia(el);
    var u = mediaUrlOf(el);
    if (!u) return;
    reportCandidate({
      url: u,
      from: from || 'dom',
      evidence: evidence || 'dom',
      el: el
    }, true);
  }

  window.__ssPlayerReport = function (u, from) {
    var fmt = formatOfUrl(u);
    if (fmt === 'segment' || fmt === 'unknown') return;
    reportCandidate({
      url: u,
      from: from || 'manual',
      evidence: fmt === 'progressive' ? 'url' : 'playlist'
    }, true);
  };

  // fetch 包装：有 Sniffer 时由统一元数据层供证据；没有时仍兜住显式后缀。
  try {
    var origFetch = window.fetch;
    if (origFetch) {
      window.fetch = function (input) {
        var u = (typeof input === 'string') ? input : (input && input.url);
        var ret = origFetch.apply(this, arguments);
        try {
          if (!window.__ssInjected) {
            var fmt = formatOfUrl(u);
            if (fmt !== 'segment' && fmt !== 'unknown') {
              reportCandidate({
                url: u,
                from: 'fetch',
                evidence: fmt === 'progressive' ? 'url' : 'playlist'
              }, true);
            }
          }
        } catch (e) {}
        return ret;
      };
    }
  } catch (e) {}

  // XHR open 包装：保留原始返回与异常，统一证据由 Sniffer 的响应记录补全。
  try {
    var origOpen = XMLHttpRequest.prototype.open;
    XMLHttpRequest.prototype.open = function (method, url) {
      this.__ssPlayerXhrUrl = absolute(url);
      var ret = origOpen.apply(this, arguments);
      try {
        if (!window.__ssInjected) {
          var fmt = formatOfUrl(this.__ssPlayerXhrUrl);
          if (fmt !== 'segment' && fmt !== 'unknown') {
            reportCandidate({
              url: this.__ssPlayerXhrUrl,
              from: 'xhr',
              evidence: fmt === 'progressive' ? 'url' : 'playlist'
            }, true);
          }
        }
      } catch (e) {}
      return ret;
    };
  } catch (e) {}

  // media src setter：链式调用，不替换原 setter 的返回值与异常行为。
  try {
    var desc = Object.getOwnPropertyDescriptor(HTMLMediaElement.prototype, 'src');
    if (desc && desc.set) {
      Object.defineProperty(HTMLMediaElement.prototype, 'src', {
        configurable: true,
        enumerable: desc.enumerable,
        get: desc.get,
        set: function (v) {
          var ret = desc.set.call(this, v);
          try {
            bindMedia(this);
            reportElement(this, 'dom', 'dom');
          } catch (e) {}
          return ret;
        }
      });
    }
  } catch (e) {}

  // play 包装：只旁路上报，原 Promise / 同步异常原样返回。
  try {
    var origPlay = HTMLMediaElement.prototype.play;
    if (origPlay) {
      HTMLMediaElement.prototype.play = function () {
        try {
          bindMedia(this);
          var u = mediaUrlOf(this);
          if (u) {
            reportCandidate({
              url: u,
              from: 'play',
              evidence: 'video-play',
              el: this
            }, true);
          }
        } catch (e) {}
        return origPlay.apply(this, arguments);
      };
    }
  } catch (e) {}

  window.__ssPlayerScan = function () {
    try { parseFlashvars(); } catch (e) {}
    try { scanIwara(); } catch (e) {}
    if (document.body || document.documentElement) {
      reportCandidate({
        url: location.href,
        from: 'page',
        evidence: 'url',
        visible: true
      }, true);
    }
    try {
      var entries = performance.getEntriesByType('resource');
      for (var i = 0; i < entries.length; i++) {
        var fmt = formatOfUrl(entries[i].name);
        if (fmt !== 'segment' && fmt !== 'unknown') {
          reportCandidate({
            url: entries[i].name,
            from: 'perf',
            evidence: fmt === 'progressive' ? 'url' : 'playlist'
          }, true);
        }
      }
    } catch (e) {}
    try {
      var vids = document.querySelectorAll('video');
      for (var j = 0; j < vids.length; j++) {
        var v = vids[j];
        var s = mediaUrlOf(v);
        if (s) {
          var playing = false;
          try { playing = !v.paused && !v.ended && v.currentTime > 0; } catch (e) {}
          reportCandidate({
            url: s,
            from: playing ? 'play' : 'dom',
            evidence: playing ? 'video-play' : 'dom',
            el: v
          }, true);
        }
        var srcs = v.querySelectorAll ? v.querySelectorAll('source') : [];
        for (var k = 0; k < srcs.length; k++) {
          if (srcs[k] && srcs[k].src) {
            reportCandidate({
              url: srcs[k].src,
              from: 'dom',
              evidence: 'dom',
              el: v
            }, true);
          }
        }
      }
    } catch (e) {}
  };

  window.__ssSnifferHooks.push(onSnifferRecord);
  window.__ssPlayerScan();

  try {
    if (window.MutationObserver && document.body) {
      var mo = new MutationObserver(function (records) {
        var budget = 30;
        for (var i = 0; i < records.length && budget > 0; i++) {
          var add = records[i].addedNodes || [];
          for (var j = 0; j < add.length && budget > 0; j++) {
            var n = add[j];
            if (!n || n.nodeType !== 1) continue;
            budget--;
            if (String(n.tagName || '').toUpperCase() === 'VIDEO') {
              reportElement(n, 'dom', 'dom');
            } else if (n.querySelector) {
              var v = n.querySelector('video');
              if (v) reportElement(v, 'dom', 'dom');
            }
          }
        }
      });
      mo.observe(document.body, { childList: true, subtree: true });
      window.__ssPlayerObserver = mo;
    }
  } catch (e) {}

  if (!window.__ssPlayerTimer) {
    window.__ssPlayerTimer = setInterval(function () {
      try { window.__ssPlayerScan(); } catch (e) {}
    }, 2500);
  }
})();
''';

/// flashvars 里的一档直链与它的档位标签
class FlashvarsTrack {
  const FlashvarsTrack({
    required this.key,
    required this.labelKey,
    required this.url,
    required this.label,
    required this.quality,
  });

  final String key;
  final String labelKey;
  final String url;
  final String label;

  /// 档位标签里的数字（360 / 480 / 720 / 1080），没有数字时为 0
  final int quality;
}

/// 页面源码里解析出的 flashvars 直链集合
class FlashvarsInfo {
  const FlashvarsInfo({required this.title, required this.tracks});

  final String title;
  final List<FlashvarsTrack> tracks;

  /// 质量最高的一档；同分取靠后的键（键序从低到高）
  FlashvarsTrack? get best {
    FlashvarsTrack? top;
    for (final track in tracks) {
      if (top == null || track.quality >= top.quality) top = track;
    }
    return top;
  }
}

/// 四档直链键与档位标签键的白名单，与 JS 侧 `FLASHVARS` 保持同一份
const List<(String, String)> kFlashvarsKeys = <(String, String)>[
  ('video_url', 'video_url_text'),
  ('video_alt_url', 'video_alt_url_text'),
  ('video_alt_url2', 'video_alt_url2_text'),
  ('video_alt_url3', 'video_alt_url3_text'),
];

/// 解析页面源码里 `var flashvars = {…}` 的四档直链、档位标签与标题
///
/// 字符串感知地找平衡花括号，逐个键手写取值，不执行页面脚本；
/// 没有可识别直链时返回 null
FlashvarsInfo? parseFlashvarsHtml(String html, {String? pageUrl}) {
  // 0.9.19：放宽到 let/const/window.flashvars = {，以及 "flashvars": { 之类的键值形。
  final m = RegExp(
    r'''["']?flashvars["']?\s*[:=]\s*\{''',
    caseSensitive: false,
  ).firstMatch(html);
  if (m == null) return null;
  final start = html.indexOf('{', m.start);
  if (start < 0) return null;
  final end = _findJsObjectEnd(html, start);
  if (end < 0) return null;
  final literal = html.substring(start, end + 1);
  final title = _jsStringField(literal, 'video_title').trim();
  final tracks = <FlashvarsTrack>[];
  for (final (key, labelKey) in kFlashvarsKeys) {
    final raw = _jsStringField(literal, key).trim();
    if (raw.isEmpty) continue;
    final url = _resolveFlashvarsUrl(raw, pageUrl);
    final label = _jsStringField(literal, labelKey).trim();
    final qm = RegExp(r'(\d+)').firstMatch(label);
    tracks.add(FlashvarsTrack(
      key: key,
      labelKey: labelKey,
      url: url,
      label: label,
      quality: qm == null ? 0 : int.tryParse(qm.group(1)!) ?? 0,
    ));
  }
  if (tracks.isEmpty) return null;
  return FlashvarsInfo(title: title, tracks: tracks);
}

/// 从回源重取的新 flashvars 里，为旧直链挑同一视频同一分辨率的地址
///
/// 先比路径最后一段（如 `4789916_1080p.mp4`，token 与 hash 段变化不影响），
/// 再比去掉 `/get_file/<n>/<hash>/` 后的规范化路径；找不到或地址没变返回 null
String? refreshedFlashvarsUrl({
  required String staleUrl,
  required FlashvarsInfo fresh,
}) {
  final trimmed = staleUrl.trim();
  final stale = Uri.tryParse(trimmed);
  if (stale == null) return null;
  final staleFile = _lastPathSegment(stale.path).toLowerCase();
  final staleNormalized = _flashvarsPathWithoutHash(stale.path);
  String? pick;
  for (final track in fresh.tracks) {
    final uri = Uri.tryParse(track.url.trim());
    if (uri == null || uri.host.isEmpty) continue;
    if (_lastPathSegment(uri.path).toLowerCase() == staleFile) {
      pick = track.url.trim();
      break;
    }
  }
  if (pick == null) {
    for (final track in fresh.tracks) {
      final uri = Uri.tryParse(track.url.trim());
      if (uri == null || uri.host.isEmpty) continue;
      if (_flashvarsPathWithoutHash(uri.path) == staleNormalized) {
        pick = track.url.trim();
        break;
      }
    }
  }
  if (pick == null || pick == trimmed) return null;
  return pick;
}

String _resolveFlashvarsUrl(String raw, String? pageUrl) {
  final uri = Uri.tryParse(raw);
  if (uri == null) return raw;
  if (uri.hasScheme) return raw;
  final base = pageUrl == null ? null : Uri.tryParse(pageUrl);
  if (base == null) return raw.startsWith('//') ? 'https:$raw' : raw;
  return base.resolve(raw).toString();
}

String _lastPathSegment(String path) {
  final parts = path.split('/').where((part) => part.isNotEmpty).toList();
  return parts.isEmpty ? '' : parts.last;
}

String _flashvarsPathWithoutHash(String path) {
  return path.replaceFirst(RegExp(r'^(/get_file/\d+/)[^/]+/'), r'$1');
}

int _findJsObjectEnd(String text, int start) {
  var depth = 0;
  String? quote;
  var escaped = false;
  for (var i = start; i < text.length; i++) {
    final ch = text[i];
    if (quote != null) {
      if (escaped) {
        escaped = false;
        continue;
      }
      if (ch == '\\') {
        escaped = true;
        continue;
      }
      if (ch == quote) quote = null;
      continue;
    }
    if (ch == '"' || ch == "'" || ch == '`') {
      quote = ch;
      continue;
    }
    if (ch == '{') {
      depth++;
    } else if (ch == '}') {
      depth--;
      if (depth == 0) return i;
    }
  }
  return -1;
}

String _jsStringField(String literal, String key) {
  final re = RegExp(
    '(?:^|[{,\\s])[\'"]?${RegExp.escape(key)}[\'"]?\\s*:\\s*',
  );
  final m = re.firstMatch(literal);
  if (m == null) return '';
  var i = m.end;
  if (i >= literal.length) return '';
  final quote = literal[i];
  if (quote != '"' && quote != "'") {
    final end = literal.indexOf(RegExp(r'[},]'), i);
    return literal.substring(i, end < 0 ? literal.length : end).trim();
  }
  i++;
  final out = StringBuffer();
  while (i < literal.length) {
    final ch = literal[i];
    if (ch == '\\' && i + 1 < literal.length) {
      final next = literal[i + 1];
      if (next == 'u' && i + 6 <= literal.length) {
        final code = int.tryParse(literal.substring(i + 2, i + 6), radix: 16);
        if (code != null) {
          out.writeCharCode(code);
          i += 6;
          continue;
        }
      } else if (next == 'x' && i + 4 <= literal.length) {
        final code = int.tryParse(literal.substring(i + 2, i + 4), radix: 16);
        if (code != null) {
          out.writeCharCode(code);
          i += 4;
          continue;
        }
      }
      out.write(switch (next) {
        'n' => '\n',
        'r' => '\r',
        't' => '\t',
        'b' => '\b',
        'f' => '\f',
        _ => next,
      });
      i += 2;
      continue;
    }
    if (ch == quote) break;
    out.write(ch);
    i++;
  }
  return out.toString();
}

/// ── iwara 过期重取（0.9.19）──────────────────────────────────────────
///
/// iwara 的 view URL 带 `expires`（实测约 1 小时）：过期后 403。回源重取要
/// 从 referer 的视频页 `/video/<id>` 拿 videoId → `api.iwara.tv/video/<id>` 的 `fileUrl`
/// → GET 它得到 sources 数组 → 取与旧 URL 同 `filename` 分辨率档的 `src.view`。

/// 从 iwara 视频页 URL 里取 video id：`/video/<id>/<slug>` → `<id>`。取不到返回 ''。
String iwaraVideoIdFromUrl(String? pageUrl) {
  if (pageUrl == null || pageUrl.isEmpty) return '';
  final uri = Uri.tryParse(pageUrl);
  if (uri == null) return '';
  final m = RegExp(r'^/video/([A-Za-z0-9]+)').firstMatch(uri.path);
  return m == null ? '' : m.group(1)!;
}

/// `api.iwara.tv/video/<id>` 响应里的 `fileUrl`（字符串）；不是 JSON 或没有返回 null。
String? iwaraFileUrlFromVideoJson(String body) {
  try {
    final data = jsonDecode(body);
    if (data is Map && data['fileUrl'] is String) {
      final s = (data['fileUrl'] as String).trim();
      return s.isEmpty ? null : s;
    }
  } catch (_) {}
  return null;
}

/// `fileUrl` 返回的 sources 数组里的 view 地址列表（只留 name 不是 preview、有 view 的）。
List<String> iwaraViewsFromSourcesJson(String body) {
  final out = <String>[];
  try {
    final data = jsonDecode(body);
    if (data is! List) return out;
    for (final e in data) {
      if (e is! Map) continue;
      final name = '${e['name'] ?? ''}';
      if (name.isEmpty || name.toLowerCase() == 'preview') continue;
      final src = e['src'];
      if (src is! Map) continue;
      var view = '${src['view'] ?? ''}'.trim();
      if (view.isEmpty) continue;
      if (view.startsWith('//')) view = 'https:$view';
      out.add(view);
    }
  } catch (_) {}
  return out;
}

/// 旧 view URL 的 `filename` 里的分辨率段（`<fileId>_360.mp4` → `360`）。
String iwaraResolutionOfUrl(String url) {
  final uri = Uri.tryParse(url.trim());
  final m = uri == null ? null : RegExp('_(\\d+)\\.(?:mp4|m4v|webm|mov)', caseSensitive: false)
      .firstMatch(uri.queryParameters['filename'] ?? '');
  return m == null ? '' : m.group(1)!;
}

/// 从新 sources 的 view 列表里给旧 view URL 挑同分辨率的那条；找不到或没变返回 null。
String? pickIwaraViewFor({required String staleUrl, required List<String> freshViews}) {
  final stale = staleUrl.trim();
  final res = iwaraResolutionOfUrl(stale);
  for (final v in freshViews) {
    if (v.trim() == stale) continue;
    if (res.isNotEmpty && iwaraResolutionOfUrl(v) == res) return v.trim();
  }
  return null;
}

/// 打开 Nerelict 或切换标签前，暂停网页里所有 `<video>`，避免同时出声。
/// 点击接管改用 `click_sniff_js.dart` 的精确停声脚本，这里保留原行为。
const String kPauseWebVideosJs = r'''
(function () {
  try {
    var vids = document.querySelectorAll('video');
    for (var i = 0; i < vids.length; i++) {
      try { vids[i].pause(); vids[i].muted = true; } catch (e) {}
    }
  } catch (e) {}
})();
''';

/// 读取当前页面声明的网站图标：收藏时自动识别并保存，
/// 依次尝试 <link rel="icon">、apple-touch-icon、最后的 /favicon.ico。
const String kPageIconJs = r'''
(function () {
  try {
    var sel = [
      'link[rel~="icon"]',
      'link[rel="shortcut icon"]',
      'link[rel="apple-touch-icon"]',
      'link[rel="apple-touch-icon-precomposed"]',
      'meta[property="og:image"]'
    ];
    for (var i = 0; i < sel.length; i++) {
      var nodes = document.querySelectorAll(sel[i]);
      for (var j = 0; j < nodes.length; j++) {
        var href = nodes[j].getAttribute('href') ||
                   nodes[j].getAttribute('content');
        if (href) return href;
      }
    }
    return location.origin + '/favicon.ico';
  } catch (e) {
    return '';
  }
})();
''';
