// 0.9.9 页面侧接管脚本行为测试（Node，无 Flutter / 网络 / 真机依赖）。
// 用法：node tool/takeover_js_test.js
//
// 用一个可控时钟和极简 DOM/fetch/XHR 桩同时跑三支注入脚本，验证：
// 1. 请求元数据有界、头清洗、前 4KB 清单识别、跨源 302 / 正文剥离；
// 2. pointerdown -> 700ms / 12px / 可信 click 门控，确认前缓存且 confirm 先发；
// 3. 活动视频、无后缀 MIME / 清单、video/mp4 不能单凭 MIME 的证据链；
// 4. pushState / replaceState / popstate / pagehide 与原始 Referer；
// 5. 精确停声、同源 iframe 兜底与失败回报；
// 6. fetch / XHR / history 原返回值与异常不变，重复注入不套娃。
const fs = require('fs');
const path = require('path');
const vm = require('vm');
const { TextDecoder, TextEncoder } = require('util');

const root = path.resolve(__dirname, '..');

function extractScript(file, constName) {
  const src = fs.readFileSync(path.join(root, file), 'utf8');
  const marker = `const String ${constName} = r'''`;
  const start = src.indexOf(marker);
  if (start < 0) throw new Error(`找不到 ${constName}`);
  const bodyStart = start + marker.length;
  const end = src.indexOf("'''", bodyStart);
  if (end < 0) throw new Error(`${constName} 未闭合`);
  return src.slice(bodyStart, end);
}

const scripts = {
  sniffer: extractScript('lib/services/sniffer_js.dart', 'kSniffJs'),
  player: extractScript('lib/services/player_probe_js.dart', 'kPlayerProbeJs'),
  click: extractScript('lib/services/click_sniff_js.dart', 'kClickSniffJs'),
  pause: extractScript('lib/services/click_sniff_js.dart', 'kPauseTakeoverMediaJs'),
  longPress: extractScript('lib/services/long_press_js.dart', 'kLongPressJs'),
};

let passed = 0;
const failures = [];

function check(ok, label, detail) {
  if (ok) {
    passed++;
    console.log(`  ✓ ${label}`);
  } else {
    failures.push(label);
    console.log(`  ✗ ${label}${detail ? ' → ' + detail : ''}`);
  }
}

function deepEqual(a, b) {
  return JSON.stringify(a) === JSON.stringify(b);
}

function flush() {
  return new Promise((resolve) => setImmediate(resolve));
}

class FakeClock {
  constructor(start = 1000000) {
    this.now = start;
    this.nextId = 1;
    this.timers = new Map();
  }
  setTimeout(fn, ms, ...args) {
    const id = this.nextId++;
    this.timers.set(id, {
      id,
      at: this.now + Math.max(0, Number(ms) || 0),
      fn,
      args,
      every: 0,
    });
    return id;
  }
  clearTimeout(id) {
    this.timers.delete(id);
  }
  setInterval(fn, ms, ...args) {
    const id = this.nextId++;
    this.timers.set(id, {
      id,
      at: this.now + Math.max(1, Number(ms) || 1),
      fn,
      args,
      every: Math.max(1, Number(ms) || 1),
    });
    return id;
  }
  clearInterval(id) {
    this.timers.delete(id);
  }
  advance(ms) {
    const target = this.now + ms;
    while (true) {
      let due = null;
      for (const timer of this.timers.values()) {
        if (timer.at > target) continue;
        if (!due || timer.at < due.at || (timer.at === due.at && timer.id < due.id)) {
          due = timer;
        }
      }
      if (!due) break;
      this.now = due.at;
      if (due.every > 0) {
        due.at += due.every;
      } else {
        this.timers.delete(due.id);
      }
      try {
        due.fn(...due.args);
      } catch (_) {}
    }
    this.now = target;
  }
}

class ListenerTarget {
  constructor() {
    this.listeners = new Map();
  }
  addEventListener(type, fn) {
    if (!this.listeners.has(type)) this.listeners.set(type, []);
    this.listeners.get(type).push(fn);
  }
  removeEventListener(type, fn) {
    const list = this.listeners.get(type) || [];
    const index = list.indexOf(fn);
    if (index >= 0) list.splice(index, 1);
  }
  dispatch(type, event) {
    const list = (this.listeners.get(type) || []).slice();
    for (const fn of list) {
      if (event && event._stopped) break;
      fn(event);
    }
  }
}

