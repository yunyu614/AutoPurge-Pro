/* AutoPurge Pro UI Effects (v5.3.0) */
(function () {
  var reduced = window.matchMedia && window.matchMedia("(prefers-reduced-motion: reduce)").matches;
  var rafMap = new WeakMap();

  function parseValue(txt) {
    var m = String(txt || "").trim().match(/^([0-9]+(?:\.[0-9]+)?)\s*(.*)$/);
    if (!m) return null;
    var num = parseFloat(m[1]);
    if (!isFinite(num)) return null;
    var dec = (m[1].split(".")[1] || "").length;
    return { num: num, unit: m[2] || "", dec: dec };
  }

  function animateMetric(el, prevText, nextText) {
    if (reduced) return;
    var a = parseValue(prevText);
    var b = parseValue(nextText);
    if (!a || !b || a.unit !== b.unit || a.num === b.num) return;
    var oldRaf = rafMap.get(el);
    if (oldRaf) cancelAnimationFrame(oldRaf);
    var start = performance.now();
    var dur = 360;
    function step(now) {
      var p = Math.min(1, (now - start) / dur);
      var eased = 1 - Math.pow(1 - p, 3);
      var cur = a.num + (b.num - a.num) * eased;
      el.textContent = cur.toFixed(b.dec) + (b.unit ? " " + b.unit : "");
      if (p < 1) {
        rafMap.set(el, requestAnimationFrame(step));
      } else {
        el.textContent = nextText;
        rafMap.delete(el);
      }
    }
    rafMap.set(el, requestAnimationFrame(step));
  }

  document.addEventListener("DOMContentLoaded", function () {
    document.querySelectorAll(".metric-value").forEach(function (el) {
      el.setAttribute("data-ap-shown", el.textContent || "");
      var obs = new MutationObserver(function () {
        var next = el.textContent || "";
        var prev = el.getAttribute("data-ap-shown") || "";
        if (next === prev) return;
        el.setAttribute("data-ap-shown", next);
        animateMetric(el, prev, next);
      });
      obs.observe(el, { childList: true, characterData: true, subtree: true });
    });
  });
})();
