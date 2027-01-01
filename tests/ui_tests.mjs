// WebUI regression tests. Run with jsdom installed:
//   npm ci --prefix tests/ui && node tests/ui_tests.mjs
import fs from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";
import { createRequire } from "node:module";
import assert from "node:assert/strict";

const here = path.dirname(fileURLToPath(import.meta.url));
const repo = path.resolve(here, "..");
const require = createRequire(import.meta.url);
const jsdomPath = process.env.JSDOM_MODULE || path.join(here, "ui/node_modules/jsdom");
const { JSDOM } = require(jsdomPath);

const html = fs.readFileSync(path.join(repo, "source/webroot/index.html"), "utf8");
const app = fs.readFileSync(path.join(repo, "source/webroot/app.js"), "utf8");
const prop = fs.readFileSync(path.join(repo, "source/module.prop"), "utf8");
const expectedVersion = /^version=(.+)$/m.exec(prop)[1].trim();
const dom = new JSDOM(html, {
  url: "http://127.0.0.1/",
  runScripts: "outside-only",
  pretendToBeVisual: false,
});
const { window } = dom;
const doc = window.document;
const ev = (code) => window.eval(code);
window.confirm = () => true;
window.eval(app + "\nwindow.__ui = { STATE, Bridge, ONETAP };");
ev("bootApp()");

// 1. Startup without a root bridge must stay in preview mode, without guessing other globals.
assert.equal(ev("__ui.Bridge.ready"), false);
assert.equal(doc.getElementById("bridgeBanner").hidden, false);
assert.match(doc.getElementById("bridgeTitle").textContent, /预览模式/);
assert.equal(ev("detectBridge()"), false);
assert.equal(window.document.getElementById("topVersion").textContent, expectedVersion);

// 2. Official KernelSU bridge: moduleInfo() is a JSON string and exec options
// must be a JSON string (KernelSU calls JSONObject(options) natively).
assert.equal(ev("readBridgeModuleDir({ info: { moduleDir: '/data/adb/modules/Clear_Rubbish/' } })"),
  "/data/adb/modules/Clear_Rubbish");
assert.equal(ev("readBridgeModuleDir({ moduleInfo: () => JSON.stringify({ moduleDir: '/data/adb/modules/Clear_Rubbish' }) })"),
  "/data/adb/modules/Clear_Rubbish");
assert.equal(ev("readBridgeModuleDir({ moduleInfo: () => '{bad json' })"), "");
window.ksu = {
  moduleInfo: () => JSON.stringify({ moduleDir: "/data/adb/modules/Clear_Rubbish" }),
  exec: (cmd, opts, cb) => {
    if (typeof opts !== "string") throw new TypeError("KernelSU options must be a JSON string");
    JSON.parse(opts);
    if (typeof cb !== "string" || typeof window[cb] !== "function")
      throw new TypeError("KernelSU requires a registered callback name");
    window.__lastCmd = cmd;
    window.__lastOpts = opts;
    window.__cb = cb;
  },
};
assert.equal(ev("detectBridge()"), true);
assert.equal(ev("__ui.Bridge.name"), "ksu");
assert.equal(ev("detectBridge()"), true);
const direct = ev("execDirect('printf ok', 500)");
assert.equal(typeof window.__lastOpts, "string");
assert.deepEqual(JSON.parse(window.__lastOpts), { cwd: "/" });
assert.equal(typeof window.__cb, "string");
assert.equal(typeof window[window.__cb], "function");
assert.ok(window.__lastCmd.includes("printf ok"));
window[window.__cb](0, '{"ok":true}', "");
const directRes = await direct;
assert.equal(directRes.errno, 0);
assert.equal(directRes.stdout, '{"ok":true}');
assert.equal(directRes.stderr, "");
const timed = ev("execDirect('sleep 1', 15)");
const timedCb = window[window.__cb];
assert.equal((await timed).errno, 124);
// A late callback from the timed-out command must not revive the promise result.
assert.equal(typeof timedCb, "function");
timedCb(0, "late", "");
delete window.ksu;
assert.equal(ev("detectBridge()"), false);

