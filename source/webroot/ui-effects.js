/* AutoPurge Pro 界面动效
 * 只负责观感：标签指示条、首页数字滚动、按压反馈和加载提示。
 * 不参与任何清理逻辑；系统开启“减少动画”时只保留标签指示条。
 */
(function () {
  "use strict";

  var reduced = window.matchMedia && window.matchMedia("(prefers-reduced-motion: reduce)").matches;

  /* ---------- 标签指示条：跟随当前标签滑动 ---------- */
  var tab_bar = document.querySelector(".tab-bar");
  function syncTabIndicator() {
    if (!tab_bar) return;
    var tabs = tab_bar.querySelectorAll(".tab");
    for (var i = 0; i < tabs.length; i++) {
      if (tabs[i].classList.contains("active")) {
        tab_bar.style.setProperty("--tab-i", String(i));
        return;
      }
    }
  }
  if (tab_bar) {
    new MutationObserver(syncTabIndicator).observe(tab_bar, { attributes: true, subtree: true, attributeFilter: ["class"] });
    syncTabIndicator();
  }

  /* 切换页面后回到顶部，避免沿用在上一页的滚动位置 */
  if (typeof window.switchPage === "function") {
    var switch_page = window.switchPage;
    window.switchPage = function () {
      var result = switch_page.apply(this, arguments);
      window.scrollTo(0, 0);
      return result;
    };
  }

  if (reduced) return;

  /* ---------- 首页数字滚动 ---------- */
  function parseNumber(text) {
    var match = String(text).replace(/,/g, "").match(/-?\d+(\.\d+)?/);
    return match ? parseFloat(match[0]) : null;
  }

  function countUp(el, target) {
    var to = parseNumber(target);
    var from = parseNumber(el.getAttribute("data-ap-shown") || "") || 0;
    if (to === null || from === to) return;
    var decimals = (target.match(/\d+\.(\d+)/) || ["", ""])[1].length;
    var useComma = target.indexOf(",") >= 0;
    var started = performance.now();
    var duration = 900;
    el.setAttribute("data-ap-animating", "1");
    function frame(now) {
      var p = Math.min(1, (now - started) / duration);
      var eased = 1 - Math.pow(1 - p, 3);
      var value = (from + (to - from) * eased).toFixed(decimals);
      if (useComma) value = Number(value).toLocaleString("en-US");
      el.textContent = target.replace(/-?[\d,]+(\.\d+)?/, value);
      if (p < 1) {
        requestAnimationFrame(frame);
      } else {
        el.textContent = target;
        el.removeAttribute("data-ap-animating");
      }
    }
    requestAnimationFrame(frame);
  }

  var metrics = ["ovFiles", "ovDirs", "ovFreed"].map(function (id) { return document.getElementById(id); })
    .filter(function (el) { return el; });
  if (metrics.length) {
    var metricObserver = new MutationObserver(function (records) {
      records.forEach(function (record) {
        var el = record.target;
        var target = el.textContent;
        if (el.hasAttribute("data-ap-animating") || target === el.getAttribute("data-ap-shown")) return;
        el.setAttribute("data-ap-shown", target);
        countUp(el, target);
      });
    });
    metrics.forEach(function (el) {
      el.setAttribute("data-ap-shown", el.textContent);
      metricObserver.observe(el, { childList: true });
    });
  }

  /* ---------- 按压反馈：波纹 ---------- */
  document.addEventListener("pointerdown", function (event) {
    var host = event.target.closest && event.target.closest(".btn, .tab, .seg-btn, .mine-shortcut, .mine-link");
    if (!host || host.disabled || !event.clientX && !event.clientY) return;
    var rect = host.getBoundingClientRect();
    var x = event.clientX - rect.left;
    var y = event.clientY - rect.top;
    var size = Math.max(rect.width, rect.height) * 2.2;
    var ripple = document.createElement("span");
    ripple.className = "ripple";
    ripple.style.cssText = "width:" + size + "px;height:" + size + "px;left:" + (x - size / 2) + "px;top:" + (y - size / 2) + "px";
    host.appendChild(ripple);
    setTimeout(function () { if (ripple.parentNode) ripple.parentNode.removeChild(ripple); }, 700);
  }, { passive: true });

  /* ---------- 扫描和统计时的加载提示 ---------- */
  var loadingWords = ["扫描中", "统计中", "读取中", "加载中", "正在扫描", "正在分析", "正在按", "扫描应用缓存", "扫描系统垃圾", "检查卸载残留"];
  function markLoading(el) {
    var text = el.textContent || "";
    var loading = loadingWords.some(function (word) { return text.indexOf(word) >= 0; });
    el.classList.toggle("is-loading", loading);
  }
  /* 只标记“变化记录里出现的那一个”提示元素，不再每次变化都 querySelectorAll 整个页面；
   * 界面代码都是用 textContent / innerHTML 整体替换内容，只听 childList 就够了。 */
  function isHintNode(node) {
    return node && node.nodeType === 1 && node.classList && (node.classList.contains("empty") || node.classList.contains("scan-hint"));
  }

  var pendingHints = [];
  var hintFrame = 0;
  function flushHints() {
    hintFrame = 0;
    var list = pendingHints;
    pendingHints = [];
    for (var i = 0; i < list.length; i++) {
      var el = list[i];
      if (el.isConnected) markLoading(el);
    }
  }

  var loadingObserver = new MutationObserver(function (records) {
    for (var i = 0; i < records.length; i++) {
      var record = records[i];
      // 波纹是自己插入的 span，和提示文字无关
      if (record.target.classList && record.target.classList.contains("ripple")) continue;
      if (isHintNode(record.target)) {
        pendingHints.push(record.target);
        continue;
      }
      for (var j = 0; j < record.addedNodes.length; j++) {
        if (isHintNode(record.addedNodes[j])) pendingHints.push(record.addedNodes[j]);
      }
    }
    if (pendingHints.length && !hintFrame) hintFrame = requestAnimationFrame(flushHints);
  });
  /* 监听范围从 body 缩到页面内容区；底栏、顶栏、弹出提示的变化都不再触发回调 */
  var contentRoot = document.querySelector(".page-wrap") || document.body;
  loadingObserver.observe(contentRoot, { childList: true, subtree: true });
  document.querySelectorAll(".empty, .scan-hint").forEach(markLoading);
})();
