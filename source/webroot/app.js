/* AutoPurge Pro 界面控制器
 * 数据全部来自后台 JSON；本地只做选择状态与渲染。
 */

const SHELL = "/system/bin/sh";
const CMD_PREFIX = "export PATH=/system/bin:/system/xbin:/data/adb/ksu/bin:/data/adb/ap/bin:/data/adb/magisk:$PATH; ";

let MODDIR = "/data/adb/modules/Clear_Rubbish";
let CTL_SCRIPT = `${MODDIR}/bin/autopurge_ctl.sh`;
const CONFIG_DIR = "/data/media/0/Android/Clear/清理垃圾";

const FILES = {
  blacklist: `${CONFIG_DIR}/名单配置/黑名单.conf`,
  whitelist: `${CONFIG_DIR}/名单配置/白名单.conf`,
  mtlist: `${CONFIG_DIR}/名单配置/MT.conf`,
  main_conf: `${CONFIG_DIR}/配置.conf`,
  timing_conf: `${CONFIG_DIR}/自定义定时设置/定时设置.conf`,
  timing_sh: `${CONFIG_DIR}/自定义定时设置/Timing_Settings.sh`,
    clear_log: `${CONFIG_DIR}/Clear.log`,
  history_log: `${CONFIG_DIR}/History_Files.log`,
};

const PAGE_SIZE = 50;

const APP_NAMES = {
  "com.tencent.mm": "微信", "com.tencent.mobileqq": "QQ", "com.tencent.tim": "TIM",
  "com.eg.android.AlipayGphone": "支付宝", "com.taobao.taobao": "淘宝", "com.tmall.wireless": "天猫",
  "com.jingdong.app.mall": "京东", "com.xunmeng.pinduoduo": "拼多多",
  "com.ss.android.ugc.aweme": "抖音", "com.ss.android.ugc.aweme.lite": "抖音极速版",
  "com.smile.gifmaker": "快手", "tv.danmaku.bili": "哔哩哔哩", "com.zhihu.android": "知乎",
  "com.sina.weibo": "微博", "com.netease.cloudmusic": "网易云音乐", "com.tencent.qqmusic": "QQ音乐",
  "com.kugou.android": "酷狗音乐", "com.ximalaya.ting.android": "喜马拉雅",
  "com.google.android.youtube": "YouTube", "org.telegram.messenger": "Telegram",
  "com.whatsapp": "WhatsApp", "com.instagram.android": "Instagram", "com.facebook.katana": "Facebook",
  "com.twitter.android": "X", "com.quark.browser": "夸克", "com.UCMobile": "UC浏览器",
  "com.android.chrome": "Chrome", "com.hpbr.bosszhipin": "BOSS直聘", "com.job.android": "智联招聘",
  "com.linkedin.android": "LinkedIn", "com.alibaba.android.rimet": "钉钉", "com.tencent.wework": "企业微信",
  "com.tencent.mtt": "QQ浏览器", "com.baidu.searchbox": "百度", "com.baidu.BaiduMap": "百度地图",
  "com.autonavi.minimap": "高德地图", "com.MobileTicket": "12306", "com.achievo.vipshop": "唯品会",
  "com.sankuai.meituan": "美团", "me.ele": "饿了么", "com.dianping.v1": "大众点评",
  "com.ctrip.ctrip": "携程", "com.taobao.trip": "飞猪", "com.sdu.didi.psnger": "滴滴出行",
  "com.xiaomi.market": "应用商店", "com.android.vending": "Play 商店", "com.miui.player": "小米音乐",
  "com.miui.video": "小米视频", "com.miui.gallery": "相册", "com.miui.calculator": "计算器",
  "com.android.settings": "设置", "com.miui.securitycenter": "安全中心", "cn.soulapp.android": "Soul",
  "com.immomo.momo": "陌陌", "com.yuanzhu.dating": "探探", "com.lemon.lv": "剪映",
  "com.ss.android.article.news": "今日头条", "com.ss.android.article.lite": "头条极速版",
  "com.qiyi.video": "爱奇艺", "com.youku.phone": "优酷", "com.tencent.qqlive": "腾讯视频",
  "com.hunantv.imgo.activity": "芒果TV", "com.xingin.xhs": "小红书", "com.dragon.read": "番茄小说",
  "com.qidian.QDReader": "起点读书", "com.duokan.reader": "多看阅读",
  "org.mozilla.firefox": "Firefox", "com.microsoft.emmx": "Edge",
  "com.duckduckgo.mobile.android": "DuckDuckGo", "com.termux": "Termux",
  "io.github.ccch1mneyyy.dsh_app": "DSH", "com.dsh.modrepo": "Omnix",
  "me.weishu.kernelsu": "KernelSU", "com.topjohnwu.magisk": "Magisk",
  "cn.myflv.noactive": "NoActive", "org.frknkrc44.hma_oss": "HMA",
};

const STATE = {
  apps: [],
  cache: [],
  cacheAll: [],
  cacheTotal: 0,
  cacheShown: 0,
  cacheHasMore: false,
  cacheTruncated: false,
  cacheErrors: 0,
  appTotal: 0,
  system: [],
  corpse: [],
  corpseTruncated: false,
  corpseErrors: 0,
  corpsePicked: new Set(),
  selected: new Set(),
  apkItems: [],
  apkPicked: new Set(),
  apkScanIncomplete: false,
  filePicked: new Set(),
  fileScanIncomplete: false,
  fileTopItems: [],
  rules: { type: "blacklist", lines: [] },
  logCategory: "clean",
};

const Bridge = { ready: false, obj: null, moddir: "" };

/* ---------- 桥接 ---------- */
function detectBridge() {
  try {
    if (window.ksu && typeof window.ksu.exec === "function") {
      Bridge.obj = window.ksu; Bridge.ready = true;
      if (window.ksu.info && window.ksu.info.moduleDir) {
        MODDIR = String(window.ksu.info.moduleDir).replace(/\/+$/, "");
        CTL_SCRIPT = `${MODDIR}/bin/autopurge_ctl.sh`;
      }
      return true;
    }
  } catch (_) {}
  try {
    if (window.ap && typeof window.ap.exec === "function") { Bridge.obj = window.ap; Bridge.ready = true; return true; }
  } catch (_) {}
  try {
    if (window.mmrl && window.mmrl.exec) { Bridge.obj = window.mmrl; Bridge.ready = true; return true; }
  } catch (_) {}
  Bridge.ready = false;
  return false;
}

function execDirect(cmd, timeoutMs = 25000) {
  return new Promise((resolve) => {
    if (!Bridge.ready || !Bridge.obj) { resolve({ errno: 127, stdout: "", stderr: "未连接 Root 桥接" }); return; }
    let done = false;
    const cb = "apC" + Date.now() + Math.floor(Math.random() * 999);
    const finish = (r) => { if (done) return; done = true; try { delete window[cb]; } catch (_) {} resolve(r); };
    window[cb] = (e, o, s) => finish({ errno: Number(e || 0), stdout: o || "", stderr: s || "" });
    setTimeout(() => finish({ errno: 124, stdout: "", stderr: "超时" }), timeoutMs);
    try {
      const ret = Bridge.obj.exec(`${CMD_PREFIX}${cmd}`, JSON.stringify({ cwd: "/" }), cb);
      if (typeof ret === "string" && !done) finish({ errno: 0, stdout: ret, stderr: "" });
    } catch (e) {
      finish({ errno: 1, stdout: "", stderr: String(e && e.message ? e.message : e) });
    }
  });
}

function execCmd(cmd, timeoutMs = 15000) {
  return execDirect(cmd, timeoutMs);
}

function parseLoose(text) {
  const raw = String(text || "").trim();
  if (!raw) return null;
  const lines = raw.split(/\r?\n/).filter(Boolean);
  for (let i = lines.length - 1; i >= 0; i--) {
    const l = lines[i].trim();
    if (l.startsWith("{")) { try { return JSON.parse(l); } catch (_) {} }
  }
  const s = raw.indexOf("{"), e = raw.lastIndexOf("}");
  if (s >= 0 && e > s) { try { return JSON.parse(raw.slice(s, e + 1)); } catch (_) {} }
  return null;
}

function sleep(ms) { return new Promise((r) => setTimeout(r, ms)); }