// 3. Weekday parsing, persistence helpers, labels, and empty selection handling.
assert.equal(ev("weekdaySpecFromSet(new Set([1,2,3,4,5]))"), "1-5");
assert.equal(ev("weekdaySpecFromSet(new Set([1,2,3,4,5,6,7]))"), "*");
assert.equal(ev("weekdaySpecFromSet(new Set())"), "");
assert.equal(ev("Array.from(weekdaySetFromSpec('1-5,7')).sort().join(',')"), "1,2,3,4,5,7");
assert.equal(ev("weekdayLabel('1-5')"), "工作日");
assert.equal(ev("weekdayLabel('6,7')"), "周末");
ev("setWeekdayPicker('schedWeek1', '1-3')");
assert.equal(ev("getWeekdayPicker('schedWeek1')"), "1-3");
ev("toggleWeekday('schedWeek1', 2)");
assert.equal(ev("getWeekdayPicker('schedWeek1')"), "1,3");
doc.querySelectorAll("#schedWeek1 .day-chip").forEach((b) => b.classList.remove("active"));
assert.equal(ev("getWeekdayPicker('schedWeek1')"), "");
// Saving with no selected weekday must be refused before any shell command is issued.
assert.equal(doc.querySelectorAll("#schedWeek1 .day-chip.active").length, 0);
ev("window.__savedCmd = ''; window.execCmd = async (c) => { window.__savedCmd = c; return { errno: 0, stdout: '{}' }; }");
ev("saveSchedule()");
await new Promise((r) => setTimeout(r, 20));
assert.equal(ev("window.__savedCmd"), "");
ev("setWeekdayPicker('schedWeek1', '1-5')");

// 4. Interval input limits follow the selected unit.
assert.equal(ev("intervalLimits('minute')[0]"), 10);
assert.equal(ev("intervalLimits('day')[1]"), 30);
doc.getElementById("schedIntervalUnit").value = "minute";
doc.getElementById("schedIntervalVal").value = "1";
ev("onIntervalUnitChange()");
assert.equal(doc.getElementById("schedIntervalVal").value, "10");
assert.equal(doc.getElementById("schedIntervalVal").min, "10");
doc.getElementById("schedIntervalUnit").value = "day";
doc.getElementById("schedIntervalVal").value = "999";
ev("onIntervalUnitChange()");
assert.equal(doc.getElementById("schedIntervalVal").value, "30");

// 5. Cache selection uses raw indexes, works across pages and filtered full-list select-all.
const cacheCode = `
  __ui.STATE.cacheAll = Array.from({ length: 120 }, (_, i) => ({
    package: 'pkg' + i, name: '应用' + i, size: 100 + i, partial: i === 3
  }));
  __ui.STATE.cacheIndex = new Map(__ui.STATE.cacheAll.map((it, i) => [it, i]));
  __ui.STATE.cache = __ui.STATE.cacheAll.slice(0, 50);
  __ui.STATE.cacheShown = 50;
  __ui.STATE.cacheTotal = 12000;
  __ui.STATE.cacheCleanable = 11900;
  __ui.STATE.cacheMatched = 120;
  __ui.STATE.cacheHasMore = true;
  __ui.STATE.cacheTruncated = false;
  __ui.STATE.selected = new Set();
  document.getElementById('cacheFilter').value = '';
  renderCacheList();
`;
ev(cacheCode);
assert.equal(doc.querySelectorAll("#appList .app-row").length, 50);
ev("togglePick(55, true)");
assert.equal(ev("__ui.STATE.selected.has('pkg55')"), true);
assert.match(doc.getElementById("selSummary").textContent, /已选 1 个/);
assert.equal(doc.getElementById("appList").querySelector('.app-row[data-i="55"]'), null);
doc.getElementById("cacheFilter").value = "pkg11";
ev("renderCacheList()");
assert.equal(doc.querySelectorAll("#appList .app-row").length, 11);
assert.match(doc.getElementById("cacheCount").textContent, /11.*120/);
assert.equal(doc.querySelector('#appList .app-row').dataset.i, "11");
ev("selectAllApps(true)");
assert.equal(ev("__ui.STATE.selected.size"), 12);
assert.match(doc.getElementById("selSummary").textContent, /已选 12 个/);
doc.getElementById("cacheFilter").value = "";
ev("renderCacheList()");
ev("selectAllApps(true)");
assert.equal(ev("__ui.STATE.selected.size"), 119);
assert.equal(ev("__ui.STATE.selected.has('pkg3')"), false);
assert.match(doc.getElementById("selSummary").textContent, /已选 119 个/);
ev("togglePick(115, false)");
assert.equal(ev("__ui.STATE.selected.has('pkg115')"), false);
// A truncated scan must disable selection and bulk picking.
ev("selectAllApps(false); __ui.STATE.cacheTruncated = true; renderCacheList(); togglePick(2, true);");
assert.equal(ev("__ui.STATE.selected.has('pkg2')"), false);
assert.equal(doc.getElementById("btnCleanSel").disabled, true);

