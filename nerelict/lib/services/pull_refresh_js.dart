/// 下拉刷新的页面侧脚本（0.8.7）。
///
/// 为什么是注入而不是 Flutter 手势：
/// - `RefreshIndicator` 收不到滚动事件——WebView 是 platform view，手势被它吞掉；
/// - 原生 `SwipeRefreshLayout` 也不行——WebView 由 `webview_flutter` 持有，我们拿不到实例。
///
/// 所以只能自己画一条提示：只在**页面滚到顶部**时响应向下拖，超过阈值后松手
/// post 一条 `pull`，由 Dart 侧 `controller.reload()`。
///
/// 已知限制：`touchmove` 是 passive，拦不住页面自身的回弹，下拉时内容会跟着动一点。
/// 这是这条路径能做到的上限，不做“完全阻断”的假象。
library;

const String kPullRefreshJs = r'''
(function () {
  if (window.__ssPullInjected) return;
  window.__ssPullInjected = true;

  // 触发阈值（CSS px）。太小学会误触，太大要拖很久才有反馈。
  var THRESHOLD = 72;
  // 提示条存在时间：松手后先显示“正在刷新”，再淡出
  var HIDE_DELAY = 600;

  var startY = null;
  var startEl = null;
  var pulling = false;
  var bar = null;
  var hideTimer = null;

  // 从触摸起点向上逐层看：任何一层已经滚走了，就不算“在顶部”。
  //
  // 只看 `document.scrollingElement.scrollTop` 是不够的：不少站点用
  // `body{overflow:hidden}` + 内层 `div{overflow:auto}` 做滚动，文档级滚动量恒为 0，
  // 于是滚到页面中段往下拖也会触发刷新（0.8.7 的 bug，0.8.8 修）。
  function atTop(from) {
    var el = from;
    while (el && el !== document.documentElement) {
      if (el.scrollTop > 0) return false;
      el = el.parentElement;
    }
    var doc = document.scrollingElement || document.documentElement;
    return !doc || doc.scrollTop <= 0;
  }

  function ensureBar() {
    if (bar && bar.parentNode) return bar;
    bar = document.createElement('div');
    bar.setAttribute('data-ss-pull', '1');
    bar.style.cssText = [
      'position:fixed', 'left:50%', 'top:10px', 'transform:translateX(-50%)',
      'z-index:2147483647', 'padding:6px 12px', 'border-radius:16px',
      'background:rgba(0,0,0,.72)', 'color:#fff',
      'font:12px/1.4 -apple-system,system-ui,sans-serif',
      'pointer-events:none', 'opacity:0', 'transition:opacity .12s ease'
    ].join(';');
    try { (document.body || document.documentElement).appendChild(bar); } catch (e) {}
    return bar;
  }

  function show(text) {
    var el = ensureBar();
    if (!el) return;
    if (hideTimer) { clearTimeout(hideTimer); hideTimer = null; }
    el.textContent = text;
    el.style.opacity = '1';
  }

  function hideSoon(delay) {
    if (hideTimer) clearTimeout(hideTimer);
    hideTimer = setTimeout(function () {
      hideTimer = null;
      if (bar) bar.style.opacity = '0';
    }, delay || 0);
  }

  function post() {
    try { PullChannel.postMessage('pull'); } catch (e) {}
  }

  document.addEventListener('touchstart', function (e) {
    startEl = e.target || null;
    if (!e.touches || e.touches.length !== 1 || !atTop(startEl)) {
      startY = null;
      pulling = false;
      return;
    }
    startY = e.touches[0].clientY;
    pulling = true;
  }, { passive: true, capture: true });

  document.addEventListener('touchmove', function (e) {
    if (!pulling || startY === null || !e.touches || !e.touches.length) return;
    var dy = e.touches[0].clientY - startY;
    if (dy <= 0) { hideSoon(0); return; }
    // 拖到一半页面被滚动了（惯性 / 锚点跳转）：这次不算下拉
    if (!atTop(startEl)) { pulling = false; startY = null; hideSoon(0); return; }
    show(dy >= THRESHOLD ? '松开刷新' : '下拉刷新');
  }, { passive: true, capture: true });

  document.addEventListener('touchcancel', function () {
    pulling = false;
    startY = null;
    startEl = null;
    hideSoon(0);
  }, { passive: true, capture: true });

  document.addEventListener('touchend', function (e) {
    if (!pulling) return;
    var endY = startY;
    if (e.changedTouches && e.changedTouches.length) endY = e.changedTouches[0].clientY;
    var dy = (endY === null) ? 0 : (endY - startY);
    var hit = dy >= THRESHOLD && atTop(startEl);
    pulling = false;
    startY = null;
    startEl = null;
    if (hit) {
      show('正在刷新');
      post();
      hideSoon(HIDE_DELAY);
    } else {
      hideSoon(0);
    }
  }, { passive: true, capture: true });
})();
''';