function toast(msg) {
  const b = document.getElementById("toastBox");
  if (!b) return;
  b.textContent = msg; b.classList.add("show");
  clearTimeout(toast._t);
  toast._t = setTimeout(() => b.classList.remove("show"), 2200);
}

/* ---------- 工具 ---------- */
function fmt(bytes) {
  const n = Number(bytes);
  if (!isFinite(n) || n <= 0) return "0 B";
  const u = ["B", "KB", "MB", "GB", "TB"];
  let i = 0, v = n;
  while (v >= 1024 && i < u.length - 1) { v /= 1024; i++; }
  return `${v >= 100 ? v.toFixed(0) : v.toFixed(1)} ${u[i]}`;
}

function esc(s) {
  return String(s ?? "").replace(/[&<>"']/g, (c) => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" }[c]));
}

function appName(pkg) {
  if (APP_NAMES[pkg]) return APP_NAMES[pkg];
  const seg = String(pkg).split(".").filter(Boolean);
  return seg.length >= 2 ? seg[seg.length - 1] : String(pkg);
}

function iconOf(pkg) {
  let h = 0;
  for (let i = 0; i < pkg.length; i++) h = (h * 31 + pkg.charCodeAt(i)) >>> 0;
  const nm = appName(pkg);
  const ch = /[\u4e00-\u9fa5]/.test(nm[0]) ? nm[0] : (nm[0] || "?").toUpperCase();
  return { ch, color: `hsl(${h % 360} 50% 48%)` };
}


/* ---------- 导航 ---------- */
function switchPage(id) {
  const tabForPage = { overview: "overview", clean: "clean", files: "files",
    mine: "mine", rules: "mine", settings: "mine", logs: "mine" };
  document.querySelectorAll(".page").forEach((e) => e.classList.remove("active"));
  document.querySelectorAll(".tab").forEach((e) => e.classList.remove("active"));
  const p = document.getElementById(`page-${id}`);
  const t = document.getElementById("tab-" + (tabForPage[id] || "mine"));
  if (p) p.classList.add("active");
  if (t) t.classList.add("active");
  if (id === "overview") refreshOverview();
  if (id === "rules") loadRuleFile();
  if (id === "settings") loadSchedule();
  if (id === "logs") loadLogs();
}

function openLogs() { switchPage("logs"); }

/* ---------- 概览 ---------- */
let _ovBusy = false, _ovAt = 0;
async function refreshOverview(force) {
  if (!Bridge.ready) return;
  const now = Date.now();
  if (!force && (_ovBusy || now - _ovAt < 3000)) return;
  _ovBusy = true;
  _ovAt = now;
  try { await _refreshOverviewInner(); } finally { _ovBusy = false; }
}

async function _refreshOverviewInner() {
  const r = await execCmd(`${SHELL} "${CTL_SCRIPT}" status`, 10000);
  const d = parseLoose(r.stdout);
  if (!d) { document.getElementById("topStatus").innerHTML = '<i class="dot off"></i><span>读取失败</span>'; return; }
  document.getElementById("topStatus").innerHTML = '<i class="dot on"></i><span>已连接</span>';

  // status 的统计都在 stats 里，之前从顶层读，永远是 undefined → 界面全 0
  const st2 = d.stats || {};
  document.getElementById("ovFiles").textContent = Number(st2.total_files || 0).toLocaleString();
  document.getElementById("ovDirs").textContent = Number(st2.total_dirs || 0).toLocaleString();
  document.getElementById("ovLastFiles").textContent = `上次 ${Number(st2.last_run_files || 0)}`;
  document.getElementById("ovLastDirs").textContent = `上次 ${Number(st2.last_run_dirs || 0)}`;
  document.getElementById("ovFreed").textContent = fmt(Number(st2.observed_space_increase_kb || 0) * 1024);
  document.getElementById("ovRuns").textContent = `执行 ${Number(st2.total_runs || 0)} 次`;
  document.getElementById("ovLastTime").textContent = st2.last_clean_time || "—";

  const s = d.schedule || {};
  document.getElementById("ovSchedule").textContent = s.mode === "interval"
    ? `每 ${s.interval || "?"} ${s.interval_unit || ""}`
    : `每天 ${String(s.t1 ?? 0).padStart(2, "0")}:${String(s.m1 ?? 0).padStart(2, "0")}`;

  const dm = d.daemons || {};
  setDot("chipMain", dm.main_control);
  setDot("chipCron", dm.crond || dm.interval);
  setDot("chipSmart", dm.smart_clear);
  setDot("chipLog", dm.log_clear);

  const st = d.storage || {};
  const used = Number(st.used_kb || 0) * 1024;
  const total = Number(st.total_kb || 0) * 1024;
  const avail = Number(st.avail_kb || 0) * 1024;
  if (total > 0) {
    const pct = Math.min(100, (used / total) * 100);
    document.getElementById("ovBar").style.width = `${pct.toFixed(1)}%`;
    document.getElementById("ovPct").textContent = `已用 ${pct.toFixed(0)}%`;
    document.getElementById("ovUsed").textContent = `已用 ${fmt(used)}`;
    document.getElementById("ovFree").textContent = `可用 ${fmt(avail)}`;
  }

  const cfg = d.config || {};
  const set = (id, k) => { const el = document.getElementById(id); if (el && k in cfg) el.checked = cfg[k] === true; };
  set("swMaster", "master_switch"); set("swBlackClean", "blacklist_cleaning");
  set("swMtClean", "mt_cleaning"); set("swLogClean", "log_cleaning");
  set("swModResidue", "module_residue_cleaning"); set("swApkClean", "apk_cleaning");
  set("swTimed", "timed_cleaning");
  const on = cfg.master_switch === true;
  const el = document.getElementById("autoState");
  if (el) el.textContent = on ? "全部自动任务已启用" : "已关闭，不会自动清理";
  const subKeys = ["blacklist_cleaning","mt_cleaning","log_cleaning","module_residue_cleaning","apk_cleaning","timed_cleaning"];
  const enabled = subKeys.filter((k) => cfg[k] === true).length;
  const ts = document.getElementById("taskState");
  if (ts) ts.textContent = `${enabled}/6 已开`;
  document.getElementById("ovTitle").textContent = on ? "自动清理已开启" : "自动清理已关闭";
}

function setDot(id, on) {
  const el = document.getElementById(id);
  if (!el) return;
  const dot = el.querySelector(".dot");
  if (dot) dot.className = "dot " + (on ? "on" : "off");
}

/* ---------- 扫描 ---------- */
async function runScan() {
  const btn = document.getElementById("btnScan"), hint = document.getElementById("scanHint");
  if (!Bridge.ready) { toast("未连接 Root 桥接"); return; }
  btn.disabled = true;
  try {
    hint.textContent = "扫描应用缓存…";
    await resetCacheList();

    hint.textContent = "扫描系统垃圾…";
    const sys = await scanCmd("system");
    STATE.system = ((sys && sys.items) || []);
    renderSystemList();

    hint.textContent = "检查卸载残留…";
    const corpse = await scanCmd("corpse");
    STATE.corpse = (corpse && corpse.candidates) || [];
    STATE.corpseTruncated = corpse && corpse.truncated === true;
    STATE.corpseErrors = Number(corpse && corpse.errors || 0);
    // 默认一个都不勾：残留里可能有游戏预下载，删了要重下几十 GB
    STATE.corpsePicked = new Set();
    renderCorpseList();

    const apps = await scanCmd("apps --count");
    STATE.appTotal = (apps && apps.count) || 0;
    const withCache = STATE.cacheMatched || 0;
    hint.textContent = `扫描完成 · 共 ${STATE.appTotal} 个应用，${withCache} 个有缓存${STATE.corpseErrors ? ` · 卸载残留读取异常 ${STATE.corpseErrors} 处` : ""}${STATE.corpseTruncated ? " · 残留扫描不完整" : ""} · ${new Date().toLocaleTimeString()}`;
    renderCacheList();
  } catch (e) {
    hint.textContent = `扫描失败：${String(e && e.message ? e.message : e).slice(0, 80)}`;
  } finally {
    btn.disabled = false;
  }
}

