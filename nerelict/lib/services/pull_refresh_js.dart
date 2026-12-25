/// 下拉刷新的页面侧脚本（0.8.7 起；0.9.17 重做外观）。
///
/// 为什么是注入而不是 Flutter 手势：
/// - `RefreshIndicator` 收不到滚动事件——WebView 是 platform view，手势被它吞掉；
/// - 原生 `SwipeRefreshLayout` 也不行——WebView 由 `webview_flutter` 持有，我们拿不到实例。
///
/// 所以只能自己画一条提示：只在**页面滚到顶部**时响应向下拖，超过阈值后松手
/// post 一条 `pull`，由 Dart 侧 `controller.reload()`。
///
/// 0.9.17 起不再是一条灰底小字：头部是一个固定的自绘圆盘——
/// 跟手按进度滑下（`translateY`）、箭头随进度旋转、外圈圆环随进度闭合，
/// 过阈值变「松开刷新」，松手后换成「正在刷新」+ 旋转弧（CSS keyframes），随后淡出。
/// 全部 passive，不拦页面滚动；不引外部资源。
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
  // 最大跟手位移：到头了不再继续往下，避免无限拉长
  var MAX_PULL = 96;

  var startY = null;
  var startEl = null;
  var pulling = false;
  var head = null;
  var hideTimer = null;
  var seq = 0;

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

  // 下拉头：一个 fixed 居中的圆盘 + 圆环 + 箭头；不占触摸（pointer-events:none）。
  // 用 inline style + 一个 @keyframes（<style> 子节点）实现旋转弧，避免外部资源。
  function ensureHead() {
    if (head && head.parentNode) return head;
    head = document.createElement('div');
    head.setAttribute('data-ss-pull', '1');
    head.style.cssText = [
      'position:fixed', 'left:50%', 'top:0', 'z-index:2147483647',
      'width:44px', 'height:44px', 'margin-left:-22px', 'margin-top:-56px',
      'pointer-events:none', 'opacity:0',
      'transition:opacity .16s ease, transform .12s ease',
      'will-change:transform,opacity'
    ].join(';');
    var ring = document.createElement('div');
    ring.setAttribute('data-ss-pull-ring', '1');
    ring.style.cssText = [
      'position:absolute', 'left:0', 'top:0', 'width:44px', 'height:44px',
      'border-radius:50%', 'box-sizing:border-box',
      'border:2px solid rgba(255,255,255,.18)',
      'background:rgba(0,0,0,.55)'
    ].join(';');
    var arrow = document.createElement('div');
    arrow.setAttribute('data-ss-pull-arrow', '1');
    arrow.style.cssText = [
      'position:absolute', 'left:0', 'top:0', 'width:44px', 'height:44px',
      'line-height:44px', 'text-align:center', 'font-size:18px',
      'color:#fff', 'transition:transform .12s ease'
    ].join(';');
    arrow.textContent = '\u2193';
    var text = document.createElement('div');
    text.setAttribute('data-ss-pull-text', '1');
    text.style.cssText = [
      'position:absolute', 'left:50%', 'top:100%', 'transform:translateX(-50%)',
      'white-space:nowrap', 'font:11px/1.2 -apple-system,system-ui,sans-serif',
      'color:rgba(255,255,255,.75)', 'margin-top:2px'
    ].join(';');
    ring.appendChild(arrow);
    head.appendChild(ring);
    head.appendChild(text);
    try { (document.body || document.documentElement).appendChild(head); } catch (e) {}
    return head;
  }

  function setText(t) {
    try {
      var n = head && head.querySelector('[data-ss-pull-text]');
      if (n) n.textContent = t;
    } catch (e) {}
  }

  function setRing(progress) {
    // 用 border-top-color 的亮度反映进度；到底时四边都亮。
    try {
      var ring = head && head.querySelector('[data-ss-pull-ring]');
      if (!ring) return;
      var p = Math.max(0, Math.min(1, progress));
      ring.style.borderColor =
        'rgba(255,255,255,' + (0.18 + 0.72 * p).toFixed(2) + ')';
    } catch (e) {}
  }

  function setArrow(rotate) {
    try {
      var a = head && head.querySelector('[data-ss-pull-arrow]');
      if (a) a.style.transform = 'rotate(' + rotate + 'deg)';
    } catch (e) {}
  }

  function setSpin(on) {
    // 刷新中：箭头隐藏、圆环变成带缺口的一圈并旋转（CSS animation 由 <style> 提供）
    try {
      var a = head && head.querySelector('[data-ss-pull-arrow]');
      var ring = head && head.querySelector('[data-ss-pull-ring]');
      if (a) a.style.visibility = on ? 'hidden' : 'visible';
      if (ring) {
        ring.style.animation = on ? 'sspullspin .8s linear infinite' : '';
        ring.style.borderColor = on ? 'rgba(255,255,255,.7)' : ring.style.borderColor;
      }
    } catch (e) {}
  }

  function ensureStyle() {
    try {
      if (document.getElementById && document.getElementById('ss-pull-style')) return;
      var st = document.createElement('style');
      st.id = 'ss-pull-style';
      st.textContent = '@keyframes sspullspin{from{transform:rotate(0)}to{transform:rotate(360deg)}}';
      (document.head || document.documentElement).appendChild(st);
    } catch (e) {}
  }

  function show() {
    var el = ensureHead();
    if (!el) return;
    if (hideTimer) { clearTimeout(hideTimer); hideTimer = null; }
  }

  // 按已下拉距离摆位置：0 → 头部在屏外，越往下滑得越近。
  function place(dy) {
    show();
    var d = Math.max(0, Math.min(MAX_PULL, dy));
    var p = Math.min(1, d / THRESHOLD);
    try {
      head.style.opacity = d > 0 ? '1' : '0';
      head.style.transform = 'translateY(' + Math.round(8 + d) + 'px)';
      setRing(p);
      setArrow(Math.round(p * 180));
    } catch (e) {}
    return p;
  }

  function reset() {
    try {
      if (head) {
        head.style.opacity = '0';
        head.style.transform = 'translateY(0px)';
      }
      setSpin(false);
      setArrow(0);
      setRing(0);
    } catch (e) {}
  }

  function hideSoon(delay) {
    if (hideTimer) clearTimeout(hideTimer);
    hideTimer = setTimeout(function () {
      hideTimer = null;
      reset();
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
    ensureStyle();
    var p = place(dy);
    setText(dy >= THRESHOLD ? '松开刷新' : '下拉刷新');
    if (p >= 1) setArrow(180);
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
      show();
      setText('正在刷新');
      setSpin(true);
      try { head.style.transform = 'translateY(56px)'; } catch (e) {}
      post();
      hideSoon(HIDE_DELAY);
    } else {
      hideSoon(0);
    }
  }, { passive: true, capture: true });
})();
''';
