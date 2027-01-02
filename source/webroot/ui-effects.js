/* AutoPurge Pro UI Effects (v5.4.2)
 *
 * Text is application data, never an animation buffer. app.js writes the exact
 * result immediately; decorative motion may only touch opacity/position of
 * separate layers. In particular, never feed an animated number back into
 * MutationObserver or interpolate accounting totals in the DOM.
 */
(function () {
  "use strict";

  var motion = window.matchMedia
    ? window.matchMedia("(prefers-reduced-motion: reduce)")
    : { matches: false };
  var lastFade = typeof WeakMap === "function" ? new WeakMap() : null;

  function moveTabIndicator() {
    var bar = document.querySelector(".tab-bar");
    if (!bar) return;
    var tabs = Array.prototype.slice.call(bar.querySelectorAll(".tab"));
    var i = tabs.findIndex(function (tab) { return tab.classList.contains("active"); });
    bar.style.setProperty("--tab-i", String(Math.max(0, i)));
  }

  /* 底栏指示条手势：按住放大 -> 左右滑动跟手 -> 松手回到目标标签并恢复原大小。
   * 只写 --tab-shift / --tab-scale 两个变量，位置与过渡都由 CSS 负责。 */
  function initTabDrag(bar) {
    if (!bar || !window.PointerEvent) return;
    var down = false, moved = false, pointerId = null, suppressClick = false, geo = null, from = 0;

    function tabList() {
      return Array.prototype.slice.call(bar.querySelectorAll(".tab"));
    }

    function measure() {
      var list = tabList();
      if (!list.length) return null;
      var r0 = list[0].getBoundingClientRect();
      var rLast = list[list.length - 1].getBoundingClientRect();
      if (!r0.width) return null;
      return {
        list: list,
        first: r0.left + r0.width / 2,
        last: rLast.left + r0.width / 2,
        stride: list.length > 1 ? (rLast.left - r0.left) / (list.length - 1) : r0.width
      };
    }

    function setVars(shiftPx, scale) {
      bar.style.setProperty("--tab-shift", shiftPx.toFixed(2) + "px");
      bar.style.setProperty("--tab-scale", String(scale));
    }

    function clearVars() {
      bar.classList.remove("pressing");
      bar.classList.remove("dragging");
      setVars(0, 1);
    }

    function clampX(x) {
      return Math.max(geo.first, Math.min(geo.last, x));
    }

    function indexAt(x) {
      var idx = Math.round((x - geo.first) / geo.stride);
      return Math.max(0, Math.min(geo.list.length - 1, idx));
    }

    bar.addEventListener("pointerdown", function (e) {
      if (e.button !== undefined && e.button !== 0) return;
      geo = measure();
      if (!geo) return;
      var tabs = geo.list;
      from = 0;
      for (var i = 0; i < tabs.length; i++) {
        if (tabs[i].classList.contains("active")) { from = i; break; }
      }
      down = true; moved = false; pointerId = e.pointerId;
      bar.classList.remove("dragging");
      bar.classList.add("pressing");
      setVars(0, 1.16);
      try { bar.setPointerCapture(e.pointerId); } catch (_) {}
    });

    bar.addEventListener("pointermove", function (e) {
      if (!down || e.pointerId !== pointerId) return;
      var x = clampX(e.clientX);
      var base = geo.first + from * geo.stride;
      if (!moved) {
        // 与按下点有几像素偏差才算拖动，避免轻微抖动就丢掉过渡
        if (Math.abs(x - base) < 2) return;
        moved = true;
        bar.classList.remove("pressing");
        bar.classList.add("dragging");
      }
      setVars(x - base, 1.16);
    });

    function finish(e, cancelled) {
      if (!down || (e.pointerId !== undefined && e.pointerId !== pointerId)) return;
      down = false; pointerId = null;
      var idx = null;
      if (!cancelled && geo) idx = indexAt(clampX(e.clientX));
      clearVars();
      if (!cancelled && idx !== null && idx !== from) {
        suppressClick = true;
        var tab = geo.list[idx];
        var id = tab && tab.id ? tab.id.replace(/^tab-/, "") : "";
        if (id && typeof window.switchPage === "function") window.switchPage(id);
        setTimeout(function () { suppressClick = false; }, 300);
      }
    }

    bar.addEventListener("pointerup", function (e) { finish(e, false); });
    bar.addEventListener("pointercancel", function (e) { finish(e, true); });
    // 拖动到另一个标签后由这里切换页面，拦掉随后那次 click，避免再切回原标签
    bar.addEventListener("click", function (e) {
      if (!suppressClick) return;
      suppressClick = false;
      e.preventDefault();
      e.stopPropagation();
    }, true);
  }

  function initTabs() {
    var bar = document.querySelector(".tab-bar");
    if (!bar) return;
    moveTabIndicator();
    initTabDrag(bar);
    if (typeof MutationObserver === "function") {
      // switchPage() updates the active classes; CSS owns the indicator motion.
      new MutationObserver(moveTabIndicator).observe(bar, {
        subtree: true,
        attributes: true,
        attributeFilter: ["class"]
      });
    }
  }

  function emphasize(el) {
    if (motion.matches || !lastFade || !el || typeof el.animate !== "function") return;
    var previous = lastFade.get(el);
    if (previous) previous.cancel();
    // A short fade draws attention to the new value without changing its text,
    // width or layout. The final text is already present when this starts.
    var fade = el.animate(
      [{ opacity: 0.55 }, { opacity: 1 }],
      { duration: 140, easing: "ease-out" }
    );
    lastFade.set(el, fade);
  }

  function initMetricFades() {
    if (typeof MutationObserver !== "function") return;
    var shown = typeof WeakMap === "function" ? new WeakMap() : null;
    document.querySelectorAll("#page-overview .metric-value").forEach(function (el) {
      if (shown) shown.set(el, el.textContent || "");
      // Observe only text replacements made by app.js. This callback never
      // writes to the observed elements, so it cannot trigger itself.
      new MutationObserver(function () {
        var next = el.textContent || "";
        if (shown) {
          if (shown.get(el) === next) return;
          shown.set(el, next);
        }
        emphasize(el);
      }).observe(el, { childList: true });
    });
  }

  function init() {
    initTabs();
    initMetricFades();
  }

  if (document.readyState === "loading") {
    document.addEventListener("DOMContentLoaded", init);
  } else {
    init();
  }
})();