async function scanCmd(arg, timeoutMs = 90000) {
  const r = await execCmd(`${SHELL} "${CTL_SCRIPT}" scan ${arg}`, timeoutMs);
  const d = parseLoose(r.stdout);
  if (r.errno !== 0 || !d || d.ok === false) {
    const detail = String(r.stderr || r.stdout || (d && d.error) || "").trim().slice(0, 180);
    throw new Error(`scan ${arg} errno=${r.errno}${detail ? " · " + detail : ""}`);
  }
  return d;
}
/* ---------- 安装包发现与手动删除 ---------- */
function isSelectableApk(path) {
  const p = String(path || "");
  const roots = ["/sdcard/", "/storage/emulated/0/", "/data/media/0/"];
  if (!roots.some((root) => p.startsWith(root)) || p.includes("/../") || p.includes("/..")) return false;
  if (["/Android", "/DCIM", "/Pictures", "/Movies", "/Documents"].some((part) => p.includes(part))) return false;
  return /\.(apk|xapk|apks|apkm)$/i.test(p);
}

function renderApkList() {
  const box = document.getElementById("apkList");
  const btn = document.getElementById("btnDeleteApks");
  const count = document.getElementById("apkPickedCount");
  if (!box) return;
  const items = STATE.apkItems || [];
  box.innerHTML = items.map((x, i) => {
    const path = String(x.path || "");
    const selectable = !STATE.apkScanIncomplete && isSelectableApk(path);
    const checked = STATE.apkPicked.has(path);
    return '<div class="row-item apk-pick-row">' +
      (selectable ? '<label class="app-check"><input type="checkbox" ' + (checked ? "checked" : "") +
        ' onchange="toggleApkPick(' + i + ', this.checked)" /></label>' :
        '<span class="file-lock" title="扫描不完整或路径受保护，暂不可选择">🔒</span>') +
      '<div class="row-text"><h4>' + esc(x.name || path.split("/").pop()) + '</h4><p>' + esc(path) +
      '</p><p>' + (x.zip_header_valid ? "ZIP 文件头正常（非签名验证）" : "ZIP 文件头异常或无法读取，删除前请核对") +
      '</p></div><strong>' + fmt(x.size || 0) + '</strong></div>';
  }).join("") || '<div class="empty">未发现 APK / XAPK / APKS / APKM</div>';
  if (btn) btn.disabled = STATE.apkPicked.size === 0 || STATE.apkScanIncomplete;
  if (count) count.textContent = STATE.apkPicked.size ? "已选 " + STATE.apkPicked.size + " 项" : "未选择";
}

function toggleApkPick(index, on) {
  const item = (STATE.apkItems || [])[index];
  if (STATE.apkScanIncomplete || !item || !isSelectableApk(item.path)) return;
  if (on) STATE.apkPicked.add(item.path); else STATE.apkPicked.delete(item.path);
  renderApkList();
}

function selectAllApks(on) {
  if (STATE.apkScanIncomplete) { toast("扫描不完整或存在读取异常，暂不可选择删除"); return; }
  if (on) (STATE.apkItems || []).forEach((x) => {
    if (isSelectableApk(x.path)) STATE.apkPicked.add(x.path);
  });
  else STATE.apkPicked.clear();
  renderApkList();
}

async function scanApks() {
  const btn = document.getElementById("btnScanApks");
  const hint = document.getElementById("apkScanHint");
  const box = document.getElementById("apkList");
  if (!Bridge.ready) { toast("未连接 Root"); return; }
  btn.disabled = true;
  STATE.apkItems = [];
  STATE.apkPicked = new Set();
  STATE.apkScanIncomplete = true;
  renderApkList();
  hint.textContent = "正在扫描共享存储中的安装包…";
  box.innerHTML = '<div class="empty">扫描中…</div>';
  try {
    const d = await scanCmd("apk /sdcard 500");
    STATE.apkItems = Array.isArray(d.items) ? d.items : [];
    const errors = Number(d.errors || 0);
    const budgetLimited = d.scan_truncated === true;
    const listLimited = Number(d.total || 0) > STATE.apkItems.length;
    STATE.apkScanIncomplete = budgetLimited || errors > 0;
    const valid = STATE.apkItems.filter((x) => x.zip_header_valid === true).length;
    hint.textContent = "发现 " + Number(d.total || 0) + " 个安装包；ZIP 文件头正常 " + valid + " 个" +
      (budgetLimited ? "；扫描达到安全上限，结果不完整，已禁用删除" : "") +
      (listLimited ? "；当前展示前 " + STATE.apkItems.length + " 项" : "") +
      (errors ? "；读取异常 " + errors + " 处，已禁用删除" : "");
    renderApkList();
  } catch (e) {
    STATE.apkItems = [];
    STATE.apkPicked = new Set();
    STATE.apkScanIncomplete = true;
    hint.textContent = "扫描失败：" + String(e.message || e).slice(0, 100);
    box.innerHTML = '<div class="empty">暂时无法读取安装包列表</div>';
    renderApkList();
  } finally {
    btn.disabled = false;
  }
}

async function deleteSelectedApks() {
  const paths = [...STATE.apkPicked];
  if (STATE.apkScanIncomplete) { toast("安装包扫描不完整或存在读取异常，已阻止删除；请重新扫描"); return; }
  if (!paths.length) { toast("请先勾选要删除的安装包"); return; }
  if (!paths.every(isSelectableApk)) { toast("选择中包含不允许删除的路径"); return; }
  if (!confirm("永久删除已选中的 " + paths.length + " 个安装包？此操作不可撤销，请确认不是仍需保留的安装文件。")) return;
  const btn = document.getElementById("btnDeleteApks");
  if (btn) btn.disabled = true;
  try {
    const job = await runCleaner(paths);
    toast("已提交安装包删除任务，正在等待结果");
    const result = await waitCleanerResult(job.out);
    if (result && result.ok === true) {
      toast((Number(result.failed || 0) || Number(result.rejected || 0) ? "部分完成" : "删除完成") +
        "：已删除 " + Number(result.deleted || 0) + " 项 · 失败 " + Number(result.failed || 0) +
        " 项 · 安全拦截 " + Number(result.rejected || 0) + " 项 · 释放 " + fmt(result.freed_size || 0));
      STATE.apkPicked = new Set();
      await scanApks();
    } else {
      toast("删除结果暂不可用，请稍后重新扫描确认");
      STATE.apkPicked = new Set();
      renderApkList();
    }
  } catch (e) {
    toast("安装包删除失败：" + String(e.message || e).slice(0, 70));
  } finally {
    if (btn) btn.disabled = STATE.apkPicked.size === 0 || STATE.apkScanIncomplete;
  }
}

/* ---------- 文件空间分析（只读） ---------- */
function isSelectableStorageFile(path) {
  const p = String(path || "");
  const inShared = p.startsWith("/sdcard/") || p.startsWith("/storage/emulated/0/") || p.startsWith("/data/media/0/");
  if (!inShared || p.includes("/../") || p.includes("/..")) return false;
  return !["/DCIM", "/Pictures", "/Movies", "/Documents", "/Android"]
    .some((segment) => p.includes(segment));
}

