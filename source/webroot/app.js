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
  cacheIndex: new Map(),
  cacheTotal: 0,
  cacheShown: 0,
  cacheHasMore: false,
  cacheTruncated: false,
  cacheErrors: 0,
  cacheCleanable: 0,
  cachePartialApps: 0,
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
  dupGroups: [],
  dupItems: [],
  dupPicked: new Set(),
  dupIncomplete: false,
  rules: { type: "blacklist", lines: [], raw: [], ruleAt: [], eol: "\n" },
  logCategory: "clean",
  config: null,
  deep: newTierState(),
  special: newTierState(),
};

const Bridge = { ready: false, obj: null, moddir: "" };

/* 深度清理 / 专项清理两张卡片各自的状态。items 是可清理条目，blocked 是只展示的条目；
 * picked、pickedCats 里只存序号和类别名，不存路径。 */
function newTierState() {
  return {
    items: [], blocked: [], cats: [],
    picked: new Set(), pickedCats: new Set(),
    closed: new Set(), shown: {},
    truncated: false, errors: 0, total: 0, blockedCount: 0,
    scanned: false, busy: false, cleaning: false,
  };
}

/* ---------- 桥接 ---------- */
/* KernelSU 官方 WebUI 桥：exec(command, optionsJson, callbackFuncName)，moduleInfo() 返回 JSON 字符串。
 * options 必须序列化为 JSON 字符串：KernelSU 桥内直接调用 JSONObject(options)。
 * APatch 提供 KernelSU 兼容桥；MMRL 只在用户主动启用其高级 API 时才提供兼容执行入口，
 * 这里不做未经确认的全局对象猜测，未连接时明确显示“预览模式”。 */
function readBridgeModuleDir(obj) {
  try {
    if (obj && obj.info && obj.info.moduleDir) {
      return String(obj.info.moduleDir).replace(/\/+$/, "");
    }
    if (obj && typeof obj.moduleInfo === "function") {
      let info = obj.moduleInfo();
      if (typeof info === "string") info = JSON.parse(info);
      if (info && info.moduleDir) return String(info.moduleDir).replace(/\/+$/, "");
    }
  } catch (_) {}
  return "";
}

function attachBridge(obj, name) {
  Bridge.obj = obj;
  Bridge.ready = true;
  Bridge.name = name;
  const dir = readBridgeModuleDir(obj);
  if (dir) {
    MODDIR = dir;
    CTL_SCRIPT = `${MODDIR}/bin/autopurge_ctl.sh`;
  }
}

function detectBridge() {
  try {
    if (window.ksu && typeof window.ksu.exec === "function") {
      attachBridge(window.ksu, "ksu");
      return true;
    }
  } catch (_) {}
  try {
    if (window.ap && typeof window.ap.exec === "function") {
      attachBridge(window.ap, "ap");
      return true;
    }
  } catch (_) {}
  Bridge.ready = false;
  Bridge.obj = null;
  Bridge.name = "";
  return false;
}

function isQuarantineEnabled() {
  return !!(STATE.config && STATE.config.quarantine_enabled !== false);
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
  if (i === 0) return `${Math.round(v)} B`;
  return `${v >= 100 ? v.toFixed(0) : v.toFixed(1)} ${u[i]}`;
}

function fmtCount(v) {
  const n = Math.max(0, Math.floor(num(v, 0)));
  return n.toLocaleString("en-US");
}

function fmtRecentTime(raw) {
  const s = String(raw || "").trim();
  if (!s || s === "—") return "—";
  const m = s.match(/^(\d{4})-(\d{2})-(\d{2})\s+(\d{2}:\d{2})(?::\d{2})?$/);
  if (!m) return s;
  const now = new Date();
  const y = now.getFullYear(), mo = now.getMonth() + 1, d = now.getDate();
  const ry = Number(m[1]), rmo = Number(m[2]), rd = Number(m[3]);
  if (ry === y && rmo === mo && rd === d) return `今天 ${m[4]}`;
  const yest = new Date(y, mo - 1, d - 1);
  if (ry === yest.getFullYear() && rmo === yest.getMonth() + 1 && rd === yest.getDate()) return `昨天 ${m[4]}`;
  return ry === y ? `${m[2]}-${m[3]} ${m[4]}` : `${m[1]}-${m[2]}-${m[3]}`;
}

/* JSON 里的数值字段：缺失或不是数字时用 fallback，null 不当成 0。 */
function num(v, fallback) {
  const n = typeof v === "number" ? v : (typeof v === "string" && v.trim() !== "" ? Number(v) : NaN);
  return Number.isFinite(n) ? n : fallback;
}

function esc(s) {
  return String(s ?? "").replace(/[&<>"']/g, (c) => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" }[c]));
}

function appName(pkg) {
  const key = String(pkg || "");
  if (Object.prototype.hasOwnProperty.call(APP_NAMES, key)) return APP_NAMES[key];
  const seg = key.split(".").filter(Boolean);
  return seg.length >= 2 ? seg[seg.length - 1] : key;
}

function iconOf(pkg) {
  let h = 0;
  for (let i = 0; i < pkg.length; i++) h = (h * 31 + pkg.charCodeAt(i)) >>> 0;
  const nm = appName(pkg);
  const ch = /[\u4e00-\u9fa5]/.test(nm[0]) ? nm[0] : (nm[0] || "?").toUpperCase();
  return { ch, color: `hsl(${h % 360} 50% 32%)` };
}


/* ---------- 导航 ---------- */
let _pageNavSeq = 0;
function switchPage(id) {
  const tabForPage = { overview: "overview", clean: "clean", files: "files",
    mine: "mine", rules: "mine", settings: "mine", logs: "mine" };
  /* 只改当前激活的节点，不再遍历全部 .page / .tab */
  const curP = document.querySelector(".page.active");
  const p = document.getElementById(`page-${id}`);
  if (curP && curP !== p) curP.classList.remove("active");
  const t = document.getElementById("tab-" + (tabForPage[id] || "mine"));
  const curT = document.querySelector(".tab.active");
  if (curT && curT !== t) curT.classList.remove("active");
  if (p) p.classList.add("active");
  if (t) t.classList.add("active");
  /* 先让浏览器把新页画出来，再发后台读取；连续快速切页只保留最后一次。 */
  const seq = ++_pageNavSeq;
  const go = () => {
    if (seq !== _pageNavSeq) return;
    if (id === "overview") { refreshOverview(); previewOnOverview(); }
    if (id === "clean") loadDeepSwitch();
    if (id === "rules") loadRuleFile();
    if (id === "settings") loadSchedule();
    if (id === "logs") loadLogs();
  };
  if (typeof requestAnimationFrame === "function") requestAnimationFrame(() => requestAnimationFrame(go));
  else setTimeout(go, 40);
}

/* 多页共用的 status 缓存：底栏切页时不再各自发一次 exec。10 秒内的切页 0 次桥调用。 */
async function loadStatusShared(maxAgeMs) {
  const age = Date.now() - (STATE.statusAt || 0);
  if (STATE.statusData && age < (maxAgeMs || 30000)) return STATE.statusData;
  const r = await execCmd(`${SHELL} "${CTL_SCRIPT}" status`, 10000);
  const d = parseLoose(r.stdout);
  if (d) { STATE.statusData = d; STATE.statusAt = Date.now(); }
  return d;
}

function openLogs() { switchPage("logs"); }

/* ---------- 概览 ---------- */
let _ovBusy = false, _ovAt = 0;
async function refreshOverview(force) {
  if (!Bridge.ready) return;
  const now = Date.now();
  if (!force && (_ovBusy || now - _ovAt < 10000)) return;
  _ovBusy = true;
  _ovAt = now;
  try { await _refreshOverviewInner(); } finally { _ovBusy = false; }
}

async function _refreshOverviewInner() {
  const r = await execCmd(`${SHELL} "${CTL_SCRIPT}" status`, 10000);
  const d = parseLoose(r.stdout);
  if (!d) { document.getElementById("topStatus").innerHTML = '<i class="dot off"></i><span>读取失败</span>'; return; }
  STATE.statusData = d;
  STATE.statusAt = Date.now();
  document.getElementById("topStatus").innerHTML = '<i class="dot on"></i><span>已连接</span>';

  // status 的统计都在 stats 里，之前从顶层读，永远是 undefined → 界面全 0
  const st2 = d.stats || {};
  const lastFiles = Math.max(0, Math.floor(num(st2.last_run_files, 0)));
  const lastDirs = Math.max(0, Math.floor(num(st2.last_run_dirs, 0)));
  const totalFiles = Math.max(lastFiles, Math.floor(num(st2.total_files, 0)));
  const totalDirs = Math.max(lastDirs, Math.floor(num(st2.total_dirs, 0)));
  const lastFreedBytes = Math.max(0, num(st2.last_run_freed_bytes, 0));
  const totalFreedBytes = Math.max(num(st2.total_freed_bytes, 0), lastFreedBytes);
  const totalRuns = Math.max(0, Math.floor(num(st2.total_runs, 0)));

  document.getElementById("ovFiles").textContent = fmtCount(totalFiles);
  document.getElementById("ovDirs").textContent = fmtCount(totalDirs);
  document.getElementById("ovLastFiles").textContent = `上次 ${fmtCount(lastFiles)}`;
  document.getElementById("ovLastDirs").textContent = `上次 ${fmtCount(lastDirs)}`;
  // 释放量以引擎实际删除的字节数为准；df 差值会把其他应用的读写也算进来。
  document.getElementById("ovFreed").textContent = fmt(totalFreedBytes);
  const lastFreed = document.getElementById("ovLastFreed");
  if (lastFreed) lastFreed.textContent = `上次清理释放 ${fmt(lastFreedBytes)}`;
  document.getElementById("ovRuns").textContent = `执行 ${fmtCount(totalRuns)} 次`;
  const lastTimeEl = document.getElementById("ovLastTime");
  const rawTime = st2.last_clean_time || "—";
  lastTimeEl.textContent = fmtRecentTime(rawTime);
  lastTimeEl.title = rawTime;

  const s = d.schedule || {};
  const unitCn = { minute: "分钟", hour: "小时", day: "天" };
  const t2Str = (s.t2 !== undefined && s.t2 !== "" && s.t2 !== null)
    ? ` / ${String(s.t2).padStart(2, "0")}:${String(s.m2 ?? 0).padStart(2, "0")}` : "";
  document.getElementById("ovSchedule").textContent = s.mode === "interval"
    ? `每 ${s.interval || "?"} ${unitCn[s.interval_unit] || s.interval_unit || ""}`
    : `每天 ${String(s.t1 ?? 0).padStart(2, "0")}:${String(s.m1 ?? 0).padStart(2, "0")}${t2Str}`;

  const dm = d.daemons || {};
  setDot("chipMain", Bridge.ready);
  setDot("chipCron", dm.crond || dm.interval || s.scheduler_running);
  setDot("chipTrigger", dm.auto_trigger);
  setDot("chipQuarantine", (d.config || {}).quarantine_enabled !== false);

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
  } else {
    // df 读不到容量时显示“无法读取”，不按 0 计算百分比，也不显示虚构的容量。
    document.getElementById("ovBar").style.width = "0%";
    document.getElementById("ovPct").textContent = "无法读取";
    document.getElementById("ovUsed").textContent = "已用 —";
    document.getElementById("ovFree").textContent = "可用 —";
  }

  const cfg = d.config || {};
  STATE.config = cfg;
  const set = (id, k) => { const el = document.getElementById(id); if (el && k in cfg) el.checked = cfg[k] === true; };
  set("swMaster", "master_switch"); set("swBlackClean", "blacklist_cleaning");
  set("swMtClean", "mt_cleaning"); set("swLogClean", "log_cleaning");
  set("swModResidue", "module_residue_cleaning"); set("swApkClean", "apk_cleaning");
  set("swTimed", "timed_cleaning"); set("swDeep", "deep_cleaning");
  set("swDataSaver", "data_saver_mode"); set("swScreenOff", "screen_off_cleaning");
  set("swQuarantine", "quarantine_enabled"); set("swChargeDeep", "charge_only_deep");
  const setSel = (id, k, def) => { const el = document.getElementById(id); if (el) el.value = String(cfg[k] !== undefined ? cfg[k] : def); };
  setSel("selLowStorage", "low_storage_percent", "10");
  setSel("selMinBattery", "min_battery_percent", "20");
  setSel("selMaxTemp", "max_temp_c", "42");
  setSel("selQuarantineDays", "quarantine_days", "3");
  const on = cfg.master_switch === true;
  const el = document.getElementById("autoState");
  if (el) el.textContent = on ? "全部自动任务已启用" : "已关闭，不会自动清理";
  const subKeys = ["blacklist_cleaning","mt_cleaning","log_cleaning","module_residue_cleaning","apk_cleaning","timed_cleaning","deep_cleaning","data_saver_mode","screen_off_cleaning","quarantine_enabled","charge_only_deep"];
  const enabled = subKeys.filter((k) => cfg[k] === true).length;
  const ts = document.getElementById("taskState");
  if (ts) ts.textContent = `${enabled}/${subKeys.length} 已开`;
  document.getElementById("ovTitle").textContent = on ? "自动清理已开启" : "自动清理已关闭";
  loadTrendChart();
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
    hint.textContent = "并行扫描应用缓存、系统垃圾与卸载残留…";
    // 四个只读扫描互不依赖，并发发出：原来串行 4 次桥调用 + 4 段扫描时间
    const [, sys, corpse, apps] = await Promise.all([
      resetCacheList(),
      scanCmd("system"),
      scanCmd("corpse"),
      scanCmd("apps --count"),
    ]);
    STATE.system = ((sys && sys.items) || []);
    renderSystemList();
    STATE.corpse = (corpse && corpse.candidates) || [];
    STATE.corpseTruncated = corpse && corpse.truncated === true;
    STATE.corpseErrors = Number(corpse && corpse.errors || 0);
    // 默认一个都不勾：残留里可能有游戏预下载，删了要重下几十 GB
    STATE.corpsePicked = new Set();
    renderCorpseList();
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
function isProtectedSharedTop(path) {
  const p = String(path || "");
  const roots = ["/sdcard/", "/storage/emulated/0/", "/data/media/0/"];
  let rel = null;
  for (const r of roots) { if (p.startsWith(r)) { rel = p.slice(r.length); break; } }
  if (!rel) return true;
  const segs = rel.split("/").filter(Boolean);
  if (!segs.length || segs.some((s) => s === "." || s === "..")) return true;
  const top = segs[0].toLowerCase();
  return ["android", "dcim", "pictures", "movies", "documents", "music", "recordings", "download", "tencent"].includes(top);
}

