// agent-pool dashboard. Polls the sanitized snapshot and renders it. Every value goes into the
// page with textContent (never innerHTML), and links are only made for GitHub PR URLs.
"use strict";

const POLL_MS = 5000;
const STALE_S = 60;
const RANGE_SECS = { "6h": 6 * 3600, "12h": 12 * 3600, "24h": 24 * 3600, "3d": 3 * 86400, "7d": 7 * 86400 };
const FIN_STATES = ["done", "unfinished", "failed", "timed_out", "cancelled", "skipped", "stopped"];
const STEP_FINAL = ["done", "unfinished", "failed", "timed_out", "stopped", "cancelled", "skipped", "deleted"];
const SUBROW_H = 38;
const AXIS_H = 36;

let snap = null;
let skew = 0;
let fetchErr = "";
let ix = { chainName: {}, chainDesc: {}, sandbox: {}, refStep: {}, limit: {} };
const lastKey = {};
const openChains = new Set();

const uiState = {
  statsWindow: "7d",
  tlRange: "auto",
  tlShowArchived: true,
  tlShowPlanned: true,
  tlSelected: null,
  tlLeftT: null,
  histSource: "all",
  histStatus: "all",
  histRange: "all",
  histQuery: "",
  expandedJobs: new Set()
};

// Timeline scroll + drag-to-pan state. Drag listeners on window are bound on mousedown and
// removed on mouseup, so re-renders never accumulate listeners. While a drag is in progress
// renderTimeline() is deferred (pending) and replayed once the drag ends.
const tlScroll = {
  start: 0, pps: 1, set: -1, suppressing: false, dragMoved: false,
  dragging: false, dragEl: null, startX: 0, startSL: 0,
  pending: false, pendingReset: false
};

function tlDragMove(ev) {
  if (!tlScroll.dragging) return;
  // Button released somewhere we never got a mouseup (e.g. outside the window): end the drag.
  if (ev.buttons === 0) { tlDragEnd(); return; }
  const dx = ev.clientX - tlScroll.startX;
  if (Math.abs(dx) > 4) tlScroll.dragMoved = true;
  if (tlScroll.dragEl) tlScroll.dragEl.scrollLeft = tlScroll.startSL - dx;
}

function tlDragEnd() {
  window.removeEventListener("mousemove", tlDragMove);
  window.removeEventListener("mouseup", tlDragEnd);
  if (!tlScroll.dragging) return;
  tlScroll.dragging = false;
  if (tlScroll.dragEl) tlScroll.dragEl.classList.remove("dragging");
  tlScroll.dragEl = null;
  if (tlScroll.pending) {
    const reset = tlScroll.pendingReset;
    tlScroll.pending = false;
    tlScroll.pendingReset = false;
    // Let the click that follows this mouseup be handled (and ignored if it was a drag) first.
    setTimeout(() => { if (snap) renderTimeline(snap, reset); }, 0);
  }
}

