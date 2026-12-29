(function () {
  try {
    var p = JSON.parse(localStorage.getItem('autopurge_pro_ui_v600') || localStorage.getItem('autopurge_pro_ui_v500') || '{}');
    var t = p.theme || 'auto';
    if (t === 'auto') {
      var dark = window.matchMedia && window.matchMedia('(prefers-color-scheme: dark)').matches;
      document.documentElement.dataset.theme = dark ? 'dark' : 'light';
    } else {
      document.documentElement.dataset.theme = t;
    }
    document.documentElement.dataset.palette = p.palette || 'blue';
  } catch (_) {
    document.documentElement.dataset.theme = 'light';
  }
})();