async function scanFiles() {
  const btn = document.getElementById("btnScanFiles");
  const hint = document.getElementById("fileScanHint");
  if (!Bridge.ready) { toast("未连接 Root"); return; }
  btn.disabled = true;
  STATE.fileScanIncomplete = true; // 扫描期间及失败时均禁止沿用旧结果删除
  STATE.filePicked = new Set();
  STATE.fileTopItems = [];
  document.getElementById("fileTopList").textContent = "扫描中…";
  const deleteBtn = document.getElementById("btnDeleteFiles");
  if (deleteBtn) deleteBtn.disabled = true;
  hint.textContent = "正在分析共享存储…";
  try {
    const d = await scanCmd("storage /sdcard");
    document.getElementById("fileCount").textContent = Number(d.files || 0).toLocaleString();
    document.getElementById("fileBytes").textContent = fmt(d.total_bytes || 0);
    const top = d.top_files || [];
    STATE.fileTopItems = top;
    STATE.filePicked = new Set();
    STATE.fileScanIncomplete = d.truncated === true || Number(d.errors || 0) > 0;
    const deleteBtn = document.getElementById("btnDeleteFiles");
    if (deleteBtn) deleteBtn.disabled = true;
    document.getElementById("fileTopCount").textContent = top.length;
    const typeNames = { image: "图片", video: "视频", audio: "音频", archive: "压缩包",
      apk: "安装包", doc: "文档", other: "其他", unknown: "未知" };
    document.getElementById("fileTypes").innerHTML = (d.types || []).map((x) =>
      '<div class="row-item"><div class="row-text"><h4>' + esc(typeNames[x.type] || x.type) +
      '</h4><p>' + Number(x.files || 0).toLocaleString() + ' 个文件</p></div><strong>' +
      fmt(x.bytes || 0) + '</strong></div>').join("") || '<div class="empty">没有可统计的文件</div>';
    document.getElementById("fileTopList").innerHTML = top.map((x, i) => {
      const path = String(x.path || "");
      const selectable = isSelectableStorageFile(path);
      return '<div class="row-item file-pick-row">' +
        (selectable ? '<label class="app-check"><input type="checkbox" ' + (STATE.fileScanIncomplete ? "disabled" : "") + ' onchange="toggleFilePick(' + i + ', this.checked)" /></label>' :
          '<span class="file-lock" title="该位置受保护，仅供查看">🔒</span>') +
        '<div class="row-text"><h4>' + esc(String(x.path).split("/").pop()) +
        '</h4><p>' + esc(x.path) + (selectable ? '' : ' · 只读保护') +
        '</p></div><strong>' + fmt(x.size || 0) + '</strong></div>';
    }).join("") || '<div class="empty">没有大文件记录</div>';
    const partial = d.truncated === true;
    const errors = Number(d.errors || 0);
    hint.textContent = (partial ? "已达到扫描上限，以下为部分结果 · " : "扫描完成 · ") +
      Number(d.files || 0).toLocaleString() + " 个文件 · 总占用 " + fmt(d.total_bytes || 0) +
      (d.scanned_entries ? " · 检查 " + Number(d.scanned_entries).toLocaleString() + " 项" : "") +
      (errors ? " · 跳过/读取失败 " + errors + " 处" : "");
  } catch (e) {
    hint.textContent = "扫描失败：" + String(e.message || e).slice(0, 100);
  } finally {
    btn.disabled = false;
  }
}


/* 共享存储大文件：只允许明确勾选未受保护目录中的普通文件。 */
function toggleFilePick(index, on) {
  const item = (STATE.fileTopItems || [])[index];
  if (STATE.fileScanIncomplete || !item || !isSelectableStorageFile(item.path)) return;
  if (on) STATE.filePicked.add(item.path); else STATE.filePicked.delete(item.path);
  const btn = document.getElementById("btnDeleteFiles");
  if (btn) btn.disabled = STATE.filePicked.size === 0;
}

async function deleteSelectedFiles() {
  const paths = [...STATE.filePicked];
  if (STATE.fileScanIncomplete) { toast("文件扫描不完整或存在读取异常，已阻止删除；请重新扫描并确认完整结果"); return; }
  if (!paths.length) { toast("请先勾选允许手动删除的文件"); return; }
  if (!confirm(`永久删除已选中的 ${paths.length} 个文件？此操作不可撤销。`)) return;
  const btn = document.getElementById("btnDeleteFiles");
  if (btn) btn.disabled = true;
  try {
    const job = await runCleaner(paths);
    toast("已提交删除任务，正在等待结果");
    const result = await waitCleanerResult(job.out);
    if (result && result.ok === true) {
      const deleted = Number(result.deleted || 0);
      const failed = Number(result.failed || 0);
      const rejected = Number(result.rejected || 0);
      const status = failed || rejected ? "部分完成" : "删除完成";
      toast(`${status}：已删除 ${deleted} 项 · 失败 ${failed} 项 · 安全拦截 ${rejected} 项 · 释放 ${fmt(result.freed_size || 0)}`);
      STATE.filePicked = new Set();
      await scanFiles();
    } else toast("删除未完成，请查看扫描结果与日志");
  } catch (e) { toast(`删除失败：${String(e.message || e).slice(0, 80)}`); }
  finally { if (btn) btn.disabled = STATE.filePicked.size === 0; }
}
/* ---------- 重复文件识别（只读，不提供批量删除） ---------- */
async function scanDuplicates() {
  const btn = document.getElementById("btnScanDuplicates");
  const hint = document.getElementById("duplicateScanHint");
  const box = document.getElementById("duplicateList");
  if (!Bridge.ready) { toast("未连接 Root"); return; }
  btn.disabled = true;
  hint.textContent = "正在按文件大小筛选，再对候选文件计算哈希并逐字节核验…";
  box.innerHTML = '<div class="empty">扫描中…</div>';
  try {
    const d = await scanCmd("duplicates /sdcard 1048576");
    const groups = d.groups || [];
    box.innerHTML = groups.map((group, index) => {
      const files = group.files || [];
      return '<div class="row-item"><div class="row-text"><h4>重复组 ' +
        (index + 1) + ' · ' + files.length + ' 个文件</h4><p>' +
        files.map((item) => esc(item.path)).join('<br>') +
        '</p></div><strong>' + fmt(group.size || 0) + '</strong></div>';
    }).join("") || '<div class="empty">没有发现符合条件的重复文件</div>';
    hint.textContent = "发现 " + groups.length + " 组重复文件 · " +
      Number(d.duplicate_file_count || 0) + " 个文件 · 理论可回收 " +
      fmt(d.duplicate_bytes_reclaimable || 0) +
      (d.truncated ? " · 已达到扫描/哈希/核验预算，结果不完整" : " · 扫描完整") +
      " · 哈希读取 " + fmt(d.hashed_bytes || 0) +
      " · 内容核验 " + fmt(d.compared_bytes || 0) +
      (Number(d.errors || 0) ? " · 读取异常 " + Number(d.errors) + " 处" : "");
  } catch (e) {
    hint.textContent = "扫描失败：" + String(e.message || e).slice(0, 100);
    box.innerHTML = '<div class="empty">暂时无法完成重复文件识别</div>';
  } finally {
    btn.disabled = false;
  }
}

/* ---------- 应用缓存（分页） ---------- */
async function resetCacheList() {
  STATE.cache = [];
  STATE.cacheAll = [];
  STATE.selected = new Set();
  STATE.cacheShown = 0;
  STATE.cacheTruncated = false;
  STATE.cacheErrors = 0;
  /* Native discovery is expensive; fetch once and paginate locally to avoid rescanning
     every app cache directory on each tap of "load more". */
  const d = await scanCmd("cache 0 0 0", 120000);
  STATE.cacheTruncated = d.truncated === true;
  STATE.cacheErrors = Number(d.errors || 0);
  STATE.cacheTotal = Number(d.total_size || 0);
  STATE.cacheMatched = Number(d.matched || 0);
  STATE.appTotal = Number(d.scanned_apps || 0);
  STATE.cacheAll = Array.isArray(d.items) ? d.items : [];
  STATE.cache = STATE.cacheAll.slice(0, PAGE_SIZE);
  STATE.cacheShown = STATE.cache.length;
  STATE.cacheHasMore = STATE.cacheShown < STATE.cacheAll.length;
  renderCacheList();
}

async function loadMoreCache() {
  const btn = document.getElementById("btnMore");
  if (!btn || btn.disabled) return;
  btn.disabled = true;
  try {
    const next = STATE.cacheAll.slice(STATE.cacheShown, STATE.cacheShown + PAGE_SIZE);
    if (!next.length) {
      STATE.cacheHasMore = false;
      renderCacheList();
      toast("没有更多了");
    } else {
      STATE.cache.push(...next);
      STATE.cacheShown += next.length;
      STATE.cacheHasMore = STATE.cacheShown < STATE.cacheAll.length;
      renderCacheList();
    }
  } catch (e) {
    toast(`加载失败：${String(e.message || e).slice(0, 90)}`);
  } finally {
    btn.disabled = false;
  }
}

let _filterTimer = null;
function onFilterInput() {
  clearTimeout(_filterTimer);
  _filterTimer = setTimeout(renderCacheList, 220);
}