function isSelectableApk(path) {
  const p = String(path || "");
  if (isProtectedSharedTop(p)) return false;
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
      (selectable ? '<label class="app-check"><input type="checkbox" aria-label="选择安装包 ' + esc(x.name || path.split("/").pop()) + '" ' + (checked ? "checked" : "") +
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
  let rel = "";
  if (p.startsWith("/sdcard/")) rel = p.slice("/sdcard/".length);
  else if (p.startsWith("/storage/emulated/0/")) rel = p.slice("/storage/emulated/0/".length);
  else if (p.startsWith("/data/media/0/")) rel = p.slice("/data/media/0/".length);
  else return false;
  if (!rel || p.includes("/../") || p.endsWith("/..")) return false;
  // 根目录隐藏隐私目录（如 .neoplayer_private、.autopurge_quarantine）一律只读保护
  if (rel.startsWith(".")) return false;
  const protectedSegs = new Set([
    "dcim", "pictures", "movies", "documents", "android",
    "music", "recordings", "download", "tencent",
  ]);
  return !rel.split("/").some((seg) => protectedSegs.has(seg.toLowerCase()));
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
        (selectable ? '<label class="app-check"><input type="checkbox" aria-label="选择大文件 ' + esc(String(x.path).split("/").pop()) + '" ' + (STATE.fileScanIncomplete ? "disabled" : "") + ' onchange="toggleFilePick(' + i + ', this.checked)" /></label>' :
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
  const useQ = isQuarantineEnabled();
  const qDays = (STATE.config && STATE.config.quarantine_days) || 3;
  const promptMsg = useQ
    ? `将选中的 ${paths.length} 个文件移入安全隔离区？\n可在「隔离区」中保留 ${qDays} 天并随时还原。`
    : `永久删除已选中的 ${paths.length} 个文件？此操作不可撤销。`;
  if (!confirm(promptMsg)) return;
  const btn = document.getElementById("btnDeleteFiles");
  if (btn) btn.disabled = true;
  try {
    const job = await runCleaner(paths, "basic", { allowQuarantine: true });
    toast(useQ ? "已提交移入隔离区，正在等待结果" : "已提交删除任务，正在等待结果");
    const result = await waitCleanerResult(job.out);
    if (result && result.ok === true) {
      if (result.action === "move") {
        toast(`已移入隔离区 ${Number(result.moved || 0)} 项 · 拦截 ${Number(result.rejected || 0)} 项 · 共 ${fmt(result.total_bytes || 0)}`);
        if (typeof loadQuarantine === "function") loadQuarantine();
      } else {
        const deleted = Number(result.deleted || 0);
        const failed = Number(result.failed || 0);
        const rejected = Number(result.rejected || 0);
        const status = failed || rejected ? "部分完成" : "删除完成";
        toast(`${status}：已删除 ${deleted} 项 · 失败 ${failed} 项 · 安全拦截 ${rejected} 项 · 释放 ${fmt(result.freed_size || 0)}`);
      }
      STATE.filePicked = new Set();
      await scanFiles();
    } else toast("操作未完成，请查看扫描结果与日志");
  } catch (e) { toast(`操作失败：${String(e.message || e).slice(0, 80)}`); }
  finally { if (btn) btn.disabled = STATE.filePicked.size === 0; }
}
/* ---------- 重复文件识别（每组始终保留一份，其余文件可手动勾选删除） ---------- */
/* 每一组重复文件里，第一份始终保留、不能勾选；其余文件只有在不受保护的位置才可以勾选删除。
 * dupItems 是所有文件的平铺列表，行内事件只传它在 dupItems 里的序号。 */
function resetDupState() {
  STATE.dupGroups = [];
  STATE.dupItems = [];
  STATE.dupPicked.clear();
  STATE.dupIncomplete = false;
}

function applyDuplicateScan(d) {
  resetDupState();
  (Array.isArray(d.groups) ? d.groups : []).forEach((g) => {
    const files = [];
    (Array.isArray(g && g.files) ? g.files : []).forEach((f) => {
      const i = STATE.dupItems.length;
      STATE.dupItems.push({ path: String((f && f.path) || ""), size: Number((g && g.size) || 0), group: STATE.dupGroups.length, keep: files.length === 0 });
      files.push({ i });
    });
    STATE.dupGroups.push({ size: Number((g && g.size) || 0), files });
  });
  // 扫描被截断时结果不完整，不允许据此删除；读取异常只是提示
  STATE.dupIncomplete = d.truncated === true;
}

function dupFileHtml(f) {
  const it = STATE.dupItems[f.i];
  if (!it) return "";
  const on = STATE.dupPicked.has(f.i);
  let slot;
  let cls = "dup-file";
  if (it.keep) {
    slot = '<span class="tag dup-keep">保留</span>';
  } else if (!isSelectableStorageFile(it.path)) {
    slot = '<span class="tag">受保护</span>';
    cls += " locked";
  } else {
    slot = '<label class="app-check"><input type="checkbox" aria-label="选择重复文件 ' + esc(it.path) + '"' + (on ? " checked" : "") +
      (STATE.dupIncomplete ? " disabled" : "") + ' onchange="toggleDupPick(' + f.i + ', this.checked)" /></label>';
  }
  return '<div class="' + cls + '"><span class="dup-slot">' + slot + '</span><span class="dup-path">' + esc(it.path) + "</span></div>";
}

function renderDupList() {
  const box = document.getElementById("duplicateList");
  if (!box) return;
  box.innerHTML = STATE.dupGroups.map((g, gi) => {
    // 可回收的是除保留的一份之外的部分
    const reclaim = g.files.length > 1 ? g.size * (g.files.length - 1) : 0;
    return '<div class="row-item dup-group"><div class="row-text"><h4>重复组 ' + (gi + 1) + " · " + g.files.length +
      " 个文件 · 每份 " + fmt(g.size) + '</h4><div class="dup-files">' + g.files.map(dupFileHtml).join("") +
      '</div></div><strong>' + fmt(reclaim) + "</strong></div>";
  }).join("") || '<div class="empty">没有发现符合条件的重复文件</div>';
  updateDupSummary();
}

function updateDupSummary() {
  const btn = document.getElementById("btnDeleteDuplicates");
  const sum = document.getElementById("dupSelSummary");
  const picked = STATE.dupItems.filter((_, i) => STATE.dupPicked.has(i));
  const total = picked.reduce((a, x) => a + Number(x.size || 0), 0);
  if (btn) btn.disabled = STATE.dupIncomplete || picked.length === 0;
  if (sum) sum.textContent = picked.length ? `已选 ${picked.length} 个重复文件 · ${fmt(total)}` : "未选择";
}

function toggleDupPick(i, on) {
  const it = STATE.dupItems[i];
  // 每组的第一份和受保护位置的文件永远不可选
  if (STATE.dupIncomplete || !it || it.keep || !isSelectableStorageFile(it.path)) return;
  if (on) STATE.dupPicked.add(i); else STATE.dupPicked.delete(i);
  updateDupSummary();
}

async function deleteSelectedDuplicates() {
  if (STATE.dupIncomplete) { toast("重复文件扫描不完整，已阻止删除；请重新扫描"); return; }
  const picked = STATE.dupItems.filter((_, i) => STATE.dupPicked.has(i));
  if (!picked.length) { toast("请先勾选要删除的重复文件"); return; }
  // 提交前再核对一遍：不含需要保留的那一份，每一组至少留一份，路径都在可选范围内
  if (picked.some((x) => x.keep || !isSelectableStorageFile(x.path))) { toast("选择中包含不允许删除的文件"); return; }
  const byGroup = {};
  picked.forEach((x) => { byGroup[x.group] = (byGroup[x.group] || 0) + 1; });
  const leavesNone = STATE.dupGroups.some((g, gi) => byGroup[gi] && byGroup[gi] >= g.files.length);
  if (leavesNone) { toast("每一组重复文件都要保留一份，已阻止删除"); return; }
  const total = picked.reduce((a, x) => a + Number(x.size || 0), 0);
  const useQ = isQuarantineEnabled();
  const qDays = (STATE.config && STATE.config.quarantine_days) || 3;
  const dupConfirm = useQ
    ? `将选中的 ${picked.length} 个重复文件（共 ${fmt(total)}）移入安全隔离区？\n每一组重复文件都会保留一份，隔离区保留 ${qDays} 天可随时还原。`
    : `永久删除选中的 ${picked.length} 个重复文件，共 ${fmt(total)}？\n每一组重复文件都会保留一份。此操作不可撤销。`;
  if (!confirm(dupConfirm)) return;
  const btn = document.getElementById("btnDeleteDuplicates");
  if (btn) btn.disabled = true;
  try {
    // 这些路径属于共享存储里的普通文件，走默认的 basic 档位（开启隔离区时先移入隔离区）
    const job = await runCleaner(picked.map((x) => x.path), "basic", { allowQuarantine: true });
    toast(useQ ? "已提交移入隔离区，正在等待结果" : "已提交删除任务，正在等待结果");
    const result = await waitCleanerResult(job.out);
    if (result && result.ok === true) {
      if (result.action === "move") {
        toast(`已移入隔离区 ${Number(result.moved || 0)} 项 · 拦截 ${Number(result.rejected || 0)} 项 · 共 ${fmt(result.total_bytes || 0)}`);
        if (typeof loadQuarantine === "function") loadQuarantine();
      } else {
        const deleted = Number(result.deleted || 0);
        const failed = Number(result.failed || 0);
        const rejected = Number(result.rejected || 0);
        toast(`${failed || rejected ? "部分完成" : "删除完成"}：已删除 ${deleted} 项 · 失败 ${failed} 项 · 安全拦截 ${rejected} 项 · 释放 ${fmt(result.freed_size || 0)}`);
      }
      await scanDuplicates();
    } else if (result && result.error === "already_running") toast("已有清理任务运行，本次未重复执行");
    else toast("操作未完成，请重新扫描确认");
  } catch (e) {
    toast(`删除失败：${String(e && e.message ? e : "").slice(0, 80)}`);
  } finally {
    updateDupSummary();
  }
}

async function scanDuplicates() {
  const btn = document.getElementById("btnScanDuplicates");
  const hint = document.getElementById("duplicateScanHint");
  const box = document.getElementById("duplicateList");
  if (!Bridge.ready) { toast("未连接 Root"); return; }
  btn.disabled = true;
  resetDupState();
  if (document.getElementById("btnDeleteDuplicates")) document.getElementById("btnDeleteDuplicates").disabled = true;
  hint.textContent = "正在按文件大小筛选，再对候选文件计算哈希并逐字节核验…";
  box.innerHTML = '<div class="empty">扫描中…</div>';
  try {
    const d = await scanCmd("duplicates /sdcard 1048576");
    applyDuplicateScan(d);
    renderDupList();
    const errors = Number(d.errors || 0);
    hint.textContent = "发现 " + STATE.dupGroups.length + " 组重复文件 · " +
      Number(d.duplicate_file_count || 0) + " 个文件 · 理论可回收 " +
      fmt(d.duplicate_bytes_reclaimable || 0) +
      (d.truncated ? " · 已达到扫描/哈希/核验预算，结果不完整" : " · 扫描完整") +
      " · 哈希读取 " + fmt(d.hashed_bytes || 0) +
      " · 内容核验 " + fmt(d.compared_bytes || 0) +
      (errors ? " · 读取异常 " + errors + " 处" : "") +
      (STATE.dupIncomplete ? " · 扫描不完整，暂不能选择删除" : " · 每组第一份始终保留");
  } catch (e) {
    resetDupState();
    hint.textContent = "扫描失败：" + String(e.message || e).slice(0, 100);
    box.innerHTML = '<div class="empty">暂时无法完成重复文件识别</div>';
    updateDupSummary();
  } finally {
    btn.disabled = false;
  }
}

/* ---------- 应用缓存（分页） ---------- */
async function resetCacheList() {
  STATE.cache = [];
  STATE.cacheAll = [];
  STATE.cacheIndex = new Map();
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
  // cleanable_size 不含“没有读完”的应用；旧版引擎没有这个字段时按总量显示
  STATE.cacheCleanable = num(d.cleanable_size, STATE.cacheTotal);
  STATE.cachePartialApps = num(d.partial_apps, 0);
  STATE.cacheMatched = Number(d.matched || 0);
  STATE.appTotal = Number(d.scanned_apps || 0);
  STATE.cacheAll = Array.isArray(d.items) ? d.items : [];
  STATE.cacheIndex = new Map(STATE.cacheAll.map((it, i) => [it, i]));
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

/* 应用缓存的选择规则：只有“没有读完”（partial）的应用不可选；运行中的应用可以选，只加标记。
 * 整个列表只在扫描被截断（truncated）时禁用；读取异常（errors）只是提示，不禁用。 */
function cacheItemSelectable(it) {
  return !STATE.cacheTruncated && !!it && it.partial !== true;
}

/* 摘要用可清理的大小：有应用的缓存没读完时，它与总量不同。 */
function cacheCleanableSize() {
  const total = Number(STATE.cacheTotal || 0);
  return Number.isFinite(STATE.cacheCleanable) ? STATE.cacheCleanable : total;
}

function renderCacheList() {
  const box = document.getElementById("appList");
  const f = (document.getElementById("cacheFilter").value || "").trim().toLowerCase();
  const match = (x) => !f || String(x.package || "").toLowerCase().includes(f) || appName(x.package).toLowerCase().includes(f);
  /* 有搜索词时在全量 STATE.cacheAll 中搜索，避免第 51+ 个应用搜不到。
   * 行号始终指向 STATE.cacheAll，分页或搜索后勾选/加白不会改到别的应用。 */
  const source = f ? STATE.cacheAll : STATE.cache;
  const list = source.map((it) => ({ it, i: STATE.cacheIndex.get(it) }))
    .filter((x) => x.i !== undefined && match(x.it));

  document.getElementById("cacheCount").textContent = STATE.cacheTruncated
    ? `不完整 · ${f ? list.length : STATE.cacheShown} 项`
    : (f ? `${list.length} / ${STATE.cacheAll.length} 项`
      : (Number.isFinite(STATE.cacheMatched) && STATE.cacheMatched ? `${STATE.cacheShown} / ${STATE.cacheMatched}` : String(STATE.cacheShown)));
  const total = Number(STATE.cacheTotal || 0);
  document.getElementById("sumCache").textContent = fmt(cacheCleanableSize() !== total ? cacheCleanableSize() : total);
  renderCacheHint();
  document.getElementById("moreRow").hidden = !STATE.cacheHasMore;

  if (!list.length) {
    box.innerHTML = '<div class="empty">没有匹配的应用缓存</div>';
    updateSelSummary();
    return;
  }

  box.innerHTML = list.map(({ it, i }) => {
    const on = STATE.selected.has(it.package);
    const ic = iconOf(it.package);
    const partial = it.partial === true;
    const tags = (partial ? '<span class="tag l2">未读完，暂不可清理</span>' : "") +
      (it.running === true ? '<span class="tag run">运行中</span>' : "");
    return `
      <div class="app-row ${on ? "picked" : ""} ${partial ? "muted-row" : ""}" data-i="${i}">
        <label class="app-check"><input type="checkbox" aria-label="清理 ${esc(appName(it.package))} 的缓存" ${on ? "checked" : ""} ${cacheItemSelectable(it) ? "" : "disabled"} onchange="togglePick(${i}, this.checked)" /></label>
        <div class="app-icon" aria-hidden="true" style="--icon-bg:${ic.color}">${esc(ic.ch)}</div>
        <div class="app-meta">
          <div class="app-name">${esc(appName(it.package))}</div>
          <div class="app-pkg">${esc(it.package)}</div>
          ${tags ? `<div class="app-tags">${tags}</div>` : ""}
        </div>
        <div class="app-size ${it.size > 1073741824 ? "big" : ""}">${fmt(it.size)}</div>
        <button class="btn tiny" title="加入白名单" onclick="quickWhitelistCache(${i})">加白</button>
      </div>`;
  }).join("");
  updateSelSummary();
}

/* 应用缓存面板的说明行：可清理与总量、读取异常、没读完的应用数。 */
function renderCacheHint() {
  const el = document.getElementById("cacheHint");
  if (!el) return;
  if (!STATE.cacheAll.length) {
    el.textContent = STATE.cacheTruncated ? "缓存扫描不完整，暂不能选择清理，请重新扫描" : "";
    return;
  }
  const total = Number(STATE.cacheTotal || 0);
  const cleanable = cacheCleanableSize();
  const parts = [];
  if (cleanable !== total) parts.push(`可清理 ${fmt(cleanable)}，全部缓存 ${fmt(total)}`);
  if (STATE.cachePartialApps > 0) parts.push(`${STATE.cachePartialApps} 个应用的缓存没有读完，已标为不可清理`);
  if (STATE.cacheTruncated) parts.push("扫描不完整，暂不能选择清理，请重新扫描");
  else if (STATE.cacheErrors > 0) parts.push(`读取异常 ${STATE.cacheErrors} 处，列表可能偏少`);
  el.textContent = parts.join(" · ");
}

function togglePick(i, on) {
  const it = STATE.cacheAll[i];
  if (!cacheItemSelectable(it)) return;
  if (on) STATE.selected.add(it.package); else STATE.selected.delete(it.package);
  const row = document.querySelector(`#appList .app-row[data-i="${i}"]`);
  if (row) row.classList.toggle("picked", on);
  updateSelSummary();
}

function selectAllApps(on) {
  if (on && STATE.cacheTruncated) { toast("缓存扫描不完整，暂不能选择清理；请重新扫描"); return; }
  const f = (document.getElementById("cacheFilter").value || "").trim().toLowerCase();
  const inView = (it) => !f || String(it.package || "").toLowerCase().includes(f) || appName(it.package).toLowerCase().includes(f);
  STATE.cacheAll.forEach((it) => {
    if (!inView(it) || it.partial === true) return; // 没有读完的应用不参与全选
    if (on) STATE.selected.add(it.package); else STATE.selected.delete(it.package);
  });
  renderCacheList();
}

function updateSelSummary() {
  const picked = STATE.cacheAll.filter((x) => STATE.selected.has(x.package) && x.partial !== true);
  const n = picked.length;
  const total = picked.reduce((a, b) => a + Number(b.size || 0), 0);
  document.getElementById("selSummary").textContent = n ? `已选 ${n} 个 · ${fmt(total)}` : "未选择";
  document.getElementById("btnCleanSel").disabled = n === 0 || STATE.cacheTruncated;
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
    const rawLv = String(it.risk || "L2").toLowerCase();
    const lv = /^l[1-4]$/.test(rawLv) ? rawLv : "l2";
    const eligible = it.cleanup_allowed === true;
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
        <label class="app-check"><input type="checkbox" aria-label="选择残留目录 ${esc(pkg)}" ${on ? "checked" : ""} ${eligible && !STATE.corpseTruncated && STATE.corpseErrors === 0 ? "" : "disabled"} onchange="toggleCorpse(${index}, this.checked)" /></label>
        <div class="app-icon" aria-hidden="true" style="--icon-bg:${big ? "var(--danger-bg)" : ic.color}">${esc(ic.ch)}</div>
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
  const useQ = isQuarantineEnabled();
  const qDays = (STATE.config && STATE.config.quarantine_days) || 3;
  const msg = useQ
    ? `将 ${STATE.corpsePicked.size} 个残留目录移入安全隔离区（保留 ${qDays} 天可恢复）？`
    : `清理 ${STATE.corpsePicked.size} 个残留目录？将清空所选目录内容并将目录本身一并删除，删除不可撤销，不动其他路径。`;
  if (!confirm(msg)) return;
  const paths = [...STATE.corpsePicked].filter((p) =>
    STATE.corpse.some((x) => x.path === p && (x.cleanup_allowed === true || x.manual_confirm_only === true)));
  if (!paths.length) { toast("没有可人工确认的残留目录"); return; }
  const btn = document.getElementById("btnCleanCorpse");
  btn.disabled = true;
  try {
    const job = await runCleaner(paths, "basic", { allowQuarantine: true });
    toast(useQ ? "已开始移入隔离区，完成后自动刷新" : "已开始清理残留目录，完成后自动刷新");
    (async () => {
      try {
        const res = await waitCleanerResult(job.out);
        if (res && res.error === "already_running") toast("已有清理任务运行，本次未重复执行");
        else if (res && res.ok === true) {
          if (res.action === "move") {
            toast(`已移入隔离区 ${Number(res.moved || 0)} 项 · 拦截 ${Number(res.rejected || 0)} · 共 ${fmt(res.total_bytes || 0)}`);
            if (typeof loadQuarantine === "function") loadQuarantine();
          } else {
            const deleted = Number(res.deleted || 0);
            const failed = Number(res.failed || 0);
            const rejected = Number(res.rejected || 0);
            toast(`${failed || rejected ? "部分完成" : "清理完成"}：已处理 ${deleted} 项 · 失败 ${failed} · 安全拦截 ${rejected} · 释放 ${fmt(res.freed_size || 0)}`);
          }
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
let _appSizeCache = null, _appSizeAt = 0, _appSizeShownAt = 0;

function renderAppSize(d) {
  const box = document.getElementById("appsizeList");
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
        <div class="app-icon" aria-hidden="true" style="--icon-bg:${ic.color}">${esc(ic.ch)}</div>
        <div class="app-meta">
          <div class="app-name">${esc(appName(it.package))}</div>
          <div class="app-pkg">私有数据 ${fmt(it.data)} · 外部 ${fmt(it.ext)}${it.obb ? ` · obb ${fmt(it.obb)}` : ""}</div>
        </div>
        <div class="app-size big">${fmt(it.total)}</div>
      </div>`;
  }).join("");
}

async function loadAppSize() {
  const btn = document.getElementById("btnAppsize");
  const box = document.getElementById("appsizeList");
  if (!Bridge.ready) { toast("未连接 Root"); return; }
  // 90 秒内已统计过：先秒出上次结果，再点一次才重新统计（全盘统计约 2-4 秒）
  if (_appSizeCache && Date.now() - _appSizeAt < 90000 && _appSizeShownAt !== _appSizeAt) {
    _appSizeShownAt = _appSizeAt;
    renderAppSize(_appSizeCache);
    toast("显示 90 秒内的统计结果，再点一次重新统计");
    return;
  }
  btn.disabled = true;
  box.innerHTML = '<div class="empty">统计中，大目录需要十几秒…</div>';
  try {
    const r = await execCmd(`${SHELL} "${CTL_SCRIPT}" scan appsize 25`, 90000);
    const d = parseLoose(r.stdout);
    if (!d || !d.items) throw new Error("无数据");
    _appSizeCache = d; _appSizeAt = Date.now(); _appSizeShownAt = _appSizeAt;
    renderAppSize(d);
  } catch (e) {
    box.innerHTML = `<div class="empty">统计失败：${esc(String(e.message || e).slice(0, 60))}</div>`;
  } finally {
    btn.disabled = false;
  }
}

/* ---------- 深度清理 / 专项清理 ---------- */
const DEEP_TIERS = "basic,deep";
const DEEP_PAGE = 50; // 每个类别先显示这么多条，其余点“显示更多”
const TIER_VIEW = {
  deep: { list: "deepList", hint: "deepHint", btn: "btnCleanDeep", sum: "deepSelSummary", count: "deepCount" },
  special: { list: "specialList", hint: "specialHint", btn: "btnCleanSpecial", sum: "specialSelSummary", count: null },
};

/* 新一轮扫描前清空上一轮的选择：序号只对当前这批条目有意义。 */
function resetTierState(st) {
  st.items = [];
  st.blocked = [];
  st.cats = [];
  st.picked.clear();
  st.pickedCats.clear();
  st.shown = {};
  st.truncated = false;
  st.errors = 0;
  st.total = 0;
  st.blockedCount = 0;
  return st;
}

/* 只有引擎明确允许清理、且路径是绝对路径的条目才带复选框。 */
function isCleanableTierItem(x) {
  return !!(x && x.cleanup_allowed === true && typeof x.path === "string" && x.path.startsWith("/"));
}

function applyTierScan(st, d) {
  resetTierState(st);
  const ok = [];
  const no = [];
  (Array.isArray(d.items) ? d.items : []).forEach((x) => {
    if (isCleanableTierItem(x)) ok.push(x);
    else if (x && typeof x === "object") no.push(x);
  });
  st.items = ok;
  st.blocked = no;
  st.cats = (Array.isArray(d.categories) ? d.categories : [])
    .filter((c) => c && typeof c.category === "string")
    .map((c) => ({ category: c.category, label: String(c.label || c.category) }));
  // categories 里没有、但条目里出现的类别也补一个分组，保证每个条目都有归属
  const known = {};
  st.cats.forEach((c) => { known[c.category] = true; });
  const addMissing = (list) => list.forEach((x) => {
    const cat = String(x.category || "");
    if (!cat || known[cat]) return;
    known[cat] = true;
    st.cats.push({ category: cat, label: String(x.label || cat) });
  });
  addMissing(st.items);
  addMissing(st.blocked);
  st.total = Number(d.total_size || 0);
  st.blockedCount = Number(d.blocked || 0);
  st.truncated = d.truncated === true;
  st.errors = Number(d.errors || 0);
  st.scanned = true;
}

async function scanTier(which) {
  if (!Bridge.ready) { toast("未连接 Root"); return; }
  const st = STATE[which];
  const v = TIER_VIEW[which];
  if (!st || !v || st.busy) return;
  st.busy = true;
  const btn = document.getElementById("btn" + (which === "special" ? "SpecialScan" : "DeepScan"));
  if (btn) btn.disabled = true;
  renderTierList(which, true);
  try {
    // 档位是固定值：普通 + 深度，或只看专项（聊天媒体）
    const d = await scanCmd("deep " + (which === "special" ? "special" : DEEP_TIERS), 90000);
    applyTierScan(st, d);
    setTierHint(which, tierHintText(st, which));
  } catch (e) {
    resetTierState(st);
    setTierHint(which, "扫描失败：" + String(e && e.message ? e.message : e).slice(0, 100));
  } finally {
    st.busy = false;
    if (btn) btn.disabled = false;
    renderTierList(which, false);
  }
}

function scanDeep() { return scanTier("deep"); }
function scanSpecial() { return scanTier("special"); }

function setTierHint(which, text) {
  const el = document.getElementById(TIER_VIEW[which].hint);
  if (el) el.textContent = text;
}

function tierHintText(st, which) {
  if (!st.items.length && !st.blocked.length) {
    return which === "special" ? "没有发现微信 / QQ 的聊天媒体" : "没有发现可清理的缓存";
  }
  const parts = [`${which === "special" ? "聊天媒体" : "可清理缓存"} ${st.items.length} 项 · ${fmt(st.total)}`];
  if (st.blocked.length) parts.push(`${st.blocked.length} 项暂不可清理`);
  if (st.errors > 0) parts.push(`读取异常 ${st.errors} 处`);
  // 扫描不完整时列出的条目仍然可以清理，但要提示结果可能偏少
  if (st.truncated || st.errors > 0) parts.push("扫描不完整，结果可能偏少");
  return parts.join(" · ");
}

/* 引擎给出的不可清理原因 → 给用户看的一句话；不认识的原因统一显示“暂不可清理”。 */
function deepBlockReason(it) {
  if (it && it.reason === "app_running") return "应用正在运行，关闭后可清理";
  if (it && it.reason === "whitelisted") return "已在白名单";
  return "暂不可清理";
}

/* 按类别分组：items 是可清理条目（带上它在 st.items 里的序号），blocked 是只展示的条目。 */
function tierGroups(st) {
  return st.cats.map((c, ci) => ({
    ci, cat: c.category, label: c.label,
    items: st.items.map((it, i) => ({ it, i })).filter((x) => x.it.category === c.category),
    blocked: st.blocked.filter((b) => b.category === c.category),
  }));
}

function tierGroupSize(g) {
  return g.items.reduce((a, x) => a + Number(x.it.size || 0), 0);
}

function renderTierList(which, loading) {
  const v = TIER_VIEW[which];
  const st = STATE[which];
  const box = document.getElementById(v.list);
  if (!st || !box) return;
  const count = v.count ? document.getElementById(v.count) : null;
  if (loading) {
    box.innerHTML = '<div class="empty">正在扫描…</div>';
    if (count) count.textContent = "…";
  } else if (!st.scanned) {
    box.innerHTML = which === "special"
      ? '<div class="empty">点按钮查看占用；这里不会自动选择，也不会自动清理</div>'
      : '<div class="empty">点“扫描可清理缓存”读取可重新生成的缓存</div>';
    if (count) count.textContent = "0";
  } else {
    box.innerHTML = tierGroups(st).map((g) =>
      (which === "special" ? specialGroupHtml(st, g) : deepGroupHtml(st, g))).join("") ||
      '<div class="empty">' + (which === "special" ? "没有发现微信 / QQ 的聊天媒体" : "没有发现可清理的缓存") + '</div>';
    if (count) count.textContent = String(st.items.length);
  }
  updateTierSummary(which);
}

/* 重绘列表并保持滚动位置（展开、显示更多之后不跳回顶部）。 */
function rerenderTierList(which) {
  const box = document.getElementById(TIER_VIEW[which].list);
  const top = box ? box.scrollTop : 0;
  renderTierList(which, false);
  if (box) box.scrollTop = top;
}

function tierGroupMeta(st, g, pickedN) {
  let text = fmt(tierGroupSize(g)) + (g.items.length ? ` · ${g.items.length} 项` : "");
  if (pickedN) text += ` · 已选 ${pickedN}`;
  if (g.blocked.length) text += ` · ${g.blocked.length} 项暂不可清理`;
  return text;
}

/* 深度清理的分组：标题行有“全选本类”的复选框，点标题折叠或展开，组内每条各有复选框。 */
function deepGroupHtml(st, g) {
  const closed = st.closed.has(g.cat);
  const shown = st.shown[g.cat] || DEEP_PAGE;
  const visible = g.items.slice(0, shown);
  const pickedN = g.items.filter((x) => st.picked.has(x.i)).length;
  return '<div class="cat-group' + (closed ? " closed" : "") + '" data-cat="' + g.ci + '">' +
    '<div class="cat-head">' +
      '<label class="app-check"><input type="checkbox" aria-label="选择类别 ' + esc(g.label) + '"' +
        (g.items.length && pickedN === g.items.length ? " checked" : "") +
        (g.items.length ? "" : " disabled") + ' onchange="toggleDeepCat(' + g.ci + ', this.checked)" /></label>' +
      '<button type="button" class="cat-toggle" onclick="toggleDeepGroup(' + g.ci + ')" aria-expanded="' + (closed ? "false" : "true") + '">' +
        "<strong>" + esc(g.label) + "</strong>" +
        "<small>" + esc(tierGroupMeta(st, g, pickedN)) + "</small>" +
      "</button>" +
    "</div>" +
    (closed ? "" : '<div class="cat-items">' +
      visible.map((x) => tierRowHtml(x.it, x.i, st.picked.has(x.i), true)).join("") +
      g.blocked.map(tierBlockedRowHtml).join("") +
      (g.items.length > shown
        ? '<div class="btn-row"><button class="btn tiny" onclick="showMoreDeep(' + g.ci + ')">显示更多（还有 ' + (g.items.length - shown) + " 项）</button></div>"
        : "") +
    "</div>") +
  "</div>";
}

/* 专项清理的分组：只有类别一级的复选框，组内条目只列出供核对。 */
function specialGroupHtml(st, g) {
  const closed = st.closed.has(g.cat);
  const on = st.pickedCats.has(g.cat);
  return '<div class="cat-group' + (closed ? " closed" : "") + (on ? " picked" : "") + '" data-cat="' + g.ci + '">' +
    '<div class="cat-head">' +
      '<label class="app-check"><input type="checkbox" aria-label="选择类别 ' + esc(g.label) + '"' + (on ? " checked" : "") +
        (g.items.length ? "" : " disabled") + ' onchange="toggleSpecialCat(' + g.ci + ', this.checked)" /></label>' +
      '<button type="button" class="cat-toggle" onclick="toggleSpecialGroup(' + g.ci + ')" aria-expanded="' + (closed ? "false" : "true") + '">' +
        "<strong>" + esc(g.label) + "</strong>" +
        "<small>" + esc(tierGroupMeta(st, g, 0)) + "</small>" +
      "</button>" +
    "</div>" +
    (closed ? "" : '<div class="cat-items">' +
      g.items.map((x) => tierRowHtml(x.it, -1, false, false)).join("") +
      g.blocked.map(tierBlockedRowHtml).join("") +
    "</div>") +
  "</div>";
}

/* 条目行：应用图标、名称、说明、完整路径和大小。行内事件只传序号，路径等动态文字一律 esc()。 */
function tierRowHtml(it, i, on, withCheck) {
  const pkg = String(it.package || "");
  const ic = iconOf(pkg);
  const recent = Number(it.recent || 0);
  return '<div class="app-row tier-row' + (on ? " picked" : "") + '"' + (withCheck ? ' data-i="' + i + '"' : "") + ">" +
    (withCheck
      ? '<label class="app-check"><input type="checkbox" aria-label="选择清理项 ' + esc(pkg ? appName(pkg) : String(it.label || "缓存")) + '"' + (on ? " checked" : "") +
        ' onchange="toggleDeepPick(' + i + ', this.checked)" /></label>'
      : '<span class="app-check"></span>') +
    '<div class="app-icon" aria-hidden="true" style="--icon-bg:' + ic.color + '">' + esc(ic.ch) + "</div>" +
    '<div class="app-meta">' +
      '<div class="app-name">' + esc(pkg ? appName(pkg) : String(it.label || "缓存")) + "</div>" +
      '<div class="app-pkg">' + esc(it.desc || "") + (it.running === true ? '<span class="tag run">运行中</span>' : "") + "</div>" +
    "</div>" +
    '<div class="app-size">' + fmt(it.size || 0) +
      (recent > 0 ? "<small>近期文件保留 " + fmt(recent) + "</small>" : "") + "</div>" +
    '<div class="app-path">' + esc(it.path) + "</div>" +
  "</div>";
}

/* 不可清理的条目：置灰、复选框禁用，并写明原因。 */
function tierBlockedRowHtml(it) {
  const pkg = String(it.package || "");
  const ic = iconOf(pkg);
  return '<div class="app-row tier-row muted-row">' +
    '<label class="app-check"><input type="checkbox" aria-label="受保护，不可选择" disabled /></label>' +
    '<div class="app-icon" aria-hidden="true" style="--icon-bg:' + ic.color + '">' + esc(ic.ch) + "</div>" +
    '<div class="app-meta">' +
      '<div class="app-name">' + esc(pkg ? appName(pkg) : String(it.label || "缓存")) + "</div>" +
      '<div class="app-pkg">' + esc(deepBlockReason(it)) + (it.running === true && it.reason !== "app_running" ? " · 应用正在运行" : "") + "</div>" +
    "</div>" +
    '<div class="app-size">' + fmt(it.size || 0) + "</div>" +
    '<div class="app-path">' + esc(it.path) + "</div>" +
  "</div>";
}

function pickedTierItems(st, which) {
  if (which === "special") return st.items.filter((x) => st.pickedCats.has(x.category));
  return st.items.filter((_, i) => st.picked.has(i));
}

function pickedTierNames(st) {
  return st.cats.filter((c) => st.pickedCats.has(c.category)).map((c) => c.label);
}

function updateTierSummary(which) {
  const v = TIER_VIEW[which];
  const st = STATE[which];
  const btn = document.getElementById(v.btn);
  const sum = document.getElementById(v.sum);
  if (!st || !btn || !sum) return;
  const picked = pickedTierItems(st, which);
  const total = picked.reduce((a, x) => a + Number(x.size || 0), 0);
  // busy：正在扫描；cleaning：清理任务在后台执行、等待结果
  btn.disabled = !st.scanned || st.busy || st.cleaning || picked.length === 0;
  if (which === "special") {
    const names = pickedTierNames(st);
    btn.textContent = "清理所选类别";
    sum.textContent = names.length
      ? `已选：${names.join("、")} · ${picked.length} 项，约 ${fmt(total)}`
      : "未选择类别";
  } else {
    btn.textContent = picked.length ? `清理所选（${picked.length} 项，约 ${fmt(total)}）` : "清理所选";
    sum.textContent = picked.length
      ? `已选 ${picked.length} / ${st.items.length} 项 · ${fmt(total)}`
      : (st.items.length ? `共 ${st.items.length} 项可清理，勾选类别前的复选框可全选` : "没有可清理的条目");
  }
}

function toggleDeepPick(i, on) {
  const st = STATE.deep;
  const it = st.items[i];
  if (!st.scanned || st.busy || !isCleanableTierItem(it)) return;
  if (on) st.picked.add(i); else st.picked.delete(i);
  const box = document.getElementById("deepList");
  const row = box ? box.querySelector('.app-row[data-i="' + i + '"]') : null;
  if (row) row.classList.toggle("picked", on);
  syncDeepHeads();
  updateTierSummary("deep");
}

/* 类别前的复选框：选中或取消该类别下全部可清理条目。 */
function toggleDeepCat(ci, on) {
  const st = STATE.deep;
  const g = tierGroups(st)[ci];
  if (!st.scanned || st.busy || !g || !g.items.length) return;
  const box = document.getElementById("deepList");
  g.items.forEach((x) => {
    if (on) st.picked.add(x.i); else st.picked.delete(x.i);
    const row = box ? box.querySelector('.app-row[data-i="' + x.i + '"]') : null;
    if (row) row.classList.toggle("picked", on);
  });
  syncDeepHeads();
  updateTierSummary("deep");
}

/* 只更新各分组标题（复选框状态和“已选”数量），不重绘列表，滚动位置不会跳。 */
function syncDeepHeads() {
  const st = STATE.deep;
  const box = document.getElementById("deepList");
  if (!box) return;
  const groups = tierGroups(st);
  box.querySelectorAll(".cat-group").forEach((el) => {
    const g = groups[Number(el.dataset.cat)];
    if (!g) return;
    const pickedN = g.items.filter((x) => st.picked.has(x.i)).length;
    const input = el.querySelector(".cat-head input");
    if (input) {
      input.checked = g.items.length > 0 && pickedN === g.items.length;
      input.indeterminate = pickedN > 0 && pickedN < g.items.length;
    }
    const meta = el.querySelector(".cat-toggle small");
    if (meta) meta.textContent = tierGroupMeta(st, g, pickedN);
  });
}

function toggleDeepGroup(ci) { toggleTierGroup("deep", ci); }
function toggleSpecialGroup(ci) { toggleTierGroup("special", ci); }

function toggleTierGroup(which, ci) {
  const st = STATE[which];
  const c = st.cats[ci];
  if (!c) return;
  if (st.closed.has(c.category)) st.closed.delete(c.category); else st.closed.add(c.category);
  rerenderTierList(which);
}

function showMoreDeep(ci) {
  const st = STATE.deep;
  const c = st.cats[ci];
  if (!c) return;
  st.shown[c.category] = (st.shown[c.category] || DEEP_PAGE) + DEEP_PAGE;
  rerenderTierList("deep");
}

function toggleSpecialCat(ci, on) {
  const st = STATE.special;
  const c = st.cats[ci];
  if (!st.scanned || st.busy || !c) return;
  if (on && !st.items.some((x) => x.category === c.category)) return;
  if (on) st.pickedCats.add(c.category); else st.pickedCats.delete(c.category);
  const box = document.getElementById("specialList");
  const group = box ? box.querySelector('.cat-group[data-cat="' + ci + '"]') : null;
  if (group) {
    group.classList.toggle("picked", on);
    const input = group.querySelector(".cat-head input");
    if (input) input.checked = on;
  }
  updateTierSummary("special");
}

function tierCleanToast(res) {
  if (res && res.action === "move") {
    return `已移入隔离区 ${Number(res.moved || 0)} 项 · 拦截 ${Number(res.rejected || 0)} 项 · 共 ${fmt(res.total_bytes || 0)}`;
  }
  const deleted = Number(res.deleted || 0);
  const failed = Number(res.failed || 0);
  const rejected = Number(res.rejected || 0);
  return `${failed || rejected ? "部分完成" : "清理完成"}：已处理 ${deleted} 项 · 失败 ${failed} · 安全拦截 ${rejected} · 释放 ${fmt(res.freed_size || 0)}`;
}

/* 在后台等待清理结果，成功后重新扫描。paths 只来自当前扫描结果里引擎允许清理的条目。 */
function waitTierClean(job, which) {
  return (async () => {
    try {
      const res = await waitCleanerResult(job.out, 120000);
      if (res && res.error === "already_running") toast("已有清理任务运行，本次未重复执行");
      else if (res && res.ok === true) {
        toast(tierCleanToast(res));
        if (res.action === "move" && typeof loadQuarantine === "function") loadQuarantine();
        await scanTier(which);
      } else toast("清理仍在后台执行，稍后请重新扫描");
    } catch (e) {
      toast(`清理状态读取失败：${String(e && e.message ? e.message : e).slice(0, 45)}`);
    } finally {
      STATE[which].cleaning = false;
      updateTierSummary(which);
    }
  })();
}

async function cleanDeepSelected() {
  const st = STATE.deep;
  if (!st.scanned || st.busy || st.cleaning) { toast("请先扫描可清理缓存"); return; }
  const picked = pickedTierItems(st, "deep");
  if (!picked.length) { toast("请先勾选要清理的缓存"); return; }
  const total = picked.reduce((a, x) => a + Number(x.size || 0), 0);
  if (!confirm(`清理所选 ${picked.length} 项缓存，约 ${fmt(total)}？\n只清理勾选的缓存目录，应用之后会按需重新下载。`)) return;
  st.cleaning = true;
  updateTierSummary("deep");
  try {
    const job = await runCleaner(picked.map((x) => x.path), DEEP_TIERS);
    toast("已开始清理，完成后自动重新扫描");
    await waitTierClean(job, "deep");
  } catch (e) {
    st.cleaning = false;
    toast(String(e && e.message ? e.message : e).slice(0, 60));
    updateTierSummary("deep");
  }
}

/* 聊天媒体删除后无法恢复：先勾选类别，再确认两次，第二次确认框写明类别名称。 */
async function cleanSpecialSelected() {
  const st = STATE.special;
  if (!st.scanned || st.busy || st.cleaning) { toast("请先查看聊天媒体占用"); return; }
  const names = pickedTierNames(st);
  const picked = pickedTierItems(st, "special");
  if (!names.length || !picked.length) { toast("请先勾选要清理的类别"); return; }
  const total = picked.reduce((a, x) => a + Number(x.size || 0), 0);
  // 应用正在运行时删除它正在使用的媒体，容易出现破损的聊天记录：在第一次确认时提醒
  const running = picked.some((x) => x.running === true);
  if (!confirm(`将清理所选类别：${names.join("、")}\n共 ${picked.length} 项，约 ${fmt(total)}。` +
    (running ? "\n相关应用正在运行，建议先退出应用后再清理。" : ""))) return;
  const useQ = isQuarantineEnabled();
  const qDays = (STATE.config && STATE.config.quarantine_days) || 3;
  if (!confirm(useQ
    ? `再次确认：将「${names.join("、")}」移入安全隔离区（保留 ${qDays} 天可恢复）？`
    : `再次确认：删除「${names.join("、")}」？\n聊天图片、视频和文件删除后，在聊天中将无法再查看，且无法恢复。`)) return;
  st.cleaning = true;
  updateTierSummary("special");
  try {
    const job = await runCleaner(picked.map((x) => x.path), "special", { allowQuarantine: true });
    toast(useQ ? "已开始移入隔离区，完成后自动重新扫描" : "已开始清理，完成后自动重新扫描");
    await waitTierClean(job, "special");
  } catch (e) {
    st.cleaning = false;
    toast(String(e && e.message ? e.message : e).slice(0, 60));
    updateTierSummary("special");
  }
}

/* “深度清理”开关只控制自动清理（一键清理和定时清理）。这里的手动清理不受它影响，
 * 开关关闭时在卡片顶部提示，并提供开启按钮。 */
let _deepSwitchBusy = false;
async function loadDeepSwitch() {
  if (!Bridge.ready || _deepSwitchBusy) return;
  _deepSwitchBusy = true;
  try {
    const d = await loadStatusShared(60000);
    if (d && d.config && typeof d.config === "object") STATE.config = d.config;
  } catch (_) { /* 读不到状态时保持上次的显示 */ }
  finally {
    _deepSwitchBusy = false;
    renderDeepNotice();
  }
}

function renderDeepNotice() {
  const banner = document.getElementById("deepOffBanner");
  if (banner) banner.hidden = !(STATE.config && STATE.config.deep_cleaning === false);
}

async function enableDeepCleaning() {
  if (STATE.config && STATE.config.deep_cleaning === true) { renderDeepNotice(); return; }
  await setConfig("deep_cleaning", true); // 保存并应用后 refreshOverview 会更新 STATE.config
  renderDeepNotice();
}

/* ---------- 清理执行 ---------- */
/* clean_scan 接受的档位：路径只以 base64 传输，档位只允许下面三个固定值。 */
const CLEAN_TIERS = ["basic", "basic,deep", "special"];

/*
 * 清理放到后台跑：使用 POSIX 原生 trap '' HUP 替代可选的 nohup applet，
 * 在无 BusyBox 的 KernelSU Next / APatch / 精简 ROM 上也能稳定后台执行。
 */
async function runCleaner(paths, tiers, opts) {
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
  // 档位只接受固定值：basic（应用缓存、系统垃圾、残留、文件）、basic,deep（深度清理）、special（专项清理）
  const tier = CLEAN_TIERS.indexOf(tiers) >= 0 ? tiers : "basic";
  const useQuarantine = !!(opts && opts.allowQuarantine && isQuarantineEnabled());
  const actionCmd = useQuarantine
    ? `${SHELL} "${CTL_SCRIPT}" quarantine move ${tier}`
    : `${SHELL} "${CTL_SCRIPT}" clean_scan apply ${tier}`;
  /* set -C 让结果文件以独占方式创建，再由后台任务继承已打开的描述符。 */
  const cmd = "set -C; exec 3>'" + out + "' || exit 1; (trap '' HUP; { " + script + "; } | " +
    actionCmd + " >&3 2>&1) </dev/null >/dev/null 2>&1 & exec 3>&-";
  const started = await execCmd(cmd, 8000);
  if (started.errno !== 0) throw new Error("无法创建清理结果文件");
  return { background: true, out, quarantined: useQuarantine };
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
    await sleep(300);
  }
  return null;
}

async function cleanSelected() {
  if (!STATE.selected.size) { toast("没有选中应用"); return; }
  if (STATE.cacheTruncated) { toast("缓存扫描不完整，已阻止清理；请重新扫描"); return; }
  // 拉全量拿完整路径（列表是分页的）
  let full;
  try { full = await scanCmd("cache 0 0 0"); }
  catch (e) { toast(`获取清单失败：${String(e.message || e).slice(0, 50)}`); return; }

  // 只有扫描被截断才阻止清理；读取异常只是提示。没有读完的应用不参与清理。
  if (full.truncated === true) {
    toast("缓存扫描不完整（达到扫描上限），已阻止清理；请重新扫描后重试");
    return;
  }
  const errors = Number(full.errors || 0);
  const chosen = (full.items || []).filter((x) => STATE.selected.has(x.package));
  const picked = chosen.filter((x) => x.partial !== true);
  const skipped = chosen.length - picked.length;
  const paths = [];
  picked.forEach((it) => (it.paths || []).forEach((p) => paths.push(p)));
  if (!paths.length) { toast("没有可清理路径"); return; }
  const total = picked.reduce((a, b) => a + Number(b.size || 0), 0);
  const notes = [];
  if (skipped) notes.push(`${skipped} 个应用的缓存没有读完，本次不清理`);
  if (errors) notes.push(`扫描时有 ${errors} 处读取异常，结果可能偏少`);
  if (!confirm(`清理 ${picked.length} 个应用的缓存，约 ${fmt(total)}？\n只清 cache 目录，不动 files/数据库/媒体。${notes.length ? "\n" + notes.join("；") : ""}`)) return;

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
  // set_config_apply：保存配置并应用服务合并成一次 exec，少一次桥调用和一次 init_env
  const r = await execCmd(`${SHELL} "${CTL_SCRIPT}" set_config_apply ${key} ${val ? "true" : "false"}`, 20000);
  const saved = parseLoose(r.stdout);
  if (r.errno !== 0 || !saved || saved.status !== "ok") {
    toast("保存失败，正在恢复实际状态");
    await refreshOverview(true);
    return;
  }
  toast("已保存并应用");
  await refreshOverview(true);
}

async function applyServices() {
  const r = await execCmd(`${SHELL} "${CTL_SCRIPT}" apply`, 20000);
  toast(r.errno === 0 ? "服务已启动" : "启动失败");
  refreshOverview(true);
}

async function setSelectConfig(key, val) {
  const safeKey = String(key || "").replace(/[^a-z_]/g, "");
  const safeVal = String(val || "").replace(/[^0-9A-Za-z]/g, "");
  const r = await execCmd(`${SHELL} "${CTL_SCRIPT}" set_config_apply ${safeKey} ${safeVal}`, 20000);
  const saved = parseLoose(r.stdout);
  if (r.errno !== 0 || !saved || saved.status !== "ok") {
    toast("策略保存失败");
    await refreshOverview(true);
    return;
  }
  toast("策略已保存并生效");
  await refreshOverview(true);
}

/* ---------- 定时 ---------- */
let _schedMode = "daily";

/* 星期的存储格式与调度脚本一致：*=每天，1-7 代表周一至周日，支持逗号与范围。 */
const WEEKDAY_LABELS = ["一", "二", "三", "四", "五", "六", "日"];
function weekdaySetFromSpec(spec) {
  const days = new Set();
  const raw = String(spec == null ? "*" : spec).trim() || "*";
  if (raw === "*") {
    for (let d = 1; d <= 7; d++) days.add(d);
    return days;
  }
  raw.split(",").forEach((part) => {
    let m = part.match(/^([1-7])$/);
    if (m) { days.add(Number(m[1])); return; }
    m = part.match(/^([1-7])-([1-7])$/);
    if (m && Number(m[1]) <= Number(m[2])) {
      for (let d = Number(m[1]); d <= Number(m[2]); d++) days.add(d);
    }
  });
  if (!days.size) for (let d = 1; d <= 7; d++) days.add(d);
  return days;
}

function weekdaySpecFromSet(days) {
  const sorted = Array.from(days || []).filter((d) => d >= 1 && d <= 7).sort((a, b) => a - b);
  if (!sorted.length) return "";
  if (sorted.length === 7) return "*";
  const parts = [];
  let start = sorted[0], prev = sorted[0];
  for (let k = 1; k <= sorted.length; k++) {
    const cur = sorted[k];
    if (cur === prev + 1) { prev = cur; continue; }
    parts.push(start === prev ? String(start) : `${start}-${prev}`);
    start = cur; prev = cur;
  }
  return parts.join(",");
}

function setWeekdayPicker(id, spec) {
  const box = document.getElementById(id);
  if (!box) return;
  const days = weekdaySetFromSpec(spec);
  box.querySelectorAll(".day-chip").forEach((btn) => {
    const on = days.has(Number(btn.dataset.day));
    btn.classList.toggle("active", on);
    btn.setAttribute("aria-pressed", on ? "true" : "false");
  });
}

function toggleWeekday(pickerId, day) {
  const box = document.getElementById(pickerId);
  if (!box) return;
  const btn = box.querySelector(`.day-chip[data-day="${Number(day)}"]`);
  if (!btn) return;
  const on = btn.getAttribute("aria-pressed") !== "true";
  btn.setAttribute("aria-pressed", on ? "true" : "false");
  btn.classList.toggle("active", on);
}

function getWeekdayPicker(id) {
  const box = document.getElementById(id);
  const days = new Set();
  if (box) box.querySelectorAll(".day-chip.active").forEach((b) => days.add(Number(b.dataset.day)));
  return weekdaySpecFromSet(days);
}

function weekdayLabel(spec) {
  const days = weekdaySetFromSpec(spec);
  if (days.size === 7) return "每天";
  if (days.size === 5 && [1, 2, 3, 4, 5].every((d) => days.has(d))) return "工作日";
  if (days.size === 2 && [6, 7].every((d) => days.has(d))) return "周末";
  return "周" + Array.from(days).sort((a, b) => a - b).map((d) => WEEKDAY_LABELS[d - 1]).join("、");
}

function setSchedModeUI(mode) {
  _schedMode = mode === "interval" ? "interval" : "daily";
  const dBox = document.getElementById("schedDailyBox");
  const iBox = document.getElementById("schedIntervalBox");
  if (dBox) dBox.hidden = _schedMode !== "daily";
  if (iBox) iBox.hidden = _schedMode !== "interval";
  const bD = document.getElementById("modeDaily"), bI = document.getElementById("modeInterval");
  if (bD) bD.classList.toggle("active", _schedMode === "daily");
  if (bI) bI.classList.toggle("active", _schedMode === "interval");
}

async function loadSchedule() {
  if (!Bridge.ready) return;
  const d = await loadStatusShared(30000);
  if (!d) return;
  const s = d.schedule || {};
  setSchedModeUI(s.mode === "interval" ? "interval" : "daily");
  document.getElementById("schedHour").value = Number(s.t1 ?? 0);
  document.getElementById("schedMin").value = Number(s.m1 ?? 0);
  const h2 = document.getElementById("schedHour2"), m2 = document.getElementById("schedMin2");
  const hasSecond = s.t2 !== undefined && s.t2 !== "" && s.t2 !== null;
  h2.value = hasSecond ? Number(s.t2) : "";
  m2.value = hasSecond ? Number(s.m2 ?? 0) : "";
  setWeekdayPicker("schedWeek1", s.w1 || "*");
  setWeekdayPicker("schedWeek2", hasSecond ? (s.w2 || "*") : "*");
  const iv = document.getElementById("schedIntervalVal"), iu = document.getElementById("schedIntervalUnit");
  if (iu) iu.value = s.interval_unit || "hour";
  if (iv) syncIntervalInput(iu ? iu.value : "hour", Number(s.interval || 6));
  document.getElementById("schedNote").textContent = s.next_run_epoch
    ? `下次执行：${new Date(s.next_run_epoch * 1000).toLocaleString()}`
    : "尚未计算下次执行时间";
  document.getElementById("schedState").textContent = _schedMode === "interval"
    ? `每 ${s.interval || 6} ${s.interval_unit === "day" ? "天" : s.interval_unit === "minute" ? "分钟" : "小时"}`
    : `${weekdayLabel(s.w1 || "*")} ${String(s.t1 ?? 0).padStart(2, "0")}:${String(s.m1 ?? 0).padStart(2, "0")}` +
      `${hasSecond ? ` / ${weekdayLabel(s.w2 || "*")} ${String(s.t2).padStart(2, "0")}:${String(s.m2 ?? 0).padStart(2, "0")}` : ""}`;
}

const INTERVAL_LIMITS = { minute: [10, 1440], hour: [1, 720], day: [1, 30] };
function intervalLimits(unit) {
  return INTERVAL_LIMITS[unit] || INTERVAL_LIMITS.hour;
}
function syncIntervalInput(unit, value) {
  const iv = document.getElementById("schedIntervalVal");
  if (!iv) return;
  const [lo, hi] = intervalLimits(unit);
  iv.min = String(lo);
  iv.max = String(hi);
  const n = Math.trunc(Number(value) || lo);
  iv.value = String(Math.max(lo, Math.min(hi, n)));
}
function onIntervalUnitChange() {
  const iu = document.getElementById("schedIntervalUnit");
  const iv = document.getElementById("schedIntervalVal");
  syncIntervalInput(iu ? iu.value : "hour", iv ? iv.value : 6);
}

async function saveSchedule() {
  const btn = document.getElementById("btnSaveSchedule");
  if (btn) btn.disabled = true;
  try {
    let cmd;
    if (_schedMode === "interval") {
      const unit = document.getElementById("schedIntervalUnit").value || "hour";
      const [lo, hi] = intervalLimits(unit);
      const iv = Math.max(lo, Math.min(hi, Math.trunc(Number(document.getElementById("schedIntervalVal").value) || lo)));
      syncIntervalInput(unit, iv);
      cmd = `${SHELL} "${CTL_SCRIPT}" save_schedule interval ${iv} ${unit}`;
    } else {
      const h = Math.max(0, Math.min(23, Math.trunc(Number(document.getElementById("schedHour").value) || 0)));
      const m = Math.max(0, Math.min(59, Math.trunc(Number(document.getElementById("schedMin").value) || 0)));
      const h2raw = document.getElementById("schedHour2").value.trim();
      const m2raw = document.getElementById("schedMin2").value.trim();
      const h2 = h2raw === "" ? "" : String(Math.max(0, Math.min(23, Math.trunc(Number(h2raw) || 0))));
      const m2 = h2 === "" ? "" : String(Math.max(0, Math.min(59, Math.trunc(Number(m2raw) || 0))));
      const w1 = getWeekdayPicker("schedWeek1");
      const w2 = h2 === "" ? "" : getWeekdayPicker("schedWeek2");
      if (!w1 || (h2 !== "" && !w2)) {
        toast("每天至少选择一天");
        return;
      }
      cmd = `${SHELL} "${CTL_SCRIPT}" save_schedule daily ${h} ${m} '${h2}' '${m2}' '${w1}' '${w2}'`;
    }
    const r = await execCmd(cmd, 30000);
    const d = parseLoose(r.stdout);
    if (r.errno === 0 && d && (d.status === "ok" || d.ok === true)) toast("定时已原子保存并热重载");
    else toast(`保存失败：${String((d && (d.message || d.error)) || r.stderr || "未知原因").slice(0, 60)}`);
    STATE.statusAt = 0;
    await loadSchedule();
    await refreshOverview(true);
  } finally {
    if (btn) btn.disabled = false;
  }
}

/* 调度脚本归模块所有：写完定时设置后由 autopurge_ctl.sh apply_schedule 重新应用，
 * 不再直接执行配置目录里的 Timing_Settings.sh。 */
async function applySchedule() {
  const r = await execCmd(`${SHELL} "${CTL_SCRIPT}" apply_schedule`, 30000);
  const d = parseLoose(r.stdout);
  if (r.errno === 0 && d && d.status === "ok") toast("定时已应用");
  else toast(`定时应用失败：${String((d && d.message) || r.stderr || "未知原因").slice(0, 60)}`);
  STATE.statusAt = 0;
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

function markSeg(sel, key) {
  const map = { light: "浅色", dark: "深色", auto: "跟随" };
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
/* 名单文件按原始行保存：raw 是文件里的每一行（注释、空行原样保留），
 * lines 是去掉首尾空白的规则，界面上第 k 条规则对应 raw 里的第 ruleAt[k] 行。 */
function isRuleLine(line) {
  const t = String(line).trim();
  return !!t && !t.startsWith("#");
}

/* 由 raw 重新算出规则列表和行号：增删规则之后调用，raw 是唯一的依据。 */
function syncRuleIndex(r) {
  r.lines = [];
  r.ruleAt = [];
  r.raw.forEach((line, idx) => {
    if (!isRuleLine(line)) return;
    r.lines.push(line.trim());
    r.ruleAt.push(idx);
  });
}

let _ruleLoadSeq = 0;
async function loadRuleFile() {
  if (!Bridge.ready) { document.getElementById("ruleList").innerHTML = '<div class="empty">未连接 Root</div>'; return; }
  const seq = ++_ruleLoadSeq;
  const type = STATE.rules.type;
  const path = FILES[type];
  document.getElementById("rulePath").textContent = path;
  const r = await execCmd(`cat "${path}" 2>/dev/null`, 15000);
  if (seq !== _ruleLoadSeq || type !== STATE.rules.type) return;
  // 读取失败（文件不存在、无权限或超时）时不允许保存：否则会用空内容覆盖原有的名单文件。
  STATE.rules.loadFailed = r.errno !== 0;
  const text = String(r.stdout || "");
  STATE.rules.raw = text.split(/\r?\n/);
  STATE.rules.eol = text.includes("\r\n") ? "\r\n" : "\n";
  syncRuleIndex(STATE.rules);
  document.getElementById("ruleState").textContent = `${STATE.rules.lines.length} 条`;
  document.getElementById("ruleHint").textContent = STATE.rules.type === "whitelist"
    ? "白名单里的路径和包名不会被清理。聊天数据库由引擎直接保护，不需要写进白名单。"
    : STATE.rules.type === "mtlist"
      ? "MT 名单由引擎执行：每条规则展开后逐条通过保护检查再删除。共享存储根目录、.transforms、过宽通配符和用户数据目录（备份、录音、铃声等）会被拦截。可用“名单预览”查看会删除什么。"
      : "黑名单由引擎执行：每条规则展开后逐条通过保护检查再删除。指向系统关键目录、共享存储根目录或白名单路径的规则会被拦截。可用“名单预览”查看会删除什么。";
  renderRuleList();
}

function renderRuleList() {
  const box = document.getElementById("ruleList");
  document.getElementById("ruleCount").textContent = `${STATE.rules.lines.length} 条`;
  if (STATE.rules.loadFailed) {
    box.innerHTML = '<div class="empty">名单文件读取失败。读取成功之前不能修改或保存，以免覆盖原有内容；请切换到其他名单后再试。</div>';
    return;
  }
  if (!STATE.rules.lines.length) { box.innerHTML = '<div class="empty">暂无规则</div>'; return; }
  /* 行内事件只传规则的序号。受保护的规则标出来，保存前需要先删除。 */
  const type = STATE.rules.type;
  box.innerHTML = STATE.rules.lines.map((l, i) => {
    const guarded = type === "mtlist" ? isProtectedMtRule(l) : type === "blacklist" ? isProtectedBlacklistRule(l) : false;
    return `<div class="rule-row"><span class="rule-text">${esc(l)}</span>` +
      (guarded ? '<span class="tag l3">受保护</span>' : "") +
      `<button class="rule-del" onclick="deleteRuleItem(${i})">×</button></div>`;
  }).join("");
}

function switchRule(type) {
  STATE.rules.type = type;
  document.querySelectorAll("#page-rules .seg .seg-btn").forEach((b) => b.classList.remove("active"));
  const map = { blacklist: "segBlack", whitelist: "segWhite", mtlist: "segMt" };
  document.getElementById(map[type]).classList.add("active");
  loadRuleFile();
}

function addRuleItem() {
  if (STATE.rules.loadFailed) { toast("名单文件尚未成功读取，暂不能修改"); return; }
  const inp = document.getElementById("ruleNewPath");
  let v = inp.value.trim();
  if (!v) { toast("请输入路径或包名"); return; }
  if (STATE.rules.type === "whitelist") {
    if (v.startsWith(".") && !v.includes("/") && v !== "." && v !== "..") {
      v = `/data/media/0/${v}`;
      toast(`已自动补全共享存储路径：${v}`);
    } else if (v.startsWith("/") && /\*+$/.test(v)) {
      v = v.replace(/\/?\*+$/, "") || "/";
      toast(`白名单按前缀生效，已规范化为：${v}`);
    }
  }
  const isPkg = /^[a-zA-Z][a-zA-Z0-9_]*(\.[a-zA-Z0-9_]+)+$/.test(v);
  if (!v.startsWith("/") && !(STATE.rules.type === "whitelist" && isPkg)) {
    toast(STATE.rules.type === "whitelist" ? "需要绝对路径、根目录隐藏目录名或合法包名" : "需要绝对路径");
    return;
  }
  if (/\.\.|[\n\r"'`$|;&<>]/.test(v)) { toast("路径含不支持的字符"); return; }
  if (STATE.rules.type === "mtlist" && isProtectedMtRule(v)) {
    toast("该规则会清理受保护的共享存储/系统目录，已拒绝");
    return;
  }
  if (STATE.rules.type === "blacklist" && isProtectedBlacklistRule(v)) {
    toast("该规则指向系统关键目录或共享存储根目录，已拒绝");
    return;
  }
  // 新规则接在最后一条规则后面；文件末尾的注释块和空行仍留在最后
  STATE.rules.raw.splice(ruleInsertIndex(STATE.rules), 0, v);
  syncRuleIndex(STATE.rules);
  inp.value = "";
  renderRuleList();
}

function ruleInsertIndex(r) {
  let last = -1;
  r.raw.forEach((line, idx) => { if (isRuleLine(line)) last = idx; });
  if (last >= 0) return last + 1;
  // 文件里还没有规则：放在末尾，但让结尾的空行继续留在最后
  let at = r.raw.length;
  while (at > 0 && !r.raw[at - 1].trim()) at--;
  return at;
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
  // 去掉结尾的通配符、点和斜杠后只剩共享存储根目录的规则（/data/media/0/*、/data/media/0/..* 等）按根目录本身处理
  const rootWide = v.replace(/\*+$/, "").replace(/\.+$/, "").replace(/\/+$/, "");
  if (["", "/data/media/0", "/storage/emulated/0", "/sdcard"].includes(rootWide)) return true;
  if (/^\/(system|vendor|product|odm|oem|apex|metadata|proc|sys|dev|data\/(adb|system|misc|app|dalvik-cache))($|\/)/.test(v)) return true;
  // 通配符位于前两段路径（/*、/data/*）时可能整体命中系统目录，算过宽；
  // 从第三段开始（如默认名单的 /data/data/*/cache/*）只是落到目录内部，可以保存。
  return v.split("/").slice(1, 3).some((seg) => seg.includes("*"));
}

function deleteRuleItem(i) {
  const r = STATE.rules;
  if (!Number.isInteger(i) || i < 0 || i >= r.lines.length) return;
  // 删掉这条规则在文件里的原始行，注释和空行不动
  r.raw.splice(r.ruleAt[i], 1);
  syncRuleIndex(r);
  renderRuleList();
}

async function saveRuleFile() {
  if (STATE.rules.loadFailed) { toast("名单文件尚未成功读取，暂不能保存，以免覆盖原有内容"); return; }
  if (STATE.rules.type === "mtlist" && STATE.rules.lines.some(isProtectedMtRule)) {
    toast("MT 名单包含受保护规则，请先移除再保存");
    return;
  }
  if (STATE.rules.type === "blacklist" && STATE.rules.lines.some(isProtectedBlacklistRule)) {
    toast("黑名单包含指向系统关键目录或共享存储根目录的规则，请先移除再保存");
    return;
  }
  const path = FILES[STATE.rules.type];
  // 原样写回文件里的每一行：注释和空行都保留，只在末尾补上换行
  let content = STATE.rules.raw.join(STATE.rules.eol);
  if (content && !content.endsWith("\n")) content += STATE.rules.eol;
  let b64;
  try {
    const bytes = new TextEncoder().encode(content);
    let bin = "";
    for (let i = 0; i < bytes.length; i++) bin += String.fromCharCode(bytes[i]);
    b64 = btoa(bin);
  } catch (_) { toast("保存失败：文件里有无法编码的字符"); return; }
  const r = await execCmd(`printf '%s' '${b64}' | ${SHELL} "${CTL_SCRIPT}" save_rule ${STATE.rules.type}`, 15000);
  const d = parseLoose(r.stdout);
  toast(r.errno === 0 && d && d.ok ? "已原子保存" : "保存失败");
  const st = document.getElementById("ruleState");
  if (st) st.textContent = `${STATE.rules.lines.length} 条`;
}

/* ---------- 名单预览 ---------- */
/* scan lists 只预演：列出黑名单和 MT 名单会删除什么、多大，以及被保护规则拦下的条目。 */
const LIST_CATEGORY_NAMES = { blacklist: "黑名单", mtlist: "MT 名单" };
const LIST_BLOCK_REASONS = {
  protected_path: "受保护的路径",
  app_data_root: "应用数据根目录",
  unknown_package: "无法识别所属应用",
  whitelisted: "已在白名单",
  app_running: "应用正在运行，关闭后可清理",
  scan_incomplete: "扫描不完整",
  unreadable: "无法读取",
  too_large: "目录过大，未统计完整",
  covered: "已被上级目录覆盖",
};

function listBlockReason(x) {
  const key = String(x && x.reason || "");
  return Object.prototype.hasOwnProperty.call(LIST_BLOCK_REASONS, key) ? LIST_BLOCK_REASONS[key] : "暂不可清理";
}

function listPreviewRowHtml(x) {
  const blocked = x.status !== "would_delete";
  const cat = String(x.category || "");
  const name = Object.prototype.hasOwnProperty.call(LIST_CATEGORY_NAMES, cat) ? LIST_CATEGORY_NAMES[cat] : cat;
  return '<div class="app-row list-row' + (blocked ? " muted-row" : "") + '">' +
    '<div class="app-meta">' +
      '<div class="app-name"><span class="tag">' + esc(name || "名单") + "</span></div>" +
      '<div class="app-pkg">' + (blocked ? "已拦截 · " + esc(listBlockReason(x)) : "将删除") + "</div>" +
    "</div>" +
    '<div class="app-size">' + fmt(x.size || 0) + "</div>" +
    '<div class="app-path">' + esc(x.path) + "</div>" +
  "</div>";
}

async function loadListPreview() {
  if (!Bridge.ready) { toast("未连接 Root"); return; }
  const btn = document.getElementById("btnListPreview");
  const box = document.getElementById("listPreviewList");
  const hint = document.getElementById("listPreviewHint");
  const state = document.getElementById("listPreviewState");
  if (!btn || !box || btn.disabled) return;
  btn.disabled = true;
  box.innerHTML = '<div class="empty">正在扫描名单…</div>';
  if (hint) hint.textContent = "预演黑名单和 MT 名单，只统计不删除";
  try {
    const d = await scanCmd("lists", 90000);
    const items = (Array.isArray(d.items) ? d.items : []).filter((x) => x && typeof x === "object");
    // 先列出会删除的条目，再列出被拦截的条目
    const would = items.filter((x) => x.status === "would_delete");
    const blocked = items.filter((x) => x.status !== "would_delete");
    const bytes = would.reduce((a, x) => a + num(x.size, 0), 0);
    const total = (Array.isArray(d.categories) ? d.categories : []).reduce((a, c) => a + num(c.count, 0), 0);
    if (state) state.textContent = `删除 ${would.length} 项 · 拦截 ${blocked.length} 项`;
    box.innerHTML = would.concat(blocked).map(listPreviewRowHtml).join("") || '<div class="empty">名单里没有可删除的条目</div>';
    if (hint) hint.textContent = `将删除 ${would.length} 项，约 ${fmt(bytes)}` +
      (blocked.length ? ` · ${blocked.length} 项被保护规则拦截` : "") +
      (total > would.length ? ` · 条目较多，仅列出其中 ${would.length} 项` : "");
  } catch (e) {
    if (state) state.textContent = "预览失败";
    if (hint) hint.textContent = "预览失败：" + String(e && e.message ? e.message : e).slice(0, 100);
    box.innerHTML = '<div class="empty">暂时无法预览名单</div>';
  } finally {
    btn.disabled = false;
  }
}

/* ---------- 日志 ---------- */
let _logLoadSeq = 0;
let _logCache = null;
async function loadLogs() {
  if (!Bridge.ready) { document.getElementById("logView").textContent = "未连接 Root"; return; }
  const seq = ++_logLoadSeq;
  const cat = STATE.logCategory || "clean";
  if (_logCache && _logCache.cat === cat && Date.now() - _logCache.at < 5000) {
    document.getElementById("logView").textContent = _logCache.text;
    return;
  }
  const r = await execCmd(`${SHELL} "${CTL_SCRIPT}" logs ${cat}`, 15000);
  if (seq !== _logLoadSeq) return;
  const text = String(r.stdout || "").trim() || "暂无日志";
  _logCache = { cat, text, at: Date.now() };
  document.getElementById("logView").textContent = text;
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
  _logCache = null;
  loadLogs();
}

async function resetStats() {
  if (!confirm("重置累计统计？")) return;
  const r = await execCmd(`${SHELL} "${CTL_SCRIPT}" reset_stats`, 15000);
  toast(r.errno === 0 ? "已重置" : "失败");
  refreshOverview(true);
}

/* ---------- 一键清理的预览（概览） ---------- */
/* run_clean 只统计不删除，约 3 秒。同一时刻只跑一次，结果缓存 30 秒；
 * 清理进行期间不再预演，避免和清理任务抢同一把锁。 */
const ONETAP = { busy: false, at: 0, data: null, error: "", running: false, fromCache: false };
const ONETAP_CACHE_MS = 30000;
const ONETAP_STORE = "autopurge_pro_onetap_v1";

/* 上次预览结果落盘：进页面先显示上次结果，后台空闲再刷新，避免一打开就跑引擎扫描卡住操作 */
function onetapRestore() {
  try {
    const raw = localStorage.getItem(ONETAP_STORE);
    if (!raw) return;
    const o = JSON.parse(raw);
    if (o && o.data && typeof o.data === "object" && o.at) {
      ONETAP.data = o.data;
      ONETAP.at = Number(o.at) || 0;
      ONETAP.fromCache = true;
    }
  } catch (_) {}
}
function onetapPersist() {
  try {
    if (ONETAP.data && ONETAP.at) {
      localStorage.setItem(ONETAP_STORE, JSON.stringify({ at: ONETAP.at, data: ONETAP.data }));
    }
  } catch (_) {}
}

/* 先让出 delayMs（这段时间页面只做 status 与渲染，可自由操作），随后在空闲时后台刷新预览。
 * 定时器只保留一个，快速来回切页不会叠加多次扫描。 */
let _idlePreviewTimer = 0;
function scheduleIdlePreview(delayMs) {
  clearTimeout(_idlePreviewTimer);
  const wait = Math.max(500, Number(delayMs) || 1500);
  _idlePreviewTimer = setTimeout(() => {
    const run = () => { if (!ONETAP.running) loadOneTapPreview(true); };
    if (typeof requestIdleCallback === "function") requestIdleCallback(run, { timeout: 1000 });
    else run();
  }, wait);
}

/* 进入首页：有缓存先画出来（0 exec），过期才安排空闲刷新 */
function previewOnOverview() {
  if (ONETAP.data) renderOneTapPreview();
  if (ONETAP.data && Date.now() - ONETAP.at < ONETAP_CACHE_MS) return;
  scheduleIdlePreview(1500);
}

async function loadOneTapPreview(force) {
  if (!Bridge.ready || ONETAP.busy || ONETAP.running) return;
  if (!force && ONETAP.data && Date.now() - ONETAP.at < ONETAP_CACHE_MS) return;
  ONETAP.busy = true;
  ONETAP.error = "";
  renderOneTapPreview();
  try {
    // nice 降低预览扫描的 CPU 优先级，避免一打开页面就抢走交互的 CPU
    const r = await execCmd(`nice -n 10 ${SHELL} "${CTL_SCRIPT}" run_clean`, 60000);
    const d = parseLoose(r.stdout);
    if (d && typeof d === "object") {
      ONETAP.data = d;
      ONETAP.at = Date.now();
      ONETAP.fromCache = false;
      ONETAP.error = d.ok === true ? "" : String(d.error || d.status || "failed");
      onetapPersist();
    } else {
      ONETAP.data = null;
      ONETAP.error = r.errno === 124 ? "timeout" : "failed";
    }
  } catch (e) {
    ONETAP.data = null;
    ONETAP.error = "failed";
  } finally {
    ONETAP.busy = false;
    renderOneTapPreview();
  }
}

function renderOneTapPreview() {
  const total = document.getElementById("otTotal");
  const list = document.getElementById("otCats");
  const hint = document.getElementById("otHint");
  const btn = document.getElementById("otCleanBtn");
  const refresh = document.getElementById("otRefreshBtn");
  const heroBtn = document.getElementById("ovCleanBtn");
  if (!total || !list || !hint || !btn) return;
  if (ONETAP.running) {
    btn.disabled = true;
    btn.textContent = "正在清理…";
    if (refresh) refresh.disabled = true;
    if (heroBtn) heroBtn.disabled = true;
    return;
  }
  btn.textContent = "立即清理";
  if (refresh) refresh.disabled = ONETAP.busy;
  const d = ONETAP.data;
  if (ONETAP.busy || !d) {
    total.textContent = "—";
    // 预演进行中不能清理（会和预演抢锁）；预演失败不影响清理本身
    btn.disabled = ONETAP.busy;
    if (heroBtn) heroBtn.disabled = ONETAP.busy;
    if (ONETAP.busy) {
      list.innerHTML = '<div class="empty">正在扫描可清理内容…</div>';
      hint.textContent = "预览只统计大小，不会删除任何文件";
    } else {
      list.innerHTML = "";
      hint.textContent = ONETAP.error === "already_running"
        ? "已有清理任务在运行，稍后点“重新扫描”"
        : ONETAP.error === "timeout"
          ? "预览扫描超时，点“重新扫描”重试"
          : "预览失败，点“重新扫描”重试";
    }
    return;
  }
  const ready = d.ok === true;
  btn.disabled = !ready;
  if (heroBtn) heroBtn.disabled = !ready;
  total.textContent = fmt(d.total_bytes || 0);
  // 类别明细最多 8 行，沿用引擎给出的顺序（大的在前）
  list.innerHTML = oneTapRows(Array.isArray(d.categories) ? d.categories.slice(0, 8) : [], "没有可清理的内容");
  const bytes = Number(d.total_bytes || 0);
  const parts = [];
  if (!ready) parts.push(`无法清理：${d.error || "扫描失败"}`);
  else if (bytes > 0) parts.push(`共 ${Number(d.total_items || 0)} 项可清理 · 点“立即清理”执行`);
  else parts.push("当前没有可清理的内容");
  if (Array.isArray(d.scope) && d.scope.length) parts.push("范围：" + d.scope.join("、"));
  if (d.status === "partial") parts.push("部分项目失败，详情见日志");
  if (Number(d.failed || 0) > 0) parts.push(`失败 ${Number(d.failed)} 项`);
  if (d.cache_truncated === true || d.deep_truncated === true) parts.push("部分扫描不完整，结果可能偏少");
  if (ONETAP.fromCache) parts.push(`上次扫描 ${new Date(ONETAP.at).toLocaleTimeString()}`);
  hint.textContent = parts.join(" · ");
}

/* 引擎摘要里的类别明细：名称 + 大小，一行一个类别 */
function oneTapRows(cats, emptyText) {
  return (cats || []).map((c) =>
    '<div class="ot-row"><span>' + esc(c.label || c.category || "") + '</span><strong>' + fmt(c.size || 0) + '</strong></div>'
  ).join("") || `<div class="empty">${esc(emptyText)}</div>`;
}

/* ---------- 清理触发 ---------- */
/* 一键清理：后台执行 clean，立即返回；结果文件由 root 独占创建，用完即删。
 * 结果文件写好后再读 clean_status，按类别显示实际释放的大小。 */
async function triggerCleanup(mode) {
  if (!Bridge.ready) { toast("未连接 Root"); return; }
  if (ONETAP.running) { toast("已有清理任务运行中，请稍候"); return; }
  if (ONETAP.busy) { toast("正在完成预览扫描，请稍候"); return; }
  if (ONETAP.data && ONETAP.data.ok === false) {
    toast(`预览未通过（${ONETAP.data.error || "扫描失败"}），请先重新扫描`);
    return;
  }
  // 模式只接受固定值，不把任何外部输入拼进命令行
  const safeMode = mode === "all" ? "all" : "manual";
  const preview = ONETAP.data;
  const lines = ["确认立即执行一键清理？"];
  if (preview && typeof preview === "object") {
    if (Array.isArray(preview.scope) && preview.scope.length) lines.push("执行范围：" + preview.scope.join("、"));
    if (typeof preview.total_bytes === "number") {
      lines.push(`预计可清理：${fmt(preview.total_bytes || 0)}`);
    }
    const cats = Array.isArray(preview.categories) ? preview.categories.slice(0, 6) : [];
    if (cats.length) {
      lines.push(cats.map((c) => `· ${c.label || c.category || ""}：${fmt(c.size || 0)}`).join("\n"));
    }
    if (preview.status === "partial") lines.push("注意：预览中有阶段失败，本次执行可能同样无法完成。");
    if (preview.cache_truncated === true || preview.deep_truncated === true) {
      lines.push("注意：部分扫描不完整，本次清理范围可能少于预期。");
    }
  } else {
    lines.push("当前未完成预览扫描，将按已开启的开关直接清理（可能包含深度清理）。");
  }
  lines.push("清理后的缓存需由应用重新下载，是否继续？");
  if (!confirm(lines.join("\n"))) return;
  ONETAP.running = true;
  const resultBox = document.getElementById("otResult");
  if (resultBox) resultBox.hidden = true;
  renderOneTapPreview();
  let out;
  try {
    out = cleanerOutPath();
    const started = await execCmd(`set -C; exec 3>'${out}' || exit 1; (trap '' HUP; ${SHELL} "${CTL_SCRIPT}" clean ${safeMode} >&3 2>&1) </dev/null >/dev/null 2>&1 & exec 3>&-`, 8000);
    if (started.errno !== 0) throw new Error("无法创建清理结果文件");
    toast("清理已在后台开始");
  } catch (e) {
    ONETAP.running = false;
    renderOneTapPreview();
    toast(String(e && e.message ? e.message : e).slice(0, 60));
    return;
  }
  (async () => {
    try {
      const res = await waitOneTapResult(out, 120000);
      if (res && res.status === "already_running") toast("已有清理任务运行，本次未重复执行");
      else if (!res) toast("清理仍在后台执行，可稍后查看结果或日志");
      else if (res.status === "deferred" || res.status === "disabled") {
        showOneTapResult(res, null);
        toast(String(res.message || (res.status === "deferred" ? "本次自动清理已顺延" : "清理任务未执行")).slice(0, 60));
      } else {
        const finalStatus = await fetchCleanStatusDone();
        showOneTapResult(res, finalStatus);
        if (res.status === "ok") toast("清理完成");
        else if (res.status === "partial") toast("部分清理完成，详情见结果");
        else if (res.status === "error") toast("清理失败，详情见结果");
      }
    } catch (e) {
      toast(`清理状态读取失败：${String(e && e.message ? e.message : e).slice(0, 45)}`);
    } finally {
      ONETAP.running = false;
      ONETAP.at = 0; // 清理过一次，旧的预览作废
      renderOneTapPreview();
      refreshOverview(true);
      // 先让结果卡片和统计更新绘制出来，再自动开始下一次预览扫描。
      setTimeout(() => loadOneTapPreview(true), 250);
    }
  })();
}

/* 清理结束后读取按类别的结果。summary 缺失或格式不对时，由调用方回退到结果文件里的数字。 */
async function fetchCleanStatus() {
  const r = await execCmd(`${SHELL} "${CTL_SCRIPT}" clean_status`, 10000);
  const d = parseLoose(r.stdout);
  return r.errno === 0 && d && typeof d === "object" ? d : null;
}

/* 结果文件写出之后，状态文件可能还要过几毫秒才变成 done：短暂重试，等不到就交给调用方回退。 */
async function fetchCleanStatusDone() {
  let d = null;
  for (let i = 0; i < 4; i++) {
   d = await fetchCleanStatus();
    if (!d || d.status === "done") return d;
   await sleep(200);
  }
  return d;
}

/* 等待一键清理的结果文件。clean 拿不到锁时写入的是 status:"already_running"，
 * 这也是最终结果，要立即结束等待并删掉结果文件，而不是一直等到超时。 */
async function waitOneTapResult(out, timeoutMs = 120000) {
  const deadline = Date.now() + timeoutMs;
  while (Date.now() < deadline) {
    const r = await execCmd(`cat ${out} 2>/dev/null`, 8000);
    const result = parseLoose(r.stdout);
    if (result && typeof result === "object" &&
        (typeof result.status === "string" || typeof result.ok === "boolean")) {
      await execCmd(`rm -f '${out}'`, 5000);
      return result;
    }
    await sleep(300);
  }
  return null;
}

function showOneTapResult(res, status) {
  const box = document.getElementById("otResult");
  if (!box) return;
  const s = status && status.status === "done" ? status.summary : null;
  const summary = s && typeof s === "object" ? s : (res && typeof res === "object" ? res : null);
  const state = String((summary && summary.status) || (res && res.status) || "ok");
  if (state === "deferred" || state === "disabled") {
    const message = (res && res.message) || (summary && summary.message) ||
      (state === "deferred" ? "本次自动清理已顺延" : "本次清理未执行");
    box.innerHTML = '<div class="ot-result-head"><strong>' +
      (state === "deferred" ? "本次顺延" : "未执行") + '</strong><span>' +
      esc((res && res.reason) || "") + '</span></div><div class="ot-note">' + esc(message) + '</div>';
    box.hidden = false;
    return;
  }
  let rows;
  let total;
  let failed = 0;
  let rejected = 0;
  let stageErrors = 0;
  if (summary) {
    const freed = Number(summary.freed_bytes);
    const planned = Number(summary.total_bytes);
    total = Number.isFinite(freed) ? freed : added(planned, summary.categories);
    failed = Number(summary.failed || 0);
    rejected = Number(summary.rejected || 0);
    stageErrors = Number(summary.stage_errors || 0);
    rows = oneTapRows(Array.isArray(summary.categories) ? summary.categories : [], "本次没有可统计的类别");
  } else {
    // clean_status 没有给出明细：用结果文件里的实际释放量
    total = Number(res.freed_bytes || 0);
    rows = '<div class="ot-row"><span>' + Number(summary && summary.removed || res.removed || res.run_files || 0) +
      ' 个文件 · ' + Number((summary && summary.removed_dirs) || res.removed_dirs || res.run_dirs || 0) +
      ' 个目录</span><strong>' + fmt(total) + '</strong></div><div class="ot-note">按类别的明细暂不可用</div>';
  }
  let head = "本次清理释放";
  if (state === "error") head = "清理未完成";
  else if (state === "partial") head = "部分完成";
  const notes = [];
  if (state === "partial") notes.push("部分项目失败，已保留未完成项");
  if (state === "error" && (summary && summary.error || res.error)) notes.push("错误：" + String((summary && summary.error) || res.error));
  if (stageErrors > 0) notes.push(`阶段异常 ${stageErrors} 个`);
  if (summary && (summary.cache_truncated === true || summary.deep_truncated === true)) {
    notes.push("扫描不完整，结果可能偏少");
  }
  if (failed || rejected) notes.push(`失败 ${failed} 项 · 安全拦截 ${rejected} 项`);
  box.innerHTML = '<div class="ot-result-head"><strong>' + head + '</strong><span>' + fmt(total) + '</span></div>' + rows +
    (notes.length ? `<div class="ot-note">${esc(notes.join(" · "))}，详情见日志</div>` : "");
  box.hidden = false;
}

function added(v, cats) {
  const n = Number(v);
  if (Number.isFinite(n)) return n;
  return (Array.isArray(cats) ? cats : []).reduce((a, c) => a + Number(c && c.size || 0), 0);
}

/* ---------- 诊断 ---------- */
async function retryBridge() {
  detectBridge();
  if (Bridge.ready) {
    document.getElementById("bridgeBanner").hidden = true;
    toast("已连接");
    refreshOverview(true);
    loadOneTapPreview(true);
  } else {
    toast("仍未检测到 Root 桥接");
  }
}

/* ---------- v5.3.0 新增交互能力 ---------- */
function shQuote(s) {
  return "'" + String(s ?? "").replace(/'/g, "'\\''") + "'";
}

async function quickWhitelistCache(idx) {
  const it = STATE.cacheAll[idx];
  if (!it || !it.package) return;
  const r = await execCmd(`${SHELL} ${shQuote(CTL_SCRIPT)} add_whitelist ${shQuote(it.package)}`, 12000);
  const d = parseLoose(r.stdout);
  if (r.errno === 0 && d && d.ok) {
    toast(d.already ? `${it.package} 已在白名单中` : `已将 ${appName(it.package)} 加入白名单`);
  } else {
    toast("加入白名单失败");
  }
}

let _trendAt = 0;
async function loadTrendChart() {
  const box = document.getElementById("trendChart");
  if (!box || !Bridge.ready) return;
  if (Date.now() - _trendAt < 60000) return;
  const r = await execCmd(`${SHELL} ${shQuote(CTL_SCRIPT)} trend`, 10000);
  _trendAt = Date.now();
  const d = parseLoose(r.stdout);
  const items = (d && Array.isArray(d.items)) ? d.items.slice(-14) : [];
  if (items.length < 2) {
    box.innerHTML = "";
    return;
  }
  const pcts = items.map((x) => {
    const t = Number(x.total_kb || 0), u = Number(x.used_kb || 0);
    return t > 0 ? Math.min(100, Math.max(0, (u / t) * 100)) : 0;
  });
  const minP = Math.max(0, Math.min(...pcts) - 3);
  const maxP = Math.min(100, Math.max(...pcts) + 3);
  const span = Math.max(1, maxP - minP);
  const w = 280, h = 48;
  const pts = pcts.map((p, i) => {
    const x = (i / (pcts.length - 1)) * w;
    const y = h - ((p - minP) / span) * (h - 8) - 4;
    return `${x.toFixed(1)},${y.toFixed(1)}`;
  }).join(" ");
  box.innerHTML = `<div class="scan-hint left" style="margin-bottom:4px">近期空间占用趋势（最近 ${items.length} 次记录）</div>` +
    `<svg viewBox="0 0 ${w} ${h}" width="100%" height="${h}" preserveAspectRatio="none">` +
    `<polyline fill="none" stroke="var(--accent, #2563eb)" stroke-width="2" points="${pts}" /></svg>`;
}

let _quarantineItems = [];
async function loadQuarantine() {
  const box = document.getElementById("quarantineList");
  const cnt = document.getElementById("quarantineCount");
  if (!box || !Bridge.ready) return;
  box.innerHTML = '<div class="empty">加载隔离区…</div>';
  const r = await execCmd(`${SHELL} ${shQuote(CTL_SCRIPT)} quarantine list`, 15000);
  const d = parseLoose(r.stdout);
  _quarantineItems = (d && Array.isArray(d.items)) ? d.items : [];
  if (cnt) cnt.textContent = String(_quarantineItems.length);
  if (!_quarantineItems.length) {
    box.innerHTML = '<div class="empty">隔离区为空</div>';
    return;
  }
  box.innerHTML = _quarantineItems.map((it, i) =>
    `<div class="app-row">` +
      `<div class="app-meta"><div class="app-name">${esc(String(it.path || "").split("/").pop() || it.id)}</div>` +
      `<div class="app-pkg">${esc(it.path || "")}</div></div>` +
      `<div class="app-size">${fmt(it.size || 0)}</div>` +
      `<button class="btn tiny" onclick="restoreQuarantine(${i})">还原</button>` +
    `</div>`
  ).join("");
}

async function restoreQuarantine(idx) {
  const it = _quarantineItems[idx];
  if (!it || !it.id) return;
  const r = await execCmd(`${SHELL} ${shQuote(CTL_SCRIPT)} quarantine restore ${shQuote(it.id)}`, 15000);
  const d = parseLoose(r.stdout);
  if (r.errno === 0 && d && d.ok) {
    toast("已还原到原路径");
    await loadQuarantine();
  } else {
    toast(`还原失败：${String((d && d.error) || "未知原因")}`);
  }
}

async function purgeQuarantine() {
  if (!confirm("确认彻底清空隔离区内的全部文件？清空后无法恢复。")) return;
  const r = await execCmd(`${SHELL} ${shQuote(CTL_SCRIPT)} quarantine purge`, 30000);
  const d = parseLoose(r.stdout);
  if (r.errno === 0 && d && d.ok) {
    toast(`已彻底清空 ${d.purged || 0} 项，释放 ${fmt(d.freed_bytes || 0)}`);
    await loadQuarantine();
  } else {
    toast("清空隔离区失败");
  }
}

async function scanEmpty() {
  const box = document.getElementById("emptyList");
  const hint = document.getElementById("emptyHint");
  const btn = document.getElementById("btnCleanEmpty");
  if (!box || !Bridge.ready) return;
  box.innerHTML = '<div class="empty">正在扫描空目录与 0 字节文件…</div>';
  const r = await execCmd(`${SHELL} ${shQuote(CTL_SCRIPT)} empty scan /sdcard`, 30000);
  const d = parseLoose(r.stdout);
  const items = (d && Array.isArray(d.items)) ? d.items : [];
  if (hint) hint.textContent = `发现空目录 ${d?.empty_dirs || 0} 个、0 字节文件 ${d?.zero_files || 0} 个`;
  if (btn) btn.disabled = items.length === 0;
  box.innerHTML = items.slice(0, 60).map((it) =>
    `<div class="app-row"><div class="app-meta"><div class="app-name">${esc(it.path)}</div>` +
    `<div class="app-pkg">${it.type === "dir" ? "空目录" : "0 字节文件"}</div></div></div>`
  ).join("") || '<div class="empty">未发现空目录或 0 字节文件</div>';
}

async function cleanEmpty() {
  if (!confirm("确认清理已扫描到的空目录和 0 字节文件？")) return;
  const r = await execCmd(`${SHELL} ${shQuote(CTL_SCRIPT)} empty apply /sdcard`, 30000);
  const d = parseLoose(r.stdout);
  toast(r.errno === 0 && d && d.ok ? `已清理 ${d.removed || 0} 项` : "清理失败");
  await scanEmpty();
}

let _drillItems = [];
async function drillDir(targetPath) {
  const box = document.getElementById("drillList");
  const pEl = document.getElementById("drillPath");
  if (!box || !Bridge.ready) return;
  if (pEl) pEl.textContent = targetPath;
  box.innerHTML = '<div class="empty">正在统计目录占用…</div>';
  const r = await execCmd(`${SHELL} ${shQuote(CTL_SCRIPT)} drill ${shQuote(targetPath)} 40`, 30000);
  const d = parseLoose(r.stdout);
  _drillItems = (d && Array.isArray(d.items)) ? d.items : [];
  const parent = targetPath.replace(/\/+$/, "").split("/").slice(0, -1).join("/") || "/";
  const backRow = (targetPath !== "/data/media/0" && targetPath !== "/")
    ? `<div class="app-row"><div class="app-meta"><div class="app-name">⬆ 返回上级 (${esc(parent)})</div></div><button class="btn tiny" onclick="drillDir(${JSON.stringify(parent).replace(/"/g, "&quot;")})">返回</button></div>`
    : "";
  box.innerHTML = backRow + (_drillItems.map((it, i) =>
    `<div class="app-row"><div class="app-meta"><div class="app-name">${it.type === "dir" ? "📁 " : "📄 "}${esc(it.name)}</div>` +
    `<div class="app-pkg">${esc(it.path)}</div></div>` +
    `<div class="app-size">${fmt(it.size || 0)}</div>` +
    (it.type === "dir" ? `<button class="btn tiny" onclick="drillDirIndex(${i})">进入</button>` : "") +
    `</div>`
  ).join("") || '<div class="empty">目录为空或无权限读取</div>');
}

function drillDirIndex(idx) {
  const it = _drillItems[idx];
  if (it && it.path) drillDir(it.path);
}

async function testSingleRule() {
  const inp = document.getElementById("ruleNewPath");
  const out = document.getElementById("ruleTestResult");
  const rule = (inp?.value || "").trim();
  if (!rule || !rule.startsWith("/")) { toast("请输入绝对路径规则再试跑"); return; }
  if (out) out.textContent = "正在试跑规则…";
  const r = await execCmd(`${SHELL} ${shQuote(CTL_SCRIPT)} test_rule ${shQuote(rule)}`, 20000);
  const d = parseLoose(r.stdout);
  if (!d || !d.ok) {
    if (out) out.textContent = `规则无效或被拒绝：${String((d && d.error) || "unknown")}`;
    return;
  }
  if (out) {
    out.textContent = `试跑结果：命中 ${d.matched} 项（可清理 ${d.cleanable} 项 · ${fmt(d.cleanable_bytes)}，被保护拦截 ${d.blocked} 项）`;
  }
}

async function runMaint(action) {
  const note = document.getElementById("maintNote");
  const r = await execCmd(`${SHELL} ${shQuote(CTL_SCRIPT)} maint ${shQuote(action)}`, 30000);
  const d = parseLoose(r.stdout);
  if (r.errno === 0 && d && d.ok) {
    if (action === "diag") {
      const info = `版本 ${d.version} | 引擎 ${d.engine} | Android API ${d.sdk} | ${d.brand} | ${d.moddir}`;
      if (note) note.textContent = info;
      toast("环境诊断完成");
    } else {
      toast(action === "trim_caches" ? "系统缓存裁剪完成" : "闪存 FSTRIM 完成");
    }
  } else {
    toast(`维护操作失败：${String((d && d.error) || "不支持")}`);
  }
}

async function exportConfigBackup() {
  const note = document.getElementById("maintNote");
  const r = await execCmd(`${SHELL} ${shQuote(CTL_SCRIPT)} export_config`, 15000);
  const d = parseLoose(r.stdout);
  if (r.errno === 0 && d && d.ok) {
    if (note) note.textContent = `配置与名单已备份到：${d.path}`;
    toast("配置备份成功");
  } else {
    toast("配置备份失败");
  }
}

/* ---------- 启动 ---------- */
function bootApp() {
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
    const otList = document.getElementById("otCats");
    if (otList) otList.innerHTML = '<div class="empty">未连接 Root 桥接，无法预览</div>';
  } else {
    banner.hidden = true;
    refreshOverview();
    // 首屏先画上次保存的预览结果（0 exec），空闲时再后台刷新，避免刚进来就卡住操作
    onetapRestore();
    previewOnOverview();
  }
  const p = prefsGet();
  markSeg("#themeSeg", p.theme || "auto");
  document.getElementById("themeState").textContent = (p.theme === "dark" ? "深色" : p.theme === "light" ? "浅色" : "跟随系统");
  // 首屏只播放一次入页动画；之后切页由 CSS 直接显示，避免累积延迟。
  if (typeof requestAnimationFrame === "function") {
    requestAnimationFrame(() => requestAnimationFrame(() => document.body.classList.add("ui-ready")));
  } else {
    setTimeout(() => document.body.classList.add("ui-ready"), 200);
  }
}
if (document.readyState === "loading") {
  window.addEventListener("DOMContentLoaded", bootApp);
} else {
  bootApp();
}