// 6. One-tap preview states: busy/failed preview disables actions, partial result is explicit.
ev("__ui.ONETAP.busy = true; renderOneTapPreview()");
assert.equal(doc.getElementById("otCleanBtn").disabled, true);
assert.equal(doc.getElementById("ovCleanBtn").disabled, true);
ev(`__ui.ONETAP.busy = false; __ui.ONETAP.data = {
  ok: true, dry_run: true, total_bytes: 2048, total_items: 3,
  scope: ['应用缓存', 'APK 安装包'], status: 'partial', failed: 1,
  cache_truncated: true,
  categories: [{category:'app_cache',label:'应用缓存',size:1024,count:2,failed:0}]
}; renderOneTapPreview();`);
assert.equal(doc.getElementById("otCleanBtn").disabled, false);
assert.equal(doc.getElementById("ovCleanBtn").disabled, false);
assert.match(doc.getElementById("otHint").textContent, /部分项目失败/);
assert.match(doc.getElementById("otHint").textContent, /扫描不完整/);
ev("__ui.ONETAP.data = { ok: false, error: 'whitelist_invalid' }; renderOneTapPreview()");
assert.equal(doc.getElementById("otCleanBtn").disabled, true);
assert.equal(doc.getElementById("ovCleanBtn").disabled, true);
assert.match(doc.getElementById("otHint").textContent, /whitelist_invalid/);
ev("__ui.ONETAP.data = null; __ui.ONETAP.error = 'timeout'; renderOneTapPreview()");
assert.equal(doc.getElementById("otCleanBtn").disabled, false);
assert.equal(doc.getElementById("ovCleanBtn").disabled, false);
assert.match(doc.getElementById("otHint").textContent, /超时/);

// 7. Preview loader treats an ok:false JSON as a completed error and caches it.
ev(`__ui.Bridge.ready = true; __ui.ONETAP.data = null; __ui.ONETAP.at = 0; __ui.ONETAP.busy = false; __ui.ONETAP.running = false;
  window.__previewCalls = 0;
  window.execCmd = async () => { window.__previewCalls++; return { errno: 0, stdout: '{"ok":false,"error":"whitelist_invalid"}' }; };`);
await ev("loadOneTapPreview(true)");
assert.equal(ev("window.__previewCalls"), 1);
assert.equal(ev("__ui.ONETAP.data.ok"), false);
assert.equal(ev("__ui.ONETAP.error"), "whitelist_invalid");
await ev("loadOneTapPreview()");
assert.equal(ev("window.__previewCalls"), 1);

// 8. Result cards show actual freed bytes and all failure flags.
ev(`showOneTapResult({ok:true,status:'partial',freed_bytes:100,categories:[
  {category:'apk',label:'APK 安装包',size:100,count:1,failed:0}
],failed:2,rejected:1,stage_errors:1,cache_truncated:true,error:'x'}, null)`);
let resultText = doc.getElementById("otResult").textContent;
assert.match(resultText, /部分完成/);
assert.match(resultText, /失败 2 项/);
assert.match(resultText, /安全拦截 1 项/);
assert.match(resultText, /阶段异常 1 个/);
assert.match(resultText, /扫描不完整/);
assert.equal(doc.getElementById("otResult").hidden, false);
ev("showOneTapResult({status:'error',error:'load_rules'}, null)");
assert.match(doc.getElementById("otResult").textContent, /清理未完成/);
assert.match(doc.getElementById("otResult").textContent, /load_rules/);
ev("showOneTapResult({status:'deferred',reason:'battery_low',message:'电量偏低'}, null)");
assert.match(doc.getElementById("otResult").textContent, /本次顺延/);
assert.match(doc.getElementById("otResult").textContent, /电量偏低/);
ev(`showOneTapResult({ok:true,freed_bytes:7,removed:1}, {status:'done', summary:{status:'ok',freed_bytes:9,
  categories:[{category:'apk',label:'APK 安装包',size:9,count:1,failed:0}],failed:0,rejected:0,stage_errors:0}})`);
assert.equal(doc.getElementById("otResult").textContent.includes("9 B"), true);
assert.equal(doc.getElementById("otResult").textContent.includes("7 B"), false);

// 9. Result-file waiter accepts status strings and ok booleans, and ignores invalid partial JSON.
ev(`window.__waitCalls = [];
  window.execCmd = async (c) => {
    window.__waitCalls.push(c);
    if (c.startsWith('cat ')) return { errno: 0, stdout: '{"status":"deferred","reason":"master_off"}' };
    return { errno: 0, stdout: '' };
  };`);
assert.equal((await ev("waitOneTapResult('/tmp/out.json', 1000)")).status, "deferred");
assert.equal(ev("window.__waitCalls.some(c => c.startsWith('rm -f'))"), true);

// 10. Basic HTML/a11y wiring: every switch has a label; weekday chips have pressed state.
assert.equal(doc.querySelectorAll('input[type="checkbox"]').length > 0, true);
for (const el of doc.querySelectorAll('.switch input[type="checkbox"], input[type="checkbox"]')) {
  assert.ok(el.getAttribute("aria-label"), "checkbox missing aria-label");
}
for (const chip of doc.querySelectorAll('.day-chip')) {
  assert.ok(chip.getAttribute("aria-pressed") === "true" || chip.getAttribute("aria-pressed") === "false");
  assert.ok(chip.getAttribute("data-day"));
}

console.log("webui regression tests passed");
dom.window.close();
