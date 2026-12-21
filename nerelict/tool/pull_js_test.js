// 下拉刷新脚本的行为验证（需要 Node，不进 Dart 回归链）。
// 用法：node tool/pull_js_test.js
//
// 为什么要有它：“滚到中段会不会误刷”是纯行为问题，源码断言只能证明
// `atTop` 里出现了 `parentElement`，证明不了“内层容器滚动时不触发”。
// 这里用极简 DOM 桩把脚本跑起来，直接喂 touchstart / touchmove / touchend。
const fs = require('fs');
const vm = require('vm');
const path = require('path');

const root = path.resolve(__dirname, '..');
const dart = fs.readFileSync(
  path.join(root, 'lib/services/pull_refresh_js.dart'),
  'utf8',
);
const start = dart.indexOf("r'''") + 4;
const end = dart.indexOf("'''", start);
if (start < 4 || end < 0) {
  console.error("抽取注入脚本失败：pull_refresh_js.dart 里找不到 r''' 块");
  process.exit(1);
}
const code = dart.slice(start, end);

let passed = 0;
const failures = [];
function check(ok, label) {
  if (ok) {
    passed++;
    console.log('  ✓ ' + label);
  } else {
    failures.push(label);
    console.log('  ✗ ' + label);
  }
}

// ---- 极简 DOM 桩：只实现脚本用到的部分 ----
function makeElement(opts) {
  const style = {};
  return {
    scrollTop: 0,
    scrollHeight: opts && opts.scrollHeight ? opts.scrollHeight : 800,
    clientHeight: opts && opts.clientHeight ? opts.clientHeight : 800,
    parentElement: (opts && opts.parentElement) || null,
    style,
    children: [],
    setAttribute() {},
    set textContent(v) {
      this._text = v;
    },
    get textContent() {
      return this._text || '';
    },
    appendChild(child) {
      this.children.push(child);
      child.parentNode = this;
    },
    get parentNode() {
      return this._parentNode || null;
    },
    set parentNode(v) {
      this._parentNode = v;
    },
  };
}

function makeEnv() {
  const posted = [];
  const listeners = {};
  const timers = [];

  const html = makeElement();
  const body = makeElement({ parentElement: html });
  html.parentElement = html;

  const doc = {
    scrollingElement: html,
    documentElement: html,
    body,
    addEventListener(type, fn) {
      (listeners[type] = listeners[type] || []).push(fn);
    },
    createElement() {
      return makeElement();
    },
    querySelector() {
      return null;
    },
  };

  const sandbox = {
    document: doc,
    PullChannel: {
      postMessage(msg) {
        posted.push(msg);
      },
    },
    setTimeout(fn, ms) {
      timers.push({ fn, ms });
      return timers.length;
    },
    clearTimeout() {},
    console,
  };
  sandbox.window = sandbox;
  vm.runInNewContext(code, sandbox);

  function fire(type, ev) {
    (listeners[type] || []).forEach((fn) => fn(ev));
  }

  return { posted, fire, doc, sandbox, listeners, timers, body, html };
}

function touch(y, target) {
  return { touches: [{ clientY: y }], changedTouches: [{ clientY: y }], target };
}

function drag(env, from, to, target) {
  env.fire('touchstart', touch(from, target));
  env.fire('touchmove', touch(to, target));
  env.fire('touchend', touch(to, target));
}

// ---- 用例 1：页面在顶部，正常下拉 ----
{
  const env = makeEnv();
  drag(env, 100, 220, env.body); // dy = 120 > 72
  check(env.posted.length === 1 && env.posted[0] === 'pull',
    '顶部下拉超过阈值：发出一条 pull');
}

// ---- 用例 2：只拖一点点 ----
{
  const env = makeEnv();
  drag(env, 100, 130, env.body); // dy = 30
  check(env.posted.length === 0, '下拉距离不足阈值：不刷新');
}

// ---- 用例 3：文档级已经滚走 ----
{
  const env = makeEnv();
  env.html.scrollTop = 400;
  drag(env, 100, 220, env.body);
  check(env.posted.length === 0, '文档已滚到中段：不刷新');
}

// ---- 用例 4：内层 div 在滚动（0.8.7 的 bug）----
{
  const env = makeEnv();
  const inner = makeElement({ parentElement: env.body, scrollHeight: 4000 });
  inner.scrollTop = 900; // 内层滚到中段，文档级仍是 0
  drag(env, 100, 220, inner);
  check(env.html.scrollTop === 0 && env.posted.length === 0,
    '内层容器滚到中段：文档 scrollTop 为 0 但**不能**刷新（0.8.8 修复点）');
}

// ---- 用例 5：内层在顶部 ----
{
  const env = makeEnv();
  const inner = makeElement({ parentElement: env.body, scrollHeight: 4000 });
  drag(env, 100, 220, inner);
  check(env.posted.length === 1, '内层容器在顶部：正常刷新');
}

// ---- 用例 6：拖到一半被惯性滚走 ----
{
  const env = makeEnv();
  const inner = makeElement({ parentElement: env.body, scrollHeight: 4000 });
  env.fire('touchstart', touch(100, inner));
  env.fire('touchmove', touch(150, inner)); // 先触发提示
  inner.scrollTop = 600; // 页面在拖的过程中滚走了
  env.fire('touchmove', touch(230, inner));
  env.fire('touchend', touch(230, inner));
  check(env.posted.length === 0, '拖到一半被滚走：放弃，不刷新');
}

// ---- 用例 7：重复注入只装一次 ----
{
  const env = makeEnv();
  const before = (env.listeners['touchstart'] || []).length;
  vm.runInNewContext(code, env.sandbox);
  const after = (env.listeners['touchstart'] || []).length;
  check(before === 1 && after === 1, '脚本重复注入不会挂第二套监听');
}

console.log('');
if (failures.length === 0) {
  console.log('全部通过：' + passed + ' 项');
} else {
  console.log('通过 ' + passed + ' 项，失败 ' + failures.length + ' 项：');
  failures.forEach((f) => console.log('  - ' + f));
  process.exit(1);
}
