/// 网页侧「长按链接 / 图片」判定脚本（0.7.10）。
///
/// **刻意独立成文件，不并进 `kClickSniffJs`**：`tool/verify_click_sniff.dart` 把
/// 那支脚本里 `preventDefault` 的出现次数钉死为 3，并进去就得改断言——
/// 护栏一旦松动，下一次就没人记得为什么是 3。
///
/// 行为边界来自第 0 步真机探针（`docs/SPECS/v0.7.10-long-press-probe.md`）：
/// - 长按**链接 / 图片**：系统本来就没有菜单，可以放心接管；
/// - 长按**文字**：系统菜单（复制 / 全选 / 网页搜索）与选择手柄都依赖
///   `contextmenu` 的默认行为，**必须放行**，否则「长按选中文字」被弄坏。
///
/// 因此 `contextmenu` 里先判目标是不是 `a[href]` / `img`（含其后代），
/// 不是就什么都不做；命中才 `preventDefault()` 并通过 `ClickChannel` 上报
/// `t: 'longpress'`。上报走既有通道，与 0.6.0 的 `blank` / `attach` 同一套前向兼容。
const String kLongPressJs = r'''
(function () {
  if (window.__ssLongPressInjected) return;
  window.__ssLongPressInjected = true;

  var HOLD_MS = 500;
  var MOVE_LIMIT = 10;
  var timer = null, sx = 0, sy = 0, target = null;

  function absolute(u) {
    try { return new URL(u, location.href).href; } catch (e) { return ''; }
  }

  // 只认 a[href] 与 img；后代节点（<a> 里的 <span>、<img> 外包的 <picture>）
  // 用 closest 往上找。命中不了就返回 null，调用方放行默认行为。
  function hitOf(node) {
    try {
      if (!node || !node.closest) return null;
      var a = node.closest('a[href]');
      if (a) {
        var href = absolute(a.getAttribute('href') || '');
        if (href.indexOf('http') !== 0) return null;
        return { kind: 'link', url: href, text: (a.innerText || a.textContent || '') };
      }
      var img = node.closest('img');
      if (img) {
        var src = absolute(img.currentSrc || img.getAttribute('src') || '');
        if (src.indexOf('http') !== 0) return null;
        return { kind: 'image', url: src, text: (img.getAttribute('alt') || '') };
      }
    } catch (e) {}
    return null;
  }

  function report(hit) {
    try {
      ClickChannel.postMessage(JSON.stringify({
        t: 'longpress',
        kind: hit.kind,
        url: hit.url,
        text: String(hit.text || '').slice(0, 80),
        page: location.href
      }));
    } catch (e) {}
  }

  function clear() {
    if (timer) { clearTimeout(timer); timer = null; }
    target = null;
  }

  // 已经在 <video> 里的不归本脚本管：video_float_js 的浮标优先。
  function insideVideo(node) {
    try {
      if (!node || !node.closest) return false;
      return !!node.closest('video');
    } catch (e) { return false; }
  }

  document.addEventListener('touchstart', function (e) {
    clear();
    if (!e.touches || !e.touches.length) return;
    var node = e.target;
    if (insideVideo(node)) return;
    var hit = hitOf(node);
    if (!hit) return;
    sx = e.touches[0].clientX;
    sy = e.touches[0].clientY;
    target = hit;
    timer = setTimeout(function () {
      var h = target;
      timer = null;
      target = null;
      if (h) {
        try {
          if (typeof window.__ssTakeoverCancel === 'function') {
            window.__ssTakeoverCancel('long-press');
          }
        } catch (e) {}
        report(h);
      }
    }, HOLD_MS);
  }, true);

  document.addEventListener('touchmove', function (e) {
    if (!timer || !e.touches || !e.touches.length) return;
    if (Math.abs(e.touches[0].clientX - sx) > MOVE_LIMIT ||
        Math.abs(e.touches[0].clientY - sy) > MOVE_LIMIT) {
      clear();
    }
  }, true);

  document.addEventListener('touchend', clear, true);
  document.addEventListener('touchcancel', clear, true);

  // 只有命中 a[href] / img 才阻止默认行为；文字必须留给原生选择。
  document.addEventListener('contextmenu', function (e) {
    try {
      if (insideVideo(e.target)) return;
      if (!hitOf(e.target)) return;
      e.preventDefault();
    } catch (err) {}
  }, true);
})();
''';