function renderCacheList() {
  const box = document.getElementById("appList");
  const f = (document.getElementById("cacheFilter").value || "").trim().toLowerCase();
  const list = STATE.cache.filter((x) => !f || x.package.toLowerCase().includes(f) || appName(x.package).toLowerCase().includes(f));

  document.getElementById("cacheCount").textContent = (STATE.cacheTruncated || STATE.cacheErrors > 0)
    ? `部分扫描 · ${STATE.cacheShown} 项${STATE.cacheErrors ? ` · 异常 ${STATE.cacheErrors}` : ""}`
    : (Number.isFinite(STATE.cacheMatched) && STATE.cacheMatched ? `${STATE.cacheShown} / ${STATE.cacheMatched}` : String(STATE.cacheShown));
  document.getElementById("sumCache").textContent = fmt(STATE.cacheTotal);
  document.getElementById("moreRow").hidden = !STATE.cacheHasMore;

  if (!list.length) {
    box.innerHTML = '<div class="empty">没有匹配的应用缓存</div>';
    updateSelSummary();
    return;
  }

  box.innerHTML = list.map((it) => {
    const on = STATE.selected.has(it.package);
    const ic = iconOf(it.package);
    return `
      <div class="app-row ${on ? "picked" : ""}" data-pkg="${esc(it.package)}">
        <label class="app-check"><input type="checkbox" ${on ? "checked" : ""} ${STATE.cacheTruncated || STATE.cacheErrors > 0 ? "disabled" : ""} onchange="togglePick('${esc(it.package)}', this.checked)" /></label>
        <div class="app-icon" style="--icon-bg:${ic.color}">${esc(ic.ch)}</div>
        <div class="app-meta">
          <div class="app-name">${esc(appName(it.package))}</div>
          <div class="app-pkg">${esc(it.package)}</div>
        </div>
        <div class="app-size ${it.size > 1073741824 ? "big" : ""}">${fmt(it.size)}</div>
      </div>`;
  }).join("");
  updateSelSummary();
}

function togglePick(pkg, on) {
  if (STATE.cacheTruncated || STATE.cacheErrors > 0) return;
  if (on) STATE.selected.add(pkg); else STATE.selected.delete(pkg);
  const row = document.querySelector(`.app-row[data-pkg="${CSS.escape(pkg)}"]`);
  if (row) row.classList.toggle("picked", on);
  updateSelSummary();
}

function selectAllApps(on) {
  if (STATE.cacheTruncated || STATE.cacheErrors > 0) { toast("缓存扫描不完整或存在读取异常，暂不能选择清理"); return; }
  const f = (document.getElementById("cacheFilter").value || "").trim().toLowerCase();
  STATE.cache.forEach((it) => {
    const match = !f || it.package.toLowerCase().includes(f) || appName(it.package).toLowerCase().includes(f);
    if (!match) return;
    if (on) STATE.selected.add(it.package); else STATE.selected.delete(it.package);
  });
  renderCacheList();
}

function updateSelSummary() {
  const picked = STATE.cache.filter((x) => STATE.selected.has(x.package));
  const n = picked.length;
  const total = picked.reduce((a, b) => a + Number(b.size || 0), 0);
  document.getElementById("selSummary").textContent = n ? `已选 ${n} 个 · ${fmt(total)}` : "未选择";
  document.getElementById("btnCleanSel").disabled = n === 0 || STATE.cacheTruncated || STATE.cacheErrors > 0;
}

/* ---------- 系统垃圾 ---------- */
function renderSystemList() {
  const box = document.getElementById("systemList");
  const total = STATE.system.reduce((a, b) => a + Number(b.size || 0), 0);
  document.getElementById("systemCount").textContent = STATE.system.length;
  document.getElementById("sumSystem").textContent = fmt(total);
  const eligibleCount = STATE.system.filter((x) => x.cleanup_allowed === true).length;
  document.getElementById("btnCleanSystem").disabled = eligibleCount === 0;
  if (!STATE.system.length) { box.innerHTML = '<div class="empty">没有发现系统垃圾</div>'; return; }
  box.innerHTML = STATE.system.map((it) => {
    const lv = String(it.risk || "L2").toLowerCase();
    const eligible = it.cleanup_allowed === true || it.manual_confirm_only === true;
    return `
      <div class="app-row ${eligible ? "" : "muted-row"}">
        <div class="app-meta">
          <div class="app-name">${esc(it.desc || it.path)}</div>
          <div class="app-pkg">${esc(it.path)}</div>
        </div>
        <div class="app-size">${fmt(it.size)}</div>
        <div class="app-extra"><span class="tag ${lv}">${esc(it.risk)}</span><small>${eligible ? "可清理" : "仅扫描"}</small></div>
      </div>`;
  }).join("");
}

/* ---------- 卸载残留（可勾选清理） ---------- */
function renderCorpseList() {
  const box = document.getElementById("corpseList");
  document.getElementById("corpseCount").textContent = STATE.corpseErrors
    ? `读取异常 ${STATE.corpseErrors} 处 · ${STATE.corpse.length}`
    : STATE.corpseTruncated
      ? `部分扫描 · ${STATE.corpse.length}`
      : STATE.corpse.length;
  const total = STATE.corpse.reduce((a, b) => a + Number(b.size || 0), 0);
  document.getElementById("sumCorpse").textContent = fmt(total);
  document.getElementById("btnCleanCorpse").disabled = STATE.corpsePicked.size === 0 || STATE.corpseTruncated || STATE.corpseErrors > 0;
  if (!STATE.corpse.length) {
    box.innerHTML = STATE.corpseErrors
      ? '<div class="empty">残留目录读取不完整，请检查 Root 权限或存储访问权限</div>'
      : STATE.corpseTruncated
        ? '<div class="empty">扫描达到安全上限，当前结果不完整</div>'
        : '<div class="empty">没有发现卸载残留</div>';
    return;
  }
  /* 行内事件只传序号：目录名来自共享存储，不能拼进脚本字符串。 */
  box.innerHTML = STATE.corpse.map((it, index) => {
    const eligible = it.cleanup_allowed === true || it.manual_confirm_only === true;
    const on = STATE.corpsePicked.has(it.path);
    const pkg = String(it.path).split("/").pop();
    const ic = iconOf(pkg);
    const big = String(it.risk) === "L4";
    return `
      <div class="app-row ${on ? "picked" : ""} ${big ? "warn-row" : ""}" data-path="${esc(it.path)}">
        <label class="app-check"><input type="checkbox" ${on ? "checked" : ""} ${eligible && !STATE.corpseTruncated && STATE.corpseErrors === 0 ? "" : "disabled"} onchange="toggleCorpse(${index}, this.checked)" /></label>
        <div class="app-icon" style="--icon-bg:${big ? "var(--red)" : ic.color}">${esc(ic.ch)}</div>
        <div class="app-meta">
          <div class="app-name">${esc(appName(pkg))}${big ? ' <span class="tag l3">大目录</span>' : ""}</div>
          <div class="app-pkg">${big && it.note ? esc(it.note) : esc(it.path)}</div>
        </div>
        <div class="app-size ${big ? "big" : ""}">${fmt(it.size)}</div>
      </div>`;
  }).join("");
}

function toggleCorpse(index, on) {
  if (STATE.corpseTruncated || STATE.corpseErrors > 0) return;
  const item = (STATE.corpse || [])[index];
  if (!item || !(item.cleanup_allowed === true || item.manual_confirm_only === true)) return;
  const path = item.path;
  if (on) STATE.corpsePicked.add(path); else STATE.corpsePicked.delete(path);
  const row = document.querySelector(`.app-row[data-path="${CSS.escape(path)}"]`);
  if (row) row.classList.toggle("picked", on);
  document.getElementById("btnCleanCorpse").disabled = STATE.corpsePicked.size === 0 || STATE.corpseTruncated || STATE.corpseErrors > 0;
}

