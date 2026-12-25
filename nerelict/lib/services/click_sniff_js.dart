import 'dart:convert' show jsonEncode;

/// 页面侧点击接管、浮层评分、原声暂停与既有安全护栏。
///
/// 0.9.9 的真实点击规则：
/// - `pointerdown` 只建暂定会话并缓存候选，不直接打开；
/// - 700ms 内且位移不超过 12px 的 `pointerup`，或可信 `click` 才确认；
/// - 确认后先发 `confirm`，再冲刷确认前缓存的命中；
/// - 定时扫描、预加载与自动播放本身只进入列表，不产生已确认会话。
///
/// 请求证据统一来自 `SnifferJs` 的 `t:'request'` 记录；本脚本只消费记录、
/// 维护会话与停声，不另发探测请求。原有遮挡层、附件、`window.open` 与
/// `target=_blank` 出口继续保留，脚本 `.click()` 不会伪造接管会话。
const String kClickSniffJs = r'''
(function () {
  if (window.__ssClickInjected) {
    try { window.__ssClickScan && window.__ssClickScan(); } catch (e) {}
    return;
  }
  window.__ssClickInjected = true;

  var GEN = window.__ssGen || 0;
  var ATTR_MS = 16000;
  var DOWN_WINDOW_MS = 700;
  var MOVE_LIMIT = 12;
  var SWEEPS = [0, 300, 800, 1500, 2600, 4200, 7200, 10200, 13200];
  var MAX_SESSIONS = 6;
  var MAX_HITS = 24;
  var MAX_CACHE = 32;
  var MAX_SEEN = 400;
  // 浮层判定阈值，与 Dart 侧 kOverlayThreshold 保持一致
  var OVERLAY_MIN = 50;

  var seq = 0;
  var active = null;
  var lastCancelled = null;
  var seen = {};
  var seenCount = 0;
  var pageHidden = false;
  var targetMap = window.__ssTargetMap = window.__ssTargetMap || {};
  var targetOrder = window.__ssTargetOrder = window.__ssTargetOrder || [];
  var targetSeq = window.__ssTargetSeq || 0;
  var hooks = window.__ssSnifferHooks = window.__ssSnifferHooks || [];

  var HLS = /\.m3u8(\?|#|$)/i;
  var DASH = /\.mpd(\?|#|$)/i;
  var TS = /\.(ts|m4s)(\?|#|$)/i;
  var PROG = /\.(mp4|m4v|mov|webm|mkv|flv|3gp|m2ts)(\?|#|$)/i;
  var MIME_PROG = /^video\/(mp4|webm|quicktime|matroska|x-matroska|3gpp|mpeg|mp2t)/i;
  var HINT = /(modal|popup|pop-up|overlay|dialog|mask|lightbox|layer|player|float|fullscreen|sheet|drawer)/i;

  function abs(u) {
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

  function sameTarget(a, b) {
    if (!a || !b) return false;
    if (a === b) return true;
    try {
      return !!(a.contains && a.contains(b)) ||
        !!(b.contains && b.contains(a));
    } catch (e) { return false; }
  }

  function isPlaceholderTitle(t) {
    var s = String(t || '').trim();
    if (!s) return true;
    var core = s.split(/\s*[|\-–—·]\s*/)[0].trim();
    if (!core) return false;
    return /^(载入中|加载中|正在加载|Loading|loading|Loading\.{0,3}|Lade|読み込み中|読み込中|読み込み|ローディング|불러오는 중|로딩 중|Chargement|Cargando|Caricamento|Загрузка|Ładowanie)\s*\.{0,3}$/i.test(core);
  }

  function docTitle() {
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

  function referencePage() {
    if (active && !active.cancelled && !active.expired) return active.originalPage;
    return location.href;
  }

  function post(obj) {
    try {
      if (obj.gen === undefined) obj.gen = GEN;
      if (obj.page === undefined) obj.page = referencePage();
      if (obj.title === undefined) obj.title = docTitle();
      ClickChannel.postMessage(JSON.stringify(obj));
    } catch (e) {}
  }

  // 附件扩展名：与 Dart 侧 kAttachmentExtensions 保持同一份清单。
  var SS_ATTACH_RE = /\.(zip|rar|7z|pdf|apk|docx?|xlsx?|pptx?)(?:$|[?#])/i;
  function isAttachment(u) {
    try { return SS_ATTACH_RE.test(String(u)); } catch (e) { return false; }
  }

  function labelOf(el) {
    try {
      if (!el || !el.tagName) return '';
      var node = el;
      var txt = '';
      for (var i = 0; i < 3 && node; i++) {
        txt = String(node.innerText || node.textContent || '')
          .replace(/\s+/g, ' ').trim();
        if (txt) break;
        node = node.parentElement;
      }
      var cls = '';
      try { cls = String(el.className || '').split(/\s+/)[0] || ''; } catch (e) {}
      var out = el.tagName.toLowerCase();
      if (cls) out += '.' + cls.slice(0, 18);
      if (txt) out += ' “' + txt.slice(0, 24) + '”';
      return out.slice(0, 48);
    } catch (e) { return ''; }
  }

  function rectOf(el) {
    try {
      var r = el.getBoundingClientRect();
      return { x: Math.round(r.left), y: Math.round(r.top),
               w: Math.round(r.width), h: Math.round(r.height) };
    } catch (e) { return { x: 0, y: 0, w: 0, h: 0 }; }
  }

  function registerTarget(el) {
    if (!el) return '';
    try {
      if (el.__ssTargetKey) {
        targetMap[el.__ssTargetKey] = el;
        return el.__ssTargetKey;
      }
      targetSeq++;
      var key = 'ss-t-' + targetSeq;
      el.__ssTargetKey = key;
      targetMap[key] = el;
      targetOrder.push(key);
      while (targetOrder.length > 80) {
        var old = targetOrder.shift();
        delete targetMap[old];
      }
      window.__ssTargetSeq = targetSeq;
      return key;
    } catch (e) { return ''; }
  }
  window.__ssRegisterTarget = registerTarget;

  function targetElement(key) {
    try {
      if (key && targetMap[key]) return targetMap[key];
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

  function isMedia(el) {
    try {
      var tag = String(el && el.tagName || '').toUpperCase();
      return tag === 'VIDEO' || tag === 'AUDIO';
    } catch (e) { return false; }
  }

  function findMediaInside(el) {
    if (!el) return null;
    if (isMedia(el)) return el;
    try {
      return el.querySelector ? el.querySelector('video,audio') : null;
    } catch (e) { return null; }
  }

  function resolvePlayerTarget(el) {
    if (!el) return null;
    var own = findMediaInside(el);
    if (own) return own;
    var node = el, guard = 0;
    while (node && node !== document.body && guard++ < 5) {
      if (isMedia(node)) return node;
      try {
        var v = node.querySelector && node.querySelector('video,audio');
        if (v) return v;
      } catch (e) {}
      node = node.parentElement;
    }
    return null;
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

  // iwara 的视频地址是 //<cdn>.iwara.tv/view?hash=…&filename=…_360.mp4：路径没有扩展名，
  // 按 host + 路径形状特判成 progressive（0.9.17，仅限 iwara.tv 及其子域）。
  function isIwaraViewUrl(u) {
    try {
      var x = new URL(String(u), location.href);
      return /(^|\.)iwara\.tv$/i.test(String(x.hostname || '')) &&
        String(x.pathname || '') === '/view';
    } catch (e) { return false; }
  }

  function formatOfUrl(u) {
    var raw = String(u || '');
    var clean = raw.split('?')[0].split('#')[0];
    if (HLS.test(raw)) return 'hls';
    if (DASH.test(raw)) return 'dash';
    if (TS.test(clean)) return 'segment';
    if (PROG.test(clean)) return 'progressive';
    if (isIwaraViewUrl(u)) return 'progressive';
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

  function findRecordByUrl(raw) {
    try {
      if (typeof window.__ssSnifferFindByUrl === 'function') {
        return window.__ssSnifferFindByUrl(raw);
      }
    } catch (e) {}
    return null;
  }

  function headersForCandidate(record, effectiveUrl) {
    if (!record || !record.headers || record.crossOriginRedirect) return null;
    if (!sameOrigin(effectiveUrl, record.headerOrigin)) return null;
    var out = {};
    var n = 0;
    for (var k in record.headers) {
      if (Object.prototype.hasOwnProperty.call(record.headers, k)) {
        out[k] = record.headers[k];
        n++;
      }
    }
    return n ? out : null;
  }

  function forEachAccessibleMedia(visitor) {
    var seenEls = [];
    var seenDocs = [];
    function addMedia(el) {
      if (!el || seenEls.indexOf(el) >= 0) return;
      seenEls.push(el);
      try { visitor(el); } catch (e) {}
    }
    function walk(root, depth) {
      if (!root || depth > 3 || seenDocs.indexOf(root) >= 0) return;
      seenDocs.push(root);
      try {
        var ms = root.querySelectorAll('video,audio');
        for (var i = 0; i < ms.length; i++) addMedia(ms[i]);
      } catch (e) {}
      try {
        var frames = root.querySelectorAll('iframe');
        for (var j = 0; j < frames.length; j++) {
          var f = frames[j];
          var src = '';
          try { src = f.src || f.getAttribute('src') || ''; } catch (e) {}
          if (src && /^https?:/i.test(src) && originOf(src) !== originOf(location.href)) {
            continue;
          }
          var doc = null;
          try { doc = f.contentDocument; } catch (e) { doc = null; }
          if (doc) walk(doc, depth + 1);
        }
      } catch (e) {}
    }
    walk(document, 0);
  }

  function matchingMedia(raw) {
    var u = noHash(abs(raw));
    if (!u) return null;
    var found = null;
    forEachAccessibleMedia(function (el) {
      if (found) return;
      var src = noHash(abs(mediaUrlOf(el)));
      if (src && src === u) found = el;
    });
    return found;
  }

  function candidateVisible(s, match) {
    if (match) return isVisible(match);
    if (s && s.mediaTarget) return isVisible(s.mediaTarget);
    if (s && s.target) return isVisible(s.target);
    return true;
  }

  function snapshotSession(s, target) {
    try { s.preMedia = new WeakSet(); } catch (e) { s.preMedia = null; }
    try { s.prePlaying = new WeakSet(); } catch (e) { s.prePlaying = null; }
    try { s.preSrc = new WeakMap(); } catch (e) { s.preSrc = null; }
    forEachAccessibleMedia(function (el) {
      if (s.preMedia) s.preMedia.add(el);
      var playing = false;
      try { playing = !el.paused && !el.ended; } catch (e) {}
      if (playing && s.prePlaying) s.prePlaying.add(el);
      if (s.preSrc) {
        try { s.preSrc.set(el, noHash(abs(mediaUrlOf(el)))); } catch (e) {}
      }
      bindMedia(el);
    });
    var media = resolvePlayerTarget(target);
    if (media && isVisible(media)) {
      s.mediaTarget = media;
      s.targetKey = registerTarget(media);
    }
  }

  function createSession(target, e, fromClick) {
    var now = Date.now();
    var media = resolvePlayerTarget(target);
    var s = {
      id: ++seq,
      pending: true,
      confirmed: false,
      confirmedAt: 0,
      downAt: now,
      originalPage: location.href,
      title: docTitle(),
      target: target,
      mediaTarget: media || null,
      targetKey: registerTarget(media || target),
      label: labelOf(target),
      downX: e && typeof e.clientX === 'number' ? e.clientX : 0,
      downY: e && typeof e.clientY === 'number' ? e.clientY : 0,
      maxDist: 0,
      pointerId: e && e.pointerId !== undefined ? e.pointerId : null,
      via: '',
      cancelled: false,
      expired: false,
      timer: null,
      expireTimer: null,
      timers: [],
      cache: [],
      cacheKeys: {},
      emitted: [],
      hitSeen: {},
      hitCount: 0,
      score: 0,
      reported: 0,
      newPlayer: false,
      overlayTag: '',
      overlayPosted: false,
      mse: '',
      msePosted: false,
      flashSent: false,
      framesSeen: {},
      frameHints: {},
      perfBase: 0,
      flushed: false,
      preMedia: null,
      prePlaying: null,
      preSrc: null
    };
    snapshotSession(s, target);
    try { s.perfBase = performance.getEntriesByType('resource').length; } catch (e) {}
    if (s.mediaTarget) {
      try { s.score = scoreOf(s.mediaTarget, false); } catch (e) { s.score = 0; }
    } else if (target) {
      try { s.score = scoreOf(target, false); } catch (e) { s.score = 0; }
    }
    return s;
  }

  function scheduleLongPress(s) {
    if (!s) return;
    s.timer = setTimeout(function () {
      if (!s || active !== s || !s.pending || s.cancelled) return;
      lastCancelled = { el: s.target, at: Date.now(), reason: 'long-press' };
      cancelActive('long-press', true);
    }, DOWN_WINDOW_MS);
    s.timers.push(s.timer);
    s.expireTimer = setTimeout(function () {
      if (s && !s.cancelled) {
        s.expired = true;
        if (active === s && !s.confirmed) cancelSession(s, 'expired', true);
      }
    }, ATTR_MS + DOWN_WINDOW_MS);
    s.timers.push(s.expireTimer);
  }

  function beginPending(target, e) {
    if (!target) return null;
    if (active && !active.cancelled) cancelActive('new-click', true);
    var s = createSession(target, e, false);
    active = s;
    scheduleLongPress(s);
    var rect = rectOf(target);
    post({
      t: 'down',
      id: s.id,
      targetKey: s.targetKey,
      label: s.label,
      x: rect.x,
      y: rect.y,
      page: s.originalPage,
      title: s.title
    });
    return s;
  }

  function clearSessionTimers(s) {
    if (!s) return;
    var ts = s.timers || [];
    for (var i = 0; i < ts.length; i++) {
      try { clearTimeout(ts[i]); } catch (e) {}
    }
    s.timers = [];
  }

  function cancelSession(s, reason, sendCancel) {
    if (!s || s.cancelled) return;
    if (!sendCancel) s.cancelled = true;
    clearSessionTimers(s);
    s.pending = false;
    s.cancelled = true;
    s.expired = true;
    s.cache = [];
    s.cacheKeys = {};
    if (active === s) active = null;
    if (sendCancel) {
      post({
        t: 'cancel',
        id: s.id,
        reason: reason || 'cancelled',
        targetKey: s.targetKey,
        page: s.originalPage,
        title: s.title
      });
    }
  }

  function cancelActive(reason, sendCancel) {
    if (active) cancelSession(active, reason, sendCancel);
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

  function isFreshMedia(s, el, rawUrl) {
    if (!s || !el) return false;
    var u = noHash(abs(rawUrl || mediaUrlOf(el)));
    if (!u) return false;
    if (!s.preMedia || !s.preMedia.has(el)) return true;
    if (!s.preSrc) return false;
    var old = '';
    try { old = s.preSrc.get(el) || ''; } catch (e) {}
    return old !== u;
  }

  function transitionEvidence(s, el, rawUrl, hint) {
    if (!s || !el) return '';
    var u = noHash(abs(rawUrl || mediaUrlOf(el)));
    if (!u) return '';
    var wasPre = !!(s.preMedia && s.preMedia.has(el));
    var wasPlaying = !!(s.prePlaying && s.prePlaying.has(el));
    var changed = wasPre && isFreshMedia(s, el, u);
    var playing = false;
    try { playing = !el.paused && !el.ended; } catch (e) {}
    if (!wasPre) {
      if (hint === 'video-play' || hint === 'play') return 'video-play';
      return 'video-start';
    }
    if (changed) return 'video-start';
    if (wasPlaying) return '';
    if (hint === 'play' || hint === 'video-play' || playing) return 'video-play';
    return '';
  }

  function updateMediaTarget(s, el, evidence) {
    if (!s || !el || !isVisible(el)) return;
    if (!evidence || evidence === 'video-start' || evidence === 'video-play' ||
        evidence === 'dom') {
      s.mediaTarget = el;
      s.targetKey = registerTarget(el);
    }
  }

  function candidateKey(c) {
    return [noHash(c.effectiveUrl || c.url), c.evidence || '',
            c.requestId == null ? '' : c.requestId,
            c.targetKey || ''].join('|');
  }

  function emitHit(s, c, now) {
    if (!s || s.cancelled || s.expired) return false;
    var elapsed = now - s.downAt;
    if (elapsed < 0 || elapsed > ATTR_MS) return false;
    if (s.hitCount >= MAX_HITS) return false;
    var key = candidateKey(c);
    if (s.hitSeen[key]) return false;
    s.hitSeen[key] = 1;
    s.hitCount++;
    var hit = {};
    for (var k in c) {
      if (Object.prototype.hasOwnProperty.call(c, k) && k !== 't' && k.charAt(0) !== '_') {
        hit[k] = c[k];
      }
    }
    hit.t = 'hit';
    hit.id = s.id;
    hit.label = s.label;
    hit.score = Math.max(hit.score || 0, s.score || 0);
    hit.delay = elapsed;
    hit.page = s.originalPage;
    hit.title = (c.from === 'flashvars' && c.title) ? c.title : s.title;
    if (!hit.targetKey) hit.targetKey = s.targetKey;
    if (!hit.kind) {
      hit.kind = hit.format === 'progressive' ? 'progressive' : 'playlist';
    }
    s.emitted.push(hit);
    if (s.emitted.length > MAX_HITS) s.emitted.shift();
    post(hit);
    return true;
  }

  function cacheCandidate(s, c) {
    var key = candidateKey(c);
    if (s.cacheKeys[key]) {
      var old = s.cacheKeys[key];
      if (evidenceRank(c.evidence) > evidenceRank(old.evidence)) {
        for (var k in c) {
          if (Object.prototype.hasOwnProperty.call(c, k)) old[k] = c[k];
        }
      }
      return;
    }
    c._observedAt = Date.now();
    c._fromClick = true;
    s.cache.push(c);
    s.cacheKeys[key] = c;
    while (s.cache.length > MAX_CACHE) {
      var removed = s.cache.shift();
      var rk = candidateKey(removed);
      delete s.cacheKeys[rk];
    }
  }

  function observeCandidate(s, raw) {
    if (!s || !raw || s.cancelled || s.expired) return;
    var now = Date.now();
    if (s.confirmed && now - s.confirmedAt > ATTR_MS) return;
    if (s.pending && now - s.downAt > DOWN_WINDOW_MS) return;

    var c = {};
    for (var k in raw) {
      if (Object.prototype.hasOwnProperty.call(raw, k) && k.charAt(0) !== '_') {
        c[k] = raw[k];
      }
    }
    var effective = abs(c.effectiveUrl || c.url);
    if (!/^https?:/i.test(effective)) return;
    c.url = effective;
    c.effectiveUrl = effective;
    c.requestUrl = abs(c.requestUrl || effective) || effective;
    c.headerOrigin = c.headerOrigin || originOf(c.requestUrl);
    c.page = s.originalPage;
    if (!(c.from === 'flashvars' && c.title)) c.title = s.title;
    c.id = s.id;
    c.label = s.label;
    c.delay = Math.max(0, now - s.downAt);

    var el = raw._el || targetElement(c.targetKey);
    if (el && !isMedia(el)) {
      el = findMediaInside(el);
      if (el) c.targetKey = registerTarget(el);
    }
    if (el) {
      c.targetKey = registerTarget(el);
      c.visible = isVisible(el);
      if (isFreshMedia(s, el, effective)) s.newPlayer = true;
      var transition = transitionEvidence(s, el, effective, c.evidence);
      if (!transition) return;
      c.evidence = transition;
      updateMediaTarget(s, el, transition);
    } else if (!c.requestId && !raw._fromRecord && c.evidence !== 'manifest' &&
               c.evidence !== 'playlist' && c.evidence !== 'url') {
      return;
    }

    var format = c.format || formatOfUrl(effective);
    if (!format || format === 'unknown') {
      var rec = findRecordByUrl(effective);
      format = formatFromRecord(rec, c.evidence);
      if (rec && MIME_PROG.test(String(rec.contentType || '').toLowerCase())) {
        if (!el) return;
        format = 'progressive';
      }
    }
    if (format === 'segment' || format === 'unknown') return;
    c.format = format;
    c.kind = format === 'progressive' ? 'progressive' : 'playlist';
    c.newPlayer = !!(raw.newPlayer || s.newPlayer);

    if (c.headers && (c.crossOriginRedirect || !sameOrigin(effective, c.headerOrigin))) {
      delete c.headers;
    }
    c.score = Math.max(c.score || 0, s.score || 0);
    c.targetKey = c.targetKey || s.targetKey;

    if (s.pending) cacheCandidate(s, c);
    else emitHit(s, c, now);
  }

  function scanVideoState(s, el, hint) {
    if (!s || !el) return;
    bindMedia(el);
    var u = mediaUrlOf(el);
    if (!u) return;
    var raw = String(u);
    if (raw.indexOf('blob:') === 0 || raw.indexOf('data:') === 0) {
      if (raw.indexOf('blob:') === 0) noteMse(s, 'mediasource');
      return;
    }
    var evidence = transitionEvidence(s, el, u, hint || '');
    if (!evidence) return;
    var rec = findRecordByUrl(u);
    var format = formatFromRecord(rec, evidence);
    var byUrl = formatOfUrl(u);
    if (format === 'unknown' && byUrl !== 'segment') format = byUrl;
    if (format === 'unknown') return;
    if (format === 'segment' || TS.test(String(u).split('?')[0])) return;
    if (isFreshMedia(s, el, u)) s.newPlayer = true;
    var key = registerTarget(el);
    var cand = {
      url: abs(u),
      kind: format === 'progressive' ? 'progressive' : 'playlist',
      format: format,
      from: hint === 'play' || hint === 'video-play' ? 'play' :
        (hint === 'perf' ? 'perf' : 'video'),
      evidence: evidence,
      visible: isVisible(el),
      targetKey: key,
      requestId: rec ? rec.requestId : null,
      requestUrl: rec ? rec.requestUrl : abs(u),
      effectiveUrl: rec ? rec.effectiveUrl : abs(u),
      headerOrigin: rec ? rec.headerOrigin : originOf(u),
      contentType: rec ? rec.contentType : '',
      manifest: !!(rec && rec.manifest),
      manifestKind: rec ? (rec.manifestKind || '') : '',
      crossOriginRedirect: !!(rec && rec.crossOriginRedirect),
      status: rec ? (rec.status || 0) : 0,
      newPlayer: !!s.newPlayer,
      _el: el
    };
    var headers = headersForCandidate(rec, cand.effectiveUrl);
    if (headers) cand.headers = headers;
    observeCandidate(s, cand);
  }

  function inspectMediaNode(s, el, hint) {
    if (!s || !el) return;
    bindMedia(el);
    scanVideoState(s, el, hint || '');
    try {
      var isNew = !(s.preMedia && s.preMedia.has(el));
      noteOverlay(s, el, scoreOf(el, isNew));
    } catch (e) {}
  }

  function bindMedia(el) {
    if (!el || el.__ssClickBound) return;
    try { el.__ssClickBound = 1; } catch (e) { return; }
    try {
      if (typeof el.addEventListener === 'function') {
        var handler = function () {
          var s = active;
          if (s && !s.cancelled && !s.expired) {
            inspectMediaNode(s, el, 'video-play');
          }
        };
        el.addEventListener('play', handler);
        el.addEventListener('playing', handler);
      }
    } catch (e) {}
  }

  /// 浮层评分：0~100。视频本身就 30 分，固定定位 +25，铺满屏幕 +20，
  /// 有半透明遮罩 +10，类名像弹窗 +15，点击后新插入 +15。
  /// 只有达到 50 才认为“点击后浮层播放”，普通内联播放器一般停在 30~45。
  function scoreOf(el, isNew) {
    if (!el || !el.tagName) return 0;
    var vw = window.innerWidth || 360;
    var vh = window.innerHeight || 640;
    var s = 0;
    var tag = el.tagName;
    if (tag === 'VIDEO') s += 30;
    if (tag === 'IFRAME') s += 30;
    try { if (el.querySelector && el.querySelector('video')) s += 40; } catch (e) {}
    if (isNew) s += 15;

    var node = el, fixed = 0, absPos = 0, z = 0, dim = 0, i = 0, r = null;
    try { r = el.getBoundingClientRect(); } catch (e) { r = null; }
    while (node && node.nodeType === 1 && i < 6) {
      var st = null;
      try { st = window.getComputedStyle(node); } catch (e) { st = null; }
      if (st) {
        if (st.position === 'fixed') fixed = 1;
        if (st.position === 'absolute') absPos = 1;
        var zz = parseInt(st.zIndex, 10);
        if (!isNaN(zz) && zz > z) z = zz;
        var positioned = st.position === 'fixed' || st.position === 'absolute';
        if (!dim && positioned && st.backgroundColor) {
          var m = /rgba?\(([^)]+)\)/.exec(st.backgroundColor);
          if (m) {
            var parts = m[1].split(',');
            var a = parts.length > 3 ? parseFloat(parts[3]) : 1;
            if (!isNaN(a) && a >= 0.45) {
              var rr = node.getBoundingClientRect();
              if (rr.width * rr.height >= vw * vh * 0.5) dim = 1;
            }
          }
        }
      }
      node = node.parentElement;
      i++;
    }
    if (fixed) s += 25;
    else if (absPos && z >= 10) s += 15;

    var area = r ? (r.width * r.height) / (vw * vh) : 0;
    if (area >= 0.55) s += 20;
    else if (area >= 0.3) s += 10;
    if (dim) s += 10;

    var hint = '';
    try {
      hint = String(el.className || '') + ' ' + String(el.id || '') +
             ' ' + String(el.getAttribute('role') || '');
    } catch (e) {}
    if (HINT.test(hint)) s += 15;

    return s > 100 ? 100 : s;
  }

  function noteOverlay(s, el, score) {
    if (!s || s.cancelled || !el) return;
    if (score > s.score) {
      s.score = score;
      s.overlayTag = String(el.tagName || '').toLowerCase();
      if (s.mediaTarget === el || isMedia(el)) {
        s.mediaTarget = el;
        s.targetKey = registerTarget(el);
      }
    }
    if (!s.confirmed || s.pending) return;
    if (score < OVERLAY_MIN) return;
    if (s.reported && score < s.reported + 15) return;
    s.reported = score;
    s.overlayTag = String(el.tagName || '').toLowerCase();
    s.overlayPosted = true;
    var rect = rectOf(el);
    post({
      t: 'overlay', id: s.id, score: score, tag: s.overlayTag,
      cls: (function () {
        try { return String(el.className || '').slice(0, 40); } catch (e) { return ''; }
      })(),
      w: rect.w, h: rect.h, page: s.originalPage, title: s.title
    });
  }

  function noteMse(s, from) {
    if (!s || s.mse) return;
    s.mse = from || 'mediasource';
    if (!s.pending && s.confirmed && !s.cancelled) {
      postMse(s);
      sendFlashvars(s);
    }
  }

  function postMse(s) {
    if (!s || !s.mse || s.msePosted || s.cancelled) return;
    s.msePosted = true;
    post({
      t: 'mse', id: s.id, from: s.mse,
      page: s.originalPage, title: s.title
    });
  }

  function flashvarsBest() {
    var box = window.__ssFlashvars;
    if (!box || !box.items || !box.items.length) return null;
    var best = null;
    var bestQ = -1;
    for (var i = 0; i < box.items.length; i++) {
      var it = box.items[i];
      if (!it || !it.url) continue;
      var q = typeof it.quality === 'number' && isFinite(it.quality) ? it.quality : 0;
      if (q >= bestQ) {
        best = it;
        bestQ = q;
      }
    }
    return best;
  }

  // 确认会话且已确认 MSE 后，只把最高档 flashvars 候选送进点击会话池
  function sendFlashvars(s) {
    if (!s || s.cancelled || s.expired || !s.confirmed || !s.mse || s.flashSent) return;
    var best = flashvarsBest();
    if (!best) return;
    s.flashSent = true;
    try {
      if (typeof window.__ssTakeoverObserve === 'function') {
        window.__ssTakeoverObserve(best);
      }
    } catch (e) {}
  }

  function inspectFrame(s, f, isNew) {
    if (!s || !f) return;
    var src = '';
    try { src = f.src || f.getAttribute('src') || ''; } catch (e) {}
    var doc = null;
    try { doc = f.contentDocument; } catch (e) { doc = null; }
    if (doc) {
      try {
        var ms = doc.querySelectorAll('video,audio');
        for (var i = 0; i < ms.length; i++) inspectMediaNode(s, ms[i], 'iframes');
        var fs = doc.querySelectorAll('iframe');
        for (var j = 0; j < fs.length; j++) inspectFrame(s, fs[j], true);
      } catch (e) {}
    } else if (src && /^http/i.test(src)) {
      if (!s.frameHints[src]) s.frameHints[src] = 1;
      if (s.confirmed && !s.frameHints['posted|' + src]) {
        s.frameHints['posted|' + src] = 1;
        post({ t: 'iframe', id: s.id, url: src, page: s.originalPage, title: s.title });
      }
    }
    if (isNew) {
      try { noteOverlay(s, f, scoreOf(f, true)); } catch (e) {}
    }
  }

  function inspectNode(s, n, hint) {
    if (!s || !n || n.nodeType !== 1) return;
    var tag = String(n.tagName || '').toUpperCase();
    var containsMedia = false;
    try {
      containsMedia = !!(n.querySelector && n.querySelector('video,audio'));
    } catch (e) {}
    if (tag === 'VIDEO' || tag === 'AUDIO' || tag === 'IFRAME' || containsMedia) {
      s.newPlayer = true;
    }
    if (tag === 'VIDEO' || tag === 'AUDIO') {
      inspectMediaNode(s, n, hint || '');
      return;
    }
    if (tag === 'IFRAME') {
      inspectFrame(s, n, true);
      return;
    }
    var v = null;
    try { v = n.querySelector && n.querySelector('video,audio'); } catch (e) {}
    if (!v) return;
    inspectMediaNode(s, v, hint || '');
    var byParent = scoreOf(n, true);
    var bySelf = scoreOf(v, true);
    noteOverlay(s, byParent >= bySelf ? n : v, Math.max(byParent, bySelf));
  }

  function sweep(s, quiet) {
    if (!s || s.cancelled || s.expired) return;
    if (Date.now() - s.downAt > ATTR_MS) return;
    try {
      var vids = document.querySelectorAll('video,audio');
      for (var i = 0; i < vids.length; i++) scanVideoState(s, vids[i], '');
    } catch (e) {}
    try {
      var frames = document.querySelectorAll('iframe');
      for (var j = 0; j < frames.length; j++) inspectFrame(s, frames[j], false);
    } catch (e) {}
    try {
      var entries = performance.getEntriesByType('resource');
      for (var e = s.perfBase; e < entries.length; e++) {
        var url = entries[e].name;
        if (!url || !/^https?:/i.test(url)) continue;
        var rec = findRecordByUrl(url);
        if (!rec || !rec._takeover || rec._takeover.id !== s.id) continue;
        var fmt = formatOfUrl(url);
        if (fmt === 'segment' || fmt === 'unknown') continue;
        var matched = matchingMedia(url);
        var ev = fmt === 'progressive' ? 'url' : 'playlist';
        var c = {
          url: abs(url),
          kind: fmt === 'progressive' ? 'progressive' : 'playlist',
          format: fmt,
          from: 'perf',
          evidence: ev,
          visible: matched ? isVisible(matched) : candidateVisible(s, null),
          targetKey: matched ? registerTarget(matched) : s.targetKey,
          requestId: rec ? rec.requestId : null,
          requestUrl: rec ? rec.requestUrl : abs(url),
          effectiveUrl: rec ? rec.effectiveUrl : abs(url),
          headerOrigin: rec ? rec.headerOrigin : originOf(url),
          contentType: rec ? rec.contentType : '',
          manifest: !!(rec && rec.manifest),
          manifestKind: rec ? (rec.manifestKind || '') : '',
          crossOriginRedirect: !!(rec && rec.crossOriginRedirect),
          status: rec ? (rec.status || 0) : 0
        };
        var headers = headersForCandidate(rec, c.effectiveUrl);
        if (headers) c.headers = headers;
        observeCandidate(s, c);
      }
      if (entries.length > s.perfBase) s.perfBase = entries.length;
    } catch (e) {}
    try { sendFlashvars(s); } catch (e) {}
  }

  function scheduleSweeps(s) {
    for (var i = 0; i < SWEEPS.length; i++) {
      (function (delay) {
        if (delay === 0) return;
        var timer = setTimeout(function () {
          if (s && !s.cancelled && !s.expired && s.confirmed) sweep(s, true);
        }, delay);
        s.timers.push(timer);
      })(SWEEPS[i]);
    }
  }

  function flushCached(s) {
    if (!s || !s.confirmed || s.cancelled) return;
    var now = Date.now();
    var items = s.cache.slice();
    s.cache = [];
    s.cacheKeys = {};
    for (var i = 0; i < items.length; i++) {
      items[i].score = Math.max(items[i].score || 0, s.score || 0);
      emitHit(s, items[i], now);
    }
    s.flushed = true;
  }

  function confirmSession(s, via) {
    if (!s || s.cancelled || s.confirmed || !s.pending) return;
    var now = Date.now();
    if (now - s.downAt > DOWN_WINDOW_MS) {
      cancelSession(s, 'expired', true);
      return;
    }
    if (s.timer) {
      try { clearTimeout(s.timer); } catch (e) {}
      s.timer = null;
    }
    // 先保持 pending 完成补扫，确保这些候选项在 confirm 之后才冲刷。
    sweep(s, true);
    try {
      var t = s.mediaTarget || s.target;
      if (t) noteOverlay(s, t, scoreOf(t, false));
    } catch (e) {}
    s.pending = false;
    s.confirmed = true;
    s.confirmedAt = now;
    s.via = via || 'pointerup';
    var rect = rectOf(s.target);
    post({
      t: 'confirm',
      id: s.id,
      via: s.via,
      targetKey: s.targetKey,
      label: s.label,
      score: s.score,
      x: rect.x,
      y: rect.y,
      page: s.originalPage,
      title: s.title
    });
    if (s.mse) postMse(s);
    sendFlashvars(s);
    try {
      var scored = s.mediaTarget || s.target;
      if (scored) noteOverlay(s, scored, scoreOf(scored, false));
    } catch (e) {}
    try {
      var frames = document.querySelectorAll('iframe');
      for (var f = 0; f < frames.length; f++) inspectFrame(s, frames[f], false);
    } catch (e) {}
    flushCached(s);
    scheduleSweeps(s);
  }

  function onPointerDown(e) {
    if (!e || e.isTrusted !== true) return;
    var now = Date.now();
    lastDown = now;
    shell.tapAt = lastDown;
    shell.tapEl = e.target;
    var shielded = false;
    // 点在广告遮挡层上：先把这层的指针事件关掉，用户再点一次就落到播放器
    try { shielded = shieldAt(e.target); } catch (err) {}
    if (!shielded) beginPending(e.target, e);
  }

  function onPointerMove(e) {
    if (!e || e.isTrusted !== true) return;
    var s = active;
    if (!s || !s.pending || s.cancelled) return;
    if (s.pointerId !== null && e.pointerId !== undefined &&
        e.pointerId !== s.pointerId) return;
    var dx = (e.clientX || 0) - s.downX;
    var dy = (e.clientY || 0) - s.downY;
    var dist = Math.sqrt(dx * dx + dy * dy);
    if (dist > s.maxDist) s.maxDist = dist;
  }

  function onPointerUp(e) {
    if (!e || e.isTrusted !== true) return;
    var s = active;
    if (!s || !s.pending || s.cancelled) return;
    if (s.pointerId !== null && e.pointerId !== undefined &&
        e.pointerId !== s.pointerId) return;
    var dx = (e.clientX || 0) - s.downX;
    var dy = (e.clientY || 0) - s.downY;
    var dist = Math.sqrt(dx * dx + dy * dy);
    if (dist > s.maxDist) s.maxDist = dist;
    var elapsed = Date.now() - s.downAt;
    var accepted = elapsed <= DOWN_WINDOW_MS && s.maxDist <= MOVE_LIMIT;
    post({
      t: 'up',
      id: s.id,
      accepted: accepted,
      elapsed: elapsed,
      distance: Math.round(s.maxDist * 10) / 10,
      targetKey: s.targetKey,
      page: s.originalPage,
      title: s.title
    });
    if (accepted) {
      confirmSession(s, 'pointerup');
    } else {
      var reason = s.maxDist > MOVE_LIMIT ? 'drag' : 'timeout';
      lastCancelled = { el: s.target, at: Date.now(), reason: reason };
      cancelSession(s, reason, true);
    }
  }

  function onPointerCancel(e) {
    if (!e || e.isTrusted !== true) return;
    var s = active;
    if (!s || !s.pending || s.cancelled) return;
    if (s.pointerId !== null && e && e.pointerId !== undefined &&
        e.pointerId !== s.pointerId) return;
    lastCancelled = { el: s.target, at: Date.now(), reason: 'pointercancel' };
    cancelSession(s, 'pointercancel', true);
  }

  function onTrustedClick(e) {
    if (!e || e.isTrusted !== true) return;
    var now = Date.now();
    var s = active;
    if (s && s.pending && !s.cancelled) {
      if (s.pointerId !== null && e.pointerId !== undefined &&
          e.pointerId !== s.pointerId) return;
      var elapsed = now - s.downAt;
      var accepted = elapsed <= DOWN_WINDOW_MS && s.maxDist <= MOVE_LIMIT;
      if (!accepted) {
        lastCancelled = { el: s.target, at: now, reason: 'drag' };
        cancelSession(s, 'drag', true);
        return;
      }
      confirmSession(s, 'click');
      return;
    }
    if (s && s.confirmed && !s.cancelled &&
        now - s.confirmedAt <= 1200 && s.via === 'pointerup' &&
        (s.target === e.target || (s.target && s.target.contains &&
          s.target.contains(e.target)))) {
      return;
    }
    if (lastCancelled && sameTarget(lastCancelled.el, e.target) &&
        now - lastCancelled.at <= 1500) {
      return;
    }
    if (s && !s.cancelled) cancelActive('new-click', true);
    var ns = createSession(e.target, e, true);
    active = ns;
    confirmSession(ns, 'click');
  }

  function postNav(kind) {
    var s = active && !active.cancelled ? active : null;
    var page = s ? s.originalPage : location.href;
    post({
      t: 'nav',
      kind: kind,
      id: s ? s.id : null,
      url: location.href,
      originalPage: page,
      page: page,
      title: s ? s.title : docTitle()
    });
  }

  function wrapHistory(name, kind) {
    try {
      var orig = window.history && window.history[name];
      if (typeof orig !== 'function' || orig.__ssWrapped) return;
      var wrapped = function () {
        var ret = orig.apply(this, arguments);
        try { postNav(kind); } catch (e) {}
        return ret;
      };
      wrapped.__ssWrapped = 1;
      window.history[name] = wrapped;
    } catch (e) {}
  }

  function onPopState() {
    var s = active && !active.cancelled ? active : null;
    var page = s ? s.originalPage : location.href;
    if (s) cancelSession(s, 'popstate', false);
    post({
      t: 'nav',
      kind: 'pop',
      id: s ? s.id : null,
      url: location.href,
      originalPage: page,
      page: page,
      title: s ? s.title : docTitle()
    });
  }

  function onPageHide() {
    if (pageHidden) return;
    pageHidden = true;
    var s = active && !active.cancelled ? active : null;
    if (s) cancelSession(s, 'pagehide', false);
    post({
      t: 'pagehide',
      id: s ? s.id : null,
      targetKey: s ? s.targetKey : '',
      page: s ? s.originalPage : location.href,
      title: s ? s.title : docTitle()
    });
  }

  function addSeen(u) {
    if (!u || seen[u]) return false;
    if (seenCount >= MAX_SEEN) {
      seen = {};
      seenCount = 0;
    }
    seen[u] = 1;
    seenCount++;
    return true;
  }

  function onRequestRecord(record) {
    try {
      if (!record || !record._takeover) return;
      var s = active;
      var bind = record._takeover;
      if (!s || s.cancelled || s.expired || s.id !== bind.id) return;
      if (record.status && (record.status < 200 || record.status >= 400)) return;
      if (record.from === 'fetch' || record.from === 'xhr') {
        if (record.status === 0) return;
      }
      var eff = abs(record.effectiveUrl || record.requestUrl);
      if (!/^https?:/i.test(eff)) return;
      var byUrl = formatOfUrl(eff);
      if (byUrl === 'segment') return;
      var ct = String(record.contentType || '').toLowerCase();
      var format = '';
      var evidence = '';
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
        var m = matchingMedia(eff);
        if (!m) return;
        var tr = transitionEvidence(s, m, eff, '');
        if (!tr) return;
        format = 'progressive';
        evidence = tr;
      } else {
        return;
      }
      var match = matchingMedia(eff) || s.mediaTarget || null;
      var visible = candidateVisible(s, match);
      var key = match ? registerTarget(match) : s.targetKey;
      var c = {
        url: eff,
        kind: format === 'progressive' ? 'progressive' : 'playlist',
        format: format,
        from: record.from || 'fetch',
        page: s.originalPage,
        title: s.title,
        requestId: record.requestId,
        requestUrl: record.requestUrl,
        effectiveUrl: eff,
        headerOrigin: record.headerOrigin,
        contentType: record.contentType || '',
        manifest: !!record.manifest,
        manifestKind: record.manifestKind || '',
        crossOriginRedirect: !!record.crossOriginRedirect,
        status: record.status || 0,
        evidence: evidence,
        visible: visible,
        targetKey: key,
        _fromRecord: true
      };
      var headers = headersForCandidate(record, eff);
      if (headers) c.headers = headers;
      if (match && (evidence === 'video-start' || evidence === 'video-play' ||
          evidence === 'dom')) {
        updateMediaTarget(s, match, evidence);
      }
      observeCandidate(s, c);
    } catch (e) {}
  }

  window.__ssTakeoverObserve = function (cand) {
    var s = active;
    if (!s || s.cancelled || s.expired || !cand) return;
    try {
      if (!cand.format || cand.format === 'unknown') {
        var rec = findRecordByUrl(cand.effectiveUrl || cand.url);
        cand.format = formatFromRecord(rec, cand.evidence);
      }
      if (cand.format && cand.format !== 'unknown') {
        observeCandidate(s, cand);
      }
    } catch (e) {}
  };

  window.__ssTakeoverRequestStarted = function (record) {
    var s = active;
    if (!s || s.cancelled || s.expired || !record) return null;
    var started = record._startedAt || Date.now();
    if (started + 1 < s.downAt) return null;
    if (s.confirmed && started > s.confirmedAt + ATTR_MS) return null;
    if (!s.confirmed && Date.now() - s.downAt > DOWN_WINDOW_MS) return null;
    return {
      id: s.id,
      page: s.originalPage,
      targetKey: s.targetKey,
      label: s.label,
      downAt: s.downAt
    };
  };

  window.__ssTakeoverReferencePage = function () {
    if (active && !active.cancelled && !active.expired) return active.originalPage;
    return '';
  };

  window.__ssTakeoverContext = function () {
    var s = active;
    if (!s || s.cancelled || s.expired) return null;
    return {
      id: s.id,
      label: s.label,
      score: s.score || 0,
      targetKey: s.targetKey,
      page: s.originalPage,
      downAt: s.downAt,
      confirmedAt: s.confirmedAt,
      pending: s.pending,
      confirmed: s.confirmed
    };
  };

  window.__ssTakeoverCancel = function (reason) {
    var why = reason || 'host-cancel';
    if (active && !active.cancelled) {
      if (why === 'long-press') {
        lastCancelled = { el: active.target, at: Date.now(), reason: why };
      }
      cancelActive(why, true);
    }
  };

  // ---- 广告遮挡层 / 点击跳广告的通用防护 ----
  var shell = { tapAt: 0, popups: 0, layers: 0, blockClickUntil: 0, tapEl: null };
  window.__ssShell = shell;

  var killedLayers = [];
  function wasKilled(el) {
    for (var i = 0; i < killedLayers.length; i++) {
      if (killedLayers[i] === el) return true;
    }
    return false;
  }

  function alphaOf(c) {
    if (!c) return 1;
    var m = /rgba?\(([^)]+)\)/.exec(String(c));
    if (!m) return 1;
    var p = m[1].split(',');
    if (p.length < 4) return 1;
    var a = parseFloat(p[3]);
    return isNaN(a) ? 1 : a;
  }

  function bigEnough(el) {
    try {
      var r = el.getBoundingClientRect();
      var vw = window.innerWidth || 360;
      var vh = window.innerHeight || 640;
      if (r.width * r.height < vw * vh * 0.45) return false;
      return r.left <= vw * 0.15 && r.top <= vh * 0.15;
    } catch (e) { return false; }
  }

  function looksLikeAdLayer(el) {
    try {
      if (!el || el.nodeType !== 1) return false;
      var tag = String(el.tagName || '').toUpperCase();
      if (tag === 'VIDEO' || tag === 'IFRAME' || tag === 'BODY' ||
          tag === 'HTML' || tag === 'CANVAS') return false;
      var st = getComputedStyle(el);
      if (st.pointerEvents === 'none') return false;
      if (st.position !== 'fixed' && st.position !== 'absolute') return false;
      var z = parseInt(st.zIndex, 10);
      if (isNaN(z) || z < 20) return false;
      if (!bigEnough(el)) return false;
      if (el.querySelector && el.querySelector('video,iframe,canvas')) return false;
      if (el.querySelector &&
          el.querySelector('form,input,select,textarea,dialog,' +
                           '[role="dialog"],[role="alertdialog"],[aria-modal="true"]')) {
        return false;
      }
      if (alphaOf(st.backgroundColor) > 0.35) return false;
      var txt = String(el.innerText || '').trim();
      if (txt.length > 80) return false;
      return true;
    } catch (e) { return false; }
  }

  function killLayer(el) {
    try {
      el.style.setProperty('pointer-events', 'none', 'important');
      if (!wasKilled(el) && killedLayers.length < 24) killedLayers.push(el);
      shell.blockClickUntil = Date.now() + 800;
      shell.layers++;
      post({ t: 'shield', kind: 'layer', id: shell.layers,
             label: String(el.tagName || '').toLowerCase() });
    } catch (e) {}
  }

  function shieldAt(target) {
    var el = target, guard = 0;
    while (el && el !== document.body && guard++ < 6) {
      if (wasKilled(el)) return false;
      if (looksLikeAdLayer(el)) { killLayer(el); return true; }
      el = el.parentElement;
    }
    try {
      var kids = document.body.children;
      for (var i = 0; i < kids.length; i++) {
        if (wasKilled(kids[i])) continue;
        if (looksLikeAdLayer(kids[i])) { killLayer(kids[i]); return true; }
      }
    } catch (e) {}
    return false;
  }

  window.__ssClearLayers = function () {
    var n = 0;
    try {
      var kids = document.body.children;
      for (var i = 0; i < kids.length; i++) {
        if (looksLikeAdLayer(kids[i])) { killLayer(kids[i]); n++; }
      }
    } catch (e) {}
    post({ t: 'shield', kind: 'manual', id: n });
    return n;
  };

  function anyPlaying() {
    var playing = false;
    forEachAccessibleMedia(function (m) {
      if (playing) return;
      try {
        if (m && !m.paused && !m.ended && m.currentTime > 0) playing = true;
      } catch (e) {}
    });
    return playing;
  }

  function tapInPlayer() {
    var el = shell.tapEl, guard = 0;
    while (el && el !== document.body && guard++ < 5) {
      try {
        if (isMedia(el)) return true;
        if (el.querySelector && el.querySelector('video,audio')) return true;
      } catch (e) {}
      el = el.parentElement;
    }
    return false;
  }

  try {
    if (!window.__ssOpenWrapped) {
      window.__ssOpenWrapped = 1;
      var ssOpen = window.open;
      window.open = function (url) {
        var target = url ? abs(String(url)) : '';
        var isHttp = /^https?:/i.test(target);
        var nearTap = Date.now() - shell.tapAt < 1500;
        if (nearTap && (anyPlaying() || tapInPlayer())) {
          shell.popups++;
          post({ t: 'shield', kind: 'popup', id: shell.popups });
          return null;
        }
        if (isHttp) {
          if (isAttachment(target)) {
            post({ t: 'attach', url: target, title: '' });
            return null;
          }
          post({ t: 'blank', url: target, label: 'window.open' });
          return window;
        }
        return ssOpen.apply(window, arguments);
      };
    }
  } catch (e) {}

  try {
    document.addEventListener('click', function (e) {
      if (!shell.blockClickUntil || Date.now() > shell.blockClickUntil) return;
      shell.blockClickUntil = 0;
      try {
        e.preventDefault();
        e.stopImmediatePropagation();
      } catch (err) {}
      post({ t: 'shield', kind: 'blocked', id: shell.layers, label: 'blocked-tap' });
    }, { capture: true });
  } catch (e) {}

  try {
    document.addEventListener('click', function (e) {
      var a = null;
      try { a = e.target && e.target.closest ? e.target.closest('a[href]') : null; } catch (err) {}
      if (!a) return;
      var href = a.getAttribute('href') || '';
      if (!href || href.charAt(0) === '#' || /^javascript:/i.test(href)) return;
      var target = abs(href);
      if (!/^https?:/i.test(target)) return;

      if (isAttachment(target)) {
        try { e.preventDefault(); } catch (err) {}
        var text = '';
        try { text = String(a.textContent || '').replace(/\s+/g, ' ').trim(); } catch (err) {}
        if (text.length > 80) text = text.substring(0, 80);
        post({ t: 'attach', url: target, title: text });
        return;
      }

      var t = String(a.getAttribute('target') || '').toLowerCase();
      if (t !== '_blank' && t !== '_new') return;
      try { e.preventDefault(); } catch (err) {}
      post({ t: 'blank', url: target, label: 'a[target]' });
    }, { capture: true });
  } catch (e) {}

  // ---- 真实点击门控 ----
  var lastDown = 0;
  try {
    document.addEventListener('pointerdown', function (e) {
      onPointerDown(e);
    }, { capture: true, passive: true });
  } catch (e) {}

  try {
    document.addEventListener('pointermove', function (e) {
      onPointerMove(e);
    }, { capture: true, passive: true });
  } catch (e) {}

  try {
    document.addEventListener('pointerup', function (e) {
      onPointerUp(e);
    }, { capture: true, passive: true });
  } catch (e) {}

  try {
    document.addEventListener('pointercancel', function (e) {
      onPointerCancel(e);
    }, { capture: true, passive: true });
  } catch (e) {}

  try {
    document.addEventListener('click', function (e) {
      onTrustedClick(e);
    }, { capture: true, passive: true });
  } catch (e) {}

  // 播放器起播：只作旁路证据；原 Promise / 返回值与异常不变。
  try {
    var origPlay = HTMLMediaElement.prototype.play;
    if (origPlay) {
      HTMLMediaElement.prototype.play = function () {
        var s = active;
        try {
          if (s && !s.cancelled && !s.expired) inspectMediaNode(s, this, 'video-play');
        } catch (e) {}
        return origPlay.apply(this, arguments);
      };
    }
  } catch (e) {}

  // fetch 包装：保留调用栈与返回值；证据由 Sniffer 请求记录统一补全。
  try {
    var origFetch = window.fetch;
    if (origFetch) {
      window.fetch = function (input) {
        var u = (typeof input === 'string') ? input : (input && input.url);
        var ret = origFetch.apply(this, arguments);
        try {
          if (window.__ssFetchRecord) {
            var rec = window.__ssFetchRecord(ret);
            if (rec) onRequestRecord(rec);
          }
        } catch (e) {}
        return ret;
      };
    }
  } catch (e) {}

  try {
    var origOpen = XMLHttpRequest.prototype.open;
    XMLHttpRequest.prototype.open = function (method, url) {
      this.__ssClickUrl = abs(url);
      return origOpen.apply(this, arguments);
    };
  } catch (e) {}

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
            var s = active;
            if (s && !s.cancelled && !s.expired) inspectMediaNode(s, this, 'dom');
          } catch (e) {}
          return ret;
        }
      });
    }
  } catch (e) {}

  try {
    var origCreate = URL.createObjectURL;
    if (origCreate) {
      URL.createObjectURL = function (obj) {
        try {
          var s = active;
          if (s && window.MediaSource && obj && obj instanceof window.MediaSource) {
            noteMse(s, 'mediasource');
          }
        } catch (e) {}
        return origCreate.apply(this, arguments);
      };
    }
  } catch (e) {}

  try {
    if (window.MutationObserver && document.body) {
      var mo = new MutationObserver(function (records) {
        var s = active;
        if (!s || s.cancelled || s.expired) return;
        var budget = 40;
        for (var i = 0; i < records.length && budget > 0; i++) {
          var add = records[i].addedNodes;
          for (var j = 0; j < add.length && budget > 0; j++) {
            var n = add[j];
            if (!n || n.nodeType !== 1) continue;
            budget--;
            inspectNode(s, n, '');
          }
        }
      });
      var attach = function () {
        try {
          if (document.body) mo.observe(document.body, { childList: true, subtree: true });
        } catch (e) {}
      };
      if (document.body) attach();
      else document.addEventListener('DOMContentLoaded', attach);
      window.__ssClickObserver = mo;
    }
  } catch (e) {}

  try { wrapHistory('pushState', 'push'); } catch (e) {}
  try { wrapHistory('replaceState', 'replace'); } catch (e) {}
  try { window.addEventListener('popstate', onPopState); } catch (e) {}
  try { window.addEventListener('pagehide', onPageHide); } catch (e) {}
  try {
    window.addEventListener('beforeunload', function () {
      var s = active && !active.cancelled ? active : null;
      if (s) cancelSession(s, 'beforeunload', false);
    });
  } catch (e) {}

  window.__ssSnifferHooks.push(onRequestRecord);

  window.__ssClickScan = function () {
    var s = active;
    if (s && !s.cancelled && !s.expired) sweep(s, false);
  };

  window.__ssClickReset = function () {
    clearSessionTimers(active);
    var s = active;
    if (s && !s.cancelled) cancelSession(s, 'reset', false);
    active = null;
    lastCancelled = null;
    seen = {};
    seenCount = 0;
    pageHidden = false;
    for (var k in targetMap) delete targetMap[k];
    targetOrder = [];
    window.__ssTargetOrder = targetOrder;
  };
})();
''';