function matchesOne(el, selector) {
  let s = selector.trim();
  if (!s) return false;
  const attrAll = s.match(/^([a-zA-Z0-9*]+)?\[([a-zA-Z0-9_-]+)(?:="([^"]*)")?\]$/);
  if (attrAll) {
    const tag = attrAll[1];
    if (tag && tag !== '*' && String(el.tagName).toLowerCase() !== tag.toLowerCase()) {
      return false;
    }
    const name = attrAll[2];
    if (attrAll[3] !== undefined) {
      if (name === 'role') return el._opts.role === attrAll[3];
      if (name === 'aria-modal') return el._opts.ariaModal === attrAll[3];
      return String(el.getAttribute(name) || '') === attrAll[3];
    }
    if (name === 'href') return !!el.getAttribute('href');
    if (name === 'src') return !!el.getAttribute('src');
    if (name === 'role') return !!el._opts.role;
    return el.getAttribute(name) !== null;
  }
  if (s === '*') return true;
  return String(el.tagName).toLowerCase() === s.toLowerCase();
}

function matchesSelector(el, selector) {
  return String(selector)
    .split(',')
    .some((part) => matchesOne(el, part));
}

class FakeElement extends ListenerTarget {
  constructor(tag, opts = {}) {
    super();
    this.tagName = String(tag || 'div').toUpperCase();
    this.nodeType = 1;
    this.children = [];
    this.parentElement = null;
    this._opts = opts;
    this._attrs = Object.assign({}, opts.attrs || {});
    this.className = opts.className || '';
    this.id = opts.id || '';
    this._text = opts.text || '';
    this._src = opts.src || '';
    this.currentSrc = opts.currentSrc || '';
    this.paused = opts.paused !== undefined ? !!opts.paused : true;
    this.ended = !!opts.ended;
    this.currentTime = opts.currentTime || 0;
    this.muted = !!opts.muted;
    this.hidden = !!opts.hidden;
    this.playCalls = 0;
    this.pauseCalls = 0;
    this.style = {
      _v: {},
      pointerEvents: opts.pointerEvents || 'auto',
      position: opts.position || 'static',
      zIndex: opts.zIndex || 'auto',
      backgroundColor: opts.backgroundColor || 'rgba(0, 0, 0, 0)',
      display: opts.display || 'block',
      visibility: opts.visibility || 'visible',
      opacity: opts.opacity !== undefined ? opts.opacity : '1',
      setProperty: (k, v) => {
        this.style._v[k] = v;
        if (k === 'pointer-events') this.style.pointerEvents = v;
      },
      getPropertyValue: (k) => this.style._v[k] || '',
    };
    if (opts.src !== undefined) this._attrs.src = opts.src;
  }
  get innerText() {
    return this._text;
  }
  get textContent() {
    return this._text;
  }
  set textContent(v) {
    this._text = String(v);
  }
  get src() {
    return this._src;
  }
  set src(v) {
    this._src = String(v);
    this._attrs.src = this._src;
  }
  getAttribute(name) {
    if (name === 'href' || name === 'src' || name in this._attrs) {
      return this._attrs[name] !== undefined ? this._attrs[name] : null;
    }
    return null;
  }
  setAttribute(name, value) {
    this._attrs[name] = String(value);
    if (name === 'src') this._src = String(value);
  }
  append(child) {
    child.parentElement = this;
    this.children.push(child);
    return child;
  }
  contains(node) {
    if (node === this) return true;
    return this.children.some((c) => c.contains(node));
  }
  querySelector(selector) {
    for (const c of this.children) {
      if (matchesSelector(c, selector)) return c;
      const deep = c.querySelector(selector);
      if (deep) return deep;
    }
    return null;
  }
  querySelectorAll(selector) {
    const out = [];
    for (const c of this.children) {
      if (matchesSelector(c, selector)) out.push(c);
      out.push(...c.querySelectorAll(selector));
    }
    return out;
  }
  closest(selector) {
    let el = this;
    while (el) {
      if (matchesSelector(el, selector)) return el;
      el = el.parentElement;
    }
    return null;
  }
  getBoundingClientRect() {
    if (this._opts.rect) return this._opts.rect;
    if (this.hidden) return { left: 0, top: 0, width: 0, height: 0, right: 0, bottom: 0 };
    return {
      left: 0,
      top: 0,
      width: 360,
      height: 200,
      right: 360,
      bottom: 200,
    };
  }
  play() {
    this.playCalls++;
    this.paused = false;
    this.currentTime = Math.max(this.currentTime, 0.1);
    this.dispatch('play', { target: this, isTrusted: true });
    return Promise.resolve();
  }
  pause() {
    this.pauseCalls++;
    this.paused = true;
    this.dispatch('pause', { target: this, isTrusted: true });
  }
}

class FakeResponse {
  constructor(opts = {}, stats = {}) {
    this.url = opts.url || '';
    this.status = opts.status !== undefined ? opts.status : 200;
    this.ok = opts.ok !== undefined ? !!opts.ok : this.status >= 200 && this.status < 300;
    this.redirected = !!opts.redirected;
    this._contentType = opts.contentType || '';
    this._contentLength = opts.contentLength;
    this._chunks = opts.chunks || null;
    this._text = opts.text !== undefined ? String(opts.text) : '';
    this._stats = stats;
    this.headers = {
      get: (name) => {
        const lower = String(name).toLowerCase();
        if (lower === 'content-type') return this._contentType;
        if (lower === 'content-length') {
          return this._contentLength === undefined || this._contentLength === null
            ? null
            : String(this._contentLength);
        }
        return null;
      },
    };
  }
  clone() {
    this._stats.clones = (this._stats.clones || 0) + 1;
    const parent = this;
    return {
      body: parent._chunks
        ? {
            getReader() {
              let index = 0;
              let cancelled = false;
              return {
                read() {
                  if (cancelled || index >= parent._chunks.length) {
                    return Promise.resolve({ done: true, value: undefined });
                  }
                  const value = parent._chunks[index++];
                  const bytes =
                    typeof value === 'string' ? new TextEncoder().encode(value) : value;
                  parent._stats.readBytes = (parent._stats.readBytes || 0) + bytes.length;
                  return Promise.resolve({ done: false, value: bytes });
                },
                cancel() {
                  cancelled = true;
                  parent._stats.cancelled = true;
                  return Promise.resolve();
                },
              };
            },
          }
        : null,
      text() {
        parent._stats.textCalls = (parent._stats.textCalls || 0) + 1;
        return Promise.resolve(parent._text);
      },
    };
  }
}

class FakeXHR extends ListenerTarget {
  constructor(harness) {
    super();
    this._harness = harness;
    this.responseType = '';
    this.response = null;
    this.responseText = '';
    this.responseURL = '';
    this.status = 0;
    this._responseHeaders = {};
    this._headersSent = {};
  }
  open(method, url) {
    this._openArgs = [method, url];
    return this._harness.xhrReturn.open;
  }
  setRequestHeader(name, value) {
    this._headersSent[name] = value;
    return this._harness.xhrReturn.setRequestHeader;
  }
  send(body) {
    this._sendBody = body;
    return this._harness.xhrReturn.send;
  }
  getResponseHeader(name) {
    return this._responseHeaders[String(name).toLowerCase()] || null;
  }
}

class FakeMutationObserver {
  constructor(callback, list) {
    this.callback = callback;
    this.list = list;
    list.push(this);
  }
  observe() {}
  disconnect() {}
}

class Harness {
  constructor(opts = {}) {
    this.clock = new FakeClock();
    this.gen = opts.gen || 7;
    this.sniffPosts = [];
    this.clickPosts = [];
    this.playerPosts = [];
    this.fetchCalls = [];
    this.fetchStats = [];
    this.xhrCalls = [];
    this.mutations = [];
    this.observers = [];
    this.resources = [];
    this.xhrReturn = { open: 'OPEN_OK', setRequestHeader: 'HDR_OK', send: 'SEND_OK' };
    this.historyReturn = { push: 'PUSH_OK', replace: 'REPLACE_OK' };
    this.historyThrows = { push: null, replace: null };
    this.fetchResponder = () =>
      new FakeResponse({ url: '', status: 200, contentType: 'text/plain', text: '' }, {});
    this.body = new FakeElement('body');
    const self = this;
    const location = {
      href: opts.url || 'https://site.test/watch',
      get origin() {
        return new URL(this.href).origin;
      },
    };
    const sandbox = {
      console,
      URL: makeURL(),
      JSON,
      Math,
      String,
      Number,
      Object,
      Array,
      RegExp,
      Promise,
      WeakMap,
      WeakSet,
      Uint8Array,
      TextDecoder,
      TextEncoder,
      parseInt,
      parseFloat,
      isNaN,
      location,
      performance: {
        getEntriesByType: () => self.resources,
      },
      getComputedStyle: (el) => ({
        pointerEvents: el.style.pointerEvents || 'auto',
        position: el.style.position || 'static',
        zIndex: el.style.zIndex || 'auto',
        backgroundColor: el.style.backgroundColor || 'rgba(0, 0, 0, 0)',
        display: el.style.display || 'block',
        visibility: el.style.visibility || 'visible',
        opacity: el.style.opacity || '1',
      }),
      setTimeout: (fn, ms, ...args) => self.clock.setTimeout(fn, ms, ...args),
      clearTimeout: (id) => self.clock.clearTimeout(id),
      setInterval: (fn, ms, ...args) => self.clock.setInterval(fn, ms, ...args),
      clearInterval: (id) => self.clock.clearInterval(id),
      Date: makeFakeDate(self.clock),
      SniffChannel: { postMessage: (s) => self.sniffPosts.push(JSON.parse(s)) },
      ClickChannel: { postMessage: (s) => self.clickPosts.push(JSON.parse(s)) },
      PlayerChannel: { postMessage: (s) => self.playerPosts.push(JSON.parse(s)) },
      XMLHttpRequest: class BoundXHR extends FakeXHR {
        constructor() {
          super(self);
        }
      },
      HTMLMediaElement: FakeElement,
      MediaSource: function MediaSource() {},
      MutationObserver: class extends FakeMutationObserver {
        constructor(cb) {
          super(cb, self.observers);
        }
      },
      history: {
        pushState(state, title, url) {
          if (self.historyThrows.push) throw self.historyThrows.push;
          self.historyCalls = self.historyCalls || [];
          self.historyCalls.push(['push', url]);
          if (url) location.href = new URL(url, location.href).href;
          return self.historyReturn.push;
        },
        replaceState(state, title, url) {
          if (self.historyThrows.replace) throw self.historyThrows.replace;
          self.historyCalls = self.historyCalls || [];
          self.historyCalls.push(['replace', url]);
          if (url) location.href = new URL(url, location.href).href;
          return self.historyReturn.replace;
        },
      },
      fetch: (input, init) => {
        self.fetchCalls.push([input, init]);
        const result = self.fetchResponder(input, init);
        if (result && result.syncThrow) throw result.syncThrow;
        if (result && result.reject) return Promise.reject(result.reject);
        if (result && result.raw) return result.raw;
        return Promise.resolve(result);
      },
    };
    sandbox.window = sandbox;
    sandbox.window.__ssGen = this.gen;
    sandbox.window.innerWidth = 360;
    sandbox.window.innerHeight = 640;
    sandbox.window.addEventListener = ListenerTarget.prototype.addEventListener.bind(
      (this.windowEvents = new ListenerTarget())
    );
    const win = this.windowEvents;
    sandbox.window.dispatchEvent = (type, ev) => win.dispatch(type, ev);
    sandbox.document = this.makeDocument();
    sandbox.window.document = sandbox.document;
    sandbox.window.location = location;
    sandbox.window.history = sandbox.history;
    this.sandbox = sandbox;
    this.context = vm.createContext(sandbox);
    this.location = location;
    this.window = sandbox;
    this.inject(opts.order || ['sniffer', 'player', 'click']);
  }
  makeDocument() {
    const doc = new ListenerTarget();
    const self = this;
    doc.title = '测试页';
    doc.body = this.body;
    doc.documentElement = this.body;
    doc.querySelector = (s) => this.body.querySelector(s);
    doc.querySelectorAll = (s) => this.body.querySelectorAll(s);
    doc.contains = (el) => this.body.contains(el);
    doc.createElement = (tag) => new FakeElement(tag);
    return doc;
  }
  inject(order) {
    for (const name of order) {
      vm.runInContext(scripts[name], this.context, { filename: `${name}.js` });
    }
  }
  run(code) {
    return vm.runInContext(code, this.context);
  }
  fireDocument(type, event) {
    this.sandbox.document.dispatch(type, event);
  }
  fireWindow(type, event) {
    this.windowEvents.dispatch(type, event);
  }
  pointerDown(el, x = 10, y = 10, pointerId = 1, isTrusted = true) {
    this.fireDocument('pointerdown', {
      target: el,
      clientX: x,
      clientY: y,
      pointerId,
      isTrusted,
    });
  }
  pointerMove(el, x, y, pointerId = 1, isTrusted = true) {
    this.fireDocument('pointermove', {
      target: el,
      clientX: x,
      clientY: y,
      pointerId,
      isTrusted,
    });
  }
  pointerUp(el, x = 10, y = 10, pointerId = 1, isTrusted = true) {
    this.fireDocument('pointerup', {
      target: el,
      clientX: x,
      clientY: y,
      pointerId,
      isTrusted,
    });
  }
  pointerCancel(el, pointerId = 1, isTrusted = true) {
    this.fireDocument('pointercancel', {
      target: el,
      pointerId,
      isTrusted,
    });
  }
  click(el, isTrusted = true, extra = {}) {
    let defaultPrevented = false;
    const ev = Object.assign(
      {
        target: el,
        isTrusted,
        preventDefault() {
          defaultPrevented = true;
        },
        stopImmediatePropagation() {
          this._stopped = true;
        },
      },
      extra
    );
    this.fireDocument('click', ev);
    ev.defaultPrevented = defaultPrevented;
    return ev;
  }
  tap(el, isTrusted = true) {
    this.pointerDown(el);
    this.pointerUp(el);
    if (isTrusted) this.click(el, true);
  }
  mutate(addedNodes) {
    const record = { addedNodes };
    for (const observer of this.observers.slice()) {
      observer.callback([record]);
    }
  }
  async fetchAndWait(url, opts = {}) {
    const stats = {};
    this.fetchStats.push(stats);
    this.fetchResponder = () => {
      if (opts.syncThrow) return { syncThrow: opts.syncThrow };
      if (opts.reject) return { reject: opts.reject };
      if (opts.raw) return { raw: opts.raw };
      return new FakeResponse(
        {
          url: opts.responseUrl || url,
          status: opts.status !== undefined ? opts.status : 200,
          ok: opts.ok,
          contentType: opts.contentType || '',
          contentLength: opts.contentLength,
          chunks: opts.chunks,
          text: opts.text !== undefined ? opts.text : '',
          redirected: !!opts.responseUrl,
        },
        stats
      );
    };
    const ret = this.sandbox.fetch(url, opts.init || {});
    await flush();
    await flush();
    return { ret, stats };
  }
  xhrRequest(url, opts = {}) {
    const xhr = new this.sandbox.XMLHttpRequest();
    xhr.open('GET', url);
    for (const [k, v] of Object.entries(opts.headers || {})) {
      xhr.setRequestHeader(k, v);
    }
    xhr.send();
    xhr.status = opts.status !== undefined ? opts.status : 200;
    xhr.responseURL = opts.responseUrl || url;
    xhr.responseType = opts.responseType || '';
    xhr.responseText = opts.text || '';
    xhr.response = opts.response !== undefined ? opts.response : xhr.responseText;
    xhr._responseHeaders = {
      'content-type': opts.contentType || '',
    };
    xhr.dispatch('load', { target: xhr });
    return xhr;
  }
  lastClick(type) {
    for (let i = this.clickPosts.length - 1; i >= 0; i--) {
      if (!type || this.clickPosts[i].t === type) return this.clickPosts[i];
    }
    return null;
  }
  clickPostsOf(type) {
    return this.clickPosts.filter((p) => p.t === type);
  }
  sniffPostsOf(t, urlPart) {
    return this.sniffPosts.filter(
      (p) => p.t === t && (!urlPart || String(p.requestUrl || p.url || '').includes(urlPart))
    );
  }
  playerPostsFor(urlPart) {
    return this.playerPosts.filter((p) => String(p.url || '').includes(urlPart));
  }
  pause(targetKey) {
    vm.runInContext(scripts.pause, this.context, { filename: 'pause.js' });
    return JSON.parse(this.sandbox.__ssPauseForTakeover(targetKey));
  }
}

function makeFakeDate(clock) {
  const RealDate = Date;
  function FakeDate(...args) {
    return new RealDate(...args);
  }
  FakeDate.now = () => clock.now;
  FakeDate.parse = RealDate.parse;
  FakeDate.UTC = RealDate.UTC;
  FakeDate.prototype = RealDate.prototype;
  return FakeDate;
}

function makeURL() {
  function FakeURL(input, base) {
    return new URL(input, base);
  }
  FakeURL.prototype = URL.prototype;
  FakeURL.createObjectURL = () => 'blob:https://site.test/0';
  FakeURL.revokeObjectURL = () => {};
  return FakeURL;
}

async function run() {
  console.log('=== 1. 包装链保留原返回与异常 ===');
  {
    const h = new Harness();
    const sentinel = Promise.resolve(
      new FakeResponse({ url: 'https://site.test/a.bin', contentType: '' }, {})
    );
    h.fetchResponder = () => ({ raw: sentinel });
    const returned = h.sandbox.fetch('https://site.test/a.bin');
    await flush();
    check(returned === sentinel, 'fetch 返回原 Promise 对象');
    check(h.fetchCalls.length === 1, '原 fetch 只调用一次');

    const boom = new Error('fetch-boom');
    h.fetchResponder = () => ({ syncThrow: boom });
    let caught = null;
    try {
      h.sandbox.fetch('https://site.test/throw');
    } catch (e) {
      caught = e;
    }
    check(caught === boom, 'fetch 同步异常原样抛出');

    const xhr = new h.sandbox.XMLHttpRequest();
    check(xhr.open('GET', '/x') === 'OPEN_OK', 'XHR.open 返回值不变');
    check(xhr.setRequestHeader('X-A', '1') === 'HDR_OK', 'XHR.setRequestHeader 返回值不变');
    check(xhr.send() === 'SEND_OK', 'XHR.send 返回值不变');

    check(h.sandbox.history.pushState({}, '', '/p') === 'PUSH_OK', 'pushState 返回值不变');
    check(h.sandbox.history.replaceState({}, '', '/r') === 'REPLACE_OK',
      'replaceState 返回值不变');
    const histErr = new Error('history-boom');
    h.historyThrows.push = histErr;
    let caughtHist = null;
    try {
      h.sandbox.history.pushState({}, '', '/boom');
    } catch (e) {
      caughtHist = e;
    }
    check(caughtHist === histErr, 'pushState 异常原样抛出');
    const beforeFetch = h.sandbox.fetch;
    h.inject(['sniffer', 'player', 'click']);
    check(h.sandbox.fetch === beforeFetch, '三支脚本重复注入不重复包装');
  }

  console.log('=== 2. 请求元数据、4KB 边界与头清洗 ===');
  {
    const h = new Harness();
    const manifest =
      '#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=1000\nhttps://site.test/a.m3u8\n';
    const long = manifest + 'x'.repeat(7000);
    const { stats } = await h.fetchAndWait('https://site.test/api/playlist', {
      contentType: 'application/vnd.apple.mpegurl',
      chunks: [new TextEncoder().encode(long.slice(0, 2048)),
        new TextEncoder().encode(long.slice(2048, 4096)),
        new TextEncoder().encode(long.slice(4096, 6144)),
        new TextEncoder().encode(long.slice(6144))],
      init: {
        headers: {
          Authorization: 'Bearer secret',
          'X-Token': 'tok',
          Cookie: 'sid=no',
          'User-Agent': 'UA-no',
          Referer: 'https://evil.test/',
          Range: 'bytes=0-1',
        },
      },
    });
    const req = h.sniffPostsOf('request', '/api/playlist')[0];
    check(!!req, '未知后缀请求发出 t:request');
    check(req && !Object.prototype.hasOwnProperty.call(req, 'url'),
      '请求元数据不带旧聚合字段 url');
    check(
      req &&
        req.requestId >= 1 &&
        req.requestUrl === 'https://site.test/api/playlist' &&
        req.effectiveUrl === 'https://site.test/api/playlist' &&
        req.headerOrigin === 'https://site.test' &&
        req.gen === 7,
      'requestUrl / effectiveUrl / headerOrigin / gen 完整'
    );
    check(
      req &&
        req.headers.Authorization === 'Bearer secret' &&
        req.headers['X-Token'] === 'tok' &&
        !req.headers.Cookie &&
        !req.headers['User-Agent'] &&
        !req.headers.Referer &&
        !req.headers.Range,
      '请求头只留白名单鉴权头'
    );
    check(req && req.manifest === true && req.manifestKind === 'master',
      '前 4KB 识别 master 清单');
    check(req && req.contentType === 'application/vnd.apple.mpegurl' && req.status === 200,
      '响应 MIME 与状态入库');
    check(
      stats.readBytes === 4096 && stats.cancelled === true,
      '响应只读前 4096 字节并及时 cancel',
      JSON.stringify(stats)
    );
    const cand = h.playerPostsFor('/api/playlist')[0];
    check(
      cand &&
        cand.t === 'candidate' &&
        cand.format === 'hls' &&
        cand.manifest === true &&
        cand.evidence === 'manifest' &&
        cand.requestId === req.requestId &&
        cand.visible === true,
      '清单证据进入 PlayerChannel 候选'
    );
    check(h.clickPosts.length === 0, '被动请求只更新列表，无点击时不产生确认或接管命中');

    const hScan = new Harness();
    hScan.resources.push({ name: 'https://site.test/preload.m3u8' });
    hScan.run('window.__ssScan(); window.__ssPlayerScan();');
    await flush();
    check(
      hScan.sniffPostsOf('request', '/preload.m3u8').length === 1 &&
        hScan.playerPostsFor('/preload.m3u8').length >= 1 &&
        hScan.clickPosts.length === 0,
      '周期扫描 / 预载仍更新 request 与 candidate 列表，但不建点击会话'
    );
    const emptyBtn = hScan.body.append(new FakeElement('button'));
    hScan.tap(emptyBtn);
    await flush();
    check(
      hScan.clickPostsOf('hit').length === 0,
      '预载之后点空按钮不会把旧候选算成本次点击'
    );

    const late = 'x'.repeat(4200) + '#EXTM3U\n#EXTINF:4,\n';
    const hLate = new Harness();
    await hLate.fetchAndWait('https://site.test/api/late', {
      contentType: 'application/vnd.apple.mpegurl',
      contentLength: late.length,
      text: late,
    });
    const lateReq = hLate.sniffPostsOf('request', '/api/late')[0];
    check(lateReq && lateReq.manifest === false,
      '4096 字节之后才出现的 #EXTM3U 不算清单证据');

    const hUnknownLength = new Harness();
    const unknownLength = await hUnknownLength.fetchAndWait(
      'https://site.test/api/no-stream-unknown',
      {
        contentType: 'text/plain',
        text: '#EXTM3U\n#EXTINF:4,\nseg.ts\n',
      }
    );
    const unknownReq =
      hUnknownLength.sniffPostsOf('request', '/api/no-stream-unknown')[0];
    check(
      unknownLength.stats.textCalls === undefined && unknownReq &&
        unknownReq.manifest === false,
      '无 ReadableStream 且未知 Content-Length 不整段读取正文',
      JSON.stringify(unknownLength.stats)
    );

    const hLongLength = new Harness();
    const longLength = await hLongLength.fetchAndWait(
      'https://site.test/api/no-stream-long',
      {
        contentType: 'text/plain',
        contentLength: 8192,
        text: '#EXTM3U\n#EXTINF:4,\nseg.ts\n',
      }
    );
    const longReq = hLongLength.sniffPostsOf('request', '/api/no-stream-long')[0];
    check(
      longLength.stats.textCalls === undefined && longReq &&
        longReq.manifest === false,
      '无 ReadableStream 且 Content-Length 超过 4KB 时不整段读取正文',
      JSON.stringify(longLength.stats)
    );

    const hTinyLength = new Harness();
    const tinyLength = await hTinyLength.fetchAndWait(
      'https://site.test/api/no-stream-small',
      {
        contentType: 'text/plain',
        contentLength: 32,
        text: '#EXTM3U\n#EXTINF:4,\nseg.ts\n',
      }
    );
    const tinyReq =
      hTinyLength.sniffPostsOf('request', '/api/no-stream-small')[0];
    check(
      tinyLength.stats.textCalls === 1 && tinyReq && tinyReq.manifest === true,
      '无 ReadableStream 但明确声明小正文时仍可识别清单');

    const hDash = new Harness();
    const dashXml = '<?xml version="1.0"?><MPD><Period/></MPD>';
    await hDash.fetchAndWait('https://site.test/api/movie', {
      contentType: 'application/xml',
      contentLength: dashXml.length,
      text: dashXml,
    });
    const dashReq = hDash.sniffPostsOf('request', '/api/movie')[0];
    const dashCand = hDash.playerPostsFor('/api/movie')[0];
    check(dashReq && dashReq.manifest === true &&
        dashReq.manifestKind === 'dash',
      '<MPD 正文显式标成 DASH 清单');
    check(!dashCand || dashCand.format === 'dash',
      'DASH 清单不会误判成 HLS');

    const binary = await h.fetchAndWait('https://site.test/noext-binary', {
      contentType: 'video/mp4',
      chunks: [new TextEncoder().encode('binary-body-should-not-read')],
    });
    const binReq = h.sniffPostsOf('request', '/noext-binary')[0];
    check(binReq && binReq.contentType === 'video/mp4', '二进制媒体 MIME 入库');
    check(binary.stats.clones === undefined && binary.stats.readBytes === undefined,
      '二进制响应正文完全未读取');
    check(h.playerPostsFor('/noext-binary').every((p) => p.evidence !== 'url'),
      'video/mp4 仅凭 MIME 不升级为候选');

    const hBound = new Harness();
    const responses = [];
    for (let i = 0; i < 205; i++) {
      responses.push(
        new FakeResponse(
          { url: `https://site.test/item/${i}.m3u8`, contentType: 'text/plain', text: '' },
          {}
        )
      );
    }
    let cursor = 0;
    hBound.fetchResponder = () => responses[cursor++];
    for (let i = 0; i < 205; i++) hBound.sandbox.fetch(`https://site.test/item/${i}.m3u8`);
    await flush();
    const kept = hBound.run('window.__ssSnifferRecords().length');
    check(kept === 200, '请求元数据缓存有界（最多 200 条）', String(kept));
  }

  console.log('=== 3. 跨源 302 与正文地址剥离鉴权头 ===');
  {
    const h = new Harness();
    const crossManifest = '#EXTM3U\n#EXTINF:4,\nseg.ts\n';
    await h.fetchAndWait('https://site.test/start', {
      responseUrl: 'https://cdn.test/final/index.m3u8',
      contentType: 'application/x-mpegurl',
      contentLength: crossManifest.length,
      text: crossManifest,
      init: {
        headers: {
          Authorization: 'Bearer leak',
          'X-Token': 'secret',
        },
      },
    });
    const req = h.sniffPostsOf('request', '/start')[0];
    check(
      req &&
        req.requestUrl === 'https://site.test/start' &&
        req.effectiveUrl === 'https://cdn.test/final/index.m3u8' &&
        req.headerOrigin === 'https://site.test' &&
        req.crossOriginRedirect === true,
      '跨源重定向分别记录 requestUrl / effectiveUrl / headerOrigin'
    );
    const cand = h.playerPostsFor('/final/index.m3u8')[0];
    check(cand && !cand.headers, '跨源 302 的候选不携带鉴权头');
    check(
      cand && cand.crossOriginRedirect === true && cand.headerOrigin === 'https://site.test',
      '候选保留来源绑定字段供仲裁'
    );

    const hBody = new Harness();
    const body = JSON.stringify({
      same: 'https://site.test/body/same.m3u8',
      cross: 'https://cdn.test/body/cross.m3u8',
    });
    await hBody.fetchAndWait('https://site.test/api/signed', {
      contentType: 'application/json',
      contentLength: body.length,
      text: body,
      init: { headers: { 'X-Token': 'only-origin' } },
    });
    const derived = hBody.sniffPosts.filter((p) => p.from === 'body');
    const same = derived.find((p) => p.requestUrl.includes('/same.m3u8'));
    const cross = derived.find((p) => p.requestUrl.includes('/cross.m3u8'));
    check(same && same.headers['X-Token'] === 'only-origin',
      '正文同源地址保留来源头');
    check(cross && deepEqual(cross.headers, {}),
      '正文跨源地址剥离鉴权头');
    check(cross && cross.headerOrigin === 'https://site.test',
      '正文跨源地址仍记录原 headerOrigin');
    const crossCand = hBody.playerPostsFor('/body/cross.m3u8')[0];
    check(crossCand && !crossCand.headers, '正文跨源候选不携带鉴权头');
  }

  console.log('=== 4. 点击门控与确认前缓存 ===');
  {
    const h = new Harness();
    const button = h.body.append(new FakeElement('button', { text: '播放' }));
    h.pointerDown(button);
    check(h.lastClick('down') && h.lastClick('down').id === 1, 'pointerdown 只建立暂定会话');
    check(!h.lastClick('confirm') && !h.lastClick('hit'), 'pointerdown 阶段不确认、不命中');
    const pendingFetch = h.fetchAndWait('https://site.test/video', {
      contentType: 'application/vnd.apple.mpegurl',
      contentLength: 32,
      text: '#EXTM3U\n#EXTINF:4,\nseg.ts\n',
    });
    await pendingFetch;
    check(!h.lastClick('hit'), '确认前完成的响应只缓存，不发 hit');
    h.clock.advance(200);
    h.pointerUp(button);
    h.click(button, true);
    const types = h.clickPosts.map((p) => p.t);
    const ci = types.indexOf('confirm');
    const hi = types.indexOf('hit');
    check(ci >= 0 && hi > ci, '确认后先发 confirm 再冲刷缓存 hit', types.join(','));
    check(h.clickPostsOf('confirm').length === 1, 'pointerup + click 不会重复确认');
    const up = h.lastClick('up');
    check(up && up.accepted === true && up.elapsed === 200, 'pointerup 带接受结果与耗时');
    const hit = h.lastClick('hit');
    check(
      hit &&
        hit.id === 1 &&
        hit.format === 'hls' &&
        hit.kind === 'playlist' &&
        hit.requestId >= 1 &&
        hit.page === 'https://site.test/watch' &&
        hit.evidence === 'manifest' &&
        hit.visible === true,
      '命中带格式、请求序号、证据与原始页',
      JSON.stringify(hit)
    );

    const hLong = new Harness();
    const b2 = hLong.body.append(new FakeElement('button'));
    hLong.pointerDown(b2);
    hLong.clock.advance(700);
    check(hLong.lastClick('cancel') && hLong.lastClick('cancel').reason === 'long-press',
      '700ms 长按定时取消');
    hLong.pointerUp(b2);
    hLong.click(b2, true);
    check(hLong.clickPostsOf('confirm').length === 0,
      '长按后的迟到 click 不会伪造确认');

    const hDrag = new Harness();
    const b3 = hDrag.body.append(new FakeElement('button'));
    hDrag.pointerDown(b3, 10, 10);
    hDrag.pointerMove(b3, 23, 10);
    hDrag.pointerUp(b3, 23, 10);
    const dragUp = hDrag.lastClick('up');
    check(dragUp && dragUp.accepted === false && dragUp.distance === 13,
      '位移超过 12px 拒绝确认');
    check(hDrag.lastClick('cancel') && hDrag.lastClick('cancel').reason === 'drag',
      '拖拽发送 cancel');

    const hEdge = new Harness();
    const b4 = hEdge.body.append(new FakeElement('button'));
    hEdge.pointerDown(b4, 10, 10);
    hEdge.pointerUp(b4, 22, 10);
    check(hEdge.clickPostsOf('confirm').length === 1,
      '12px 边界位移仍确认');

    const hCancel = new Harness();
    const b5 = hCancel.body.append(new FakeElement('button'));
    hCancel.pointerDown(b5);
    hCancel.pointerCancel(b5);
    check(hCancel.lastClick('cancel') && hCancel.lastClick('cancel').reason === 'pointercancel',
      'pointercancel 取消会话');

    const hUn = new Harness();
    const b6 = hUn.body.append(new FakeElement('button'));
    hUn.click(b6, false);
    check(hUn.clickPosts.length === 0, '脚本 .click() 不建立会话');

    const hFakePointer = new Harness();
    const bFake = hFakePointer.body.append(new FakeElement('button'));
    hFakePointer.pointerDown(bFake, 10, 10, 1, false);
    hFakePointer.pointerUp(bFake, 10, 10, 1, false);
    check(hFakePointer.clickPosts.length === 0,
      '不可信 pointerdown / pointerup 不建立或确认会话');

    const hLongTouch = new Harness({
      order: ['sniffer', 'player', 'click', 'longPress'],
    });
    const link = hLongTouch.body.append(
      new FakeElement('a', {
        attrs: { href: 'https://site.test/episode/1' },
        text: '播放',
      })
    );
    hLongTouch.pointerDown(link);
    hLongTouch.fireDocument('touchstart', {
      target: link,
      touches: [{ clientX: 10, clientY: 10 }],
    });
    hLongTouch.clock.advance(500);
    const longTouchCancel = hLongTouch.lastClick('cancel');
    const longPress = hLongTouch.lastClick('longpress');
    check(
      longTouchCancel && longTouchCancel.reason === 'long-press' &&
        longPress && longPress.url === 'https://site.test/episode/1',
      '500ms 长按取消待决点击并上报长按目标',
      JSON.stringify(hLongTouch.clickPosts)
    );
    hLongTouch.pointerUp(link);
    hLongTouch.click(link, true);
    check(hLongTouch.clickPostsOf('confirm').length === 0,
      '长按菜单触发后的迟到 click 不再确认');

    const hKey = new Harness();
    const b7 = hKey.body.append(new FakeElement('button'));
    hKey.click(b7, true);
    check(hKey.lastClick('confirm') && hKey.lastClick('confirm').via === 'click',
      '键盘 / TalkBack 的可信 click 直接确认');
    hKey.fetchAndWait('https://site.test/kbd', {
      contentType: 'application/vnd.apple.mpegurl',
      contentLength: 32,
      text: '#EXTM3U\n#EXTINF:4,\nseg.ts\n',
    });
    await flush();
    check(hKey.lastClick('hit') && hKey.lastClick('hit').id === 1,
      '可信 click 后新请求正常命中');
  }

  console.log('=== 5. 媒体证据：无后缀、video/mp4 与视频起播 ===');
  {
    const h = new Harness();
    const old = h.body.append(
      new FakeElement('video', {
        src: 'https://site.test/old.mp4',
        paused: false,
        currentTime: 3,
      })
    );
    const btn = h.body.append(new FakeElement('button', { text: '点我播放' }));
    h.tap(btn);
    await flush();
    check(
      h.clickPostsOf('hit').every((p) => !p.url.includes('old.mp4')),
      '点击前已在播的视频不归因给本次点击'
    );

    const hBeforeClick = new Harness();
    let releaseBeforeClick;
    const beforeClickPromise = new Promise((resolve) => {
      releaseBeforeClick = resolve;
    });
    hBeforeClick.fetchResponder = () => ({ raw: beforeClickPromise });
    const beforeUrl = 'https://site.test/before-click';
    const beforeFetch = hBeforeClick.sandbox.fetch(beforeUrl);
    hBeforeClick.clock.advance(20);
    const beforeBtn = hBeforeClick.body.append(new FakeElement('button'));
    hBeforeClick.tap(beforeBtn);
    hBeforeClick.resources.push({ name: beforeUrl });
    hBeforeClick.resources.push({ name: 'https://site.test/orphan-perf.m3u8' });
    releaseBeforeClick(
      new FakeResponse(
        {
          url: beforeUrl,
          contentType: 'application/vnd.apple.mpegurl',
          chunks: [],
        },
        {}
      )
    );
    await beforeFetch;
    await flush();
    hBeforeClick.run('window.__ssClickScan(); window.__ssPlayerScan();');
    await flush();
    check(
      hBeforeClick.playerPostsFor(beforeUrl).length >= 1 &&
        hBeforeClick.clickPostsOf('hit').length === 0,
      '点击前发出的请求在点击后完成并进入列表，但不补成点击命中',
      JSON.stringify(hBeforeClick.clickPosts)
    );
    check(hBeforeClick.playerPostsFor('orphan-perf.m3u8').length >= 1,
      '旧 performance 资源仍更新播放器候选列表');

    const hScanMid = new Harness();
    const scanBtn = hScanMid.body.append(new FakeElement('button'));
    hScanMid.tap(scanBtn);
    hScanMid.resources.push({ name: 'https://site.test/periodic-scan.m3u8' });
    hScanMid.run('window.__ssPlayerScan()');
    await flush();
    check(
      hScanMid.clickPostsOf('hit').length === 0 &&
        hScanMid.playerPostsFor('periodic-scan.m3u8').length >= 1 &&
        hScanMid.playerPostsFor('periodic-scan.m3u8')
          .every((p) => p.takeover !== true),
      '周期 __ssPlayerScan 只更新列表，不补入当前点击',
      JSON.stringify(hScanMid.playerPostsFor('periodic-scan.m3u8'))
    );

    const hStalePerf = new Harness();
    const staleUrl = 'https://site.test/prior-session.m3u8';
    const firstBtn = hStalePerf.body.append(new FakeElement('button'));
    hStalePerf.tap(firstBtn);
    await hStalePerf.fetchAndWait(staleUrl, {
      contentType: 'application/vnd.apple.mpegurl',
      chunks: [new TextEncoder().encode('#EXTM3U\n#EXTINF:4,\nseg.ts\n')],
    });
    hStalePerf.clock.advance(2000);
    const secondBtn = hStalePerf.body.append(new FakeElement('button'));
    hStalePerf.tap(secondBtn);
    hStalePerf.resources.push({ name: staleUrl });
    hStalePerf.run('window.__ssClickScan()');
    await flush();
    check(
      hStalePerf.clickPostsOf('hit')
        .every((p) => !(p.id === 2 && p.url.includes('prior-session.m3u8'))),
      '上一会话的 performance 资源不串入新点击',
      JSON.stringify(hStalePerf.clickPostsOf('hit'))
    );

    const hNewVideo = new Harness();
    const newVideoBtn = hNewVideo.body.append(new FakeElement('button'));
    hNewVideo.tap(newVideoBtn);
    const freshVideo = hNewVideo.body.append(
      new FakeElement('video', {
        src: 'https://site.test/fresh-player.mp4',
        paused: false,
        currentTime: 1,
      })
    );
    hNewVideo.mutate([freshVideo]);
    await flush();
    const freshHit = hNewVideo.clickPostsOf('hit')
      .find((p) => p.url.includes('fresh-player.mp4'));
    check(
      freshHit && freshHit.newPlayer === true &&
        freshHit.evidence === 'video-start',
      '点击后新建 video 的候选带 newPlayer:true',
      JSON.stringify(freshHit)
    );

    const hSwapSource = new Harness();
    const existingVideo = hSwapSource.body.append(
      new FakeElement('video', {
        src: 'https://site.test/old-source.mp4',
        paused: true,
      })
    );
    const swapBtn = hSwapSource.body.append(new FakeElement('button'));
    hSwapSource.tap(swapBtn);
    existingVideo.src = 'https://site.test/new-source.mp4';
    hSwapSource.run('window.__ssClickScan()');
    await flush();
    const swapHit = hSwapSource.clickPostsOf('hit')
      .find((p) => p.url.includes('new-source.mp4'));
    check(
      swapHit && swapHit.newPlayer === true &&
        swapHit.evidence === 'video-start',
      '点击后已有 video 换源仍带 newPlayer:true',
      JSON.stringify(swapHit)
    );

    const hNewPlaylist = new Harness();
    const playlistBtn = hNewPlaylist.body.append(new FakeElement('button'));
    hNewPlaylist.tap(playlistBtn);
    const frame = hNewPlaylist.body.append(new FakeElement('iframe'));
    hNewPlaylist.mutate([frame]);
    await hNewPlaylist.fetchAndWait('https://site.test/new-player/master.m3u8', {
      contentType: 'application/vnd.apple.mpegurl',
      chunks: [new TextEncoder().encode('#EXTM3U\n#EXTINF:4,\nseg.ts\n')],
    });
    const playlistHit = hNewPlaylist.clickPostsOf('hit')
      .find((p) => p.url.includes('/new-player/master.m3u8'));
    check(
      playlistHit && playlistHit.newPlayer === true &&
        playlistHit.format === 'hls',
      '点击后新播放器发起的播放列表带 newPlayer:true',
      JSON.stringify(playlistHit)
    );

    const hMime = new Harness();
    const target = hMime.body.append(new FakeElement('button'));
    hMime.tap(target);
    const mimeUrl = 'https://site.test/raw-video';
    await hMime.fetchAndWait(mimeUrl, { contentType: 'video/mp4', chunks: [] });
    check(
      hMime.clickPostsOf('hit').every((p) => p.url !== mimeUrl),
      '未知后缀 + video/mp4 仅凭 MIME 不命中'
    );
    const v = hMime.body.append(new FakeElement('video'));
    v.src = mimeUrl;
    await flush();
    const mimeHit = hMime.clickPostsOf('hit').find((p) => p.url === mimeUrl);
    check(
      mimeHit &&
        mimeHit.format === 'progressive' &&
        mimeHit.evidence === 'video-start' &&
        mimeHit.visible === true &&
        mimeHit.targetKey,
      'video/mp4 关联活动 video 后得到渐进证据'
    );

    const hPre = new Harness();
    const pre = hPre.body.append(
      new FakeElement('video', {
        src: 'https://site.test/resume.mp4',
        paused: true,
      })
    );
    const preBtn = hPre.body.append(new FakeElement('button'));
    hPre.tap(preBtn);
    await pre.play();
    await flush();
    const playHit = hPre.clickPostsOf('hit').find((p) => p.url.includes('resume.mp4'));
    check(
      playHit && playHit.evidence === 'video-play' && playHit.targetKey,
      '点击前暂停、点击后转播的 video 命中'
    );

    const hHidden = new Harness();
    const hiddenBtn = hHidden.body.append(new FakeElement('button'));
    hHidden.tap(hiddenBtn);
    const hidden = hHidden.body.append(
      new FakeElement('video', { src: 'https://site.test/hidden.mp4', hidden: true })
    );
    hHidden.mutate([hidden]);
    await flush();
    const hiddenHit = hHidden.clickPostsOf('hit').find((p) => p.url.includes('hidden.mp4'));
    check(hiddenHit && hiddenHit.visible === false, '隐藏预载只带可见性标记，不算可见主视频');
  }

  console.log('=== 6. 同次 pushState、popstate 与 pagehide ===');
  {
    const h = new Harness();
    const b = h.body.append(new FakeElement('button'));
    h.tap(b);
    h.sandbox.history.pushState({}, '', '/watch/episode-2');
    const navPush = h.clickPosts.filter((p) => p.t === 'nav').at(-1);
    check(
      navPush &&
        navPush.kind === 'push' &&
        navPush.page === 'https://site.test/watch' &&
        navPush.url === 'https://site.test/watch/episode-2',
      '同次 pushState 发 nav push，不取消并保留原始页'
    );
    h.sandbox.history.replaceState({}, '', '/watch/episode-2?x=1');
    const navRep = h.clickPosts.filter((p) => p.t === 'nav').at(-1);
    check(navRep && navRep.kind === 'replace' && navRep.page === 'https://site.test/watch',
      '同次 replaceState 发 nav replace，仍保留原始页');
    check(h.clickPostsOf('cancel').length === 0, 'push/replace 不取消待决会话');

    await h.fetchAndWait('https://site.test/after-push', {
      contentType: 'application/vnd.apple.mpegurl',
      text: '#EXTM3U\n#EXTINF:4,\nseg.ts\n',
    });
    const afterPush = h.lastClick('hit');
    check(afterPush && afterPush.page === 'https://site.test/watch',
      'pushState 后新请求的 Referer 仍是点击前页面');
    const reqAfterPush = h.sniffPostsOf('request', '/after-push')[0];
    check(reqAfterPush && reqAfterPush.page === 'https://site.test/watch',
      '请求元数据的 page 同样锁定原始页');

    h.fireWindow('popstate', { isTrusted: true });
    const pop = h.clickPosts.filter((p) => p.t === 'nav').at(-1);
    check(pop && pop.kind === 'pop', 'popstate 发 nav pop');
    await h.fetchAndWait('https://site.test/after-pop', {
      contentType: 'application/vnd.apple.mpegurl',
      text: '#EXTM3U\n#EXTINF:4,\nseg.ts\n',
    });
    check(
      h.clickPostsOf('hit').every((p) => !p.url.includes('/after-pop')),
      'popstate 之后旧会话不再命中'
    );

    const hHide = new Harness();
    const hb = hHide.body.append(new FakeElement('button'));
    hHide.pointerDown(hb);
    hHide.fireWindow('pagehide', { persisted: false });
    check(hHide.lastClick('pagehide') && !hHide.lastClick('confirm'),
      'pagehide 单独上报并取消未确认会话');
    hHide.pointerUp(hb);
    check(hHide.clickPostsOf('confirm').length === 0, 'pagehide 后 pointerup 不再确认');
  }

  console.log('=== 7. 精确停声与同源 iframe 兜底 ===');
  {
    const h = new Harness();
    const frameDoc = new ListenerTarget();
    const frameBody = new FakeElement('body');
    const frameVid = frameBody.append(
      new FakeElement('video', {
        src: 'https://site.test/frame.mp4',
        paused: false,
        currentTime: 2,
      })
    );
    frameDoc.body = frameBody;
    frameDoc.querySelectorAll = (s) => frameBody.querySelectorAll(s);
    const sameFrame = h.body.append(
      new FakeElement('iframe', { src: 'https://site.test/frame' })
    );
    sameFrame.contentDocument = frameDoc;
    const crossFrame = h.body.append(
      new FakeElement('iframe', { src: 'https://cdn.test/frame' })
    );
    Object.defineProperty(crossFrame, 'contentDocument', {
      get() {
        throw new Error('cross-origin');
      },
    });

    const exact = h.body.append(
      new FakeElement('video', {
        src: 'https://site.test/exact.mp4',
        paused: false,
        currentTime: 4,
      })
    );
    const other = h.body.append(
      new FakeElement('video', {
        src: 'https://site.test/other.mp4',
        paused: false,
        currentTime: 5,
      })
    );
    const audio = h.body.append(
      new FakeElement('audio', {
        src: 'https://site.test/a.mp3',
        paused: false,
        currentTime: 1,
      })
    );
    const key = h.run('window.__ssRegisterTarget')(
      h.body.append(new FakeElement('div'))
    );
    exact.__ssTargetKey = 'ss-t-exact';
    h.sandbox.__ssTargetMap['ss-t-exact'] = exact;
    const r1 = h.pause('ss-t-exact');
    check(
      r1.ok === true &&
        r1.count === 1 &&
        r1.target === true &&
        r1.fallback === false,
      '精确目标只暂停对应播放器'
    );
    check(exact.paused === true && exact.muted === true, '目标已 paused 且 muted');
    check(other.pauseCalls === 0 && audio.pauseCalls === 0 &&
      frameVid.pauseCalls === 0 && sameFrame.pauseCalls === 0,
    '精确目标之外的同页媒体与 iframe 不动');

    const r2 = h.pause('missing-key');
    check(
      r2.ok === true &&
        r2.target === false &&
        r2.fallback === true &&
        other.paused &&
        audio.paused &&
        frameVid.paused,
      '目标缺失时兜底主文档与同源 iframe 的 video/audio',
      JSON.stringify(r2)
    );
    check(other.muted && audio.muted && frameVid.muted, '兜底媒体全部静音');

    const hFail = new Harness();
    const bad = hFail.body.append(
      new FakeElement('video', {
        src: 'https://site.test/bad.mp4',
        paused: false,
      })
    );
    bad.pause = () => {
      throw new Error('pause failed');
    };
    bad.__ssTargetKey = 'bad-key';
    hFail.sandbox.__ssTargetMap['bad-key'] = bad;
    const r3 = hFail.pause('bad-key');
    check(r3.ok === false && r3.count === 1 && r3.target === true && r3.fallback === false,
      'pause 抛错时返回 ok:false', JSON.stringify(r3));
  }

  console.log('=== 8. 注入顺序无关与重新打开 ===');
  {
    const h = new Harness({ order: ['player', 'click', 'sniffer'] });
    const b = h.body.append(new FakeElement('button'));
    h.pointerDown(b);
    await h.fetchAndWait('https://site.test/reverse', {
      contentType: 'application/vnd.apple.mpegurl',
      text: '#EXTM3U\n#EXTINF:4,\nseg.ts\n',
    });
    h.pointerUp(b);
    const hit1 = h.lastClick('hit');
    check(hit1 && hit1.url.includes('/reverse'), '任意注入顺序下确认后仍可命中');

    h.tap(b);
    await h.fetchAndWait('https://site.test/reverse', {
      contentType: 'application/vnd.apple.mpegurl',
      text: '#EXTM3U\n#EXTINF:4,\nseg.ts\n',
    });
    const hits = h.clickPostsOf('hit').filter((p) => p.url.includes('/reverse'));
    check(hits.length >= 2 && hits.at(-1).id === 2, '新点击可立即再次命中同一地址');

    const hKeep = new Harness();
    const kb = hKeep.body.append(new FakeElement('button'));
    hKeep.pointerDown(kb);
    hKeep.pointerUp(kb);
    const before = hKeep.clickPostsOf('confirm').length;
    hKeep.pointerDown(kb);
    check(
      hKeep.clickPosts.length > 0 &&
        hKeep.lastClick('cancel') &&
        hKeep.lastClick('cancel').reason === 'new-click',
      '新 pointerdown 取消前一个待决任务'
    );
    check(hKeep.clickPostsOf('confirm').length === before,
      '新点击不会把旧会话再次确认');
  }

  console.log('');
  if (failures.length === 0) {
    console.log(`全部通过：${passed} 项断言`);
  } else {
    console.log(`通过 ${passed} 项，失败 ${failures.length} 项：`);
    for (const failure of failures) console.log(`  - ${failure}`);
    process.exitCode = 1;
  }
}

run().catch((e) => {
  console.error(e);
  process.exitCode = 1;
});