async function cleanCorpse() {
  if (STATE.corpseTruncated || STATE.corpseErrors > 0) { toast("卸载残留扫描不完整或存在读取异常，已阻止清理；请重新扫描"); return; }
  if (!STATE.corpsePicked.size) { toast("没有选中残留"); return; }
  if (!confirm(`清理 ${STATE.corpsePicked.size} 个残留目录？将清空所选目录内容并保留目录本身，不动其他路径。`)) return;
  const paths = [...STATE.corpsePicked].filter((p) =>
    STATE.corpse.some((x) => x.path === p && (x.cleanup_allowed === true || x.manual_confirm_only === true)));
  if (!paths.length) { toast("没有可人工确认的残留目录"); return; }
  const btn = document.getElementById("btnCleanCorpse");
  btn.disabled = true;
  try {
    const job = await runCleaner(paths);
    toast("已开始清理残留目录，完成后自动刷新");
    (async () => {
      try {
        const res = await waitCleanerResult(job.out);
        if (res && res.error === "already_running") toast("已有清理任务运行，本次未重复执行");
        else if (res && res.ok === true) {
          const deleted = Number(res.deleted || 0);
          const failed = Number(res.failed || 0);
          const rejected = Number(res.rejected || 0);
          toast(`${failed || rejected ? "部分完成" : "清理完成"}：已处理 ${deleted} 项 · 失败 ${failed} · 安全拦截 ${rejected} · 释放 ${fmt(res.freed_size || 0)}`);
          const c = await scanCmd("corpse");
          STATE.corpse = (c && c.candidates) || [];
          STATE.corpseTruncated = c && c.truncated === true;
          STATE.corpseErrors = Number(c && c.errors || 0);
          STATE.corpsePicked = new Set();
          renderCorpseList();
        } else toast("清理仍在后台执行，列表暂未刷新");
      } catch (e) {
        toast(`清理状态读取失败：${String(e.message || e).slice(0, 45)}`);
      } finally {
        btn.disabled = false;
      }
    })();
  } catch (e) {
    btn.disabled = false;
    toast(String(e.message || e).slice(0, 60));
  }
}


/* ---------- 应用占用排行（只读） ---------- */
async function loadAppSize() {
  const btn = document.getElementById("btnAppsize");
  const box = document.getElementById("appsizeList");
  if (!Bridge.ready) { toast("未连接 Root"); return; }
  btn.disabled = true;
  box.innerHTML = '<div class="empty">统计中，大目录需要十几秒…</div>';
  try {
    const r = await execCmd(`${SHELL} "${CTL_SCRIPT}" scan appsize 25`, 90000);
    const d = parseLoose(r.stdout);
    if (!d || !d.items) throw new Error("无数据");
    const total = Number(d.total_all || 0);
    const scanErrors = Number(d.errors || 0);
    document.getElementById("appsizeState").textContent =
      (d.truncated === true || scanErrors > 0 ? "部分统计 · " : "") +
      `${d.apps || 0} 个 · ${fmt(total)}` +
      (scanErrors > 0 ? ` · 跳过/读取失败 ${scanErrors} 处` : "");
    box.innerHTML = d.items.map((it) => {
      const ic = iconOf(it.package);
      return `
        <div class="app-row">
          <div class="app-icon" style="--icon-bg:${ic.color}">${esc(ic.ch)}</div>
          <div class="app-meta">
            <div class="app-name">${esc(appName(it.package))}</div>
            <div class="app-pkg">私有数据 ${fmt(it.data)} · 外部 ${fmt(it.ext)}${it.obb ? ` · obb ${fmt(it.obb)}` : ""}</div>
          </div>
          <div class="app-size big">${fmt(it.total)}</div>
        </div>`;
    }).join("");
  } catch (e) {
    box.innerHTML = `<div class="empty">统计失败：${esc(String(e.message || e).slice(0, 60))}</div>`;
  } finally {
    btn.disabled = false;
  }
}

/* ---------- 清理执行 ---------- */
/*
 * 清理放到后台跑：管道前面加 nohup ... & 后立即返回，WebView 不会卡在
 * 长命令上。状态写进临时文件，调用方延迟刷新即可看到结果。
 */
async function runCleaner(paths) {
  /* The native cleaner consumes newline-delimited paths; reject control chars
   * and overlong inputs before encoding so one filename cannot forge entries. */
  if (paths.some((p) => {
    const value = String(p);
    return /[\r\n\0]/.test(value) || value.length >= 1024;
  })) throw new Error("路径包含不支持的控制字符或长度超限");
  /* Paths are transported as base64 data, never interpolated as shell syntax. */
  const script = paths.map((p) => {
    const encoded = btoa(unescape(encodeURIComponent(String(p))));
    return "printf '%s' '" + encoded + "' | base64 -d; printf '\\n'";
  }).join("; ");
  const out = cleanerOutPath();
  /* set -C 让结果文件以独占方式创建，再由后台任务继承已打开的描述符。 */
  const cmd = "set -C; exec 3>'" + out + "' || exit 1; { " + script + "; } | nohup " +
    SHELL + " \"" + CTL_SCRIPT + "\" clean_scan apply >&3 2>&1 & exec 3>&-";
  const started = await execCmd(cmd, 8000);
  if (started.errno !== 0) throw new Error("无法创建清理结果文件");
  return { background: true, out };
}

/* 结果文件名不可预测，并且由 root 独占创建后再把文件描述符交给后台任务。
 * /data/local/tmp 对 shell 用户可写，这样 shell 用户就无法抢先用符号链接占用同名路径，
 * 让 root 把输出写到别处。 */
function cleanerOutPath() {
  return "/data/local/tmp/ap_clean_" + Date.now() + "_" + Math.floor(Math.random() * 1e9) + ".json";
}

async function readCleanerResult(out) {
  if (!out) return null;
  const r = await execCmd(`cat ${out} 2>/dev/null`, 8000);
  const result = parseLoose(r.stdout);
  if (!result || typeof result !== "object") return null;
  if (result.error === "already_running") return result;
  if (result.ok === true || result.status === "ok" || result.status === "error") return result;
  return null;
}

async function waitCleanerResult(out, timeoutMs = 120000) {
  const deadline = Date.now() + timeoutMs;
  while (Date.now() < deadline) {
    const result = await readCleanerResult(out);
    if (result) {
      await execCmd(`rm -f '${out}'`, 5000);
      return result;
    }
    await sleep(1000);
  }
  return null;
}

async function cleanSelected() {
  if (!STATE.selected.size) { toast("没有选中应用"); return; }
  // 拉全量拿完整路径（列表是分页的）
  let full;
  try { full = await scanCmd("cache 0 0 0"); }
  catch (e) { toast(`获取清单失败：${String(e.message || e).slice(0, 50)}`); return; }

  if (full.truncated === true || Number(full.errors || 0) > 0) {
    toast(`缓存扫描未完整（截断：${full.truncated === true ? "是" : "否"}，读取异常：${Number(full.errors || 0)}），已阻止清理；请检查权限后重试`);
    return;
  }
  const picked = (full.items || []).filter((x) => STATE.selected.has(x.package));
  const paths = [];
  picked.forEach((it) => (it.paths || []).forEach((p) => paths.push(p)));
  if (!paths.length) { toast("没有可清理路径"); return; }
  const total = picked.reduce((a, b) => a + Number(b.size || 0), 0);
  if (!confirm(`清理 ${picked.length} 个应用的缓存，约 ${fmt(total)}？\n只清 cache 目录，不动 files/数据库/媒体。`)) return;

  const btn = document.getElementById("btnCleanSel");
  btn.disabled = true;
  try {
    const job = await runCleaner(paths);
    toast(`已开始清理 ${picked.length} 个应用，完成后自动刷新`);
    (async () => {
      try {
        const res = await waitCleanerResult(job.out);
        if (res && res.error === "already_running") toast("已有清理任务运行，本次未重复执行");
        else if (res && res.ok === true) {
          toast(`清理完成：${res.deleted || 0} 项，释放 ${fmt(res.freed_size || 0)}`);
          await resetCacheList();
        } else toast("清理仍在后台执行，列表暂未刷新");
      } catch (e) {
        toast(`缓存清理状态读取失败：${String(e.message || e).slice(0, 45)}`);
      } finally {
        btn.disabled = false;
      }
    })();
  } catch (e) {
    toast(String(e.message || e).slice(0, 60));
    btn.disabled = false;
  }
}

async function cleanSystem() {
  if (!STATE.system.length) return;
  const paths = STATE.system.filter((x) => x.cleanup_allowed === true)
    .map((x) => x.path).filter((p) => !p.includes("*"));
  if (!paths.length) { toast("当前没有符合安全规则的系统垃圾可清理"); return; }
  if (!confirm(`清理 ${paths.length} 项系统垃圾？`)) return;
  const btn = document.getElementById("btnCleanSystem");
  btn.disabled = true;
  try {
    const job = await runCleaner(paths);
    toast("已开始清理系统垃圾，完成后自动刷新");
    (async () => {
      try {
        const res = await waitCleanerResult(job.out);
        if (res && res.error === "already_running") toast("已有清理任务运行，本次未重复执行");
        else if (res && res.ok === true) {
          toast(`清理完成：${res.deleted || 0} 项，释放 ${fmt(res.freed_size || 0)}`);
          const sys = await scanCmd("system");
          STATE.system = (sys && sys.items) || [];
          renderSystemList();
        } else toast("清理仍在后台执行，列表暂未刷新");
      } catch (e) {
        toast(`清理状态读取失败：${String(e.message || e).slice(0, 45)}`);
      } finally {
        btn.disabled = false;
      }
    })();
  } catch (e) {
    btn.disabled = false;
    toast(String(e.message || e).slice(0, 60));
  }
}

