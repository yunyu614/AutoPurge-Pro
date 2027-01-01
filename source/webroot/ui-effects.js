/* AutoPurge Pro UI Effects (v5.4.1)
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

  function initTabs() {
    var bar = document.querySelector(".tab-bar");
    if (!bar) return;
    moveTabIndicator();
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