/// 清空点击会话与去重表，下一次点击重新计数。
const String kClickSniffResetJs = r'''
(function () {
  try { window.__ssClickReset && window.__ssClickReset(); } catch (e) {}
})();
''';

/// 手动嗅探时顺带跑一次点击会话的补扫（没有活跃会话时是空操作）。
const String kClickSniffScanJs = r'''
(function () {
  try { window.__ssClickScan && window.__ssClickScan(); } catch (e) {}
})();
''';

/// 打开内置播放器前的精确停声脚本。
///
/// `window.__ssPauseForTakeover(targetKey)` 先定位本次点击对应的播放器，
/// 找不到时再兜底主文档与可访问同源 iframe 里的 `<video>` / `<audio>`。
/// 返回值是 JSON 字符串：`{ok, count, target, fallback}`。
const String kPauseTakeoverMediaJs = r'''
(function () {
  if (typeof window.__ssPauseForTakeover === 'function') return;

  function targetOrigin(u) {
    try {
      var x = new URL(String(u), location.href);
      if (x.origin && x.origin !== 'null') return x.origin;
      return x.protocol + '//' + x.host;
    } catch (e) { return ''; }
  }

  function mediaTag(el) {
    try {
      var t = String(el && el.tagName || '').toUpperCase();
      return t === 'VIDEO' || t === 'AUDIO';
    } catch (e) { return false; }
  }

  function collectInRoot(root, depth, out, seenDocs, mediaOnlyKey) {
    if (!root || depth > 3 || seenDocs.indexOf(root) >= 0) return;
    seenDocs.push(root);
    try {
      var nodes = root.querySelectorAll(mediaOnlyKey);
      for (var i = 0; i < nodes.length; i++) {
        var node = nodes[i];
        if (mediaTag(node)) {
          if (out.indexOf(node) < 0) out.push(node);
        } else if (String(node.tagName || '').toUpperCase() === 'IFRAME') {
          var src = '';
          try { src = node.src || node.getAttribute('src') || ''; } catch (e) {}
          if (src && /^https?:/i.test(src) &&
              targetOrigin(src) !== targetOrigin(location.href)) continue;
          var doc = null;
          try { doc = node.contentDocument; } catch (e) { doc = null; }
          if (doc) collectInRoot(doc, depth + 1, out, seenDocs, mediaOnlyKey);
        }
      }
    } catch (e) {}
  }

  function collectAll() {
    var out = [];
    collectInRoot(document, 0, out, [], 'video,audio,iframe');
    return out;
  }

  function findTarget(targetKey) {
    var map = window.__ssTargetMap || {};
    var exact = targetKey ? map[targetKey] : null;
    if (exact) return exact;
    var all = [];
    try {
      var els = document.querySelectorAll('[__ss-target-key]');
      for (var i = 0; i < els.length; i++) all.push(els[i]);
    } catch (e) {}
    for (var j = 0; j < all.length; j++) {
      if (targetKey && all[j].__ssTargetKey === targetKey) return all[j];
    }
    return null;
  }

  window.__ssPauseForTakeover = function (targetKey) {
    var ok = true;
    var count = 0;
    var exactTarget = findTarget(targetKey);
    var targetFound = false;
    var fallback = false;
    function pauseOne(el) {
      if (!mediaTag(el)) return;
      count++;
      try {
        el.pause();
        el.muted = true;
        if (el.paused === false) ok = false;
      } catch (e) {
        ok = false;
      }
    }

    if (exactTarget) {
      var exactList = [];
      if (mediaTag(exactTarget)) {
        exactList.push(exactTarget);
      } else {
        try {
          var inside = exactTarget.querySelectorAll('video,audio');
          for (var i = 0; i < inside.length; i++) exactList.push(inside[i]);
        } catch (e) {}
      }
      if (exactList.length) {
        targetFound = true;
        for (var j = 0; j < exactList.length; j++) pauseOne(exactList[j]);
        return JSON.stringify({
          ok: ok,
          count: count,
          target: targetFound,
          fallback: false
        });
      }
    }

    fallback = true;
    var all = collectAll();
    for (var k = 0; k < all.length; k++) pauseOne(all[k]);
    return JSON.stringify({
      ok: ok,
      count: count,
      target: targetFound,
      fallback: fallback
    });
  };
})();
''';

/// 生成可直接 `runJavaScript` 的停声调用；会幂等补注入停声函数。
String takeoverPauseInvokeJs(String targetKey) {
  final key = jsonEncode(targetKey);
  return '$kPauseTakeoverMediaJs\n'
      '(function () {\n'
      '  try {\n'
      '    return window.__ssPauseForTakeover($key);\n'
      '  } catch (e) {\n'
      '    return JSON.stringify({ok:false,count:0,target:false,fallback:false,error:String(e)});\n'
      '  }\n'
      '})()';
}