/* ---------- 开关 ---------- */
async function toggleMaster(on) { await setConfig("master_switch", on); }
async function toggleSwitch(key, on) { await setConfig(key, on); }

async function setConfig(key, val) {
  const r = await execCmd(`${SHELL} "${CTL_SCRIPT}" set_config ${key} ${val ? "true" : "false"}`, 12000);
  const saved = parseLoose(r.stdout);
  if (r.errno !== 0 || !saved || saved.status !== "ok") {
    toast("保存失败，正在恢复实际状态");
    await refreshOverview(true);
    return;
  }
  const applied = await execCmd(`${SHELL} "${CTL_SCRIPT}" apply`, 20000);
  if (applied.errno !== 0) toast("设置已保存，但服务应用失败");
  else toast("已保存并应用");
  await refreshOverview(true);
}

async function applyServices() {
  const r = await execCmd(`${SHELL} "${CTL_SCRIPT}" apply`, 20000);
  toast(r.errno === 0 ? "服务已启动" : "启动失败");
  refreshOverview();
}

/* ---------- 定时 ---------- */
async function loadSchedule() {
  if (!Bridge.ready) return;
  const r = await execCmd(`${SHELL} "${CTL_SCRIPT}" status`, 10000);
  const d = parseLoose(r.stdout);
  if (!d) return;
  const s = d.schedule || {};
  document.getElementById("schedHour").value = Number(s.t1 ?? 0);
  document.getElementById("schedMin").value = Number(s.m1 ?? 0);
  const h2 = document.getElementById("schedHour2"), m2 = document.getElementById("schedMin2");
  const hasSecond = s.t2 !== undefined && s.t2 !== "" && s.t2 !== null;
  h2.value = hasSecond ? Number(s.t2) : "";
  m2.value = hasSecond ? Number(s.m2 ?? 0) : "";
  document.getElementById("schedNote").textContent = s.next_run_epoch
    ? `下次执行：${new Date(s.next_run_epoch * 1000).toLocaleString()}`
    : "尚未计算下次执行时间";
  document.getElementById("schedState").textContent = `${String(s.t1 ?? 0).padStart(2, "0")}:${String(s.m1 ?? 0).padStart(2, "0")}`;
}

async function saveSchedule() {
  const h = Math.max(0, Math.min(23, Number(document.getElementById("schedHour").value) || 0));
  const m = Math.max(0, Math.min(59, Number(document.getElementById("schedMin").value) || 0));
  const h2raw = document.getElementById("schedHour2").value.trim();
  const m2raw = document.getElementById("schedMin2").value.trim();
  const h2 = h2raw === "" ? "" : Math.max(0, Math.min(23, Number(h2raw) || 0));
  const m2 = m2raw === "" ? "0" : Math.max(0, Math.min(59, Number(m2raw) || 0));
  const cmd = [
    `F="${FILES.timing_conf}"`, `touch "$F"`,
    `if grep -q '^Set_Mode=' "$F"; then sed -i 's/^Set_Mode=.*/Set_Mode=daily/' "$F"; else echo "Set_Mode=daily" >> "$F"; fi`,
    `if grep -q '^Set_Time1=' "$F"; then sed -i 's/^Set_Time1=.*/Set_Time1=${h}/' "$F"; else echo "Set_Time1=${h}" >> "$F"; fi`,
    `if grep -q '^Set_minute1=' "$F"; then sed -i 's/^Set_minute1=.*/Set_minute1=${m}/' "$F"; else echo "Set_minute1=${m}" >> "$F"; fi`,
    `if [ -n "${h2}" ]; then
       if grep -q '^Set_Time2=' "$F"; then sed -i 's/^Set_Time2=.*/Set_Time2=${h2}/' "$F"; else echo "Set_Time2=${h2}" >> "$F"; fi
       if grep -q '^Set_minute2=' "$F"; then sed -i 's/^Set_minute2=.*/Set_minute2=${m2}/' "$F"; else echo "Set_minute2=${m2}" >> "$F"; fi
     else
       sed -i '/^Set_Time2=/d; /^Set_minute2=/d' "$F"
     fi`,
    `"${SHELL}" "${FILES.timing_sh}" >/dev/null 2>&1`, `echo ok`,
  ].join("; ");
  const r = await execCmd(cmd, 20000);
  toast(r.errno === 0 ? "定时已应用" : "保存失败");
  loadSchedule();
}

/* ---------- 外观 ---------- */
function prefsGet() { try { return JSON.parse(localStorage.getItem("autopurge_pro_ui_v600") || "{}"); } catch (_) { return {}; } }
function prefsSet(p) { localStorage.setItem("autopurge_pro_ui_v600", JSON.stringify(p)); }

function setTheme(mode) {
  const p = prefsGet(); p.theme = mode; prefsSet(p);
  if (mode === "auto") {
    const dark = window.matchMedia && window.matchMedia("(prefers-color-scheme: dark)").matches;
    document.documentElement.dataset.theme = dark ? "dark" : "light";
  } else {
    document.documentElement.dataset.theme = mode;
  }
  markSeg("#themeSeg", mode);
  document.getElementById("themeState").textContent = mode === "auto" ? "跟随系统" : mode === "dark" ? "深色" : "浅色";
}

function setLanguage(lang) {
  const p = prefsGet(); p.lang = lang; prefsSet(p);
  markSeg("#langSeg", lang);
  toast(lang === "zh" ? "中文界面" : "English UI（部分说明仍为中文）");
}

function markSeg(sel, key) {
  const map = { light: "浅色", dark: "深色", auto: "跟随", zh: "中文", en: "English" };
  document.querySelectorAll(`${sel} .seg-btn`).forEach((b) => {
    b.classList.toggle("active", b.textContent.trim() === map[key]);
  });
}

function initPalette() {
  const box = document.getElementById("paletteRow");
  const colors = [["blue", "#477fce"], ["sage", "#4c9079"], ["lilac", "#806bc1"], ["rose", "#c46f8b"], ["sand", "#b17c45"]];
  const cur = prefsGet().palette || "blue";
  box.innerHTML = colors.map(([k, c]) =>
    `<button class="pal ${k === cur ? "active" : ""}" style="background:${c}" data-pal="${k}" onclick="setPalette('${k}')"></button>`).join("");
}

function setPalette(key) {
  const p = prefsGet(); p.palette = key; prefsSet(p);
  document.documentElement.dataset.palette = key;
  document.querySelectorAll(".pal").forEach((e) => e.classList.toggle("active", e.dataset.pal === key));
}

/* ---------- 规则 ---------- */
async function loadRuleFile() {
  if (!Bridge.ready) { document.getElementById("ruleList").innerHTML = '<div class="empty">未连接 Root</div>'; return; }
  const path = FILES[STATE.rules.type];
  document.getElementById("rulePath").textContent = path;
  const r = await execCmd(`cat "${path}" 2>/dev/null`, 15000);
  const lines = String(r.stdout || "").split(/\r?\n/).map((l) => l.trim()).filter((l) => l && !l.startsWith("#"));
  STATE.rules.lines = lines;
  document.getElementById("ruleState").textContent = `${lines.length} 条`;
  document.getElementById("ruleHint").textContent = STATE.rules.type === "whitelist"
    ? "白名单对新清理引擎生效；旧版黑名单与 MT 名单组件不读取白名单，请谨慎填写。"
    : STATE.rules.type === "mtlist"
      ? "MT 名单由旧版组件按通配符直接删除；共享存储根目录、.transforms、过宽通配符和用户数据目录（备份、录音、铃声等）会被拦截。"
      : "黑名单路径由旧版组件清理，不读取白名单，命中即删。指向系统关键目录、共享存储根目录或白名单路径的规则会被自动移除。";
  renderRuleList();
}

