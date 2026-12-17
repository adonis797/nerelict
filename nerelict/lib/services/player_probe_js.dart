/// 注入到 WebView 的“可播放视频”探测脚本。
///
/// 0.9.9 起只上报候选与证据，不再由周期扫描直接触发自动打开：
/// - 周期扫描、自动播放只更新列表；
/// - `video/mp4` 的 MIME 不能单独证明是主视频，还需活动 `<video>` 或播放证据；
/// - 无后缀 HLS / DASH 由 `SnifferJs` 的清单与 MIME 元数据补全；
/// - 候选统一通过 `PlayerChannel` 的 `t:'candidate'` 上报，`isTrusted` 仅在
///   点击门控里排除误触，不承担安全边界。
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
      (document.title || '').slice(0, 120);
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