// ---------- DOM & format helpers ----------
function el(tag, cls, text) {
  const e = document.createElement(tag);
  if (cls) e.className = cls;
  if (text !== undefined && text !== null) e.textContent = String(text);
  return e;
}
function svgEl(tag, attrs) {
  const e = document.createElementNS("http://www.w3.org/2000/svg", tag);
  if (attrs) Object.entries(attrs).forEach(([k, v]) => e.setAttribute(k, String(v)));
  return e;
}
function clear(node) { while (node.firstChild) node.removeChild(node.firstChild); }
function paint(id, build) {
  const target = document.getElementById(id);
  if (!target) return;
  const f = document.createDocumentFragment();
  build(f);
  target.replaceChildren(f);
}
function nowS() { return Math.floor(Date.now() / 1000 + skew); }
function changed(section, data) {
  const key = JSON.stringify(data);
  if (lastKey[section] === key) return false;
  lastKey[section] = key;
  return true;
}
function clock(t) { return t ? new Date(t * 1000).toLocaleTimeString([], { hour: "2-digit", minute: "2-digit" }) : "–"; }
function dateClock(t) {
  if (!t) return "–";
  const d = new Date(t * 1000);
  return d.toLocaleDateString([], { month: "short", day: "numeric" }) + " " + clock(t);
}
function rel(t) {
  if (!t) return "–";
  const d = t - nowS(), a = Math.abs(d);
  if (a < 3) return "just now";
  const s = a < 60 ? `${a} s` : a < 3600 ? `${Math.round(a / 60)} min` : a < 172800 ? `${(a / 3600).toFixed(a < 36000 ? 1 : 0)} h` : `${Math.round(a / 86400)} d`;
  return d >= 0 ? `in ${s}` : `${s} ago`;
}
function relCell(t) {
  const e = el("span", "rel", rel(t));
  e.dataset.t = String(t || "");
  e.title = t ? new Date(t * 1000).toLocaleString() : "";
  return e;
}
function liveText(e) {
  const f = Number(e.dataset.from);
  return (e.dataset.pre || "") + dur(Number(e.dataset.base || 0) + (f ? Math.max(0, nowS() - f) : 0)) + (e.dataset.post || "");
}
function liveDur(base, from, pre, post) {
  const e = el("span", "live");
  e.dataset.base = String(base || 0);
  e.dataset.from = String(from || "");
  if (pre) e.dataset.pre = pre;
  if (post) e.dataset.post = post;
  e.textContent = liveText(e);
  return e;
}
function updateRel() {
  document.querySelectorAll(".rel").forEach(e => { const t = Number(e.dataset.t); if (t) e.textContent = rel(t); });
  document.querySelectorAll(".live").forEach(e => { e.textContent = liveText(e); });
}
function hm(s) {
  const h = Math.floor(s / 3600), m = Math.round((s % 3600) / 60);
  return h ? `${h}h${m ? `${m}m` : ""}` : `${m}m`;
}
function dur(s) {
  if (s === null || s === undefined || Number.isNaN(s)) return "–";
  if (s < 60) return s > 0 ? "< 1 min" : "0 min";
  if (s < 3600) return `${Math.round(s / 60)} min`;
  const m = Math.round((s % 3600) / 60);
  return `${Math.floor(s / 3600)} h${m ? ` ${m} min` : ""}`;
}
function shortDur(s) {
  if (s === null || s === undefined || Number.isNaN(s)) return "–";
  if (s < 60) return `${Math.max(0, Math.round(s))}s`;
  if (s < 3600) return `${Math.round(s / 60)}m`;
  const h = Math.floor(s / 3600), m = Math.round((s % 3600) / 60);
  return m ? `${h}h${m}m` : `${h}h`;
}
function shortId(id) {
  const m = /^j-\d{8}-(\d{6}-[0-9a-f]{4})(#f\d+)?$/.exec(String(id || ""));
  return m ? m[1] + (m[2] || "") : String(id || "–");
}
function idCell(id, suffix) {
  const e = el("span", "mono", shortId(id) + (suffix || ""));
  e.title = String(id || "") + (suffix || "");
  return e;
}
function k(n) {
  if (n === null || n === undefined) return "–";
  return n >= 1e6 ? `${(n / 1e6).toFixed(1)}M` : n >= 1e3 ? `${(n / 1e3).toFixed(1)}k` : String(n);
}
function fmtUsd(v) {
  if (v === null || v === undefined || Number.isNaN(Number(v))) return "–";
  const n = Number(v);
  if (n === 0) return "$0.00";
  return n < 0.01 ? `$${n.toFixed(4)}` : `$${n.toFixed(2)}`;
}
function gib(mib) {
  return mib === null || mib === undefined ? "–" : mib >= 1024 ? `${(mib / 1024).toFixed(1)} GiB` : `${mib} MiB`;
}
function model(m) { return m ? String(m).replace(/^claude-/, "") : "default"; }
function mdl(m, e) { return model(m) + (e ? ` / ${e}` : ""); }
function cores(n) { return `${n} ${n === 1 ? "core" : "cores"}`; }
function size(j) { return j && j.profile ? `${j.profile} · ${cores(j.cpus)} / ${j.mem_gb} GB` : "–"; }
function state(s) { return el("span", `state ${String(s || "").replace(/[^a-z_]/g, "")}`, String(s || "?").replace(/_/g, " ")); }
function parseLimit(text) {
  const m = /^(?:(\d+)h)?(?:(\d+)m)?$/.exec(String(text || ""));
  return m && (m[1] || m[2]) ? Number(m[1] || 0) * 3600 + Number(m[2] || 0) * 60 : null;
}
function safeLink(url, text) {
  if (typeof url === "string" && /^https:\/\/github\.com\/[\w.-]+\/[\w.-]+\/pull\/\d+$/.test(url)) {
    const a = el("a", null, text);
    a.href = url;
    a.rel = "noopener noreferrer";
    a.target = "_blank";
    return a;
  }
  return document.createTextNode(text);
}
function barMeter(pct, tone) {
  const wrap = el("div", "bar-meter" + (tone ? ` ${tone}` : ""));
  const fill = el("span");
  fill.style.width = `${Math.max(0, Math.min(100, pct || 0))}%`;
  wrap.appendChild(fill);
  return wrap;
}
function meter(pct) {
  const m = el("span", "meter" + (pct > 85 ? " hot" : "")), f = el("span");
  f.style.width = `${Math.max(0, Math.min(100, pct))}%`;
  m.appendChild(f);
  return m;
}
function table(head, rows, numCols = [], optCols = [], tableCls) {
  const wrap = el("div", "table-wrap"), t = el("table", tableCls), th = el("thead"), tr = el("tr");
  const cls = i => [numCols.includes(i) ? "num" : "", optCols.includes(i) ? "opt" : ""].join(" ").trim() || null;
  head.forEach((h, i) => { const c = el("th", cls(i), h); c.scope = "col"; tr.appendChild(c); });
  th.appendChild(tr);
  t.appendChild(th);
  const tb = el("tbody");
  rows.forEach(r => {
    const row = el("tr");
    r.forEach((v, i) => {
      const td = el("td", cls(i));
      if (v instanceof Node) td.appendChild(v);
      else td.textContent = v === null || v === undefined ? "–" : String(v);
      row.appendChild(td);
    });
    tb.appendChild(row);
  });
  t.appendChild(tb);
  wrap.appendChild(t);
  return wrap;
}

// ---------- indexing ----------
function indexChains(s) {
  const r = { chainName: {}, chainDesc: {}, sandbox: {}, refStep: {}, limit: {} };
  (s.chains || []).forEach(c => {
    r.chainName[c.id] = c.name || c.id;
    if (c.description) r.chainDesc[c.id] = c.description;
    let n = 0;
    (c.steps || []).forEach(st => {
      const job = st.job || String(st.ref || "").split("#")[0];
      if (!job) return;
      r.refStep[st.ref] = st.step;
      if (!r.sandbox[job]) r.sandbox[job] = { n: ++n, step: st.step };
      const p = String(st.line || "").split(" | ");
      if (p.length >= 6 && !String(st.ref).includes("#")) r.limit[job] = parseLimit(p[4].replace(/^limit\s+/, ""));
    });
  });
  ((s.history && s.history.jobs) || []).forEach(j => {
    if (j.chain && j.chain_name && !r.chainName[j.chain]) r.chainName[j.chain] = j.chain_name;
  });
  return r;
}
function names(text) { return String(text || "").replace(/j-\d{8}-\d{6}-[0-9a-f]{4}(#f\d+)?/g, r => ix.refStep[r] || shortId(r)); }
function jobStep(j) {
  const f = (j.followups || []).find(x => x.step && x.run === j.runs);
  return f ? f.step : j.step;
}
function jobName(j, step = jobStep(j)) {
  const cn = (j.chain && (ix.chainName[j.chain] || j.chain_name || j.chain)) || null;
  if (cn && step) return `${cn} / ${step}`;
  const parts = [];
  if (step) parts.push(step);
  if (j.label) parts.push(j.label);
  else if (j.repo) parts.push(String(j.repo).split("/").pop());
  return parts.length ? parts.join(" · ") : j.id;
}
// A short description (the job's or flow's own, else derived from the brief: shown dimmer).
// Text only, via textContent; the full text in the tooltip.
function descEl(tag, cls, text, auto) {
  const e = el(tag, cls + (auto ? " desc-auto" : ""), text);
  e.title = auto ? `${text} (no description given: taken from the brief)` : text;
  return e;
}
function laneDesc(lane) {
  if (!lane.key.startsWith("job:") && ix.chainDesc[lane.key]) return { text: ix.chainDesc[lane.key], auto: false };
  const pick = lane.items.find(b => b.kind === "running") || lane.items.find(b => b.kind === "queued")
    || lane.items.slice().sort((a, b) => b.to - a.to)[0];
  const j = pick && pick.job;
  return j && j.description ? { text: j.description, auto: Boolean(j.description_auto) } : null;
}
function currentRun(j) {
  const r = (j.run_log && j.run_log.length) ? j.run_log[j.run_log.length - 1] : null;
  return r && r.run === j.runs ? r : null;
}
// "· provider" or "· harness" (agy, codex, vibe) after a model name; nothing for the Claude login.
function viaLabel(j) { return j.provider ? ` · ${j.provider}` : ((j.harness && j.harness !== "claude") ? ` · ${j.harness}` : ""); }
function runModel(j) {
  const r = currentRun(j), via = viaLabel(j);
  return (r ? mdl(r.model_used || r.model_requested, r.effort_used || r.effort_requested) : mdl(j.model, j.effort)) + via;
}
function runDurSec(j) {
  const rl = j.run_log || [];
  if (rl.length) return rl.reduce((sum, r) => sum + ((r.started_at && r.finished_at && r.finished_at > r.started_at) ? (r.finished_at - r.started_at) : 0), 0);
  if (j.started_at && j.finished_at && j.finished_at > j.started_at) return j.finished_at - j.started_at;
  return 0;
}
function jobCost(j) {
  if (j.cost_usd !== undefined && j.cost_usd !== null && Number(j.cost_usd) > 0) return Number(j.cost_usd);
  const rl = j.run_log || [];
  const s = rl.reduce((acc, r) => acc + ((r.usage && Number(r.usage.cost_usd)) || 0), 0);
  return s;
}
// A provider job's cost: "≈" = an estimate; "+ (incomplete)" = a run used a model without a price,
// so the total is a lower bound (docs/PROVIDERS.md: unknown, never 0).
function fmtJobCost(j) {
  const c = jobCost(j);
  if (j.cost_basis === "partial") return `${c ? fmtUsd(c) : "$?"}+ (incomplete)`;
  if (!c) return "–";
  return (j.cost_basis === "estimate" ? "≈" : "") + fmtUsd(c);
}
function allFinishedJobs(s) {
  const live = (s.jobs || []).filter(j => FIN_STATES.includes(j.status)).map(j => Object.assign({ _archived: false }, j));
  const seen = new Set(live.map(j => j.id));
  const archived = ((s.history && s.history.jobs) || [])
    .filter(j => !seen.has(j.id))
    .map(j => Object.assign({ _archived: true }, j));
  return live.concat(archived);
}

// ---------- Header & Banners ----------
function renderHeader() {
  const s = snap, age = nowS() - s.generated_at;
  const pill = document.getElementById("health-pill");
  const isStale = age > STALE_S || Boolean(fetchErr) || Boolean(s.stale);
  pill.className = "health-pill " + (isStale ? "is-stale" : "is-live");
  pill.textContent = fetchErr ? "unreachable" : isStale ? "stale" : "live";
  document.getElementById("updated").textContent = `Updated ${clock(s.generated_at)} (${rel(s.generated_at)})`;

  const stale = document.getElementById("stale");
  const msg = age <= STALE_S && !fetchErr ? "" : `No new data since ${clock(s.generated_at)}. ` + (
    fetchErr ? `Couldn't load snapshot (${fetchErr}). Check that agent-pool-dash is running.`
    : s.stale ? `Collector couldn't read the pool${s.last_error ? ` (${s.last_error})` : ""}.`
    : "The collector may have stopped (check agent-pool-dash.service).");
  if (stale.dataset.msg !== msg) {
    stale.dataset.msg = msg;
    clear(stale);
    if (msg) stale.appendChild(el("p", null, msg));
    stale.hidden = !msg;
  }
  const w = document.getElementById("warnings");
  if (changed("warnings", s.warnings)) {
    clear(w);
    (s.warnings || []).forEach(x => w.appendChild(el("li", null, x)));
    w.hidden = !(s.warnings || []).length;
  }
}

// ---------- Overview KPI Grid ----------
function fallbackStats(s, winKey) {
  const now = s.generated_at || nowS();
  const minTs = winKey === "last_24h" ? now - 86400 : winKey === "last_7d" ? now - 7 * 86400 : 0;
  const arr = allFinishedJobs(s).filter(j => (j.finished_at || j.deleted_at || j.created_at || 0) >= minTs);
  return {
    jobs: arr.length,
    done: arr.filter(j => j.status === "done").length,
    failed: arr.filter(j => j.status === "failed").length,
    timed_out: arr.filter(j => j.status === "timed_out").length,
    unfinished: arr.filter(j => j.status === "unfinished").length,
    other: arr.filter(j => !["done", "failed", "timed_out", "unfinished"].includes(j.status)).length,
    runs: arr.reduce((a, j) => a + (j.runs || 0), 0),
    run_s: arr.reduce((a, j) => a + runDurSec(j), 0),
    input_tokens: arr.reduce((a, j) => a + ((j.tokens_total && j.tokens_total.input) || 0), 0),
    output_tokens: arr.reduce((a, j) => a + ((j.tokens_total && j.tokens_total.output) || 0), 0),
    cache_read_tokens: arr.reduce((a, j) => a + ((j.tokens_total && j.tokens_total.cache_read) || 0), 0),
    cost_usd: arr.reduce((a, j) => a + jobCost(j), 0)
  };
}

function renderOverview(s) {
  const c = s.capacity || {}, h = s.host || {}, dk = s.disk;
  // Card 1: Pool capacity
  const cpuPct = c.cpus_total ? (100 * (c.cpus_used || 0) / c.cpus_total) : 0;
  const memPct = c.mem_gb_total ? (100 * (c.mem_gb_used || 0) / c.mem_gb_total) : 0;
  document.getElementById("kpi-pool-badge").textContent = `${c.running ?? 0} running · ${c.queued ?? 0} queued`;
  paint("kpi-pool-body", f => {
    const r1 = el("div", "kpi-row");
    const h1 = el("div", "kpi-row-head");
    h1.appendChild(el("span", null, "Worker CPU"));
    h1.appendChild(el("b", null, `${c.cpus_used ?? "?"} / ${c.cpus_total ?? "?"} cores`));
    r1.appendChild(h1);
    r1.appendChild(barMeter(cpuPct, cpuPct > 90 ? "hot" : cpuPct > 75 ? "warn" : ""));
    f.appendChild(r1);

    const r2 = el("div", "kpi-row");
    const h2 = el("div", "kpi-row-head");
    h2.appendChild(el("span", null, "Worker RAM"));
    h2.appendChild(el("b", null, `${c.mem_gb_used ?? "?"} / ${c.mem_gb_total ?? "?"} GB`));
    r2.appendChild(h2);
    r2.appendChild(barMeter(memPct, memPct > 90 ? "hot" : memPct > 75 ? "warn" : ""));
    f.appendChild(r2);

    const m = el("div", "kpi-metrics");
    const addM = (v, lbl) => { const d = el("div", "kpi-stat"); d.appendChild(el("span", "kpi-stat-val", v)); d.appendChild(el("span", "kpi-stat-lbl", lbl)); m.appendChild(d); };
    addM(c.running ?? 0, "running");
    addM(c.queued ?? 0, "queued");
    addM(c.waiting ?? 0, "waiting");
    f.appendChild(m);
    if (c.run_limit_secs) f.appendChild(el("span", "kpi-sub", `Run limit ${dur(c.run_limit_secs.default)} (max ${dur(c.run_limit_secs.max)})`));
  });

  // Card 2: Server & storage
  document.getElementById("kpi-host-badge").textContent = h.load1 !== undefined ? `load ${h.load1}` : "–";
  paint("kpi-host-body", f => {
    if (h.mem_total_gb) {
      const usedRamPct = 100 * (h.mem_total_gb - h.mem_avail_gb) / h.mem_total_gb;
      const r1 = el("div", "kpi-row");
      const h1 = el("div", "kpi-row-head");
      h1.appendChild(el("span", null, "Host RAM free"));
      h1.appendChild(el("b", null, `${h.mem_avail_gb} / ${h.mem_total_gb} GB`));
      r1.appendChild(h1);
      r1.appendChild(barMeter(usedRamPct, usedRamPct > 88 ? "hot" : usedRamPct > 75 ? "warn" : "ok"));
      f.appendChild(r1);
    }
    if (dk) {
      const diskPct = 100 * (dk.total_gb - dk.free_gb) / dk.total_gb;
      const r2 = el("div", "kpi-row");
      const h2 = el("div", "kpi-row-head");
      h2.appendChild(el("span", null, "Disk free"));
      h2.appendChild(el("b", diskPct > 85 ? "warn" : null, `${dk.free_gb} / ${dk.total_gb} GB`));
      r2.appendChild(h2);
      r2.appendChild(barMeter(diskPct, diskPct > 85 ? "hot" : diskPct > 75 ? "warn" : "ok"));
      f.appendChild(r2);
    }
    const parts = [];
    if (dk && dk.vms_gb !== null) {
      const sbs = s.sandboxes || [];
      parts.push(`VMs ${dk.vms_gb} GB (${sbs.length} total, ${sbs.filter(x => x.status === "running").length} live)`);
    }
    if (dk && dk.jobs_gb !== null) parts.push(`data ${dk.jobs_gb} GB`);
    if (h.load1 !== undefined) parts.push(`load ${h.load1} / ${h.load5} / ${h.load15}`);
    if (parts.length) f.appendChild(el("span", "kpi-sub", parts.join(" · ")));
    if (c.host) f.appendChild(el("span", "kpi-sub", `Headroom floor: ${c.host.min_free_mem_gb} GB RAM` + (c.host.max_load_pct > 0 ? `, <${c.host.max_load_pct}% load` : "")));
  });

  // Card 3: Job stats & spend (toggleable 24h / 7d / All)
  const winMap = { "24h": "last_24h", "7d": "last_7d", "all": "all_time" };
  const wk = winMap[uiState.statsWindow] || "last_7d";
  const st = (s.history && s.history.summary && s.history.summary[wk]) || fallbackStats(s, wk);
  paint("kpi-stats-body", f => {
    const passPct = st.jobs ? Math.round(100 * st.done / st.jobs) : 0;
    const r1 = el("div", "kpi-row");
    const h1 = el("div", "kpi-row-head");
    h1.appendChild(el("span", null, `${st.jobs} finished (${st.done} done, ${st.failed + st.timed_out + (st.unfinished || 0)} failed/timeout/unfinished)`));
    h1.appendChild(el("b", null, st.jobs ? `${passPct}% ok` : "–"));
    r1.appendChild(h1);
    const bar = el("div", "bar-meter ok");
    const okSpan = el("span");
    okSpan.style.width = `${st.jobs ? (100 * st.done / st.jobs) : 0}%`;
    const failSpan = el("span", "seg-fail");
    failSpan.style.width = `${st.jobs ? (100 * (st.failed + st.timed_out + (st.unfinished || 0)) / st.jobs) : 0}%`;
    bar.appendChild(okSpan);
    bar.appendChild(failSpan);
    r1.appendChild(bar);
    f.appendChild(r1);

    const m = el("div", "kpi-metrics");
    const addM = (v, lbl) => { const d = el("div", "kpi-stat"); d.appendChild(el("span", "kpi-stat-val", v)); d.appendChild(el("span", "kpi-stat-lbl", lbl)); m.appendChild(d); };
    addM(fmtUsd(st.cost_usd), "API / est cost");
    addM(shortDur(st.run_s), "compute time");
    addM(k(st.output_tokens), "output tokens");
    f.appendChild(m);
    const archN = (s.history && s.history.total_count) || 0;
    f.appendChild(el("span", "kpi-sub", `${st.runs} runs · ${k(st.cache_read_tokens)} cache reads · ${archN} archived after delete`));
  });

  // Profile readiness strip
  const ul = document.getElementById("profiles");
  clear(ul);
  Object.entries(c.profiles || {}).forEach(([name, p]) => {
    ul.appendChild(el("li", p.starts_now ? "fits" : "blocked",
      `${name} (${cores(p.cpus)}, ${p.mem_gb} GB): ${p.starts_now ? "starts now" : `wait · ${p.blocked_by}`}`));
  });
}

// ---------- Timeline Engine ----------
function jobDisplayUrl(j) {
  return j && typeof j.pr_url === "string" && /^https:\/\/github\.com\/[\w.-]+\/[\w.-]+\/pull\/\d+$/.test(j.pr_url) ? j.pr_url : null;
}

function buildTimelineModel(s) {
  const now = s.generated_at || nowS();
  const defLimit = (s.capacity && s.capacity.run_limit_secs && s.capacity.run_limit_secs.default) || 10800;
  const liveJobs = s.jobs || [];
  const liveById = Object.fromEntries(liveJobs.map(j => [j.id, j]));
  const items = [];

  // 1. Estimate finish times (preferring historical p75 when available) so downstream waiting steps can be projected
  const estEnd = {};
  liveJobs.forEach(j => {
    if (FIN_STATES.includes(j.status)) estEnd[j.id] = j.finished_at || now;
    else if (j.status === "running" || j.status === "starting") {
      const from = j.run_started_at || j.started_at || now;
      const lim = j.timeout_secs || ix.limit[j.id] || defLimit;
      estEnd[j.id] = j.est_finish_at || Math.max(now + 60, j.deadline || (from + lim));
    } else if (j.status === "queued") {
      const from = Math.max(now, (j.eta && (j.eta.likely || j.eta.no_later_than)) || now);
      const lim = j.est_duration_s || j.timeout_secs || ix.limit[j.id] || defLimit;
      estEnd[j.id] = from + lim;
    }
  });
  for (let pass = 0; pass < 8; pass++) {
    let moved = false;
    liveJobs.forEach(j => {
      if (j.status !== "waiting" || estEnd[j.id]) return;
      const deps = j.after || [];
      const times = deps.map(r => estEnd[String(r).split("#")[0]]).filter(Boolean);
      if (times.length === deps.length) {
        const ps = times.length ? Math.max(...times) : now;
        const lim = j.est_duration_s || j.timeout_secs || ix.limit[j.id] || defLimit;
        estEnd[j.id] = ps + lim;
        moved = true;
      }
    });
    if (!moved) break;
  }

  function pushRunItem(j, r, archived) {
    if (!r.started_at || !r.finished_at) return;
    const f = (j.followups || []).find(x => x.step && x.run === r.run);
    const step = (f && f.step) || r.step || j.step;
    const st = r.timed_out ? "timed_out" : String(r.status || j.status || "done");
    const laneKey = j.chain || `job:${j.id}`;
    items.push({
      uid: `${j.id}#r${r.run}`,
      jobId: j.id,
      runIdx: r.run,
      laneKey,
      laneTitle: j.chain ? (ix.chainName[j.chain] || j.chain_name || j.chain) : (j.label || (j.repo ? j.repo.split("/").pop() : shortId(j.id))),
      laneSub: j.chain ? `${j.repo || ""}` : `${size(j)}`,
      kind: "past",
      cls: st.replace(/[^a-z_]/g, "") + (archived ? " is-archived" : ""),
      archived,
      stepLabel: step || (r.run > 1 ? `run ${r.run}` : "run"),
      status: st,
      from: r.started_at,
      to: r.finished_at,
      cpus: j.cpus || 0,
      job: j,
      run: r,
      priority: 3
    });
  }

  // Live jobs (past runs, active runs, queued, waiting)
  liveJobs.forEach(j => {
    const laneKey = j.chain || `job:${j.id}`;
    const laneTitle = j.chain ? (ix.chainName[j.chain] || j.chain_name || j.chain) : (j.label || (j.repo ? j.repo.split("/").pop() : shortId(j.id)));
    const laneSub = j.chain ? (j.repo || j.id) : size(j);

    // Completed runs within this live job
    (j.run_log || []).forEach(r => {
      if (r.started_at && r.finished_at && !(j.status === "running" && r.run === j.runs)) {
        pushRunItem(j, r, false);
      }
    });

    if (j.status === "running" || j.status === "starting") {
      const from = j.run_started_at || j.started_at || now;
      const dl = j.deadline || (from + (j.timeout_secs || ix.limit[j.id] || defLimit));
      const overdue = dl < now;
      items.push({
        uid: `${j.id}#live`,
        jobId: j.id,
        runIdx: j.runs || 1,
        laneKey, laneTitle, laneSub,
        kind: "running",
        cls: "running" + (overdue ? " overdue" : ""),
        archived: false,
        stepLabel: jobStep(j) || "running",
        status: "running",
        from,
        to: overdue ? now + 300 : dl,
        now,
        overdue,
        cpus: j.cpus || 0,
        job: j,
        run: currentRun(j),
        priority: 0
      });
    } else if (j.status === "queued") {
      const eta = j.eta && (j.eta.likely || j.eta.no_later_than);
      const from = Math.max(now, eta || now);
      const lim = j.est_duration_s || j.timeout_secs || ix.limit[j.id] || defLimit;
      items.push({
        uid: `${j.id}#queued`,
        jobId: j.id,
        runIdx: null,
        laneKey, laneTitle, laneSub,
        kind: "queued",
        cls: "queued" + (eta ? "" : " unknown"),
        archived: false,
        stepLabel: `#${j.queue_position || "?"}${j.priority === "high" ? " ★" : ""} ${jobStep(j) || "queued"}`,
        status: "queued",
        from,
        to: from + lim,
        cpus: j.cpus || 0,
        job: j,
        run: null,
        priority: 1
      });
    } else if (j.status === "waiting" && uiState.tlShowPlanned) {
      const deps = j.after || [];
      const depEnds = deps.map(r => estEnd[String(r).split("#")[0]]).filter(Boolean);
      const ps = depEnds.length ? Math.max(...depEnds) : now + 600;
      const lim = j.est_duration_s || j.timeout_secs || ix.limit[j.id] || defLimit;
      items.push({
        uid: `${j.id}#plan`,
        jobId: j.id,
        runIdx: null,
        laneKey, laneTitle, laneSub,
        kind: "planned",
        cls: "planned",
        archived: false,
        stepLabel: `plan: ${j.step || shortId(j.id)}`,
        status: "planned",
        from: ps,
        to: ps + lim,
        cpus: j.cpus || 0,
        job: j,
        run: null,
        priority: 2
      });
    }

    // Pending deferred followups inside active chain or standalone jobs
    if (uiState.tlShowPlanned) {
      (j.followups || []).filter(f => f.status === "pending" || f.status === "waiting").forEach(f => {
        const deps = (f.after && f.after.length) ? f.after : [j.id];
        const depEnds = deps.map(r => estEnd[String(r).split("#")[0]]).filter(Boolean);
        const ps = depEnds.length ? Math.max(...depEnds) : (estEnd[j.id] || now + 900);
        const lim = f.timeout || ix.limit[j.id] || defLimit;
        items.push({
          uid: `${j.id}#f${f.n}`,
          jobId: j.id,
          runIdx: null,
          laneKey, laneTitle, laneSub,
          kind: "planned",
          cls: "planned",
          archived: false,
          stepLabel: `plan: ${f.step || `followup ${f.n}`}`,
          status: "planned",
          from: ps,
          to: ps + lim,
          cpus: j.cpus || 0,
          job: j,
          followup: f,
          run: null,
          priority: 2
        });
      });
    }
  });

  // Archived deleted jobs from persistent history
  if (uiState.tlShowArchived) {
    ((s.history && s.history.jobs) || []).forEach(j => {
      if (liveById[j.id]) return;
      const rl = j.run_log || [];
      if (rl.length) {
        rl.forEach(r => pushRunItem(j, r, true));
      } else if (j.started_at && j.finished_at) {
        pushRunItem(j, { run: j.runs || 1, kind: "start", status: j.status, model_used: j.model, started_at: j.started_at, finished_at: j.finished_at, usage: j.tokens_total }, true);
      }
    });
  }

  return { items, now };
}

function renderTimeline(s, resetView) {
  // Never replace the track under the user's hand: defer until the drag ends.
  if (tlScroll.dragging) {
    tlScroll.pending = true;
    tlScroll.pendingReset = tlScroll.pendingReset || Boolean(resetView);
    return;
  }
  const shell = document.getElementById("tl-shell");
  const prevScrollEl = shell.querySelector(".tl-track-scroll");
  const viewportW = prevScrollEl ? prevScrollEl.clientWidth : Math.max(460, (shell.clientWidth || 1100) - 230);

  const { items, now } = buildTimelineModel(s);
  const rangeSpan = RANGE_SECS[uiState.tlRange] || null;
  let winStart, winEnd;

  const activeItems = items.filter(b => b.kind === "running" || b.kind === "queued" || b.kind === "planned");
  if (rangeSpan) {
    winStart = now - Math.round(rangeSpan * 0.72);
    winEnd = Math.max(now + Math.round(rangeSpan * 0.28), ...activeItems.map(b => b.to + Math.round(rangeSpan * 0.05)));
  } else {
    const recentItems = items.filter(b => b.to >= now - 24 * 3600);
    const baseSet = activeItems.length ? recentItems : (items.length ? items.filter(b => b.to >= now - 48 * 3600) : []);
    winStart = baseSet.length ? Math.min(now - 2 * 3600, ...baseSet.map(b => b.from)) : now - 6 * 3600;
    winStart = Math.max(winStart, now - 48 * 3600);
    winEnd = baseSet.length ? Math.max(now + 3 * 3600, ...baseSet.map(b => b.to)) : now + 4 * 3600;
    const span = winEnd - winStart;
    winStart -= Math.round(span * 0.04);
    winEnd += Math.round(span * 0.04);
  }

  // Filter items that overlap [winStart, winEnd]
  const visible = items.filter(b => b.to > winStart && b.from < winEnd);

  // Narrow-screen accessible summary list
  document.getElementById("lane-list").replaceChildren(
    ...visible.filter(b => b.kind !== "past").map(b => el("li", b.kind,
      `${b.laneTitle} / ${b.stepLabel}: ${b.status}, ${clock(b.from)} -> ${clock(b.to)}`)));

  // Group into swimlanes and assign subrows for overlapping bars inside a lane
  const laneMap = new Map();
  visible.forEach(b => {
    if (!laneMap.has(b.laneKey)) laneMap.set(b.laneKey, { key: b.laneKey, title: b.laneTitle, sub: b.laneSub, items: [] });
    laneMap.get(b.laneKey).items.push(b);
  });

  const lanes = [...laneMap.values()].map(lane => {
    const rowsEnd = [];
    lane.items.sort((a, b) => a.from - b.from || a.priority - b.priority);
    lane.items.forEach(b => {
      let r = rowsEnd.findIndex(endT => endT <= b.from - 30);
      if (r < 0) r = rowsEnd.length;
      rowsEnd[r] = Math.max(rowsEnd[r] || 0, b.to);
      b.subRow = r;
    });
    lane.subRows = Math.max(1, rowsEnd.length);
    lane.hasLive = lane.items.some(b => b.kind === "running");
    lane.hasFuture = lane.items.some(b => b.kind === "queued" || b.kind === "planned");
    lane.allArchived = lane.items.every(b => b.archived);
    lane.sortTs = Math.max(...lane.items.map(b => b.to));
    lane.minPri = Math.min(...lane.items.map(b => b.priority));
    return lane;
  }).sort((a, b) => a.minPri - b.minPri || b.sortTs - a.sortTs);

  const emptyMsg = document.getElementById("tl-empty-msg");
  if (!lanes.length) {
    emptyMsg.textContent = "No runs inside the selected window yet. Try switching range to 7d or enabling Past & deleted.";
    emptyMsg.hidden = false;
  } else {
    emptyMsg.hidden = true;
  }

  // Coordinate scale: readable track width with generous horizontal panning for wider ranges
  const totalSpan = Math.max(3600, winEnd - winStart);
  const viewSpan = rangeSpan ? Math.min(totalSpan, rangeSpan) : totalSpan;
  const pps = Math.max(viewportW / viewSpan, 840 / totalSpan);
  const trackW = Math.max(viewportW, Math.round(totalSpan * pps));
  const X = t => (Math.max(winStart, Math.min(winEnd, t)) - winStart) * pps;

  // Build left sticky swimlane labels column
  const labelCol = el("div", "tl-label-col");
  const lHead = el("div", "tl-label-head");
  lHead.appendChild(el("span", null, `Swimlanes (${lanes.length})`));
  labelCol.appendChild(lHead);

  // Build right track container
  const scrollWrap = el("div", "tl-track-scroll");
  const trackInner = el("div", "tl-track-inner");
  trackInner.style.width = `${trackW}px`;

  // Past shading
  if (now > winStart) {
    const pastBg = el("div", "tl-past-bg");
    pastBg.style.width = `${Math.min(trackW, X(now))}px`;
    trackInner.appendChild(pastBg);
  }

  // Time axis + gridlines
  const axis = el("div", "tl-axis");
  const stepS = [1800, 3600, 7200, 14400, 21600, 43200, 86400].find(sec => sec * pps >= 86) || 86400;
  for (let t = Math.ceil(winStart / stepS) * stepS; t <= winEnd; t += stepS) {
    const x = X(t);
    const d = new Date(t * 1000);
    const isDay = d.getHours() === 0 && d.getMinutes() === 0;
    const gl = el("div", "tl-gridline" + (isDay ? " day" : ""));
    gl.style.left = `${x}px`;
    trackInner.appendChild(gl);
    if (Math.abs(x - X(now)) < 54) continue;
    const lbl = isDay ? d.toLocaleDateString([], { weekday: "short", month: "short", day: "numeric" }) : clock(t);
    const tick = el("span", "tl-tick" + (isDay ? " day" : ""), lbl);
    tick.style.left = `${x}px`;
    axis.appendChild(tick);
  }

  if (now >= winStart && now <= winEnd) {
    const nb = el("span", "tl-nowbadge", `NOW · ${clock(now)}`);
    nb.style.left = `${X(now)}px`;
    axis.appendChild(nb);
    const nl = el("div", "tl-nowline");
    nl.style.left = `${X(now)}px`;
    trackInner.appendChild(nl);
  }
  trackInner.appendChild(axis);

  // Swimlane rows (matching left column and right tracks pixel-for-pixel)
  const selectedKey = uiState.tlSelected ? `${uiState.tlSelected.jobId}:${uiState.tlSelected.runIdx ?? ""}` : null;
  lanes.forEach((lane, idx) => {
    const ld = laneDesc(lane);
    const rowH = Math.max(ld ? 66 : 42, lane.subRows * SUBROW_H + 6);
    const isAlt = idx % 2 === 1;
    const laneSel = lane.items.some(b => `${b.jobId}:${b.runIdx ?? ""}` === selectedKey);

    const lRow = el("div", "tl-label-row" + (isAlt ? " is-alt" : "") + (laneSel ? " is-selected" : ""));
    lRow.style.height = `${rowH}px`;
    lRow.appendChild(el("div", "tl-lane-title", lane.title));
    if (ld) lRow.appendChild(descEl("div", "tl-lane-desc", ld.text, ld.auto));
    const sub = el("div", "tl-lane-sub");
    sub.appendChild(el("span", null, lane.sub));
    if (lane.allArchived) sub.appendChild(el("span", "badge-archived", "archived"));
    lRow.appendChild(sub);
    lRow.title = ld ? `${lane.title}\n${ld.text}\n${lane.sub}` : `${lane.title}\n${lane.sub}`;
    labelCol.appendChild(lRow);

    const rTrack = el("div", "tl-lane-track" + (isAlt ? " is-alt" : "") + (laneSel ? " is-selected" : ""));
    rTrack.style.height = `${rowH}px`;
    lane.items.forEach(b => {
      const leftPx = X(b.from);
      const rightPx = X(b.to);
      const barW = Math.max(10, rightPx - leftPx);
      const isBarSel = `${b.jobId}:${b.runIdx ?? ""}` === selectedKey;
      const bar = el("div", `tl-bar ${b.cls}` + (isBarSel ? " is-selected" : ""));
      bar.style.left = `${leftPx}px`;
      bar.style.width = `${barW}px`;
      bar.style.top = `${6 + b.subRow * SUBROW_H}px`;

      if (b.kind === "running") {
        const donePart = el("span", "done-part");
        donePart.style.width = `${Math.max(4, Math.min(100, 100 * (now - b.from) / Math.max(1, b.to - b.from)))}%`;
        bar.appendChild(donePart);
        if (b.job && b.job.est_finish_at && b.job.est_finish_at > b.from && b.job.est_finish_at < b.to) {
          const mark = el("span", "tl-est-mark");
          mark.style.left = `${(100 * (b.job.est_finish_at - b.from) / (b.to - b.from)).toFixed(2)}%`;
          bar.appendChild(mark);
        }
        bar.appendChild(el("span", "tl-live-dot"));
      }
      if (b.job && b.job.priority && b.job.priority !== "normal" && barW >= 72) {
        bar.appendChild(el("span", `badge-pri ${b.job.priority}`, b.job.priority));
      }
      if (b.job && b.job.stalled_since && barW >= 72) {
        bar.appendChild(el("span", "badge-stalled", "stalled"));
      }
      if (barW >= 44) bar.appendChild(el("span", "tl-bar-txt", b.stepLabel));
      if (barW >= 115) {
        const dSec = b.kind === "running" ? (now - b.from) : (b.to - b.from);
        bar.appendChild(el("span", "tl-bar-dur", shortDur(dSec)));
      }

      bar.addEventListener("mouseenter", ev => showTip(ev, b, now));
      bar.addEventListener("mousemove", ev => moveTip(ev));
      bar.addEventListener("mouseleave", hideTip);
      bar.addEventListener("click", ev => {
        if (tlScroll.dragMoved) return;
        ev.stopPropagation();
        uiState.tlSelected = { jobId: b.jobId, runIdx: b.runIdx };
        renderTimeline(snap, false);
        renderDetail(snap);
      });
      rTrack.appendChild(bar);
    });
    trackInner.appendChild(rTrack);
  });

  // Aligned CPU Concurrency Spark Strip
  const poolCpus = (s.capacity && s.capacity.cpus_total) || 16;
  const events = [];
  visible.forEach(b => {
    const c = Number(b.cpus) || 0;
    if (!c) return;
    const f = Math.max(winStart, b.from), t = Math.min(winEnd, b.to);
    if (t > f) { events.push([f, c]); events.push([t, -c]); }
  });
  events.sort((a, b) => a[0] - b[0] || a[1] - b[1]);
  const pts = [{ t: winStart, c: 0 }];
  let curC = 0, peakC = poolCpus;
  for (let i = 0; i < events.length;) {
    const t = events[i][0];
    while (i < events.length && events[i][0] === t) { curC = Math.max(0, curC + events[i][1]); i++; }
    if (curC > peakC) peakC = curC;
    pts.push({ t, c: curC });
  }
  pts.push({ t: winEnd, c: curC });

  const cpuLbl = el("div", "tl-cpu-label");
  cpuLbl.appendChild(el("span", "tl-lane-title", "Pool CPU load"));
  cpuLbl.appendChild(el("span", "tl-lane-sub", `${(s.capacity && s.capacity.cpus_used) ?? 0} / ${poolCpus} cores`));
  labelCol.appendChild(cpuLbl);

  const cpuTrack = el("div", "tl-cpu-track");
  const svgH = 52, padY = 6, usableH = svgH - padY * 2;
  const cpuY = c => padY + usableH * (1 - Math.min(peakC, c) / Math.max(1, peakC));
  const svg = svgEl("svg", { class: "tl-cpu-svg", viewBox: `0 0 ${trackW} ${svgH}`, preserveAspectRatio: "none" });
  const capY = cpuY(poolCpus);
  svg.appendChild(svgEl("line", { x1: 0, y1: capY, x2: trackW, y2: capY, class: "tl-cpu-cap-line" }));

  function buildStepArea(tFrom, tTo) {
    if (tTo <= tFrom) return "";
    let lastC = 0;
    const seg = [];
    for (let i = 0; i < pts.length; i++) {
      if (pts[i].t <= tFrom) lastC = pts[i].c;
      else if (pts[i].t < tTo) seg.push(pts[i]);
    }
    let d = `M ${X(tFrom).toFixed(1)} ${cpuY(0).toFixed(1)} L ${X(tFrom).toFixed(1)} ${cpuY(lastC).toFixed(1)}`;
    seg.forEach(p => {
      const px = X(p.t).toFixed(1);
      d += ` L ${px} ${cpuY(lastC).toFixed(1)} L ${px} ${cpuY(p.c).toFixed(1)}`;
      lastC = p.c;
    });
    d += ` L ${X(tTo).toFixed(1)} ${cpuY(lastC).toFixed(1)} L ${X(tTo).toFixed(1)} ${cpuY(0).toFixed(1)} Z`;
    return d;
  }
  const splitNow = Math.max(winStart, Math.min(winEnd, now));
  const dPast = buildStepArea(winStart, splitNow);
  if (dPast) svg.appendChild(svgEl("path", { d: dPast, class: "tl-cpu-area-past" }));
  const dFut = buildStepArea(splitNow, winEnd);
  if (dFut) svg.appendChild(svgEl("path", { d: dFut, class: "tl-cpu-area-future" }));

  cpuTrack.appendChild(svg);
  trackInner.appendChild(cpuTrack);

  scrollWrap.appendChild(trackInner);
  shell.replaceChildren(labelCol, scrollWrap);

  // Restore scroll or center around NOW cleanly
  tlScroll.start = winStart;
  tlScroll.pps = pps;
  let targetScroll;
  if (resetView || uiState.tlLeftT === null) {
    const targetLeftT = Math.max(winStart, Math.min(now - (viewportW * 0.55) / pps, winEnd - viewportW / pps));
    targetScroll = Math.max(0, (targetLeftT - winStart) * pps);
    if (resetView) uiState.tlLeftT = null;
  } else {
    targetScroll = Math.max(0, Math.min(trackW - viewportW, (uiState.tlLeftT - winStart) * pps));
  }
  tlScroll.suppressing = true;
  scrollWrap.scrollLeft = targetScroll;
  tlScroll.set = scrollWrap.scrollLeft;
  requestAnimationFrame(() => { tlScroll.suppressing = false; });

  scrollWrap.addEventListener("scroll", () => {
    if (tlScroll.suppressing || Math.abs(scrollWrap.scrollLeft - tlScroll.set) < 2) return;
    tlScroll.set = scrollWrap.scrollLeft;
    uiState.tlLeftT = tlScroll.start + scrollWrap.scrollLeft / tlScroll.pps;
  });

  // Mouse drag-to-pan on the track: window listeners live only for the duration of one drag.
  scrollWrap.addEventListener("mousedown", ev => {
    if (ev.button !== 0) return;
    tlDragEnd(); // defensive: drop any drag that never saw its mouseup
    tlScroll.dragging = true;
    tlScroll.dragMoved = false;
    tlScroll.dragEl = scrollWrap;
    tlScroll.startX = ev.clientX;
    tlScroll.startSL = scrollWrap.scrollLeft;
    scrollWrap.classList.add("dragging");
    window.addEventListener("mousemove", tlDragMove);
    window.addEventListener("mouseup", tlDragEnd);
  });

  renderDetail(s);
}

// ---------- Floating Tooltip & Inspector Drawer ----------
function showTip(ev, b, now) {
  const tip = document.getElementById("tl-tooltip");
  clear(tip);
  const hd = el("div", "tl-tip-head");
  hd.appendChild(el("span", null, `${b.laneTitle} / ${b.stepLabel}`));
  hd.appendChild(state(b.status));
  const j0 = b.job || {};
  if (j0.priority && j0.priority !== "normal") hd.appendChild(el("span", `badge-pri ${j0.priority}`, `${j0.priority} prio`));
  if (j0.stalled_since) hd.appendChild(el("span", "badge-stalled", "stalled"));
  if (b.archived) hd.appendChild(el("span", "badge-archived", "deleted"));
  tip.appendChild(hd);

  const g = el("div", "tl-tip-grid");
  const add = (kTxt, vTxt) => { g.appendChild(el("span", "tl-tip-k", kTxt)); g.appendChild(el("span", null, vTxt)); };
  const j = b.job || {}, r = b.run || {};
  add("When", `${dateClock(b.from)} -> ${b.kind === "running" ? `limit ${clock(b.to)}` : dateClock(b.to)}`);
  add("Duration", b.kind === "running" ? `${dur(now - b.from)} running` : dur(b.to - b.from));
  if (b.kind === "running" && j.est_finish_at) add("Likely finish", `${clock(j.est_finish_at)} (${j.est_basis || "p75"})`);
  if (b.kind === "queued" && j.eta) {
    if (j.eta.likely) add("Likely start", `${clock(j.eta.likely)} (${j.eta.likely_basis || "p75"})`);
    if (j.eta.no_later_than) add("Latest start", clock(j.eta.no_later_than));
  }
  if (j.stalled_reason) add("Watchdog", j.stalled_reason);
  if (j.queued_at && b.from > j.queued_at && b.runIdx === 1) add("Queue wait", dur(b.from - j.queued_at));
  add("Size", size(j));
  const modStr = mdl(r.model_used || r.model_requested || (b.followup && b.followup.model) || j.model,
                     r.effort_used || r.effort_requested || (b.followup && b.followup.effort) || j.effort) + viaLabel(j);
  add("Model", modStr);
  const cost = (r.usage && r.usage.cost_usd) || jobCost(j);
  const outT = (r.usage && r.usage.output) || (j.tokens_total && j.tokens_total.output);
  if (outT || cost) add("Tokens / cost", `${outT ? k(outT) + " out" : "–"}${cost ? " · " + fmtUsd(cost) : ""}`);
  if (r.mem && r.mem.peak_used_mib) add("Peak RAM", `${gib(r.mem.peak_used_mib)} / ${gib(r.mem.total_mib)}`);
  if (j.findings) add("Findings", j.findings.replace(/^FINDINGS:\s*/i, ""));
  tip.appendChild(g);
  if (j.error) tip.appendChild(el("div", "tl-tip-err", j.error));
  tip.hidden = false;
  moveTip(ev);
}
function moveTip(ev) {
  const tip = document.getElementById("tl-tooltip");
  if (tip.hidden) return;
  const pad = 14, w = tip.offsetWidth || 280, h = tip.offsetHeight || 140;
  let x = ev.clientX + pad, y = ev.clientY + pad;
  if (x + w > window.innerWidth - 8) x = Math.max(8, ev.clientX - w - pad);
  if (y + h > window.innerHeight - 8) y = Math.max(8, ev.clientY - h - pad);
  tip.style.left = `${x}px`;
  tip.style.top = `${y}px`;
}
function hideTip() { document.getElementById("tl-tooltip").hidden = true; }

function findJobEverywhere(s, id) {
  const live = (s.jobs || []).find(j => j.id === id);
  if (live) return Object.assign({ _archived: false }, live);
  const arch = ((s.history && s.history.jobs) || []).find(j => j.id === id);
  return arch ? Object.assign({ _archived: true }, arch) : null;
}

function renderDetail(s) {
  const box = document.getElementById("tl-detail");
  if (!uiState.tlSelected) { box.hidden = true; clear(box); return; }
  const j = findJobEverywhere(s, uiState.tlSelected.jobId);
  if (!j) { uiState.tlSelected = null; box.hidden = true; clear(box); return; }
  box.hidden = false;
  clear(box);

  const hd = el("div", "tl-detail-head");
  const title = el("div", "tl-detail-title");
  title.appendChild(el("span", null, jobName(j)));
  title.appendChild(state(j.status));
  if (j.priority && j.priority !== "normal") title.appendChild(el("span", `badge-pri ${j.priority}`, `${j.priority} priority`));
  if (j.stalled_since) title.appendChild(el("span", "badge-stalled", `stalled: ${j.stalled_reason || "idle"}`));
  if (j._archived) title.appendChild(el("span", "badge-archived", "archived (deleted)"));
  title.appendChild(idCell(j.id));
  hd.appendChild(title);
  const closeBtn = el("button", "pill-btn", "Close");
  closeBtn.type = "button";
  closeBtn.addEventListener("click", () => { uiState.tlSelected = null; renderTimeline(snap, false); });
  hd.appendChild(closeBtn);
  box.appendChild(hd);

  const kv = el("div", "tl-detail-kv");
  const addKV = (label, val) => {
    const item = el("div");
    item.appendChild(el("span", null, label));
    if (val instanceof Node) item.appendChild(val);
    else item.appendChild(document.createTextNode(val || "–"));
    kv.appendChild(item);
  };
  if (j.description) addKV("Description", descEl("span", "detail-desc", j.description, j.description_auto));
  addKV("Repository", j.repo);
  addKV("Size", size(j));
  addKV("Model / provider", runModel(j));
  addKV("Run time", runDurSec(j) ? dur(runDurSec(j)) : "–");
  addKV("Tokens (in / out / cache)", j.tokens_total ? `${k(j.tokens_total.input)} / ${k(j.tokens_total.output)} / ${k(j.tokens_total.cache_read)}` : "–");
  addKV("Cost", fmtJobCost(j));
  const branchVal = el("span");
  branchVal.appendChild(document.createTextNode(j.branch_pushed ? (j.branch || "pushed") : "not pushed"));
  if (jobDisplayUrl(j)) { branchVal.appendChild(document.createTextNode(" · ")); branchVal.appendChild(safeLink(j.pr_url, "PR")); }
  addKV("Branch / PR", branchVal);
  if (j.findings) addKV("Findings", j.findings.replace(/^FINDINGS:\s*/i, ""));
  if (j.deleted_at) addKV("Deleted", dateClock(j.deleted_at));
  box.appendChild(kv);

  if (j.error) box.appendChild(el("p", "warn", `Error: ${j.error}`));
  if ((j.run_log || []).length) {
    box.appendChild(buildRunLogTable(j));
  }
}

// "2 of 5 extra turns · check passed" for a run with a repeat-until-done check; null without one.
function extraTurns(r) {
  if (!r || r.again_max === null || r.again_max === undefined) return null;
  const chk = r.until_ok === true ? "check passed" : r.until_ok === false ? "check failed" : "check not run yet";
  return `${r.again || 0} of ${r.again_max} extra turns · ${chk}`;
}
function runState(r) {
  const box = el("span");
  box.appendChild(state(r.timed_out ? "timed_out" : r.status));
  const x = extraTurns(r);
  if (x) box.appendChild(el("div", "attr", x));
  return box;
}

function buildRunLogTable(j) {
  return table(
    ["Run", "Step", "State", "Model / effort", "Started", "Duration", "Peak RAM", "Output", "Cost"],
    (j.run_log || []).map(r => {
      const f = (j.followups || []).find(x => x.step && x.run === r.run);
      const step = (f && f.step) || r.step || (r.kind === "start" ? (j.step || "start") : r.kind);
      const dSec = (r.started_at && r.finished_at) ? (r.finished_at - r.started_at) : null;
      return [
        `#${r.run}`,
        step,
        runState(r),
        mdl(r.model_used || r.model_requested, r.effort_used || r.effort_requested),
        dateClock(r.started_at),
        dSec !== null ? dur(dSec) : "–",
        r.mem ? `${gib(r.mem.peak_used_mib)} / ${gib(r.mem.total_mib)}` : "–",
        r.usage ? k(r.usage.output) : "–",
        r.usage && r.usage.cost_usd ? fmtUsd(r.usage.cost_usd) : "–"
      ];
    }),
    [0, 7, 8], [4, 6], "hist-subtable"
  );
}

// ---------- VMs ----------
function cpuShare(pct, cpus) { return cpus ? Math.max(0, Math.min(100, pct / cpus)) : null; }
function renderVms(s, box) {
  const v = s.vms, sb = s.sandboxes || [];
  if (!v) { box.appendChild(el("p", "none", "VM stats are not available right now (see warnings).")); return; }
  const byName = Object.fromEntries(sb.map(x => [x.name, x]));
  const jobs = Object.fromEntries((s.jobs || []).map(j => [j.id, j]));
  const ncpu = (s.capacity && s.capacity.host && s.capacity.host.ncpu) || null;
  const rows = (v.list || []).map(m => {
    const j = m.job ? jobs[m.job] : null, cfg = m.sandbox ? byName[m.sandbox] : null;
    const who = el("span");
    who.appendChild(document.createTextNode(j ? jobName(j) : (m.note || m.vnum || "VM")));
    who.appendChild(el("span", "attr", m.note ? "" : m.attribution === "none" ? " (not matched to a job)" : m.attribution === "exact" ? "" : ` (matched by ${m.attribution})`));

    const memCell = el("span"), used = m.pss_mib ?? m.rss_mib;
    const allocMib = cfg ? cfg.memory_mib : (j ? j.mem_gb * 1024 : null);
    if (allocMib) memCell.appendChild(meter(100 * used / allocMib));
    memCell.appendChild(document.createTextNode(`${gib(used)}${allocMib ? ` of ${gib(allocMib)}` : ""}`));
    memCell.title = `Host touched RAM (PSS ${gib(m.pss_mib)}, RSS ${gib(m.rss_mib)}).`;

    const guest = el("span"), mn = j && j.mem_now;
    if (mn) {
      guest.appendChild(meter(100 * mn.used_mib / mn.total_mib));
      guest.appendChild(document.createTextNode(`${gib(mn.used_mib)} of ${gib(mn.total_mib)}`));
      if (mn.at_limit_since) guest.appendChild(el("span", "warn", ` at limit since ${clock(mn.at_limit_since)}`));
    } else guest.textContent = "–";

    const cpus = cfg ? cfg.cpus : (j ? j.cpus : null), share = cpuShare(m.cpu_pct, cpus);
    const cpuCell = el("span");
    if (share !== null) cpuCell.appendChild(meter(share));
    cpuCell.appendChild(document.createTextNode(share !== null ? `${Math.round(share)}% of ${cores(cpus)}` : `${m.cpu_pct}% of one core`));
    return [who, j ? idCell(j.id) : (m.vnum || "–"), size(j), j ? runModel(j) : "–", guest, memCell, cpuCell, relCell(m.started_at)];
  });
  if (!rows.length) box.appendChild(el("p", "none", "No sandbox VM is running."));
  else box.appendChild(table(["Job", "Id", "Size", "Model / effort", "Used in VM", "Host RAM (touched)", "CPU", "Started"], rows, [], [1, 3, 5, 7]));
  const t = v.totals || {}, cg = v.daemon_cgroup;
  const srv = p => (ncpu ? `${Math.round(p / ncpu)}% of host CPU (${ncpu} cores)` : `${p}% of one core`);
  box.appendChild(el("p", "muted",
    `All VMs together: ${gib(t.pss_mib ?? t.rss_mib)} RAM and ${srv(t.cpu_pct ?? 0)}` +
    (cg ? ` (sbx service total: ${gib(cg.mem_current_mib)}, ${cg.cpu_pct === null || cg.cpu_pct === undefined ? "–" : srv(cg.cpu_pct)})` : "") +
    ". Stopped sandboxes keep their disk until deleted."));
}

// ---------- Chains ----------
function stepRequest(st, j) {
  const p = String(st.line || "").split(" | "), hasLine = p.length >= 6;
  const n = Number((/#f(\d+)$/.exec(String(st.ref || "")) || [])[1]);
  const f = n && j ? (j.followups || []).find(x => x.n === n) : null;
  let m = hasLine ? p[3].split("/")[0] : (f && f.model) || (j && j.model);
  const e = hasLine ? p[3].split("/")[1] : (f && f.effort) || (j && j.effort);
  if (st.model) m = st.model;
  return { model: !hasLine && !j && !m ? "–" : mdl(m === "default" ? null : m, e), limit: hasLine ? p[4].replace(/^limit\s+/, "") : "–" };
}
function chainOutcome(c) {
  const st = (c.steps || []).map(x => x.state);
  if (!st.length || !st.every(x => STEP_FINAL.includes(x))) return null;
  return ["failed", "timed_out", "unfinished", "stopped", "cancelled"].find(x => st.includes(x)) || "done";
}
function chainEnd(c, jobs) {
  return Math.max(0, ...(c.steps || []).map(st => (jobs[st.job || String(st.ref || "").split("#")[0]] || {}).finished_at || 0)) || null;
}
function stepCounts(steps) {
  const count = {};
  steps.forEach(st => { count[st.state] = (count[st.state] || 0) + 1; });
  return Object.entries(count).map(([st, n]) => `${n} ${st.replace(/_/g, " ")}`).join(", ");
}
function sandboxCell(jobId, j, reused) {
  const e = el("span", "sbx"), sb = ix.sandbox[jobId];
  if (sb) {
    const b = el("span", "sbx-n" + (reused ? " reused" : ""), sb.n);
    b.title = `Sandbox ${sb.n} of this chain: job ${jobId}${j ? `, ${size(j)}` : ""}`;
    e.appendChild(b);
  }
  if (reused && sb) {
    e.appendChild(document.createTextNode(`same as ${sb.step}`));
    if (j && j.profile) e.appendChild(el("span", "attr", ` (${j.profile})`));
  } else e.appendChild(document.createTextNode(reused ? `same sandbox (${j ? j.profile : "?"})` : size(j)));
  return e;
}
function runOf(j, n) { return j && n ? (j.run_log || []).find(r => r.run === n) || null : null; }
function refParts(ref, jobs) {
  const id = String(ref || "").split("#")[0], j = jobs[id], m = /#f(\d+)$/.exec(String(ref || ""));
  const f = m && j ? (j.followups || []).find(x => x.n === Number(m[1])) : null;
  return { j, f, run: m ? (f ? f.run : null) : (((j && j.run_log) || []).filter(r => r.kind === "start").pop() || { run: 1 }).run };
}
function stepTimes(st, c, jobs, now) {
  const { j, f, run } = refParts(st.ref, jobs);
  const r = runOf(j, st.run || run);
  const after = f ? ((f.after || []).length ? f.after : [j.id]) : ((j && j.after) || []);
  let ready = after.length ? 0 : (j && j.created_at) || c.created_at;
  for (const a of after) {
    const p = refParts(a, jobs), pr = runOf(p.j, p.run);
    if (!pr || !pr.finished_at) { ready = null; break; }
    ready = Math.max(ready, pr.finished_at);
  }
  const queuedNow = !r && st.state === "queued";
  const qFrom = ready && (r || queuedNow) ? ready : null, qTo = r ? r.started_at : queuedNow ? now : null;
  return { start: r ? r.started_at : null, end: r ? r.finished_at : null, queuedNow, queue: qFrom && qTo && qTo > qFrom ? [qFrom, qTo] : null };
}
function unionLen(iv, now) {
  let total = 0, cur = null;
  iv.filter(x => x[1] > x[0]).sort((a, b) => a[0] - b[0]).forEach(([a, b]) => {
    if (cur && a <= cur[1]) cur[1] = Math.max(cur[1], b);
    else { if (cur) total += cur[1] - cur[0]; cur = [a, b]; }
  });
  if (!cur) return { base: 0, from: null };
  if (cur[1] >= now) return { base: total, from: cur[0] };
  return { base: total + cur[1] - cur[0], from: null };
}
function timeCell(t, wait) {
  const e = el("span", "times");
  if (t.start) {
    e.appendChild(el("span", null, `${clock(t.start)} -> ${t.end ? clock(t.end) : "now"}`));
    const l2 = el("span", "muted");
    l2.appendChild(t.end ? document.createTextNode(dur(t.end - t.start)) : liveDur(0, t.start, "", " so far"));
    if (t.queue && t.queue[1] - t.queue[0] >= 60) l2.appendChild(document.createTextNode(` · queued ${dur(t.queue[1] - t.queue[0])} before`));
    e.appendChild(l2);
  } else if (t.queuedNow && t.queue) {
    e.appendChild(el("span", null, `queued since ${clock(t.queue[0])}`));
    const l2 = el("span", "muted"); l2.appendChild(liveDur(0, t.queue[0], "for ")); e.appendChild(l2);
  } else if (wait && (wait.after || wait.cond)) {
    if (wait.after) e.appendChild(el("span", null, wait.after));
    if (wait.cond) e.appendChild(el("span", "muted", `only if ${wait.cond}`));
  } else e.textContent = "–";
  return e;
}
function withMem(cell, st) {
  const m = st.mem_now, p = st.mem;
  if (m) cell.appendChild(el("span", m.at_limit_since ? "muted warn" : "muted", `RAM ${gib(m.used_mib)} / ${gib(m.total_mib)}${m.at_limit_since ? " (at limit)" : ""}`));
  else if (p) cell.appendChild(el("span", p.oom_kills ? "muted warn" : "muted", `peak ${gib(p.peak_used_mib)} / ${gib(p.total_mib)}${p.oom_kills ? `, ${p.oom_kills} OOM` : ""}` +
    (p.cpu_avg_pct !== null && p.cpu_avg_pct !== undefined ? ` · CPU ${p.cpu_avg_pct}%` : "")));
  return cell;
}
function waitInfo(j, f) {
  if (!j) return null;
  if (f) return { after: `after ${names((f.after || []).length ? f.after.join(", ") : j.id)}`, cond: f.condition ? names(f.condition) : "" };
  const after = j.waiting_for || ((j.after || []).length ? `after ${j.after.join(", ")}` : "");
  return { after: names(after), cond: j.condition ? names(j.condition) : "" };
}
function chainStats(c, jobs, end, now) {
  const ts = (c.steps || []).map(st => stepTimes(st, c, jobs, now));
  const run = unionLen(ts.filter(t => t.start).map(t => [t.start, t.end || now]), now);
  const q = unionLen(ts.filter(t => t.queue).map(t => t.queue), now);
  const e = el("span", "chain-stats");
  const txt = t => e.appendChild(document.createTextNode(t));
  txt(`started ${clock(c.created_at)}${end ? `, ended ${clock(end)}` : ""} · `);
  e.appendChild(end ? document.createTextNode(`${dur(end - c.created_at)} total`) : liveDur(0, c.created_at, "", " so far"));
  txt(": ");
  e.appendChild(end ? document.createTextNode(dur(run.base)) : liveDur(run.base, run.from));
  txt(" running, ");
  e.appendChild(end ? document.createTextNode(dur(q.base)) : liveDur(q.base, q.from));
  txt(" queued");
  return e;
}
function stepState(st) {
  const x = extraTurns(st);
  if (!x) return state(st.state);
  const box = el("span");
  box.appendChild(state(st.state));
  box.appendChild(el("div", "attr", x));
  return box;
}
function chainSteps(c, jobs, into) {
  const steps = c.steps || [], now = nowS();
  into.appendChild(table(["Step", "Sandbox", "Model / effort", "Limit", "State", "When", "Output", "Findings", "Job"],
    steps.map(st => {
      const id = st.job || String(st.ref || "").split("#")[0], j = jobs[id], rq = stepRequest(st, j);
      return [st.step, st.state === "deleted" ? "–" : sandboxCell(id, j, String(st.ref || "").includes("#f")), rq.model, rq.limit, stepState(st),
        withMem(timeCell(stepTimes(st, c, jobs, now), st.state === "waiting" ? waitInfo(j, refParts(st.ref, jobs).f) : null), st),
        st.usage ? k(st.usage.output) : "–", st.findings ? String(st.findings).replace(/^FINDINGS:\s*/, "") : "–", idCell(st.ref)];
    }), [6], [3, 6, 8], "fixed chain-steps"));
  steps.filter(st => st.reason && ["cancelled", "skipped", "failed", "unfinished"].includes(st.state))
    .forEach(st => into.appendChild(el("p", "reason", `${st.step}: ${names(st.reason)}`)));
}
function soloBlock(s, jobs, into) {
  const now = nowS(), rows = [];
  (s.jobs || []).filter(j => !j.chain).forEach(j => {
    const live = j.status === "running" || j.status === "starting";
    if (live || j.status === "queued" || (j.status === "waiting" && j.pending !== "entry")) {
      const r = live ? runOf(j, j.runs) : null;
      const t = { start: r ? r.started_at : null, end: null, queuedNow: j.status === "queued",
                  queue: j.queued_at && (r ? r.started_at > j.queued_at : j.status === "queued") ? [j.queued_at, r ? r.started_at : now] : null };
      rows.push([jobName(j), sandboxCell(j.id, j, false), runModel(j), live && j.deadline ? hm(j.deadline - (j.run_started_at || j.started_at)) : "–",
        live && extraTurns(r) ? runState(r) : state(live ? "running" : j.status), timeCell(t, j.status === "waiting" ? waitInfo(j) : null), j.tokens_total ? k(j.tokens_total.output) : "–", "–", idCell(j.id)]);
    }
    (j.followups || []).filter(f => f.status === "pending" || f.status === "waiting").forEach(f =>
      rows.push([`${jobName(j)} · followup ${f.n}`, sandboxCell(j.id, j, true), mdl(f.model || j.model, f.effort || j.effort), "–",
        state("waiting"), timeCell({}, waitInfo(j, f)), "–", "–", idCell(j.id, `#f${f.n}`)]));
  });
  if (!rows.length) return 0;
  const d = el("div", "chain solo"), h = el("h3", null, "Individual active jobs");
  h.appendChild(el("span", "chain-meta", ` · standalone · ${rows.length} active`));
  d.appendChild(h);
  d.appendChild(table(["Job", "Sandbox", "Model / effort", "Limit", "State", "When", "Output", "Findings", "Job id"], rows, [6], [3, 6, 8], "fixed chain-steps"));
  into.appendChild(d);
  return rows.length;
}
const FINISHED_CHAINS = 20;
function renderChains(s, box) {
  const chains = (s.chains || []).slice().sort((a, b) => b.created_at - a.created_at);
  const jobs = Object.fromEntries((s.jobs || []).map(j => [j.id, j]));
  const active = chains.filter(c => !chainOutcome(c));
  const fin = chains.filter(c => chainOutcome(c)).map(c => ({ c, end: chainEnd(c, jobs) })).sort((a, b) => (b.end || 0) - (a.end || 0));
  const solo = document.createDocumentFragment(), nSolo = soloBlock(s, jobs, solo);
  if (!active.length && !nSolo) box.appendChild(el("p", "none", chains.length ? "Nothing is running, queued or waiting." : "Nothing is running, queued or waiting."));
  active.forEach(c => {
    const d = el("div", "chain");
    const h = el("h3", null, c.name || "unnamed flow");
    h.appendChild(el("span", "chain-meta", ` · ${c.id} · ${c.repo} · ${stepCounts(c.steps || [])}`));
    d.appendChild(h);
    if (c.description) d.appendChild(descEl("p", "chain-desc", c.description, false));
    d.appendChild(el("p", "chain-line")).appendChild(chainStats(c, jobs, null, nowS()));
    chainSteps(c, jobs, d);
    box.appendChild(d);
  });
  box.appendChild(solo);
  if (!fin.length) return;
  box.appendChild(el("h3", "chains-sub", fin.length > FINISHED_CHAINS ? `Finished flows on disk (latest ${FINISHED_CHAINS} of ${fin.length})` : `Finished flows on disk (${fin.length})`));
  fin.slice(0, FINISHED_CHAINS).forEach(({ c, end }) => {
    const d = el("details", "chain finished"), sm = el("summary"), steps = c.steps || [];
    d.open = openChains.has(c.id);
    d.addEventListener("toggle", () => { if (d.open) openChains.add(c.id); else openChains.delete(c.id); });
    sm.appendChild(state(chainOutcome(c)));
    sm.appendChild(el("b", "chain-name", c.name || "unnamed flow"));
    if (c.description) sm.appendChild(descEl("span", "chain-desc", c.description, false));
    const meta = el("span", "chain-meta", "finished ");
    if (end) meta.appendChild(relCell(end)); else meta.appendChild(document.createTextNode("–"));
    const out = steps.reduce((n, st) => n + ((st.usage && st.usage.output) || 0), 0);
    meta.appendChild(document.createTextNode(` · ${stepCounts(steps)} · ${k(out)} out · ${c.repo}`));
    sm.appendChild(meta);
    d.appendChild(sm);
    d.appendChild(el("p", "chain-line")).appendChild(chainStats(c, jobs, end, nowS()));
    chainSteps(c, jobs, d);
    box.appendChild(d);
  });
}

// ---------- Insights & Right-Sizing ----------
function renderInsights(s, box) {
  const ins = (s.history && s.history.insights) || { by_repo: [], by_model: [], sizing_hints: [] };
  const hints = ins.sizing_hints || [], byModel = ins.by_model || [], byRepo = ins.by_repo || [];
  if (!hints.length && !byModel.length && !byRepo.length) {
    box.appendChild(el("p", "none", "Insights appear once finished or archived jobs have recorded run metrics."));
    return;
  }
  if (hints.length) {
    const row = el("div", "hints-row");
    hints.forEach(h => {
      const card = el("article", `hint-card ${h.kind}`);
      const head = el("div", "hint-card-head");
      head.appendChild(el("span", null, h.repo));
      head.appendChild(el("span", "hint-pill", `${h.profile} -> ${h.suggested}`));
      card.appendChild(head);
      const cpuTxt = (h.avg_cpu_pct !== null && h.avg_cpu_pct !== undefined) ? ` · avg CPU ${h.avg_cpu_pct}%` : "";
      const oomTxt = h.oom_kills ? ` · ${h.oom_kills} OOM kill(s)` : "";
      card.appendChild(el("span", "kpi-sub", `Peak RAM ${h.peak_mem_pct}%${cpuTxt}${oomTxt} (${h.samples} runs)`));
      row.appendChild(card);
    });
    box.appendChild(row);
  }
  const grid = el("div", "insights-grid");
  const mPan = el("div", "insight-panel");
  mPan.appendChild(el("h3", null, "By model & provider"));
  if (!byModel.length) mPan.appendChild(el("p", "none", "No model stats yet."));
  else mPan.appendChild(table(
    ["Provider / model", "Runs", "Ok", "Avg dur", "Output", "Cost"],
    byModel.map(r => [`${r.provider} · ${model(r.model)}`, r.jobs, r.jobs ? `${Math.round(100 * r.done / r.jobs)}%` : "–",
      shortDur(r.avg_run_s), k(r.output_tokens), fmtUsd(r.cost_usd)]),
    [1, 2, 3, 4, 5], [3, 4]));
  grid.appendChild(mPan);

  const rPan = el("div", "insight-panel");
  rPan.appendChild(el("h3", null, "By repository"));
  if (!byRepo.length) rPan.appendChild(el("p", "none", "No repository stats yet."));
  else rPan.appendChild(table(
    ["Repository", "Jobs", "Ok", "Compute", "Output", "Cost"],
    byRepo.map(r => [r.repo, r.jobs, r.jobs ? `${Math.round(100 * r.done / r.jobs)}%` : "–",
      shortDur(r.run_s), k(r.output_tokens), fmtUsd(r.cost_usd)]),
    [1, 2, 3, 4, 5], [3, 4]));
  grid.appendChild(rPan);
  box.appendChild(grid);
}

// ---------- Unified Finished & History Table ----------
function renderDone(s) {
  const now = s.generated_at || nowS();
  const minTs = uiState.histRange === "24h" ? now - 86400 : uiState.histRange === "7d" ? now - 7 * 86400 : uiState.histRange === "30d" ? now - 30 * 86400 : 0;
  const q = uiState.histQuery.trim().toLowerCase();

  const filtered = allFinishedJobs(s).filter(j => {
    if (uiState.histSource === "live" && j._archived) return false;
    if (uiState.histSource === "archived" && !j._archived) return false;
    if (uiState.histStatus === "done" && j.status !== "done") return false;
    if (uiState.histStatus === "failed" && j.status !== "failed") return false;
    if (uiState.histStatus === "timed_out" && j.status !== "timed_out") return false;
    if (uiState.histStatus === "unfinished" && j.status !== "unfinished") return false;
    if (uiState.histStatus === "other" && ["done", "failed", "timed_out", "unfinished"].includes(j.status)) return false;
    const ts = j.finished_at || j.deleted_at || j.created_at || 0;
    if (minTs && ts < minTs) return false;
    if (q) {
      const hay = [j.id, j.description, j.repo, j.label, j.chain, j.chain_name, ix.chainName[j.chain], ix.chainDesc[j.chain], j.step, j.model, j.provider, (j.models_used || []).join(" ")].join(" ").toLowerCase();
      if (!hay.includes(q)) return false;
    }
    return true;
  }).sort((a, b) => (b.finished_at || b.deleted_at || 0) - (a.finished_at || a.deleted_at || 0));

  const sumEl = document.getElementById("hist-summary");
  clear(sumEl);
  const doneC = filtered.filter(j => j.status === "done").length;
  const failC = filtered.filter(j => j.status === "failed" || j.status === "timed_out" || j.status === "unfinished").length;
  const totDur = filtered.reduce((a, j) => a + runDurSec(j), 0);
  const totOut = filtered.reduce((a, j) => a + ((j.tokens_total && j.tokens_total.output) || 0), 0);
  const totCost = filtered.reduce((a, j) => a + jobCost(j), 0);
  const addChip = (bTxt, tailTxt) => {
    const sp = el("span");
    sp.appendChild(el("b", null, bTxt));
    if (tailTxt) sp.appendChild(document.createTextNode(tailTxt));
    sumEl.appendChild(sp);
  };
  addChip(`${filtered.length}`, " matching jobs");
  addChip(`${doneC}`, ` done / ${failC} failed·timeout·unfinished`);
  addChip(dur(totDur), " compute");
  addChip(k(totOut), " output tokens");
  addChip(fmtUsd(totCost), " cost");

  // The snapshot only carries the latest DASHBOARD_HISTORY_LIMIT archived jobs, while
  // history.total_count / history.summary cover all of them. Say so when the list is cut.
  const hist = s.history || {};
  const archLoaded = Array.isArray(hist.jobs) ? hist.jobs.length : 0;
  const archTotal = Number(hist.total_count);
  const archTruncated = uiState.histSource !== "live" && Number.isFinite(archTotal) && archTotal > archLoaded;

  const SHOW_MAX = 100;
  const shown = filtered.slice(0, SHOW_MAX);
  paint("done", box => {
    if (archTruncated) {
      box.appendChild(el("p", "hint",
        `Showing the latest ${archLoaded} of ${archTotal} archived jobs; the counts above cover only those. All-time totals are in Job stats & spend.`));
    }
    if (filtered.length > SHOW_MAX) {
      box.appendChild(el("p", "hint", `Table lists the ${SHOW_MAX} most recent of ${filtered.length} matching jobs.`));
    }
    if (!shown.length) {
      box.appendChild(el("p", "none", "No finished or archived jobs match these filters."));
      return;
    }
    const wrap = el("div", "table-wrap"), t = el("table"), th = el("thead"), hr = el("tr");
    const cols = ["Job", "Id", "Size", "State", "Finished", "Duration", "Model", "Runs", "Output", "Cost", "Branch"];
    const nums = [5, 7, 8, 9], opts = [1, 2, 7, 10];
    cols.forEach((c, i) => {
      const thc = el("th", [nums.includes(i) ? "num" : "", opts.includes(i) ? "opt" : ""].join(" ").trim(), c);
      thc.scope = "col";
      hr.appendChild(thc);
    });
    th.appendChild(hr);
    t.appendChild(th);
    const tb = el("tbody");

    shown.forEach(j => {
      const models = [...new Set((j.run_log || []).map(r => model(r.model_used || r.model_requested)))].join(", ") || model(j.model);
      const tks = j.tokens_total || {};
      const stWrap = el("span");
      stWrap.appendChild(state(j.status));
      if (j._archived) { stWrap.appendChild(document.createTextNode(" ")); stWrap.appendChild(el("span", "badge-archived", "archived")); }
      if (j.error) stWrap.title = j.error;

      const branch = el("span");
      branch.appendChild(document.createTextNode(j.branch_pushed ? "pushed" : "–"));
      if (jobDisplayUrl(j)) { branch.appendChild(document.createTextNode(" · ")); branch.appendChild(safeLink(j.pr_url, "PR")); }

      const nameCell = el("span");
      nameCell.appendChild(el("span", null, jobName(j)));
      if (j.repo) nameCell.appendChild(el("div", "attr", j.repo));

      const cells = [
        nameCell,
        idCell(j.id),
        size(j),
        stWrap,
        relCell(j.finished_at || j.deleted_at),
        runDurSec(j) ? shortDur(runDurSec(j)) : "–",
        models + viaLabel(j),
        j.runs ?? 0,
        k(tks.output),
        fmtJobCost(j),
        branch
      ];

      const row = el("tr", "hist-row");
      cells.forEach((v, i) => {
        const td = el("td", [nums.includes(i) ? "num" : "", opts.includes(i) ? "opt" : ""].join(" ").trim() || null);
        if (v instanceof Node) td.appendChild(v);
        else td.textContent = v === null || v === undefined ? "–" : String(v);
        row.appendChild(td);
      });
      row.addEventListener("click", () => {
        if (uiState.expandedJobs.has(j.id)) uiState.expandedJobs.delete(j.id);
        else uiState.expandedJobs.add(j.id);
        renderDone(snap);
      });
      tb.appendChild(row);

      if (uiState.expandedJobs.has(j.id)) {
        const er = el("tr", "hist-expand");
        const td = el("td");
        td.colSpan = cols.length;
        const inner = el("div", "hist-expand-inner");
        const metaLine = [
          j.owner ? `Owner: ${j.owner}` : null,
          `Created: ${dateClock(j.created_at)}`,
          j.started_at ? `Started: ${dateClock(j.started_at)}` : null,
          j.finished_at ? `Finished: ${dateClock(j.finished_at)}` : null,
          j.deleted_at ? `Deleted: ${dateClock(j.deleted_at)}` : null,
          j.branch_pushed ? `Branch: ${j.branch}` : null
        ].filter(Boolean).join(" · ");
        inner.appendChild(el("span", "muted", metaLine));
        if (j.findings) inner.appendChild(el("span", null, `Findings: ${j.findings.replace(/^FINDINGS:\s*/i, "")}`));
        if (j.error) inner.appendChild(el("span", "warn", `Error: ${j.error}`));
        if ((j.run_log || []).length) inner.appendChild(buildRunLogTable(j));
        td.appendChild(inner);
        er.appendChild(td);
        tb.appendChild(er);
      }
    });
    t.appendChild(tb);
    wrap.appendChild(t);
    box.appendChild(wrap);
  });
}

// ---------- Master render & polling ----------
function render(force) {
  if (!snap) return;
  const s = snap;
  ix = indexChains(s);
  renderHeader();
  if (force || changed("overview", [s.capacity, s.host, s.disk, (s.sandboxes || []).map(x => x.status), s.history && s.history.summary, uiState.statsWindow])) {
    renderOverview(s);
  }
  // Timeline inputs only; generated_at ("now") is left out on purpose: the 30 s interval
  // re-renders the timeline so the NOW line and running bars keep moving.
  if (force || changed("timeline", [s.jobs, s.chains, ix.chainName, ix.limit, s.capacity, s.history && s.history.jobs,
    uiState.tlRange, uiState.tlShowArchived, uiState.tlShowPlanned, uiState.tlSelected])) {
    renderTimeline(s, false);
  }

  const jobsSlim = (s.jobs || []).map(j => [j.id, j.status, j.waiting_for, j.followups, j.runs, j.finished_at, j.tokens_total, j.cost_usd, j.cost_basis, j.pr_url, j.branch_pushed, j.error, j.profile, j.model, j.effort, j.priority, j.stalled_since, j.est_finish_at]);
  const histSlim = ((s.history && s.history.jobs) || []).map(j => [j.id, j.status, j.deleted_at, j.cost_usd, j.cost_basis]);
  if (force || changed("vms", [s.vms, s.sandboxes, jobsSlim, ix.chainName])) paint("vms", b => renderVms(s, b));
  if (force || changed("chains", [s.chains, jobsSlim])) paint("chains", b => renderChains(s, b));
  if (force || changed("insights", [s.history && s.history.insights])) paint("insights", b => renderInsights(s, b));
  if (force || changed("done", [jobsSlim, histSlim, s.history && s.history.total_count, ix.chainName, uiState.histSource, uiState.histStatus, uiState.histRange, uiState.histQuery, [...uiState.expandedJobs]])) {
    renderDone(s);
  }
  updateRel();
  const v = snap.version || {};
  const archCount = (snap.history && snap.history.total_count) || 0;
  document.getElementById("footer").textContent = `Snapshot schema ${snap.schema}, agent-pool ${v.git_sha || "?"}, ${archCount} archived job(s) in history. ${snap.dashboard_write === true ? "Read-only view, except saving the model policy" : "Read-only view"}; manage jobs with ap / agentctl.`;
}

async function poll() {
  try {
    const r = await fetch("api/snapshot.json", { cache: "no-store" });
    if (!r.ok) throw new Error(`HTTP ${r.status}`);
    const d = Date.parse(r.headers.get("Date") || "");
    if (!Number.isNaN(d)) skew = (d - Date.now()) / 1000;
    snap = await r.json();
    fetchErr = "";
    render(false);
  } catch (e) {
    fetchErr = e.message || "no answer";
    if (snap) renderHeader();
    else document.getElementById("updated").textContent = `Couldn't load snapshot (${fetchErr}). Is agent-pool-dash running?`;
  }
}

// ---------- Persistent controls & theme ----------
const THEMES = ["auto", "dark", "light"];
const themeBtn = document.getElementById("theme");
function savedTheme() { try { const t = localStorage.getItem("ap-theme"); return THEMES.includes(t) ? t : "auto"; } catch (e) { return "auto"; } }
function setTheme(t) {
  if (t === "auto") delete document.documentElement.dataset.theme;
  else document.documentElement.dataset.theme = t;
  try { localStorage.setItem("ap-theme", t); } catch (e) { /* storage blocked */ }
  themeBtn.textContent = `Theme: ${t}`;
  themeBtn.dataset.theme = t;
}
themeBtn.addEventListener("click", () => setTheme(THEMES[(THEMES.indexOf(themeBtn.dataset.theme) + 1) % THEMES.length]));
setTheme(savedTheme());

document.getElementById("refresh-btn").addEventListener("click", poll);

document.querySelectorAll("[data-stats-win]").forEach(btn => {
  btn.addEventListener("click", () => {
    uiState.statsWindow = btn.dataset.statsWin;
    document.querySelectorAll("[data-stats-win]").forEach(b => b.classList.toggle("is-active", b === btn));
    if (snap) render(true);
  });
});

document.querySelectorAll("[data-tl-range]").forEach(btn => {
  btn.addEventListener("click", () => {
    uiState.tlRange = btn.dataset.tlRange;
    uiState.tlLeftT = null;
    document.querySelectorAll("[data-tl-range]").forEach(b => b.classList.toggle("is-active", b === btn));
    if (snap) renderTimeline(snap, true);
  });
});

document.getElementById("tl-opt-archived").addEventListener("change", ev => {
  uiState.tlShowArchived = ev.target.checked;
  if (snap) renderTimeline(snap, false);
});
document.getElementById("tl-opt-planned").addEventListener("change", ev => {
  uiState.tlShowPlanned = ev.target.checked;
  if (snap) renderTimeline(snap, false);
});
document.getElementById("tl-now-btn").addEventListener("click", () => {
  uiState.tlLeftT = null;
  if (snap) renderTimeline(snap, true);
});

document.querySelectorAll("[data-hist-src]").forEach(btn => {
  btn.addEventListener("click", () => {
    uiState.histSource = btn.dataset.histSrc;
    document.querySelectorAll("[data-hist-src]").forEach(b => b.classList.toggle("is-active", b === btn));
    if (snap) renderDone(snap);
  });
});
document.getElementById("hist-status").addEventListener("change", ev => { uiState.histStatus = ev.target.value; if (snap) renderDone(snap); });
document.getElementById("hist-range").addEventListener("change", ev => { uiState.histRange = ev.target.value; if (snap) renderDone(snap); });
document.getElementById("hist-search").addEventListener("input", ev => { uiState.histQuery = ev.target.value; if (snap) renderDone(snap); });

window.addEventListener("resize", () => { if (snap) renderTimeline(snap, false); });

poll();
setInterval(poll, POLL_MS);
setInterval(() => { if (!snap) return; renderHeader(); renderTimeline(snap, false); updateRel(); }, 30000);