function renderRuleList() {
  const box = document.getElementById("ruleList");
  document.getElementById("ruleCount").textContent = `${STATE.rules.lines.length} 条`;
  if (!STATE.rules.lines.length) { box.innerHTML = '<div class="empty">暂无规则</div>'; return; }
  box.innerHTML = STATE.rules.lines.map((l, i) =>
    `<div class="rule-row"><span>${esc(l)}</span><button class="rule-del" onclick="deleteRuleItem(${i})">×</button></div>`).join("");
}

function switchRule(type) {
  STATE.rules.type = type;
  document.querySelectorAll("#page-rules .seg .seg-btn").forEach((b) => b.classList.remove("active"));
  const map = { blacklist: "segBlack", whitelist: "segWhite", mtlist: "segMt" };
  document.getElementById(map[type]).classList.add("active");
  loadRuleFile();
}

function addRuleItem() {
  const inp = document.getElementById("ruleNewPath");
  const v = inp.value.trim();
  if (!v) { toast("请输入路径"); return; }
  if (!v.startsWith("/")) { toast("需要绝对路径"); return; }
  if (/\.\.|[\n\r"'`$|;&<>]/.test(v)) { toast("路径含不支持的字符"); return; }
  if (STATE.rules.type === "mtlist" && isProtectedMtRule(v)) {
    toast("该规则会清理受保护的共享存储/系统目录，已拒绝");
    return;
  }
  if (STATE.rules.type === "blacklist" && isProtectedBlacklistRule(v)) {
    toast("该规则指向系统关键目录或共享存储根目录，已拒绝");
    return;
  }
  STATE.rules.lines.push(v);
  inp.value = "";
  renderRuleList();
}

function isProtectedMtRule(rule) {
  const v = String(rule || "").trim();
  if (!v) return false;
  if (v === "/data/media/0" || v === "/data/media/0/" ||
      v === "/data/media/0/*" || v === "/data/media/0/.*" ||
      v === "/data/media/0/Download/.*" || v === "/data/media/0/Pictures/.*") return true;
  if (/^\/data\/media\/0\/\.transforms/.test(v)) return true;
  /* v5.0.4 起默认 MT 名单不再包含用户数据目录，升级时也会从旧名单移除。 */
  const base = v.replace(/\/+$/, "");
  return ["/data/media/0/TWRP", "/data/media/0/Recordings", "/data/media/0/Alarms", "/data/media/0/Ringtones",
    "/data/media/0/Audiobooks", "/data/media/0/Podcasts", "/data/media/0/Subtitles", "/data/media/0/backups",
    "/data/media/0/com.*"].includes(base);
}

/* 与 autopurge_ctl.sh 的黑名单迁移规则保持一致：系统关键目录和共享存储根目录本身不能写入黑名单。 */
function isProtectedBlacklistRule(rule) {
  const v = String(rule || "").trim().replace(/\/+$/, "");
  if (!v) return false;
  const rootWide = v.replace(/\*+$/, "").replace(/\.+$/, "").replace(/\/+$/, "");
  if (["", "/data/media/0", "/storage/emulated/0", "/sdcard"].includes(rootWide)) return true;
  return /^\/(system|vendor|product|odm|oem|apex|metadata|proc|sys|dev|data\/(adb|system|misc|app|dalvik-cache))($|\/)/.test(v) ||
    /^\/([^/]*\/)?[^/]*\*/.test(v);
}

function deleteRuleItem(i) {
  STATE.rules.lines.splice(i, 1);
  renderRuleList();
}

async function saveRuleFile() {
  if (STATE.rules.type === "mtlist" && STATE.rules.lines.some(isProtectedMtRule)) {
    toast("MT 名单包含受保护规则，请先移除再保存");
    return;
  }
  if (STATE.rules.type === "blacklist" && STATE.rules.lines.some(isProtectedBlacklistRule)) {
    toast("黑名单包含指向系统关键目录或共享存储根目录的规则，请先移除再保存");
    return;
  }
  const path = FILES[STATE.rules.type];
  const content = STATE.rules.lines.join("\n") + "\n";
  const b64 = btoa(unescape(encodeURIComponent(content)));
  const r = await execCmd(`printf '%s' '${b64}' | base64 -d > "${path}"`, 15000);
  toast(r.errno === 0 ? "已保存" : "保存失败");
}

/* ---------- 排除应用 ---------- */
/* ---------- 日志 ---------- */
async function loadLogs() {
  if (!Bridge.ready) { document.getElementById("logView").textContent = "未连接 Root"; return; }
  const map = { clean: FILES.clear_log, history: FILES.history_log, interval: `${CONFIG_DIR}/interval.log` };
  const f = map[STATE.logCategory] || map.clean;
  const r = await execCmd(`tail -n 150 "${f}" 2>/dev/null`, 15000);
  document.getElementById("logView").textContent = String(r.stdout || "").trim() || "暂无日志";
}

function switchLog(cat, btn) {
  STATE.logCategory = cat;
  document.querySelectorAll("#logSeg .seg-btn").forEach((b) => b.classList.remove("active"));
  if (btn) btn.classList.add("active");
  loadLogs();
}

async function clearLogs() {
  if (!confirm("清空日志？不可恢复。")) return;
  const r = await execCmd(`${SHELL} "${CTL_SCRIPT}" clear_logs`, 15000);
  toast(r.errno === 0 ? "已清空" : "失败");
  loadLogs();
}

async function resetStats() {
  if (!confirm("重置累计统计？")) return;
  const r = await execCmd(`${SHELL} "${CTL_SCRIPT}" reset_stats`, 15000);
  toast(r.errno === 0 ? "已重置" : "失败");
  refreshOverview();
}

/* ---------- 清理触发 ---------- */
async function triggerCleanup(mode, btnId) {
  if (!Bridge.ready) { toast("未连接 Root"); return; }
  const btn = document.getElementById(btnId);
  if (btn) btn.disabled = true;
  try {
    // 后台执行，立即返回；结果文件由 root 独占创建，用完即删
    const out = cleanerOutPath();
    const started = await execCmd(`set -C; exec 3>'${out}' || exit 1; nohup ${SHELL} "${CTL_SCRIPT}" clean ${mode} >&3 2>&1 & exec 3>&-`, 8000);
    if (started.errno !== 0) throw new Error("无法创建清理结果文件");
    toast("清理已在后台开始");
    (async () => {
      let res = null;
      for (let i = 0; i < 30 && !res; i++) { await sleep(1000); res = await readCleanerResult(out); }
      if (res) await execCmd(`rm -f '${out}'`, 5000);
      if (res) toast(`完成：${res.run_files || 0} 文件，释放 ${fmt((res.freed_kb || 0) * 1024)}`);
      else toast("清理仍在后台执行");
      if (btn) btn.disabled = false;
      refreshOverview(true);
    })();
  } catch (e) {
    toast(String(e.message || e).slice(0, 60));
    if (btn) btn.disabled = false;
  }
}

/* ---------- 诊断 ---------- */
async function retryBridge() {
  detectBridge();
  if (Bridge.ready) {
    document.getElementById("bridgeBanner").hidden = true;
    toast("已连接");
    refreshOverview();
  } else {
    toast("仍未检测到 Root 桥接");
  }
}

/* ---------- 启动 ---------- */
window.addEventListener("DOMContentLoaded", () => {
  initPalette();
  const mineVersion = document.getElementById("mineVersion");
  const topVersion = document.getElementById("topVersion");
  if (mineVersion && topVersion) mineVersion.textContent = topVersion.textContent;
  detectBridge();
  const banner = document.getElementById("bridgeBanner");
  if (!Bridge.ready) {
    banner.hidden = false;
    document.getElementById("bridgeTitle").textContent = "预览模式：未检测到 Root 桥接";
    document.getElementById("bridgeDetail").textContent = "请在 KernelSU / APatch 的模块 WebUI 里打开本页面。";
    document.getElementById("topStatus").innerHTML = '<i class="dot off"></i><span>预览</span>';
  } else {
    banner.hidden = true;
    refreshOverview();
  }
  const p = prefsGet();
  markSeg("#themeSeg", p.theme || "auto");
  markSeg("#langSeg", p.lang || "zh");
  document.getElementById("themeState").textContent = (p.theme === "dark" ? "深色" : p.theme === "light" ? "浅色" : "跟随系统");
});
