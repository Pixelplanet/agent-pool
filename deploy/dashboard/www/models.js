// agent-pool dashboard: the Models page (model policy editor). It polls the sanitized snapshot like
// the main page and edits its `models` section in a client-side draft until the draft is copied as an
// agentctl command or saved (PUT api/model-policy, only when the server enables it). Every pending
// change is marked in place against the saved policy. Model names only ever go into textContent.
//
// The base revision: the snapshot can lag the policy by a few seconds, so the page also reads
// api/policy-result.json, whose "current" holds the server's policy right after every write. The
// newer of the two is the base; the base never moves back to an older rev. When a newer rev arrives
// while a draft is open (or a Save is refused as stale), the draft is rebased onto it per target.
"use strict";

const POLL_MS = 5000;
const STALE_S = 60;
const MP_CAP = 200;
const MP_NOTE_MAX = 200;
const MP_ENTRY_RE = /^[A-Za-z0-9][A-Za-z0-9._:/@[\]-]{0,127}\*?$/;
const MP_HOST_RE = /^[A-Za-z0-9._@:-]{1,128}$/;
const MP_POLL_MS = 1500;
const MP_WAIT_MS = 60000;
const MP_FAMILIES = ["opus", "sonnet", "haiku"];

let snap = null;
let skew = 0;
let fetchErr = "";
let modelsKey = null;

const mp = {
  base: null,      // draft-shaped copy of the server's policy the draft is based on
  draft: null,     // edited copy of base; null while nothing was touched
  serverCur: null, // newest "current" from api/policy-result.json ({rev, updated_at, updated_by, policy})
  conflicts: new Set(), // targets (and "target order") changed on the server and in the draft
  rebased: null,   // { from, to } after the draft was moved onto a newer rev
  savedRev: null,  // rev of a successful Save, until the snapshot catches up
  busy: false,
  status: null,    // { kind: "info" | "ok" | "err", text }
  cmd: "",         // apply command shown in a box when the clipboard is not available
  key: null,       // the target shown in the main area
  sel: {}, anchor: {}, active: {}, q: {}, shown: {},
  tq: {},          // per target: the "filter both lists" box
  hidden: {},      // per list: names of moved items the list's filter hides
  view: null,      // DOM handles of the shown target
  foot: null,
  diffOpen: false
};

// ---------- DOM & format helpers (same as app.js) ----------
function el(tag, cls, text) {
  const e = document.createElement(tag);
  if (cls) e.className = cls;
  if (text !== undefined && text !== null) e.textContent = String(text);
  return e;
}
function nowS() { return Math.floor(Date.now() / 1000 + skew); }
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
function updateRel() { document.querySelectorAll(".rel").forEach(e => { const t = Number(e.dataset.t); if (t) e.textContent = rel(t); }); }
function $(id) { return document.getElementById(id); }

// ---------- policy model ----------
function mpSk(key, side) { return `${key}|${side}`; }
function mpSel(key, side) { const k2 = mpSk(key, side); return mp.sel[k2] || (mp.sel[k2] = new Set()); }
function mpCur() { return mp.draft || mp.base; }
function mpSnapTarget(key) {
  const ts = (snap && snap.models && Array.isArray(snap.models.targets)) ? snap.models.targets : [];
  return ts.find(t => t && t.key === key) || { key, catalog: [], locked: [] };
}
function mpEnsureDraft() {
  if (!mp.draft) mp.draft = JSON.parse(JSON.stringify(mp.base));
  return mp.draft;
}
function mpEmptyTarget() { return { order: [], avoidExtra: [], blocked: [], unlisted: "block", note: "" }; }
function mpFromSnap(m) {
  const targets = {}, keys = [];
  (m.targets || []).forEach(t => {
    if (!t || typeof t.key !== "string" || targets[t.key]) return;
    const order = (t.order || []).map(String), avoid = new Set((t.avoid || []).map(String));
    targets[t.key] = {
      order: order.map(n => ({ name: n, avoid: avoid.has(n) })),
      avoidExtra: [...avoid].filter(n => !order.includes(n)),
      blocked: (t.blocked || []).map(String),
      unlisted: t.unlisted === "block" ? "block" : "allow",
      note: String(t.note || "")
    };
    keys.push(t.key);
  });
  const order = (m.target_order || []).filter((k2, i, a) => targets[k2] && a.indexOf(k2) === i);
  keys.forEach(k2 => { if (!order.includes(k2)) order.push(k2); });
  return { rev: Number(m.rev) || 0, updated_at: m.updated_at || null, updated_by: m.updated_by || null, target_order: order, targets };
}
// A valid "current" from the result file, or null.
function mpValidCur(c) {
  return c && typeof c === "object" && Number.isInteger(c.rev) && c.rev > 0 && c.policy && typeof c.policy === "object"
    && c.policy.targets && typeof c.policy.targets === "object" && !Array.isArray(c.policy.targets) ? c : null;
}
// The result file's policy, draft-shaped. Targets the policy file doesn't name keep what the snapshot
// shows for them (as models --json does); catalog, defaults and locks always come from the snapshot.
function mpFromCurrent(c) {
  const p = c.policy, pt = p.targets;
  const st = (snap && snap.models && Array.isArray(snap.models.targets)) ? snap.models.targets.filter(t => t && typeof t.key === "string") : [];
  const keys = [];
  st.forEach(t => { if (!keys.includes(t.key)) keys.push(t.key); });
  Object.keys(pt).forEach(k2 => { if (!keys.includes(k2)) keys.push(k2); });
  const targets = keys.map(k2 => (pt[k2] && typeof pt[k2] === "object") ? Object.assign({}, pt[k2], { key: k2 }) : st.find(t => t.key === k2)).filter(Boolean);
  return mpFromSnap({ rev: c.rev, updated_at: c.updated_at, updated_by: c.updated_by,
    target_order: Array.isArray(p.target_order) ? p.target_order : [], targets });
}
// The newest policy the page knows of: the snapshot's, or the result file's when that is newer.
function mpServerBase() {
  const m = snap && snap.models;
  if (!m || !Array.isArray(m.targets)) return null;
  const c = mpValidCur(mp.serverCur);
  return c && c.rev > (Number(m.rev) || 0) ? mpFromCurrent(c) : mpFromSnap(m);
}
function mpNoteCurrent(c) {
  c = mpValidCur(c);
  if (c && (!mp.serverCur || c.rev > mp.serverCur.rev)) mp.serverCur = c;
}
// One target as agentctl expects it.
function mpPolTarget(t) {
  const order = t.order.map(e => e.name), inOrder = new Set(order);
  const avoid = [...new Set(t.order.filter(e => e.avoid).map(e => e.name).concat(t.avoidExtra))];
  return { order, avoid, blocked: t.blocked.filter(n => !inOrder.has(n)), unlisted: t.unlisted, note: t.note };
}
// Policy JSON as agentctl expects it (rev and updated_* are set by the server).
function mpPolicy(d) {
  const targets = {};
  d.target_order.forEach(key => { if (d.targets[key]) targets[key] = mpPolTarget(d.targets[key]); });
  return { schema: 1, target_order: d.target_order.filter(k2 => targets[k2]), targets };
}
function mpDirty() {
  return Boolean(mp.draft && mp.base) && JSON.stringify(mpPolicy(mp.draft)) !== JSON.stringify(mpPolicy(mp.base));
}
function mpTargetDirty(key) {
  if (!mp.draft || !mp.base) return false;
  const a = mp.base.targets[key], b = mp.draft.targets[key];
  return JSON.stringify(a ? mpPolTarget(a) : null) !== JSON.stringify(b ? mpPolTarget(b) : null);
}
function mpClone(x) { return JSON.parse(JSON.stringify(x)); }
function mpTj(t) { return JSON.stringify(t ? mpPolTarget(t) : null); }
// Rebase the open draft onto nb (a newer rev): per target, a 3-way choice against the old base.
// Changed only in the draft: the draft's version. Changed only on the server: the server's. Changed in
// both (differently): the draft's, marked as a conflict. target_order follows the same rule.
function mpRebase(nb) {
  const old = mp.base, dr = mp.draft, conflicts = new Set(mp.conflicts);
  const targets = {};
  Object.keys(nb.targets).forEach(k2 => {
    const o = mpTj(old.targets[k2]), s = mpTj(nb.targets[k2]), d = mpTj(dr.targets[k2]);
    if (d === o || !dr.targets[k2]) targets[k2] = mpClone(nb.targets[k2]);
    else {
      targets[k2] = mpClone(dr.targets[k2]);
      if (s !== o && s !== d) conflicts.add(k2);
    }
  });
  const jo = old.target_order.join("\n"), js = nb.target_order.join("\n"), jd = dr.target_order.join("\n");
  let order = jd === jo ? nb.target_order.slice() : dr.target_order.slice();
  if (jd !== jo && js !== jo && js !== jd) conflicts.add("target order");
  order = order.filter((k2, i, a) => targets[k2] && a.indexOf(k2) === i);
  nb.target_order.forEach(k2 => { if (!order.includes(k2)) order.push(k2); });
  const from = old.rev;
  mp.base = nb;
  mp.draft = { rev: nb.rev, target_order: order, targets };
  if (!mpDirty()) { mpDropDraft(); return; }
  // Keep only conflicts that still differ from the server's version.
  mp.conflicts = new Set([...conflicts].filter(k2 => k2 === "target order" ? mp.draft.target_order.join("\n") !== nb.target_order.join("\n") : mpTargetDirty(k2)));
  mp.rebased = { from: mp.rebased ? mp.rebased.from : from, to: nb.rev };
}
function mpDropDraft() {
  mp.draft = null;
  mp.conflicts = new Set();
  mp.rebased = null;
  mp.hidden = {};
}
// Take a policy from the server as the base: never an older rev; a newer one with an open draft
// rebases the draft onto it.
function mpTakeBase(nb) {
  if (!mp.base) { mp.base = nb; mpDropDraft(); return; }
  if (nb.rev < mp.base.rev) return;
  if (nb.rev === mp.base.rev) {
    if (!mp.draft) mp.base = nb;
    return;
  }
  if (!mpDirty()) { mp.base = nb; mpDropDraft(); return; }
  mpRebase(nb);
}
function mpFamily(n) { const s = String(n).toLowerCase(); return MP_FAMILIES.find(f => s.includes(f)) || null; }
function mpIsFamily(key, entry) { return key === "claude" && MP_FAMILIES.includes(String(entry).toLowerCase()); }
// Same matching as agentctl: case-insensitive, prefix entries end in one "*" (startsWith), and for
// claude an entry that is exactly a family word (opus, sonnet, haiku) matches every name of that family.
function mpMatches(key, entry, name) {
  const e = String(entry).toLowerCase(), n = String(name).toLowerCase();
  if (e.endsWith("*")) return n.startsWith(e.slice(0, -1));
  if (e === n) return true;
  return mpIsFamily(key, e) && mpFamily(n) === e;
}
function mpWhen(v) {
  if (typeof v === "number") return dateClock(v);
  const t = Date.parse(String(v || ""));
  return Number.isNaN(t) ? String(v || "–") : dateClock(Math.floor(t / 1000));
}
function mpAvoidList(d) { return d.order.filter(e => e.avoid).map(e => e.name).concat(d.avoidExtra); }

// Names of b (a reordering of a) that are not part of the longest common subsequence with a: the
// fewest entries whose move explains the new order (moving one item marks only that item).
function mpMovedEntries(a, b) {
  const n = a.length, m = b.length, out = new Set();
  if (a.join("\n") === b.join("\n")) return out;
  const L = Array.from({ length: n + 1 }, () => new Uint16Array(m + 1));
  for (let i = n - 1; i >= 0; i--) for (let j = m - 1; j >= 0; j--) L[i][j] = a[i] === b[j] ? L[i + 1][j + 1] + 1 : Math.max(L[i + 1][j], L[i][j + 1]);
  let i = 0, j = 0;
  while (j < m) {
    if (i < n && a[i] === b[j]) { i++; j++; }
    else if (i < n && L[i + 1][j] > L[i][j + 1]) i++;
    else out.add(b[j++]);
  }
  return out;
}
// Per-render context: catalog, locks and pins of one target, plus the saved state to compare with.
function mpCtx(key) {
  const t = mpSnapTarget(key), d = mpCur().targets[key];
  const catalog = (t.catalog || []).map(c => String(c && typeof c === "object" ? c.name : c));
  const src = new Map((t.catalog || []).filter(c => c && typeof c === "object").map(c => [String(c.name), String(c.source || "")]));
  // Locks stop adding an entry, never removing one. A pinned avoid is no lock: it only forces the avoid tag.
  const locked = new Map(), cfgLocked = new Set();
  (t.locked || []).forEach(x => {
    if (!x || !x.name) return;
    const reason = String(x.reason || "locked by the root config");
    const kind = x.kind || (reason.includes("MODEL_PINNED_AVOID") ? "pin_avoid" : reason.includes("MODEL_PINNED_BLOCK") ? "pin_block" : "config");
    if (kind === "pin_avoid") return;
    locked.set(String(x.name), reason);
    if (kind === "config") cfgLocked.add(String(x.name));
  });
  const pins = [];
  const P = (snap.models && snap.models.pins) || {};
  [["avoid", "pinned avoid (root config MODEL_PINNED_AVOID)"], ["block", "pinned block (root config MODEL_PINNED_BLOCK)"]].forEach(([kind, reason]) => {
    (P[kind] || []).forEach(p => { p = String(p); if (p.startsWith(key + ":")) pins.push({ entry: p.slice(key.length + 1), kind, reason }); });
  });
  const bd = (mp.base && mp.base.targets[key]) || mpEmptyTarget();
  const bRank = new Map(bd.order.map((e, i) => [e.name, i + 1]));
  // Entries whose order relative to the other kept entries changed (same rule as the summary's
  // "new order"): only these get "was N", not every row that an insert or removal shifted.
  const dNames = new Set(d.order.map(e => e.name));
  const keptB = bd.order.map(e => e.name).filter(n => dNames.has(n)), keptD = d.order.map(e => e.name).filter(n => bRank.has(n));
  const relMoved = mpMovedEntries(keptB, keptD);
  // Live-catalog facts per model (a provider's prices in USD per 1M tokens, tiered, free).
  const info = new Map((t.catalog || []).filter(c => c && typeof c === "object").map(c => [String(c.name), c]));
  return { key, t, d, catalog, catSet: new Set(catalog), src, info, locked, cfgLocked, pins, relMoved,
    blockedSet: new Set(d.blocked), rank: new Map(d.order.map((e, i) => [e.name, i + 1])), avoidNow: mpAvoidList(d), matchCache: new Map(),
    b: { d: bd, rank: bRank, avoid: new Set(mpAvoidList(bd)), avoidList: mpAvoidList(bd), blocked: new Set(bd.blocked) } };
}
// Hard lock: not allowed by the root config, or pinned block. Such entries cannot be added to the
// allowed list or blocked; one already on the right can still be removed.
function mpHardLock(ctx, name) {
  if (ctx.locked.has(name)) return ctx.locked.get(name);
  const p = ctx.pins.find(x => x.kind === "block" && mpMatches(ctx.key, x.entry, name));
  return p ? p.reason : null;
}
function mpAvoidPin(ctx, name) {
  const p = ctx.pins.find(x => x.kind === "avoid" && mpMatches(ctx.key, x.entry, name));
  return p ? p.reason : null;
}
function mpMatchCount(ctx, entry) {
  if (!ctx.matchCache.has(entry)) ctx.matchCache.set(entry, ctx.catalog.filter(c => c !== entry && mpMatches(ctx.key, entry, c)).length);
  return ctx.matchCache.get(entry);
}
// What a name would be under target state d (the draft or the saved one), in agentctl's order:
// blocked entries win over the allowed list, which wins over the "new models" setting.
function mpEff(ctx, d, avoidList, name) {
  const bl = d.blocked.find(b => mpMatches(ctx.key, b, name));
  if (bl) return { s: "blocked", by: bl };
  const oe = d.order.find(e => mpMatches(ctx.key, e.name, name));
  if (oe) return { s: mpAvoidPin(ctx, name) || avoidList.some(a => mpMatches(ctx.key, a, name)) ? "avoid" : "ok", by: oe.name };
  return { s: d.unlisted === "allow" ? "unranked" : "blocked", by: null };
}
function mpUsable(e) { return e.s !== "blocked"; }
function mpLeftItems(ctx) {
  const right = new Set(ctx.d.order.map(e => e.name)), seen = new Set(), out = [];
  const add = n => { if (!seen.has(n) && !right.has(n)) { seen.add(n); out.push(n); } };
  ctx.catalog.forEach(add);
  ctx.d.blocked.forEach(add);
  ctx.locked.forEach((_, n) => add(n));
  ctx.b.d.order.forEach(e => add(e.name)); // removed entries stay visible (marked) until saved or reset
  return out;
}

// ---------- list items ----------
function mpTag(cls, text, title) {
  const s = el("span", `mp-tag ${cls}`, text);
  if (title) s.title = title;
  return s;
}
function mpBadge(cls, text, title) {
  const s = el("span", `mp-badge ${cls}`, text);
  if (title) s.title = title;
  return s;
}
// A provider model's catalog price (USD per million tokens, input/output), "free", or nothing.
function mpUsd(v) { return String(v >= 10 ? Math.round(v * 10) / 10 : Math.round(v * 1000) / 1000); }
function mpPriceTag(ctx, name) {
  const c = ctx.info.get(name);
  if (!c) return null;
  if (c.free === true) return mpTag("price", "free", "A free variant in the live catalog (rate-limited by the provider)");
  const p = c.prices;
  if (!p || typeof p.in !== "number" || typeof p.out !== "number") return null;
  let title = `USD per million tokens, from the live catalog: input ${p.in}, output ${p.out}`;
  if (typeof p.cr === "number") title += `, cache read ${p.cr}`;
  if (typeof p.cw === "number") title += `, cache write ${p.cw}`;
  if (c.tiered === true) title += ". Tiered or per-request prices: job costs are estimates (≈)";
  return mpTag("price", `$${mpUsd(p.in)}/${mpUsd(p.out)}${c.tiered === true ? " ≈" : ""}`, title);
}
function mpLi(side, i, sel, name) {
  const li = document.createElement("li");
  const on = sel.has(name);
  li.className = "mp-item" + (on ? " is-sel" : "");
  li.id = `mp-o-${side}-${i}`;
  li.setAttribute("role", "option");
  li.setAttribute("aria-selected", on ? "true" : "false");
  li.dataset.i = String(i);
  return li;
}
function mpTog(text, pressed, title) {
  const b = el("button", "mp-tog" + (pressed ? " is-on" : ""), text);
  b.type = "button";
  b.tabIndex = -1;
  b.setAttribute("aria-pressed", pressed ? "true" : "false");
  b.title = title;
  return b;
}
function mpLeftItem(ctx, name, i, sel) {
  const li = mpLi("L", i, sel, name);
  li.appendChild(el("span", "mp-name mono", name));
  const price = mpPriceTag(ctx, name);
  if (price) li.appendChild(price);
  const wasRank = ctx.b.rank.get(name);
  if (wasRank) {
    li.classList.add("is-removed");
    li.appendChild(mpBadge("del", "removed", `Was allowed at position ${wasRank}: leaves the allowed list when you save`));
  }
  const lock = mpHardLock(ctx, name);
  if (lock) {
    li.classList.add("is-locked");
    li.setAttribute("aria-disabled", "true");
    li.title = lock;
    li.appendChild(mpTag("lock", "locked", lock));
    return li;
  }
  const now = mpEff(ctx, ctx.d, ctx.avoidNow, name), was = mpEff(ctx, ctx.b.d, ctx.b.avoidList, name);
  const changed = mpUsable(now) !== mpUsable(was);
  if (!wasRank && changed) {
    li.classList.add(mpUsable(now) ? "is-gain" : "is-loss");
    li.title = mpUsable(now) ? "Changed: usable after saving (blocked now)" : "Changed: blocked after saving (usable now)";
  }
  const explicit = ctx.blockedSet.has(name), wasExplicit = ctx.b.blocked.has(name);
  // The state that only follows from "New models" is said once above the list; a row shows it only
  // when it changed or the row was just taken off the allowed list. Explicit blocks show as the
  // pressed "blocked" toggle, patterns that decide a row show their entry.
  if (now.s === "blocked") {
    if (!explicit && now.by) li.appendChild(mpTag("blocked", `blocked by ${now.by}`, "A block entry matches this model"));
    else if (!explicit && (changed || wasRank)) li.appendChild(mpTag("blocked soft", "blocked", "Not in the allowed list, and new models are blocked for this target"));
  } else if (now.s === "unranked") {
    if (changed || wasRank) li.appendChild(mpTag("usable", "usable, unranked", "Not in the allowed list, but new models are allowed: agents can use it when they name it"));
  } else li.appendChild(mpTag(now.s === "avoid" ? "avoid" : "via", now.s === "avoid" ? "avoid, by pattern" : "allowed, by pattern", `Matched by the allowed entry ${now.by} (rank ${ctx.rank.get(now.by) || "?"})`));
  if (name.endsWith("*")) li.appendChild(mpTag("unl", `${mpMatchCount(ctx, name)} match`));
  else if (!ctx.catSet.has(name)) li.appendChild(mpTag("unl", "not in catalog"));
  else if (ctx.src.get(name) === "live") li.title = li.title || "From the cached live model list";
  const byDefault = now.s === "blocked" && !explicit && !now.by;
  const tog = mpTog(explicit ? "blocked" : wasExplicit ? "was blocked" : byDefault ? "block always" : "block", explicit,
    explicit ? (ctx.catSet.has(name) ? "Blocked explicitly: click to remove the block (B)" : "Block entry: click to remove it (B)")
      : byDefault ? "Block explicitly, so it stays blocked even if new models are allowed later (B)" : "Block explicitly (B)");
  if (explicit !== wasExplicit) {
    tog.classList.add("is-changed");
    tog.title += explicit ? " · changed: newly blocked" : " · changed: was blocked";
  }
  li.appendChild(tog);
  return li;
}
function mpRightItem(ctx, name, i, sel) {
  const li = mpLi("R", i, sel, name);
  const rank = ctx.rank.get(name), e = ctx.d.order[rank - 1], wasRank = ctx.b.rank.get(name);
  li.appendChild(el("span", "mp-rank", String(rank)));
  li.appendChild(el("span", "mp-name mono", name));
  const price = mpPriceTag(ctx, name);
  if (price) li.appendChild(price);
  if (!wasRank) {
    li.classList.add("is-added");
    li.appendChild(mpBadge("add", "new", "Newly allowed: not saved yet"));
  } else {
    if (ctx.relMoved.has(name)) {
      li.classList.add("is-changed");
      li.appendChild(mpBadge("was", `was ${wasRank}`, `Position ${wasRank} in the saved policy`));
    }
    // A saved entry that a new (or removed) block entry now covers is marked like the left side.
    const now = mpEff(ctx, ctx.d, ctx.avoidNow, name), was = mpEff(ctx, ctx.b.d, ctx.b.avoidList, name);
    if (mpUsable(now) !== mpUsable(was)) {
      li.classList.add(mpUsable(now) ? "is-gain" : "is-loss");
      li.title = mpUsable(now) ? "Changed: usable after saving (blocked now)" : "Changed: blocked after saving (usable now)";
    }
  }
  const lock = mpHardLock(ctx, name), pin = mpAvoidPin(ctx, name);
  if (name.endsWith("*")) li.appendChild(mpTag("via", `${mpMatchCount(ctx, name)} match`, "Catalog models matched by this prefix"));
  else if (!ctx.catSet.has(name)) li.appendChild(mpTag("unl", "not in catalog"));
  if (lock) {
    li.title = `${lock}: move it back to the left`;
    li.appendChild(mpTag("lock", ctx.cfgLocked.has(name) ? "not allowed: remove" : "blocked (pinned)", li.title));
  } else {
    const bp = ctx.d.blocked.find(b => b !== name && mpMatches(ctx.key, b, name));
    if (bp) li.appendChild(mpTag("blocked", `blocked by ${bp}`, "A block entry wins over the allowed list: after saving this stays blocked"));
  }
  if (pin) li.appendChild(mpTag("avoid", "avoid (pinned)", pin));
  else if (lock) { if (e && e.avoid) li.appendChild(mpTag("avoid", "avoid")); }
  else {
    const on = Boolean(e && e.avoid), wasOn = Boolean(wasRank) && ctx.b.avoid.has(name);
    const off = Boolean(wasRank) && !on && wasOn;
    const tog = mpTog(off ? "was avoid" : "avoid", on, "Avoid: only when really needed, never the default (A)");
    if (wasRank && on !== wasOn) {
      tog.classList.add("is-changed");
      tog.title += on ? " · changed: newly avoid" : " · changed: avoid switched off";
      if (!li.classList.contains("is-changed")) li.classList.add("is-changed");
    }
    li.appendChild(tog);
  }
  return li;
}

// ---------- rendering the shown target ----------
function mpRenderList(side) {
  const v = mp.view;
  if (!v) return;
  const key = v.key, ctx = mpCtx(key), sk = mpSk(key, side);
  const items = side === "L" ? mpLeftItems(ctx) : ctx.d.order.map(e => e.name);
  const q = (mp.q[sk] || "").trim().toLowerCase();
  const shown = q ? items.filter(n => n.toLowerCase().includes(q)) : items;
  mp.shown[sk] = shown;
  const all = new Set(items), sel = mpSel(key, side);
  if (mp.hidden[sk]) mp.hidden[sk] = mp.hidden[sk].filter(n => all.has(n)); // e.g. an added name taken back
  [...sel].forEach(n => { if (!all.has(n)) sel.delete(n); });
  const f = document.createDocumentFragment();
  shown.forEach((n, i) => f.appendChild(side === "L" ? mpLeftItem(ctx, n, i, sel) : mpRightItem(ctx, n, i, sel)));
  if (!shown.length) {
    const li = el("li", "mp-empty", q ? "No match." : side === "L" ? "Nothing here: every known model is allowed." : "Nothing allowed yet: move models here from the left or add a name below.");
    li.setAttribute("role", "presentation");
    f.appendChild(li);
  }
  v.ul[side].replaceChildren(f);
  v.cnt[side].textContent = q ? `${shown.length} of ${items.length}` : `${items.length}`;
  if (side === "L" && v.cap) {
    v.cap.textContent = ctx.d.unlisted === "block" ? "Not allowed: agents can't use these unless you move them right."
      : "Usable when an agent names them (unranked), except the ones marked blocked.";
    v.cap.classList.toggle("is-allow", ctx.d.unlisted !== "block");
  }
  if (mp.active[sk] !== undefined && mp.active[sk] >= shown.length) mp.active[sk] = shown.length - 1;
  mpRenderNotice(side);
  mpSyncSel(side, false);
}
// "N moved item(s) hidden by filter" under a list's search box.
function mpRenderNotice(side) {
  const v = mp.view;
  if (!v) return;
  const sk = mpSk(v.key, side), names = mp.hidden[sk] || [], shown = new Set(mp.shown[sk] || []);
  const n = names.filter(x => !shown.has(x)).length, box = v.notice[side];
  box.replaceChildren();
  box.hidden = !n;
  if (!n) return;
  box.appendChild(el("span", null, `${n} moved item${n === 1 ? "" : "s"} hidden by the filter`));
  const b = el("button", "mp-link", "Clear filter");
  b.type = "button";
  b.addEventListener("click", () => {
    mp.q[sk] = "";
    v.q[side].value = "";
    mpRenderList(side);
    const first = (mp.shown[sk] || []).findIndex(x => names.includes(x));
    if (first >= 0) mp.active[sk] = first;
    mp.hidden[sk] = [];
    mpRenderNotice(side);
    mpSyncSel(side, true);
    v.ul[side].focus();
  });
  box.appendChild(b);
}
function mpSyncSel(side, scroll) {
  const v = mp.view;
  if (!v) return;
  const sk = mpSk(v.key, side), sel = mpSel(v.key, side), shown = mp.shown[sk] || [], ul = v.ul[side];
  const a = mp.active[sk];
  for (let i = 0; i < shown.length; i++) {
    const li = ul.children[i];
    if (!li) break;
    const on = sel.has(shown[i]);
    li.classList.toggle("is-sel", on);
    li.setAttribute("aria-selected", on ? "true" : "false");
    li.classList.toggle("is-active", i === a);
  }
  const act = a !== undefined && a >= 0 ? ul.children[a] : null;
  if (act && act.id) {
    ul.setAttribute("aria-activedescendant", act.id);
    if (scroll) act.scrollIntoView({ block: "nearest" });
  } else ul.removeAttribute("aria-activedescendant");
}
function mpRenderMarkers() {
  const v = mp.view;
  if (!v) return;
  const d = mpCur().targets[v.key], b = mp.base.targets[v.key] || mpEmptyTarget();
  v.seg.querySelectorAll("button").forEach(x => { const on = x.dataset.val === d.unlisted; x.classList.toggle("is-active", on); x.setAttribute("aria-pressed", on ? "true" : "false"); });
  v.unlChg.hidden = d.unlisted === b.unlisted;
  v.unlChg.textContent = `changed (was ${b.unlisted})`;
  v.noteChg.hidden = d.note === b.note;
  v.reset.disabled = mp.busy || !mpTargetDirty(v.key);
}
function mpRefresh() {
  mpRenderList("L");
  mpRenderList("R");
  mpRenderMarkers();
  mpRenderSide();
  mpRenderFooter();
}

// ---------- sidebar: targets ----------
function mpSummary(key) {
  const ctx = mpCtx(key), d = ctx.d;
  const avoidN = d.order.filter(e => e.avoid || mpAvoidPin(ctx, e.name)).length;
  return `${d.order.length} allowed${avoidN ? ` · ${avoidN} avoid` : ""} · new: ${d.unlisted}`;
}
function mpRenderSide() {
  const ul = $("mp-side-list");
  if (!ul) return;
  const cur = mpCur(), baseOrder = mp.base.target_order;
  const f = document.createDocumentFragment();
  cur.target_order.forEach((key, i) => {
    const t = mpSnapTarget(key), li = el("li");
    const b = el("button", "mp-tgt");
    b.type = "button";
    b.id = `mp-tgt-${key}`;
    b.dataset.key = key;
    if (key === mp.key) b.setAttribute("aria-current", "true");
    b.appendChild(el("span", "mp-tgt-pos", String(i + 1)));
    const txt = el("span", "mp-tgt-txt");
    txt.appendChild(el("span", "mp-tgt-label", t.label || key));
    txt.appendChild(el("span", "mp-tgt-sum", mpSummary(key) + (t.enabled === false ? " · disabled" : "")));
    b.appendChild(txt);
    const wasPos = baseOrder.indexOf(key) + 1;
    const marks = el("span", "mp-tgt-marks");
    if (wasPos && wasPos !== i + 1) marks.appendChild(mpBadge("was", `was ${wasPos}`, `Position ${wasPos} in the saved target order`));
    if (mp.conflicts.has(key)) marks.appendChild(mpBadge("conflict", "check", "Changed on the server too: your version is kept, check it before saving"));
    if (mpTargetDirty(key)) {
      const dot = el("span", "mp-dot");
      dot.title = "Pending changes";
      marks.appendChild(dot);
    }
    b.appendChild(marks);
    b.setAttribute("aria-label", `${t.label || key}: ${mpSummary(key)}${mpTargetDirty(key) ? ", pending changes" : ""}${mp.conflicts.has(key) ? ", changed on the server too" : ""}`);
    li.appendChild(b);
    f.appendChild(li);
  });
  ul.replaceChildren(f);
  // On narrow screens the list is a horizontal tab bar: keep the shown target in view.
  const curBtn = mp.key ? $(`mp-tgt-${mp.key}`) : null;
  if (curBtn && ul.scrollWidth > ul.clientWidth) {
    const li = curBtn.parentElement;
    if (li.offsetLeft < ul.scrollLeft || li.offsetLeft + li.offsetWidth > ul.scrollLeft + ul.clientWidth) ul.scrollLeft = li.offsetLeft - 8;
  }
  const i = cur.target_order.indexOf(mp.key);
  $("mp-t-up").disabled = i <= 0;
  $("mp-t-down").disabled = i < 0 || i >= cur.target_order.length - 1;
}
function mpSelectTarget(key, focus) {
  if (!mpCur().targets[key]) return;
  mp.key = key;
  try { history.replaceState(null, "", "#" + encodeURIComponent(key)); } catch (e) { /* file: or sandboxed */ }
  mpRender();
  if (focus) { const b = $(`mp-tgt-${key}`); if (b) b.focus(); }
}
function mpMoveTarget(dir) {
  if (mpFrozen()) return;
  const key = mp.key, arr = mpEnsureDraft().target_order, i = arr.indexOf(key), j = i + dir;
  if (i < 0 || j < 0 || j >= arr.length) return;
  arr[i] = arr[j];
  arr[j] = key;
  mpAfterEdit();
  mpRenderSide();
  mpRenderFooter();
  const b = $(dir < 0 ? "mp-t-up" : "mp-t-down");
  if (b && !b.disabled) b.focus(); else { const t = $(`mp-tgt-${key}`); if (t) t.focus(); }
}
function mpSideKey(ev) {
  const b = ev.target.closest("button.mp-tgt");
  if (!b) return;
  const order = mpCur().target_order, i = order.indexOf(b.dataset.key);
  if (ev.altKey && (ev.key === "ArrowUp" || ev.key === "ArrowDown")) {
    if (b.dataset.key !== mp.key) mpSelectTarget(b.dataset.key, false);
    mpMoveTarget(ev.key === "ArrowUp" ? -1 : 1);
    const t = $(`mp-tgt-${mp.key}`);
    if (t) t.focus();
  } else if (ev.key === "ArrowUp" || ev.key === "ArrowDown") {
    const n = order[i + (ev.key === "ArrowUp" ? -1 : 1)];
    if (n) mpSelectTarget(n, true);
  } else return;
  ev.preventDefault();
}

// ---------- edits ----------
// A draft that no longer differs from the saved policy is dropped, so "no pending changes" is exact.
// If a newer revision arrived meanwhile, the clean page then switches to it.
// While a Save is on its way the draft is frozen: an edit then would be lost when the result lands.
function mpFrozen() { return mp.busy; }
function mpAfterEdit() {
  // A message about an earlier copy or save no longer describes this draft.
  if (!mp.busy) { mp.status = null; mp.cmd = ""; }
  if (!mp.draft) return;
  const had = Boolean(mp.rebased) || mp.conflicts.size > 0;
  if (mpDirty()) {
    // A conflict mark goes once its target matches the server's version again.
    [...mp.conflicts].forEach(k2 => {
      if (k2 === "target order" ? mp.draft.target_order.join("\n") === mp.base.target_order.join("\n") : !mpTargetDirty(k2)) mp.conflicts.delete(k2);
    });
  } else mpDropDraft();
  if (had) mpRenderBanners(); // the rebase notice names the conflicts, or goes with the draft
}
function mpMove(to, names, block) {
  if (mpFrozen()) return;
  const key = mp.key, ctx = mpCtx(key);
  names = [...new Set(names)];
  if (to === "R") names = names.filter(n => !mpHardLock(ctx, n));
  if (!names.length) return;
  const d = mpEnsureDraft().targets[key], from = to === "R" ? "L" : "R";
  const moved = new Set(names);
  if (to === "R") {
    const have = new Set(d.order.map(e => e.name)), wasAvoid = ctx.b.avoid;
    // An entry that comes back keeps its saved avoid flag, so undoing a move leaves no change behind.
    names.forEach(n => { if (!have.has(n)) { d.order.push({ name: n, avoid: d.avoidExtra.includes(n) || (ctx.b.rank.has(n) && wasAvoid.has(n)) }); have.add(n); } });
    d.avoidExtra = d.avoidExtra.filter(n => !have.has(n));
    d.blocked = d.blocked.filter(n => !moved.has(n));
  } else {
    d.order = d.order.filter(e => !moved.has(e.name));
    // A removed entry is only taken off the list; it gets its block entry back only if the saved
    // policy had one, so moving a model there and back leaves no change. Blocking stays explicit
    // (Block button, B key; B on the right list removes and blocks). A block that would also cover
    // an entry still on the right is skipped.
    const b = new Set(d.blocked);
    names.forEach(n => {
      if (!(block || ctx.b.blocked.has(n)) || b.has(n) || mpHardLock(ctx, n) || d.order.some(e => mpMatches(key, n, e.name))) return;
      d.blocked.push(n);
      b.add(n);
    });
  }
  mpAfterEdit();
  mpSel(key, from).clear();
  const ts = mpSel(key, to);
  ts.clear();
  names.forEach(n => ts.add(n));
  mp.anchor[mpSk(key, to)] = names[0];
  delete mp.active[mpSk(key, from)];
  mp.hidden[mpSk(key, from)] = [];
  mp.hidden[mpSk(key, to)] = names;
  mpRefresh();
  // Keep the moved items selected and show where they went.
  const shownTo = mp.shown[mpSk(key, to)] || [];
  const first = shownTo.findIndex(n => moved.has(n));
  mp.active[mpSk(key, to)] = first;
  mpSyncSel(to, true);
}
function mpReorder(dir) {
  if (mpFrozen()) return;
  const key = mp.key, sel = mpSel(key, "R");
  if (!sel.size) return;
  const arr = mpEnsureDraft().targets[key].order;
  const swap = (a, b) => { const t = arr[a]; arr[a] = arr[b]; arr[b] = t; };
  if (dir < 0) { for (let i = 1; i < arr.length; i++) if (sel.has(arr[i].name) && !sel.has(arr[i - 1].name)) swap(i - 1, i); }
  else { for (let i = arr.length - 2; i >= 0; i--) if (sel.has(arr[i].name) && !sel.has(arr[i + 1].name)) swap(i, i + 1); }
  mpAfterEdit();
  mpRefresh();
  const shown = mp.shown[mpSk(key, "R")] || [];
  const first = shown.findIndex(n => sel.has(n));
  if (first >= 0) mp.active[mpSk(key, "R")] = dir < 0 ? first : shown.length - 1 - [...shown].reverse().findIndex(n => sel.has(n));
  mpSyncSel("R", true);
}
function mpToggleAvoid(names) {
  if (mpFrozen()) return;
  const key = mp.key, ctx = mpCtx(key);
  const ok = new Set(names.filter(n => !mpHardLock(ctx, n) && !mpAvoidPin(ctx, n)));
  if (!ok.size) return;
  const entries = mpEnsureDraft().targets[key].order.filter(e => ok.has(e.name));
  const on = !entries.every(e => e.avoid);
  entries.forEach(e => { e.avoid = on; });
  mpAfterEdit();
  mpRefresh();
}
function mpToggleBlock(names) {
  if (mpFrozen()) return;
  const key = mp.key, ctx = mpCtx(key);
  const ok = names.filter(n => !mpHardLock(ctx, n));
  if (!ok.length) return;
  const d = mpEnsureDraft().targets[key];
  const b = new Set(d.blocked);
  if (ok.every(n => b.has(n))) d.blocked = d.blocked.filter(n => !ok.includes(n));
  else ok.forEach(n => { if (!b.has(n)) { d.blocked.push(n); b.add(n); } });
  mpAfterEdit();
  mpRefresh();
}
function mpSetUnlisted(val) {
  if (mpFrozen()) return;
  mpEnsureDraft().targets[mp.key].unlisted = val;
  mpAfterEdit();
  mpRefresh();
}
function mpResetTarget() {
  const key = mp.key;
  if (!mp.draft || mp.busy) return;
  mp.draft.targets[key] = JSON.parse(JSON.stringify(mp.base.targets[key] || mpEmptyTarget()));
  mp.conflicts.delete(key);
  mp.hidden[mpSk(key, "L")] = [];
  mp.hidden[mpSk(key, "R")] = [];
  mpAfterEdit();
  if (mp.view) mp.view.note.value = mpCur().targets[key].note;
  mpRefresh();
}
function mpAddHint(input, hint) {
  const name = input.value.trim();
  hint.classList.remove("warn");
  if (!name) { hint.textContent = ""; return null; }
  if (!MP_ENTRY_RE.test(name)) { hint.textContent = "Not a valid name: letters, digits and . _ - : / @ [ ], optional * at the end."; hint.classList.add("warn"); return null; }
  const ctx = mpCtx(mp.key);
  const lock = mpHardLock(ctx, name);
  if (lock) { hint.textContent = `Locked: ${lock}.`; hint.classList.add("warn"); return null; }
  if (ctx.rank.has(name)) { hint.textContent = `Already allowed at position ${ctx.rank.get(name)}.`; return name; }
  // With a model list in the root config the server only accepts what that list covers.
  if (ctx.t.allowlist === true && !ctx.catSet.has(name)
      && !((name.endsWith("*") || mpIsFamily(mp.key, name)) && ctx.catalog.some(c => ctx.src.get(c) === "config" && mpMatches(mp.key, name, c)))) {
    hint.textContent = "Not covered by the root config's model list: the server would refuse it.";
    hint.classList.add("warn");
    return null;
  }
  hint.textContent = name.endsWith("*") ? `Matches ${mpMatchCount(ctx, name)} catalog model(s).` : ctx.catSet.has(name) ? "In the catalog." : "Not in the catalog yet (allowed once it exists).";
  return name;
}
function mpAdd(input, hint) {
  if (mpFrozen()) return;
  const name = mpAddHint(input, hint);
  if (!name) return;
  const key = mp.key;
  if (!mpCtx(key).rank.has(name)) mpMove("R", [name]);
  else {
    const s = mpSel(key, "R"), sk = mpSk(key, "R");
    s.clear();
    s.add(name);
    mp.q[sk] = "";
    mp.view.q.R.value = "";
    mpRenderList("R");
    mp.active[sk] = (mp.shown[sk] || []).indexOf(name);
    mpSyncSel("R", true);
  }
  input.value = "";
  mpAddHint(input, hint);
}

// ---------- list events (one delegated listener per list) ----------
function mpRange(side, from, to, keep) {
  const key = mp.key, sk = mpSk(key, side), shown = mp.shown[sk] || [], sel = mpSel(key, side), ul = mp.view.ul[side];
  if (!keep) sel.clear();
  for (let j = Math.min(from, to); j <= Math.max(from, to); j++) {
    const li = ul.children[j];
    if (li && !li.classList.contains("is-locked")) sel.add(shown[j]);
  }
}
function mpListClick(side, ev) {
  const li = ev.target.closest("li.mp-item");
  if (!li) return;
  const key = mp.key, sk = mpSk(key, side), i = Number(li.dataset.i), shown = mp.shown[sk] || [], name = shown[i];
  if (name === undefined) return;
  if (ev.target.closest("button.mp-tog")) {
    if (side === "R") mpToggleAvoid([name]); else mpToggleBlock([name]);
    return;
  }
  const sel = mpSel(key, side);
  if (!li.classList.contains("is-locked")) {
    if (ev.shiftKey) {
      const a = shown.indexOf(mp.anchor[sk]);
      mpRange(side, a < 0 ? i : a, i, ev.ctrlKey || ev.metaKey);
    } else if (ev.ctrlKey || ev.metaKey) {
      if (sel.has(name)) sel.delete(name); else sel.add(name);
      mp.anchor[sk] = name;
    } else {
      sel.clear();
      sel.add(name);
      mp.anchor[sk] = name;
    }
  }
  mp.active[sk] = i;
  mpSyncSel(side, false);
}
function mpListDbl(side, ev) {
  const li = ev.target.closest("li.mp-item");
  if (!li || ev.target.closest("button.mp-tog")) return;
  const name = (mp.shown[mpSk(mp.key, side)] || [])[Number(li.dataset.i)];
  if (name !== undefined) mpMove(side === "L" ? "R" : "L", [name]);
}
function mpListKey(side, ev) {
  const key = mp.key, sk = mpSk(key, side), shown = mp.shown[sk] || [], n = shown.length, sel = mpSel(key, side);
  if (!n) return;
  const a = mp.active[sk] === undefined ? -1 : mp.active[sk];
  const go = j => {
    j = Math.max(0, Math.min(n - 1, j));
    if (ev.shiftKey) {
      const an = shown.indexOf(mp.anchor[sk]);
      mpRange(side, an < 0 ? j : an, j, false);
    } else if (!(ev.ctrlKey || ev.metaKey)) {
      sel.clear();
      if (!mp.view.ul[side].children[j].classList.contains("is-locked")) sel.add(shown[j]);
      mp.anchor[sk] = shown[j];
    }
    mp.active[sk] = j;
    mpSyncSel(side, true);
  };
  const chosen = () => (sel.size ? shown.filter(x => sel.has(x)) : (a >= 0 ? [shown[a]] : []));
  const k2 = ev.key.length === 1 ? ev.key.toLowerCase() : ev.key;
  if (k2 === "ArrowDown") { if (ev.altKey && side === "R") mpReorder(1); else go(a + 1); }
  else if (k2 === "ArrowUp") { if (ev.altKey && side === "R") mpReorder(-1); else go(a < 0 ? 0 : a - 1); }
  else if (k2 === "Home") go(0);
  else if (k2 === "End") go(n - 1);
  else if (k2 === " ") {
    if (a < 0) { go(0); } else if (!mp.view.ul[side].children[a].classList.contains("is-locked")) {
      if (sel.has(shown[a])) sel.delete(shown[a]); else sel.add(shown[a]);
      mp.anchor[sk] = shown[a];
      mpSyncSel(side, false);
    }
  }
  else if (k2 === "Enter") mpMove(side === "L" ? "R" : "L", chosen());
  else if (k2 === "a" && (ev.ctrlKey || ev.metaKey)) { mpRange(side, 0, n - 1, false); mpSyncSel(side, false); }
  else if (k2 === "a" && side === "R" && !ev.altKey) mpToggleAvoid(chosen());
  else if (k2 === "b" && !ev.altKey && !(ev.ctrlKey || ev.metaKey)) { if (side === "L") mpToggleBlock(chosen()); else mpMove("L", chosen(), true); }
  else return;
  ev.preventDefault();
}

// ---------- building the page ----------
function mpBtn(text, label, onClick, cls) {
  const b = el("button", cls || "pill-btn mp-btn", text);
  b.type = "button";
  b.title = label;
  b.setAttribute("aria-label", label);
  b.addEventListener("click", onClick);
  return b;
}
function mpPane(key, side, v) {
  const sk = mpSk(key, side), L = side === "L", what = L ? "available" : "allowed";
  const pane = el("div", `mp-pane mp-pane-${L ? "left" : "right"}`);
  const ph = el("div", "mp-pane-head");
  const h = el("h3", null, L ? "Available" : "Allowed · in order of use");
  h.id = `mp-h-${side}`;
  const cnt = el("span", "mp-count");
  cnt.setAttribute("aria-live", "polite");
  ph.appendChild(h);
  ph.appendChild(cnt);
  pane.appendChild(ph);
  if (L) {
    // What every row without its own tag is: follows from the "New models" setting.
    v.cap = el("p", "mp-cap");
    pane.appendChild(v.cap);
  }

  const q = el("input", "search-input mp-q");
  q.type = "search";
  q.id = `mp-q-${side}`;
  q.placeholder = `Filter ${what} models…`;
  q.autocomplete = "off";
  q.spellcheck = false;
  q.setAttribute("aria-label", `Filter ${what} models`);
  q.value = mp.q[sk] || "";
  q.addEventListener("input", () => { mp.q[sk] = q.value; mpRenderList(side); });
  q.addEventListener("keydown", ev => { if (ev.key === "ArrowDown") { ev.preventDefault(); ul.focus(); } });
  pane.appendChild(q);

  const notice = el("div", "mp-notice");
  notice.setAttribute("role", "status");
  notice.hidden = true;
  pane.appendChild(notice);

  const ul = el("ul", "mp-list");
  ul.id = `mp-list-${side}`;
  ul.tabIndex = 0;
  ul.setAttribute("role", "listbox");
  ul.setAttribute("aria-multiselectable", "true");
  ul.setAttribute("aria-labelledby", h.id);
  ul.addEventListener("click", ev => mpListClick(side, ev));
  ul.addEventListener("dblclick", ev => mpListDbl(side, ev));
  ul.addEventListener("keydown", ev => mpListKey(side, ev));
  ul.addEventListener("focus", () => {
    if (mp.active[sk] === undefined && (mp.shown[sk] || []).length) { mp.active[sk] = 0; mpSyncSel(side, false); }
  });
  pane.appendChild(ul);

  const tools = el("div", "mp-tools");
  if (!L) {
    tools.appendChild(mpBtn("↑", "Move selected up (Alt+Up)", () => mpReorder(-1)));
    tools.appendChild(mpBtn("↓", "Move selected down (Alt+Down)", () => mpReorder(1)));
    tools.appendChild(mpBtn("Avoid", "Toggle avoid on the selected models (A)", () => mpToggleAvoid([...mpSel(key, "R")])));
    const add = el("div", "mp-add");
    const inp = el("input", "search-input mp-add-input");
    inp.type = "text";
    inp.id = "mp-add";
    inp.placeholder = "Add name or prefix*";
    inp.autocomplete = "off";
    inp.spellcheck = false;
    inp.maxLength = 129;
    inp.setAttribute("aria-label", "Add a model name or a prefix ending in * to the allowed list");
    const hint = el("span", "mp-add-hint");
    hint.id = "mp-add-hint";
    hint.setAttribute("aria-live", "polite");
    inp.setAttribute("aria-describedby", hint.id);
    inp.addEventListener("input", () => mpAddHint(inp, hint));
    inp.addEventListener("keydown", ev => { if (ev.key === "Enter") { ev.preventDefault(); mpAdd(inp, hint); } });
    add.appendChild(inp);
    add.appendChild(mpBtn("Add", "Add to the allowed list", () => mpAdd(inp, hint)));
    tools.appendChild(add);
    tools.appendChild(hint);
  } else {
    tools.appendChild(mpBtn("Block", "Toggle the explicit block on the selected models (B)", () => mpToggleBlock([...mpSel(key, "L")])));
  }
  pane.appendChild(tools);
  v.ul[side] = ul;
  v.cnt[side] = cnt;
  v.q[side] = q;
  v.notice[side] = notice;
  return pane;
}
function mpTargetView(key) {
  const t = mpSnapTarget(key), d = mpCur().targets[key];
  const v = mp.view = { key, ul: {}, cnt: {}, q: {}, notice: {} };
  const sec = el("section", "mp-main");
  sec.setAttribute("aria-labelledby", "mp-title");

  const head = el("div", "mp-thead");
  const h2 = el("h2", null, t.label || key);
  h2.id = "mp-title";
  head.appendChild(h2);
  if (t.label && t.label !== key) head.appendChild(el("span", "mono mp-key", key));
  if (t.enabled === false) head.appendChild(el("span", "mp-pill", "disabled"));
  const fact = (lbl, val) => { const s = el("span", "mp-fact"); s.appendChild(el("span", "muted", `${lbl} `)); s.appendChild(el("span", "mono", val)); head.appendChild(s); };
  fact("default", t.default || "–");
  fact("start", t.start || "(no flag)");
  v.reset = mpBtn("Reset", `Discard the pending changes of ${t.label || key}`, mpResetTarget, "pill-btn mp-btn mp-reset");
  head.appendChild(v.reset);
  sec.appendChild(head);

  // A long (live) catalog: one filter for both lists, and where the list comes from.
  if ((t.catalog || []).length > 20 || t.list_count != null) {
    const fw = el("div", "mp-tfilter");
    const tq = el("input", "search-input mp-tq");
    tq.type = "search";
    tq.id = "mp-tq";
    tq.placeholder = "Filter both lists, e.g. anthropic/ or :free";
    tq.autocomplete = "off";
    tq.spellcheck = false;
    tq.setAttribute("aria-label", `Filter both model lists of ${t.label || key}`);
    tq.value = mp.tq[key] || "";
    tq.addEventListener("input", () => {
      mp.tq[key] = tq.value;
      ["L", "R"].forEach(s => { mp.q[mpSk(key, s)] = tq.value; if (v.q[s]) v.q[s].value = tq.value; mpRenderList(s); });
    });
    fw.appendChild(tq);
    if (t.list_count != null) {
      const li = el("span", "mp-listinfo muted", `live catalog: ${Number(t.list_count) || 0} models`);
      if (t.list_fetched_at) { li.appendChild(document.createTextNode(" · fetched ")); li.appendChild(relCell(t.list_fetched_at)); }
      else li.appendChild(document.createTextNode(" · not fetched yet"));
      if (t.list_error) li.appendChild(el("span", "mp-listerr", ` · ${t.list_error === "truncated" ? "truncated (more models than kept)" : `last refresh failed: ${t.list_error}`}`));
      fw.appendChild(li);
    }
    sec.appendChild(fw);
  }

  const dual = el("div", "mp-dual");
  dual.appendChild(mpPane(key, "L", v));
  const mid = el("div", "mp-mid");
  mid.setAttribute("role", "group");
  mid.setAttribute("aria-label", "Move models between the lists");
  const visible = side => (mp.shown[mpSk(key, side)] || []);
  mid.appendChild(mpBtn("›", "Allow the selected models (Enter)", () => mpMove("R", visible("L").filter(n => mpSel(key, "L").has(n)))));
  mid.appendChild(mpBtn("»", "Allow all models shown by the filter", () => mpMove("R", visible("L").slice())));
  mid.appendChild(mpBtn("‹", "Remove the selected models from the allowed list (Enter; B removes and blocks)", () => mpMove("L", visible("R").filter(n => mpSel(key, "R").has(n)))));
  mid.appendChild(mpBtn("«", "Remove all models shown by the filter from the allowed list", () => mpMove("L", visible("R").slice())));
  dual.appendChild(mid);
  dual.appendChild(mpPane(key, "R", v));
  sec.appendChild(dual);

  // Less used settings, one compact row.
  const set = el("div", "mp-settings");
  const unl = el("div", "mp-unl");
  unl.appendChild(el("span", "muted", "New models"));
  const seg = el("div", "seg");
  seg.setAttribute("role", "group");
  seg.setAttribute("aria-label", "Models not in the catalog or lists yet");
  seg.title = "Models that are not in the allowed list and not blocked: usable (unranked) or blocked";
  ["allow", "block"].forEach(val => {
    const b = el("button", "seg-btn", val);
    b.type = "button";
    b.id = `mp-unl-${val}`;
    b.dataset.val = val;
    b.addEventListener("click", () => mpSetUnlisted(val));
    seg.appendChild(b);
  });
  unl.appendChild(seg);
  v.seg = seg;
  v.unlChg = el("span", "mp-chg");
  v.unlChg.hidden = true;
  unl.appendChild(v.unlChg);
  set.appendChild(unl);
  const noteWrap = el("label", "mp-note");
  noteWrap.appendChild(el("span", "muted", "Owner note"));
  const note = el("input", "search-input");
  note.type = "text";
  note.id = "mp-note";
  note.maxLength = MP_NOTE_MAX;
  note.placeholder = "Guidance for agents (max 200 characters)";
  note.value = d.note;
  note.addEventListener("input", () => {
    if (mpFrozen()) { note.value = mpCur().targets[key].note; return; }
    mpEnsureDraft().targets[key].note = note.value;
    mpAfterEdit();
    mpRenderMarkers();
    mpRenderSide();
    mpRenderFooter();
  });
  noteWrap.appendChild(note);
  v.note = note;
  v.noteChg = el("span", "mp-chg", "changed");
  v.noteChg.hidden = true;
  noteWrap.appendChild(v.noteChg);
  set.appendChild(noteWrap);
  sec.appendChild(set);
  return sec;
}
function mpBanner(cls, text) { return el("p", `mp-banner ${cls}`, text); }
function mpRenderMeta() {
  const meta = $("mp-meta"), m = snap && snap.models;
  meta.replaceChildren();
  if (!m || !Array.isArray(m.targets)) return;
  // The base can be newer than the snapshot (from the result file right after a write).
  const src = mp.base && mp.base.rev > (Number(m.rev) || 0) ? mp.base : m;
  meta.appendChild(document.createTextNode(`Policy rev ${src.rev || 0}`));
  if (src.updated_at) meta.appendChild(document.createTextNode(` · changed ${mpWhen(src.updated_at)}${src.updated_by ? ` by ${src.updated_by}` : ""}`));
  if (m.agy_list_fetched_at) { meta.appendChild(document.createTextNode(" · agy list ")); meta.appendChild(relCell(m.agy_list_fetched_at)); }
  if (m.vibe_list_fetched_at) { meta.appendChild(document.createTextNode(" · vibe list ")); meta.appendChild(relCell(m.vibe_list_fetched_at)); }
  const P = m.pins || {};
  const pins = [].concat((P.avoid || []).map(p => `avoid ${p}`), (P.block || []).map(p => `block ${p}`));
  if (pins.length) meta.appendChild(document.createTextNode(` · root pins: ${pins.join(", ")}`));
}
function mpRenderBanners() {
  const box = $("mp-banners"), m = snap && snap.models, f = document.createDocumentFragment();
  if (m && m.enabled === false) f.appendChild(mpBanner("info", "Enforcement is off (MODEL_POLICY=off in the root config). You can still edit the policy; it applies once enforcement is on."));
  if (m && m.policy_error) f.appendChild(mpBanner("err", `The policy file has a problem: ${m.policy_error}`));
  if (mp.rebased && mp.draft) f.appendChild(mpBanner(mp.conflicts.size ? "warn" : "info", `The policy changed on the server while you were editing (rev ${mp.rebased.from} → ${mp.rebased.to}). Your changes were re-applied on top of rev ${mp.rebased.to}; the pending changes below are against it.${mp.conflicts.size ? " Some targets were changed on the server too: see the footer." : ""}`));
  box.replaceChildren(f);
}
function mpRender() {
  mpRenderMeta();
  mpRenderBanners();
  mpRenderEndpoints();
  const body = $("mp-body");
  const m = snap.models;
  if (!m || !Array.isArray(m.targets) || !mp.base) {
    body.replaceChildren(el("p", "none", "This server does not report model data yet. Update agent-pool; the snapshot then carries the model policy."));
    mp.view = null;
    $("mp-foot").hidden = true;
    return;
  }
  const cur = mpCur();
  if (!cur.targets[mp.key]) mp.key = cur.target_order[0] || null;
  const a = document.activeElement;
  const focus = a && a.id && body.contains(a) ? { id: a.id, s: a.selectionStart, e: a.selectionEnd } : null;
  const sameKey = mp.view && mp.view.key === mp.key;
  const scroll = {};
  if (sameKey) body.querySelectorAll(".mp-list").forEach(u => { scroll[u.id] = u.scrollTop; });
  mp.view = null;

  const f = document.createDocumentFragment();
  const nav = el("nav", "mp-side");
  nav.setAttribute("aria-label", "Harnesses and providers");
  const ul = el("ul", "mp-side-list");
  ul.id = "mp-side-list";
  ul.addEventListener("click", ev => { const b = ev.target.closest("button.mp-tgt"); if (b) mpSelectTarget(b.dataset.key, true); });
  ul.addEventListener("keydown", mpSideKey);
  nav.appendChild(ul);
  const ord = el("div", "mp-side-ord");
  ord.appendChild(el("span", "muted", "Target order"));
  const up = mpBtn("↑", "Move the selected target up in the target order (Alt+Up)", () => mpMoveTarget(-1));
  up.id = "mp-t-up";
  const dn = mpBtn("↓", "Move the selected target down in the target order (Alt+Down)", () => mpMoveTarget(1));
  dn.id = "mp-t-down";
  ord.appendChild(up);
  ord.appendChild(dn);
  nav.appendChild(ord);
  f.appendChild(nav);
  if (mp.key) f.appendChild(mpTargetView(mp.key));
  else f.appendChild(el("p", "none", "No harness or provider is configured."));
  body.replaceChildren(f);

  if (mp.view) { mpRenderList("L"); mpRenderList("R"); mpRenderMarkers(); }
  body.querySelectorAll(".mp-list").forEach(u => { if (scroll[u.id]) u.scrollTop = scroll[u.id]; });
  mpRenderSide();
  $("mp-foot").hidden = false;
  mpRenderFooter();
  if (focus) {
    const n = $(focus.id);
    if (n) {
      n.focus();
      if (typeof focus.s === "number" && n.setSelectionRange) { try { n.setSelectionRange(focus.s, focus.e); } catch (e) { /* not a text input */ } }
    }
  }
  updateRel();
}

// ---------- endpoints panel (docs/PROVIDERS.md) ----------
// Subscription cards (read-only) and one card per API endpoint. Changes go through
// PUT api/provider (only when the snapshot says apdash_secrets and dashboard_write); the outcome
// is polled from api/provider-result.json. A key typed here is sent once, the field is cleared
// right away and the value is never shown again (last4 only). The panel re-renders only when the
// snapshot's endpoint data changes, so a poll never wipes a half-typed form.
const EP_PRESETS = {
  openrouter: "https://openrouter.ai/api", deepseek: "https://api.deepseek.com/anthropic",
  moonshot: "https://api.moonshot.ai/anthropic", zai: "https://api.z.ai/api/anthropic",
  minimax: "https://api.minimax.io/anthropic", qwen: "https://dashscope-intl.aliyuncs.com/apps/anthropic",
  custom: ""
};
const EP_CODES = {
  ok: "done.", auth_failed: "the key was rejected: nothing stored, the old key (if any) stays.",
  unreachable: "the host did not answer (a key may have been stored; test it again later).",
  untested: "401/403 on the models probe: the key may be wrong. Re-enter it and choose “Store anyway” to keep it.",
  bad_key: "the key must be 8–512 printable characters, no spaces or line breaks.",
  stale: "the endpoint list changed on the server meanwhile: reload and try again.",
  disabled: "endpoint changes are off on this server (APDASH_SECRETS=off in the root config).",
  host_not_allowed: "the host is not in PROVIDER_HOSTS_ALLOWED (root config).",
  host_pending: "the host is still pending: approve it first.",
  host_collision: "the host collides with a built-in login or service secret.",
  wire_not_allowed: "the wire is not in PROVIDER_WIRES_ALLOWED (root config).",
  bad_url: "the URL must be https on port 443, without userinfo or an IP address.",
  bad_request: "the request was refused as invalid.",
  bad_name: "the name must be lowercase letters, digits or underscores (1–32).",
  not_found: "no such endpoint in the registry.",
  exists: "an endpoint with that name exists already.",
  too_many: "too many endpoints (PROVIDER_MAX in the root config).",
  in_use: "jobs are using this endpoint: wait for them, or delete with force from the CLI.",
  private_address: "the host resolves to a private or reserved address: refused.",
  sbx_failed: "sbx refused: nothing (or only part) was stored; check 'agentctl provider list'."
};
let epSig = null;
const epStatus = {};   // name -> {kind, text} (kept across re-renders)
const epForm = {};     // name -> {mode: "key"|"edit"|"confirm", kind, label} open inline form
function epCanWrite() { return Boolean(snap && snap.apdash_secrets === true && snap.dashboard_write === true); }
function epSetStatus(name, kind, text) {
  epStatus[name] = { kind, text };
  const n = $("ep-status-" + name);
  if (n) { n.className = "ep-status is-" + kind; n.textContent = text; }
}
function epBusyName(name, on) {
  const n = $("ep-card-" + name);
  if (n) n.querySelectorAll("button, input").forEach(x => { x.disabled = on; });
}
// One endpoint request: PUT api/provider, then poll the result file for its request_id (the
// policy-Save pattern). Resolves to the result object; throws with a display text on transport failure.
// Highest registry rev a request result reported. The 5 s poll replaces `snap` with the last
// collector snapshot, which can still carry an older providers_rev for ~10 s after a change, so
// the base_rev sent is never below what this page has already seen succeed.
let epRevFloor = 0;
async function epRequest(payload) {
  const rid = mpRequestId();
  payload.request_id = rid;
  payload.base_rev = Math.max(Number(snap.providers_rev) || 0, epRevFloor);
  let r;
  try {
    r = await fetch("api/provider", {
      method: "PUT", cache: "no-store",
      headers: { "Content-Type": "application/json", "X-Apdash-Write": "1" },
      body: JSON.stringify(payload)
    });
  } catch (e) { throw new Error(`couldn't send the request (${e.message || "no answer"})`); }
  if (r.status === 403) throw new Error("endpoint changes are disabled on this server or you are not authorized (HTTP 403). Use the agentctl provider commands instead.");
  if (r.status === 429) throw new Error("too many endpoint requests: wait a minute and try again.");
  if (!r.ok) throw new Error(`the server refused the request (HTTP ${r.status})`);
  const t0 = Date.now();
  while (Date.now() - t0 < MP_WAIT_MS) {
    await mpSleep(MP_POLL_MS);
    let res = null;
    try {
      const q = await fetch("api/provider-result.json", { cache: "no-store" });
      if (q.ok) res = await q.json();
    } catch (e) { res = null; }
    if (res && res.request_id === rid) {
      // Rebase at once from the result's rev: every op bumps the registry rev, and the next
      // snapshot is up to ~10 s away (collector + poll). Without this, a second action right
      // after a successful one (key -> Test -> Refresh) sends the old base_rev and gets stale.
      if (typeof res.rev === "number") {
        epRevFloor = Math.max(epRevFloor, res.rev);
        if (snap) snap.providers_rev = res.rev;
      }
      return res;
    }
  }
  throw new Error("no answer from the server after 60 s. Check 'agentctl provider list' on the server.");
}
// Send one request for endpoint NAME and show the fixed outcome on its card. done(res) on a result.
async function epSend(name, payload, done, statusName) {
  const sn = statusName || name;   // the Add form has no card yet: it reports on "__add" instead
  epBusyName(name, true);
  epSetStatus(sn, "info", "Working…");
  try {
    const res = await epRequest(payload);
    const txt = EP_CODES[res.code] || res.code || "unknown outcome";
    epSetStatus(sn, res.ok ? "ok" : "err", res.ok ? txt : `Not done (${res.code}): ${txt}`);
    if (done) done(res);
    if (res.code === "stale") poll();
  } catch (e) {
    epSetStatus(sn, "err", String(e.message || e));
  }
  epBusyName(name, false);
}
function epFact(card, lbl, val, title) {
  const s = el("span", "ep-fact");
  s.appendChild(el("span", "muted", `${lbl} `));
  const v = el("span", "mono", val);
  if (title) v.title = title;
  s.appendChild(v);
  card.appendChild(s);
}
function epKeyField(name) {
  // autocomplete="new-password" on a CSS-masked text input: browsers ignore autocomplete=off on
  // password fields and would offer to save the key.
  const inp = el("input", "ep-input mp-key-input");
  // CSS masking only where -webkit-text-security works; elsewhere fall back to a real
  // password field so the key is never shown in clear text on screen.
  let cssMask = false;
  try { cssMask = Boolean(window.CSS && CSS.supports && CSS.supports("-webkit-text-security", "disc")); } catch (e) { cssMask = false; }
  inp.type = cssMask ? "text" : "password";
  inp.name = "api-key";
  inp.autocomplete = "new-password";
  inp.spellcheck = false;
  inp.autocapitalize = "off";
  inp.setAttribute("aria-label", `API key for ${name} (sent once, never shown again)`);
  inp.placeholder = "API key";
  return inp;
}
function epStatusEl(name) {
  const s = el("p", "ep-status", epStatus[name] ? epStatus[name].text : "");
  s.id = "ep-status-" + name;
  s.setAttribute("aria-live", "polite");
  if (epStatus[name]) s.className = "ep-status is-" + epStatus[name].kind;
  return s;
}
function epConfirmRow(name, label, want, btnLabel, action) {
  // Typed confirmation: the endpoint name (or, for approve_host, the host) must be typed to enable.
  const wrap = el("div", "ep-confirm");
  wrap.appendChild(el("span", "ep-confirm-msg", `${label} Type ${want} to confirm:`));
  const inp = el("input", "ep-input");
  inp.type = "text"; inp.spellcheck = false; inp.autocomplete = "off";
  inp.setAttribute("aria-label", `Type ${want} to confirm`);
  const btn = mpBtn(btnLabel, `${label} (after typing ${want})`, () => {
    const v = inp.value.trim();
    delete epForm[name];
    action(v);
  }, "pill-btn mp-btn");
  btn.disabled = true;
  inp.addEventListener("input", () => { btn.disabled = inp.value.trim() !== want; });
  const row = el("div", "ep-confirm-row");
  row.appendChild(inp);
  row.appendChild(btn);
  wrap.appendChild(row);
  return wrap;
}
function epKeyForm(name, p) {
  // kind: set_key | test | refresh
  const kind = epForm[name].kind, force = Boolean(epForm[name].force);
  const form = el("form", "ep-form");
  const inp = epKeyField(name);
  inp.classList.add("ep-wide");
  form.appendChild(inp);
  const actions = el("div", "ep-actions-row");
  form.appendChild(actions);
  const label = kind === "test" ? "Test key" : kind === "refresh" ? "Refresh models" : force ? "Store anyway" : (p.key && p.key.set ? "Rotate key" : "Set key");
  const btn = el("button", "pill-btn mp-btn", label);
  btn.type = "submit";
  btn.title = "Send the key once to the server (never shown again)";
  actions.appendChild(btn);
  const cancel = mpBtn("Cancel", "Close without sending", () => { delete epForm[name]; mpRenderEndpoints(true); });
  actions.appendChild(cancel);
  if (kind === "set_key" && force) actions.appendChild(el("span", "ep-hint muted", "stores a key the models probe rejected with 401/403"));
  form.addEventListener("submit", ev => {
    ev.preventDefault();
    const key = inp.value;
    inp.value = ""; // cleared at once; the local copy ends with this handler
    const payload = { op: kind, name };
    if (key) payload.key = key;
    if (force) payload.force_untested = true;
    delete epForm[name];
    epSend(name, payload, res => {
      if (kind === "set_key" && res.code === "untested") {
        // Offer "store anyway": re-open the key form in force mode (the key was cleared, by design).
        epForm[name] = { mode: "key", kind: "set_key", force: true };
        mpRenderEndpoints(true);
        epSetStatus(name, "err", `Not stored (${res.code}): ${EP_CODES.untested}`);
      }
    });
    mpRenderEndpoints(true);
  });
  return form;
}
function epEditForm(name, p) {
  const form = el("form", "ep-form");
  const mk = (label, val, type) => {
    const l = el("label", null, label);
    const i = el("input", "ep-input");
    i.type = type || "text"; i.spellcheck = false; i.autocomplete = "off";
    i.value = val == null ? "" : String(val);
    i.dataset.f = label;
    l.appendChild(i); form.appendChild(l);
    return i;
  };
  const url = mk("base URL", p.base_url), def = mk("default model", p.default), sm = mk("small model", p.small),
        mj = mk("max jobs", p.max_jobs, "number");
  const enL = el("label", "ep-check");
  const en = el("input"); en.type = "checkbox"; en.checked = p.enabled !== false;
  enL.appendChild(en); enL.appendChild(el("span", null, "enabled")); form.appendChild(enL);
  const actions = el("div", "ep-actions-row");
  const save = el("button", "pill-btn mp-btn", "Save endpoint"); save.type = "submit";
  actions.appendChild(save);
  actions.appendChild(mpBtn("Cancel", "Close without saving", () => { delete epForm[name]; mpRenderEndpoints(true); }));
  form.appendChild(actions);
  form.addEventListener("submit", ev => {
    ev.preventDefault();
    const provider = { url: url.value.trim(), default: def.value.trim(), small: sm.value.trim(), enabled: en.checked };
    if (mj.value.trim() !== "") provider.max_jobs = Number(mj.value.trim());
    delete epForm[name];
    epSend(name, { op: "edit", name, provider });
    mpRenderEndpoints(true);
  });
  return form;
}
function epCard(p) {
  const name = String(p.name || "");
  const card = el("article", "ep-card");
  card.id = "ep-card-" + name;
  const h = el("h3");
  h.appendChild(el("span", "mono", name));
  if (p.preset) h.appendChild(el("span", "muted", p.preset));
  if (p.host_state === "pending") h.appendChild(el("span", "ep-badge is-pending", "host pending"));
  else if (p.host_state === "approved") h.appendChild(el("span", "ep-badge is-approved", "host approved"));
  else if (p.host_state === "not_allowed") h.appendChild(el("span", "ep-badge is-pending", "host not allowed"));
  if (p.enabled === false) h.appendChild(el("span", "ep-badge is-off", "disabled"));
  if (p.source === "config") h.appendChild(el("span", "ep-badge is-off", "root config only"));
  card.appendChild(h);
  const facts = el("div", "ep-facts");
  card.appendChild(facts);
  epFact(facts, "URL", p.base_url || "–");
  epFact(facts, "host", `${p.host || "–"} (${p.host_state || "?"})`);
  epFact(facts, "wire → harness", `${p.wire || "anthropic"} → ${p.harness || "claude"}`);
  const k = p.key || {};
  if (k.set) {
    epFact(facts, "key", `set${k.last4 ? " …" + k.last4 : ""} · test ${k.test || "untested"}${k.updated_at ? ` · updated ${rel(k.updated_at)}` : ""}`,
      k.updated_at ? `updated ${dateClock(k.updated_at)}` : "set before the registry knew it (migrate)");
    if (k.drift) epFact(facts, "key in sbx", k.drift);
    if (typeof k.limit_usd === "number") epFact(facts, "key limit/usage", `$${k.limit_usd} limit, $${k.usage_usd ?? "?"} used`);
  } else epFact(facts, "key", "none");
  epFact(facts, "network", p.net && p.net.allowed === true ? "allowed" : "not allowed");
  if (p.catalog) {
    epFact(facts, "models", `${p.catalog.count ?? "–"} live${p.catalog.error === "truncated" ? " (truncated)" : ""}`);
    if (p.catalog.fetched_at) { const s = el("span", "ep-fact"); s.appendChild(el("span", "muted", "catalog fetched ")); s.appendChild(relCell(p.catalog.fetched_at)); facts.appendChild(s); }
    if (p.catalog.error && p.catalog.error !== "truncated") epFact(facts, "catalog error", String(p.catalog.error));
  }
  if (p.prices) epFact(facts, "prices", p.prices === "auto" ? "catalog (auto)" : "config");
  if (p.max_jobs != null) epFact(facts, "cap", `max ${p.max_jobs} jobs`);
  if (p.default) epFact(facts, "default", p.default);
  card.appendChild(epStatusEl(name));
  const writable = epCanWrite() && p.source === "registry";
  const acts = el("div", "ep-actions");
  const showModels = mpBtn("Show models", `Show the provider:${name} target below`, () => {
    mpSelectTarget(`provider:${name}`, false);
    const b = $("mp-body"); if (b) b.scrollIntoView({ block: "start" });
  });
  acts.appendChild(showModels);
  if (writable) {
    const open = (mode, kind, extra) => () => { epForm[name] = Object.assign({ mode, kind }, extra || {}); mpRenderEndpoints(true); };
    acts.appendChild(mpBtn(k.set ? "Rotate key" : "Set key", `Store a new API key for ${name}`, open("key", "set_key")));
    acts.appendChild(mpBtn("Test", `Test a key for ${name} without storing it`, open("key", "test")));
    if (p.discovery && p.discovery.mode && p.discovery.mode !== "none") {
      acts.appendChild(mpBtn("Refresh models", `Refetch the model catalog of ${name}`,
        p.discovery.mode === "key" ? open("key", "refresh") : () => epSend(name, { op: "refresh", name })));
    }
    if (p.host_state === "pending") {
      acts.appendChild(mpBtn("Approve host", `Allow every sandbox to reach ${p.host || name}`, () => {
        epForm[name] = { mode: "confirm", kind: "approve_host", want: p.host || "" };
        mpRenderEndpoints(true);
      }));
    }
    acts.appendChild(mpBtn("Edit", `Edit ${name}`, open("edit")));
    if (k.set) acts.appendChild(mpBtn("Remove key", `Remove the key of ${name}`, () => {
      epForm[name] = { mode: "confirm", kind: "rm_key", want: name }; mpRenderEndpoints(true);
    }));
    acts.appendChild(mpBtn("Delete", `Delete endpoint ${name} (its policy entries stay)`, () => {
      epForm[name] = { mode: "confirm", kind: "rm", want: name }; mpRenderEndpoints(true);
    }));
  }
  card.appendChild(acts);
  const f = epForm[name];
  if (writable && f) {
    if (f.mode === "key") card.appendChild(epKeyForm(name, p));
    else if (f.mode === "edit") card.appendChild(epEditForm(name, p));
    else if (f.mode === "confirm") {
      const label = f.kind === "approve_host" ? `Approve ${p.host} for every sandbox? ` : f.kind === "rm" ? `Delete ${name}? Its policy entries stay. ` : `Remove the key of ${name}? `;
      const btnLabel = f.kind === "approve_host" ? "Approve host" : f.kind === "rm" ? "Delete endpoint" : "Remove key";
      card.appendChild(epConfirmRow(name, label, f.kind === "approve_host" ? (p.host || "") : name, btnLabel, v => {
        const payload = { op: f.kind, name };
        if (f.kind === "approve_host") payload.confirm = v;
        epSend(name, payload);
      }));
    }
  }
  if (p.source === "config" && !writable)
    card.appendChild(el("p", "ep-note muted", "Defined in the root config only: run 'agentctl provider migrate' on the server to manage it in the registry (then its key can be set here)."));
  return card;
}
function epSubCard(key, label, cli, facts) {
  const card = el("article", "ep-card");
  const h = el("h3");
  h.appendChild(el("span", null, label));
  card.appendChild(h);
  const f = el("div", "ep-facts");
  facts.forEach(([l2, v]) => epFact(f, l2, v));
  card.appendChild(f);
  card.appendChild(el("p", "ep-note muted mono", cli));
  return card;
}
function epTargets() {
  const ts = (snap && snap.models && Array.isArray(snap.models.targets)) ? snap.models.targets : [];
  const find = k2 => ts.find(t => t && t.key === k2) || null;
  return { claude: find("claude"), agy: find("agy"), codex: find("codex"), vibe: find("vibe") };
}
function epAddForm() {
  const wrap = el("div", "ep-add");
  wrap.appendChild(el("h3", null, "Add endpoint"));
  if (!epCanWrite()) return wrap;
  const form = el("form", "ep-form ep-form-add");
  const presetL = el("label", "ep-f-preset", "preset");
  const preset = el("select", "ep-input");
  Object.keys(EP_PRESETS).forEach(k2 => { const o = el("option", null, k2 === "custom" ? "Custom" : k2); o.value = k2; preset.appendChild(o); });
  presetL.appendChild(preset); form.appendChild(presetL);
  const wireL = el("label", "ep-f-wire", "wire");
  const wire = el("select", "ep-input");
  ((snap.provider_wires_allowed && snap.provider_wires_allowed.length) ? snap.provider_wires_allowed : ["anthropic"]).forEach(w2 => {
    const o = el("option", null, w2); o.value = w2; if (w2 === "anthropic") o.selected = true; wire.appendChild(o);
  });
  wireL.appendChild(wire); form.appendChild(wireL);
  const nameL = el("label", "ep-f-name", "name");
  const name = el("input", "ep-input"); name.type = "text"; name.spellcheck = false; name.autocomplete = "off"; name.maxLength = 32;
  name.placeholder = "e.g. moonshot"; nameL.appendChild(name); form.appendChild(nameL);
  const urlL = el("label", "ep-f-url", "base URL");
  const url = el("input", "ep-input"); url.type = "text"; url.spellcheck = false; url.autocomplete = "off";
  url.value = EP_PRESETS.openrouter; urlL.appendChild(url); form.appendChild(urlL);
  const mjL = el("label", "ep-f-mj", "max jobs");
  const mj = el("input", "ep-input"); mj.type = "number"; mj.min = "0"; mj.placeholder = "preset default"; mjL.appendChild(mj); form.appendChild(mjL);
  const hint = el("span", "ep-hint muted");
  hint.id = "ep-add-hint";
  const save = el("button", "pill-btn mp-btn", "Add endpoint"); save.type = "submit";
  save.title = "Store the endpoint in the registry (no key yet: set one on its card next)";
  const actions = el("div", "ep-actions-row");
  actions.appendChild(save);
  actions.appendChild(hint);
  form.appendChild(actions);
  // Add outcomes land here: a new name has no card for ep-status-<name> to live on, so the
  // form carries its own status element (id ep-status-__add), fed via epSend's statusName.
  form.appendChild(epStatusEl("__add"));
  preset.addEventListener("change", () => { if (preset.value !== "custom") url.value = EP_PRESETS[preset.value]; epAddCheck(); });
  function hostOf(u) { try { return new URL(u).hostname.toLowerCase(); } catch (e) { return ""; } }
  function epAddCheck() {
    const h = hostOf(url.value.trim());
    const allowed = (snap.provider_hosts_allowed || []).includes(h);
    if (!h) { hint.textContent = "Enter an https base URL first."; save.disabled = true; return "bad"; }
    if (allowed) { hint.textContent = `host ${h}: allowed`; save.disabled = false; return "allowed"; }
    if (snap.provider_hosts_dashboard === "approve") {
      hint.textContent = `host ${h} is not in PROVIDER_HOSTS_ALLOWED: the endpoint is stored as pending; approve the host afterwards on its card (type the host to confirm).`;
      save.disabled = false; return "pending";
    }
    hint.textContent = `host ${h} not allowed: add it to PROVIDER_HOSTS_ALLOWED in /etc/agent-pool/config.`;
    save.disabled = true; return "blocked";
  }
  [url, name].forEach(i => i.addEventListener("input", epAddCheck));
  form.addEventListener("submit", ev => {
    ev.preventDefault();
    const nm = name.value.trim();
    if (!/^[a-z0-9_]{1,32}$/.test(nm)) { hint.textContent = "The name must be lowercase letters, digits or underscores (1–32)."; return; }
    const provider = { url: url.value.trim(), wire: wire.value || "anthropic", preset: preset.value };
    if (mj.value.trim() !== "") provider.max_jobs = Number(mj.value.trim());
    epSend(nm, { op: "add", name: nm, provider }, res => {
      if (res.ok) {
        epStatus[nm] = { kind: "ok", text: "Endpoint added: set its key next (same card ↑)." };
        epSetStatus("__add", "ok", "Endpoint added: set its key next (same card ↑).");
      }
      poll();
    }, "__add");
  });
  wrap.appendChild(form);
  epAddCheck();
  return wrap;
}
function mpRenderEndpoints(force) {
  const box = $("mp-endpoints");
  if (!box || !snap) return;
  const T = epTargets();
  const sig = JSON.stringify({
    p: snap.providers || [], r: snap.providers_rev || 0, re: snap.providers_registry_error || null,
    t: [T.claude, T.agy, T.codex, T.vibe].map(t => t ? [t.key, t.enabled, t.list_count || null, t.list_fetched_at || null] : null),
    c: snap.codex || null, vb: snap.vibe || null, s: snap.apdash_secrets === true, w: snap.dashboard_write === true,
    ha: snap.provider_hosts_allowed || [], hd: snap.provider_hosts_dashboard || null,
    wa: snap.provider_wires_allowed || [],
    busy: Object.keys(epForm).sort()
  });
  if (!force && sig === epSig) return;
  epSig = sig;
  const root = el("section", "mp-endpoints");
  root.setAttribute("aria-labelledby", "mp-ep-title");
  const head = el("div", "ep-head");
  const h2 = el("h2", null, "Endpoints");
  h2.id = "mp-ep-title";
  head.appendChild(h2);
  root.appendChild(head);
  if (snap.apdash_secrets !== true)
    root.appendChild(el("p", "ep-note muted", "Read-only: endpoint changes from the dashboard are off (APDASH_SECRETS=off in the root config). The owner manages keys with 'agentctl provider …' on the server."));
  else if (snap.dashboard_write !== true)
    root.appendChild(el("p", "ep-note muted", "Read-only here: the stack's APDASH_WRITE is off, so requests cannot be sent. The owner manages keys with 'agentctl provider …' on the server."));
  if (snap.providers_registry_error)
    root.appendChild(el("p", "ep-note", `The provider registry could not be read (${snap.providers_registry_error}); endpoints are shown as far as known.`));
  const grid = el("div", "ep-grid");
  // Subscription cards (read-only).
  grid.appendChild(epSubCard("claude", "Claude (subscription)", "claude login: 'claude setup-token' (on the host)",
    [["enabled", !T.claude ? "no" : T.claude.enabled !== false ? "yes" : "no"],
     ["list", T.claude && T.claude.list_count != null ? `${T.claude.list_count} models` : "config models"]]));
  // capacity_json nests the harness block under capacity (bin/agentctl capacity_json).
  const agyAuth = snap.capacity && snap.capacity.harnesses && snap.capacity.harnesses.agy && snap.capacity.harnesses.agy.auth;
  grid.appendChild(epSubCard("agy", "agy (Antigravity)", "agentctl agy status",
    [["enabled", T.agy ? "yes" : "no (AGY_ENABLED=off)"],
     ["auth", String(agyAuth || "login")],
     ["list", T.agy && T.agy.list_fetched_at ? `${T.agy.list_count || "?"} models, fetched ${rel(T.agy.list_fetched_at)}` : "not fetched yet"]]));
  const cx = snap.codex || {};
  grid.appendChild(epSubCard("codex", "Codex (ChatGPT subscription)", "agentctl codex status --smoke",
    [["enabled", cx.enabled ? "yes" : "no (CODEX_ENABLED=off)"],
     ["login", String(cx.login || "unknown")], ["credential", String(cx.credential_type || "unknown")],
     ["models", cx.list_fetched_at ? `${cx.models_count || 0}, fetched ${rel(cx.list_fetched_at)}` : "not fetched yet"],
     ["max jobs", String(cx.max_jobs != null ? cx.max_jobs : "–")],
     ["last error", cx.last_error ? `${cx.last_error.code} (${rel(cx.last_error.at)})` : "none"]]));
  // Mistral Vibe (an API key kept in the sbx proxy): read-only like the other harness cards. The key itself
  // is never shown (only whether the `mistral` secret exists).
  const vb = snap.vibe || {};
  grid.appendChild(epSubCard("vibe", "Mistral Vibe (API key)",
    "Vibe API key: chat.mistral.ai/code/extensions › Advanced; store it with: read -rsp \"Vibe key: \" K; echo; [ -n \"$K\" ] && printf '%s' \"$K\" | sbx secret set mistral; unset K (agentctl vibe key-help; agentctl vibe status --smoke)",
    [["enabled", vb.enabled ? "yes" : "no (VIBE_ENABLED=off)"],
     ["key", String(vb.key || "unknown")], ["kit", String(vb.kit || "–")],
     ["vibe", vb.version ? `${vb.version} (checked at every run)` : "the image's own"],
     ["models", vb.list_fetched_at ? `${vb.models_count || 0}, fetched ${rel(vb.list_fetched_at)}` : "not fetched yet"],
     ["max jobs", String(vb.max_jobs ? vb.max_jobs : "no cap")],
     ["last error", vb.last_error ? `${vb.last_error.code} (${rel(vb.last_error.at)})` : "none"]]));
  (snap.providers || []).forEach(p => { if (p && p.name) grid.appendChild(epCard(p)); });
  root.appendChild(grid);
  if (epCanWrite()) root.appendChild(epAddForm());
  else if (snap.apdash_secrets === true) root.appendChild(el("p", "ep-note muted", "Adding an endpoint needs the dashboard Save route (APDASH_WRITE=on in the stack)."));
  box.replaceChildren(root);
  updateRel();
}

// ---------- footer: changes, checks, copy, save ----------
function mpListDiff(a, b) {
  const sa = new Set(a), sb = new Set(b);
  return { add: b.filter(x => !sa.has(x)), del: a.filter(x => !sb.has(x)) };
}
function mpFew(list) { return list.slice(0, 4).join(", ") + (list.length > 4 ? ` +${list.length - 4} more` : ""); }
// Pending changes as lines for the summary and a count (each touched model, reorder, setting or note is one).
function mpDiff(a, b) {
  const lines = [];
  let count = 0;
  if (a.target_order.join("\n") !== b.target_order.join("\n")) { lines.push(`target order: ${b.target_order.join(" > ")}`); count++; }
  b.target_order.forEach(key => {
    const ta = a.targets[key] || { order: [], avoid: [], blocked: [], unlisted: "allow", note: "" }, tb = b.targets[key], parts = [];
    const o = mpListDiff(ta.order, tb.order), av = mpListDiff(ta.avoid, tb.avoid), bl = mpListDiff(ta.blocked, tb.blocked);
    if (o.add.length) parts.push(`allow ${mpFew(o.add)}`);
    if (o.del.length) parts.push(`no longer allowed ${mpFew(o.del)}`);
    const keptA = ta.order.filter(x => tb.order.includes(x)), keptB = tb.order.filter(x => ta.order.includes(x));
    const reordered = keptA.join("\n") !== keptB.join("\n");
    if (reordered) parts.push("new order");
    if (av.add.length) parts.push(`avoid ${mpFew(av.add)}`);
    // A root pin keeps "avoid" whatever the policy says: dropping it there changes nothing.
    const pctx = mpCtx(key), avDel = av.del.filter(x => !mpAvoidPin(pctx, x));
    if (avDel.length) parts.push(`no longer avoid ${mpFew(avDel)}`);
    if (bl.add.length) parts.push(`block ${mpFew(bl.add)}`);
    if (bl.del.length) parts.push(`unblock ${mpFew(bl.del)}`);
    if (ta.unlisted !== tb.unlisted) parts.push(`new models: ${tb.unlisted}`);
    if (ta.note !== tb.note) parts.push("note changed");
    count += new Set([].concat(o.add, o.del, av.add, av.del, bl.add, bl.del)).size + (reordered ? 1 : 0) + (ta.unlisted !== tb.unlisted ? 1 : 0) + (ta.note !== tb.note ? 1 : 0);
    if (parts.length) lines.push({ key, text: parts.join("; ") });
  });
  return { lines, count };
}
function mpValidate(pol) {
  const errs = [];
  Object.entries(pol.targets).forEach(([key, t]) => {
    ["order", "avoid", "blocked"].forEach(f => { if (t[f].length > MP_CAP) errs.push(`${key}: the ${f === "order" ? "allowed" : f} list has ${t[f].length} entries (max ${MP_CAP}).${f === "blocked" ? " Set new models to block instead of blocking each one." : ""}`); });
    if (t.note.length > MP_NOTE_MAX) errs.push(`${key}: the note is longer than ${MP_NOTE_MAX} characters.`);
    // Same rule as agentctl: no control, bidi or zero-width characters.
    // eslint-disable-next-line no-control-regex
    if (/[\u0000-\u001f\u007f-\u009f\u200b-\u200f\u2028-\u202e\u2066-\u2069\ufeff]/.test(t.note)) errs.push(`${key}: the note contains control, bidi or zero-width characters.`);
    const st = mpSnapTarget(key), ctx = mpCtx(key);
    if (st.enabled !== false && t.unlisted === "block" && !t.order.length) errs.push(`${key}: no model would be usable (nothing allowed and new models blocked).`);
    else if (st.enabled !== false && t.unlisted === "block" && t.order.every(n => t.avoid.includes(n))) errs.push(`${key}: no model would be usable (every allowed model is "avoid" and new models are blocked).`);
    const bad = t.order.filter(n => ctx.cfgLocked.has(n));
    if (bad.length) errs.push(`${key}: not allowed by the root config, move back to the left: ${mpFew(bad)}.`);
  });
  return errs;
}
// Allowed entries that a block entry also matches: they stay blocked after saving.
function mpWarnings(pol) {
  const w = [];
  Object.entries(pol.targets).forEach(([key, t]) => {
    t.order.forEach(e => {
      const b = t.blocked.find(x => x !== e && mpMatches(key, x, e));
      if (b) w.push(`${key}: ${e} is in the allowed list, but the block entry ${b} also matches it, so it stays blocked.`);
    });
  });
  const allAvoid = Object.entries(pol.targets).filter(([, t]) => t.unlisted !== "block" && t.order.length && t.order.every(n => t.avoid.includes(n))).map(([k2]) => k2);
  if (allAvoid.length) w.push(`Every allowed model is "avoid" for ${allAvoid.join(", ")}: agents fall back to the config default.`);
  return w;
}
function mpBuildFoot() {
  const foot = $("mp-foot");
  const row = el("div", "mp-foot-row");
  const count = el("span", "mp-pending");
  count.id = "mp-pending";
  count.setAttribute("aria-live", "polite");
  row.appendChild(count);
  const details = mpBtn("Show changes", "Show or hide the list of pending changes", () => { mp.diffOpen = !mp.diffOpen; mpRenderFooter(); }, "mp-link");
  details.setAttribute("aria-expanded", "false");
  details.setAttribute("aria-controls", "mp-foot-dyn");
  row.appendChild(details);
  const act = el("div", "mp-actions");
  const hostLbl = el("label", "mp-host");
  hostLbl.appendChild(el("span", "muted", "ssh host"));
  const host = el("input", "search-input");
  host.type = "text";
  host.id = "mp-host";
  host.spellcheck = false;
  host.autocomplete = "off";
  host.placeholder = "SERVER";
  host.title = "Server name used in the copied apply command";
  try { host.value = localStorage.getItem("ap-ssh-host") || "SERVER"; } catch (e) { host.value = "SERVER"; }
  host.addEventListener("change", () => { try { localStorage.setItem("ap-ssh-host", host.value.trim()); } catch (e) { /* storage blocked */ } });
  hostLbl.appendChild(host);
  act.appendChild(hostLbl);
  const discard = mpBtn("Discard", "Throw the whole draft away and show the server's policy", mpDiscard);
  const copy = mpBtn("Copy apply command", "Copy an ssh command that applies this policy with agentctl", mpCopy);
  const save = mpBtn("Save", "Save this policy on the server now", mpSave, "pill-btn mp-btn mp-save");
  act.appendChild(discard);
  act.appendChild(copy);
  act.appendChild(save);
  row.appendChild(act);
  foot.appendChild(row);
  const dyn = el("div", "mp-foot-dyn");
  dyn.id = "mp-foot-dyn";
  foot.appendChild(dyn);
  mp.foot = { count, details, dyn, discard, copy, save, host };
}
function mpRenderFooter() {
  const ft = mp.foot;
  if (!ft || !mp.base) return;
  const dirty = mpDirty(), pol = mpPolicy(mpCur()), errs = mpValidate(pol);
  const diff = dirty ? mpDiff(mpPolicy(mp.base), pol) : { lines: [], count: 0 };
  ft.count.textContent = dirty ? `${diff.count} pending change${diff.count === 1 ? "" : "s"}`
    : mp.savedRev !== null ? "Saved. Waiting for the next snapshot to show it." : "No pending changes";
  ft.count.classList.toggle("is-dirty", dirty);
  ft.details.hidden = !dirty;
  ft.details.textContent = mp.diffOpen ? "Hide changes" : "Show changes";
  ft.details.setAttribute("aria-expanded", mp.diffOpen ? "true" : "false");
  const f = document.createDocumentFragment();
  if (dirty && mp.diffOpen) {
    const ul = el("ul", "mp-diff");
    diff.lines.forEach(l => {
      const li = el("li");
      if (typeof l === "string") li.textContent = l;
      else {
        const t = mpSnapTarget(l.key);
        const b = el("button", "mp-link mono", t.label || l.key);
        b.type = "button";
        b.title = `Show ${t.label || l.key}`;
        b.addEventListener("click", () => mpSelectTarget(l.key, true));
        li.appendChild(b);
        li.appendChild(document.createTextNode(`: ${l.text}`));
      }
      ul.appendChild(li);
    });
    f.appendChild(ul);
  }
  if (errs.length) {
    const ul = el("ul", "mp-errs");
    errs.forEach(e => ul.appendChild(el("li", "warn", e)));
    f.appendChild(ul);
  }
  if (dirty && mp.conflicts.size) {
    const names = [...mp.conflicts].map(k2 => k2 === "target order" ? "the target order" : (mpSnapTarget(k2).label || k2));
    f.appendChild(el("p", "mp-status warn mp-conflict", `Changed on the server too, check before saving: ${names.join(", ")}. Your version is kept there.`));
  }
  if (dirty) mpWarnings(pol).forEach(w => f.appendChild(el("p", "mp-status info", w)));
  if (mp.status) f.appendChild(el("p", `mp-status ${mp.status.kind}`, mp.status.text));
  if (mp.cmd) {
    const ta = el("textarea", "mp-cmd");
    ta.readOnly = true;
    ta.rows = 8;
    ta.value = mp.cmd;
    ta.setAttribute("aria-label", "Apply command");
    ta.addEventListener("focus", () => ta.select());
    f.appendChild(ta);
  }
  ft.dyn.replaceChildren(f);
  ft.dyn.hidden = !ft.dyn.firstChild;
  ft.discard.disabled = mp.busy || (!dirty && !mp.draft);
  ft.copy.disabled = mp.busy || errs.length > 0;
  ft.save.hidden = !(snap && snap.dashboard_write === true);
  ft.save.disabled = mp.busy || !dirty || errs.length > 0;
  ft.save.textContent = mp.busy ? "Saving…" : "Save";
  if (mp.view) {
    mp.view.reset.disabled = mp.busy || !mpTargetDirty(mp.view.key);
    mp.view.note.readOnly = mpFrozen();
  }
  const body = $("mp-body");
  if (body) { body.classList.toggle("is-frozen", mpFrozen()); body.setAttribute("aria-busy", mpFrozen() ? "true" : "false"); }
}
function mpDiscard() {
  if (mp.busy) return;
  const nb = mpServerBase();
  if (nb && (!mp.base || nb.rev >= mp.base.rev)) mp.base = nb;
  mpDropDraft();
  mp.status = null;
  mp.cmd = "";
  mpRender();
}
function mpCommand() {
  const h = mp.foot ? mp.foot.host.value.trim() : "";
  const host = MP_HOST_RE.test(h) ? h : "SERVER";
  const json = JSON.stringify(mpPolicy(mpCur()), null, 2);
  return `ssh ${host} sudo -u agentpool /opt/agent-pool/bin/agentctl models set --stdin --base-rev ${mp.base.rev} <<'EOF'\n${json}\nEOF\n`;
}
async function mpCopy() {
  const cmd = mpCommand();
  try {
    await navigator.clipboard.writeText(cmd);
    mp.cmd = "";
    mp.status = { kind: "ok", text: "Apply command copied. Paste it into a terminal (replace SERVER with your server's ssh name first)." };
  } catch (e) {
    mp.cmd = cmd;
    mp.status = { kind: "info", text: "The clipboard is not available here: copy the command from the box below." };
  }
  mpRenderFooter();
}
function mpRequestId() {
  const b = new Uint8Array(16);
  crypto.getRandomValues(b);
  return Array.from(b, x => x.toString(16).padStart(2, "0")).join("");
}
function mpSleep(ms) { return new Promise(r => setTimeout(r, ms)); }
async function mpSave() {
  if (mp.busy || !mpDirty()) return;
  const policy = mpPolicy(mpCur());
  if (mpValidate(policy).length) return;
  const rid = mpRequestId();
  mp.busy = true;
  mp.cmd = "";
  mp.status = { kind: "info", text: "Sending…" };
  mpRenderFooter();
  // Snapshots that arrive while the request is open are looked at only now (see mpOnSnapshot).
  const done = (kind, text) => { mp.busy = false; mp.status = { kind, text }; mpOnSnapshot(); };
  let r;
  try {
    r = await fetch("api/model-policy", {
      method: "PUT",
      cache: "no-store",
      headers: { "Content-Type": "application/json", "X-Apdash-Write": "1" },
      body: JSON.stringify({ request_id: rid, base_rev: mp.base.rev, policy })
    });
  } catch (e) { return done("err", `Couldn't send the policy (${e.message || "no answer"}).`); }
  if (r.status === 403) return done("err", "Saving is disabled on this server or you are not authorized (HTTP 403). Use \"Copy apply command\" instead.");
  if (!r.ok) return done("err", `The server refused the request (HTTP ${r.status}).`);
  mp.status = { kind: "info", text: "Sent. Waiting for the server to apply it…" };
  mpRenderFooter();
  const t0 = Date.now();
  while (Date.now() - t0 < MP_WAIT_MS) {
    await mpSleep(MP_POLL_MS);
    let res = null;
    try {
      const q = await fetch("api/policy-result.json", { cache: "no-store" });
      if (q.ok) res = await q.json();
    } catch (e) { res = null; }
    if (!res || res.request_id !== rid) continue;
    mpNoteCurrent(res.current);
    if (res.ok) {
      // What was sent is the server's policy now: it becomes the base right away, so the page is
      // clean (no "unsaved changes"), and further edits are a new draft on top of that rev.
      const rev = Number(res.rev) || 0;
      if (rev) {
        const cur = mpValidCur(res.current);
        mp.base = cur && cur.rev === rev ? mpFromCurrent(cur)
          : mpFromSnap({ rev, target_order: policy.target_order, targets: policy.target_order.map(k2 => Object.assign({ key: k2 }, policy.targets[k2])) });
        mpDropDraft();
        mp.savedRev = rev;
      }
      // done() also checks the current snapshot: it may already show the new rev.
      done("ok", `Saved as policy rev ${res.rev}.`);
      poll();
    } else if (/stale base rev/.test(String(res.error || "")) && mpValidCur(res.current) && res.current.rev > mp.base.rev) {
      // Someone (or an earlier Save of ours the page hadn't seen yet) changed the policy: done()
      // rebases the draft onto the server's current policy, then it can be saved again.
      done("info", `Not saved yet: the policy changed on the server meanwhile (now rev ${res.current.rev}). Your changes were re-applied on top of it: check them and Save again.`);
      // The rebase may leave nothing to save (the server made the same change): say so instead.
      if (!mpDirty()) {
        mp.status = { kind: "ok", text: `The server already has these changes (rev ${mp.base ? mp.base.rev : res.current.rev}); nothing left to save.` };
        mpRenderFooter();
      }
    } else done("err", `The server did not apply the policy: ${res.error || "unknown error"}`);
    return;
  }
  done("err", "No answer from the server after 60 s. Check 'agentctl models log' on the server; your draft is kept.");
}
function mpOnSnapshot() {
  const nb = mpServerBase();
  if (!nb) {
    if (!mp.draft) mp.base = null;
    mpRender();
    return;
  }
  // During a Save a new rev is most likely our own: decide when the result is in (done() calls this).
  if (mp.busy) { mpRender(); return; }
  // "Saved, waiting for the snapshot" until the snapshot itself shows that rev (or a newer one).
  if (mp.savedRev !== null && (Number(snap.models.rev) || 0) >= mp.savedRev) mp.savedRev = null;
  mpTakeBase(nb);
  mpRender();
}

// ---------- header, polling ----------
function renderHeader() {
  const s = snap, age = nowS() - s.generated_at;
  const pill = $("health-pill");
  const isStale = age > STALE_S || Boolean(fetchErr) || Boolean(s.stale);
  pill.className = "health-pill " + (isStale ? "is-stale" : "is-live");
  pill.textContent = fetchErr ? "unreachable" : isStale ? "stale" : "live";
  $("updated").textContent = `Updated ${clock(s.generated_at)} (${rel(s.generated_at)})`;
  const stale = $("stale");
  const msg = age <= STALE_S && !fetchErr ? "" : `No new data since ${clock(s.generated_at)}. ` + (
    fetchErr ? `Couldn't load snapshot (${fetchErr}). Check that agent-pool-dash is running.`
    : s.stale ? `Collector couldn't read the pool${s.last_error ? ` (${s.last_error})` : ""}.`
    : "The collector may have stopped (check agent-pool-dash.service).");
  if (stale.dataset.msg !== msg) {
    stale.dataset.msg = msg;
    stale.replaceChildren();
    if (msg) stale.appendChild(el("p", null, msg));
    stale.hidden = !msg;
  }
}
// The result of the last policy write (any writer). 404 = none yet; errors are ignored.
async function fetchResult() {
  try {
    const q = await fetch("api/policy-result.json", { cache: "no-store" });
    if (q.ok) mpNoteCurrent((await q.json()).current);
  } catch (e) { /* no result file: the snapshot alone decides */ }
}
async function poll() {
  try {
    const [r] = await Promise.all([fetch("api/snapshot.json", { cache: "no-store" }), fetchResult()]);
    if (!r.ok) throw new Error(`HTTP ${r.status}`);
    const d = Date.parse(r.headers.get("Date") || "");
    if (!Number.isNaN(d)) skew = (d - Date.now()) / 1000;
    snap = await r.json();
    fetchErr = "";
    renderHeader();
    // Re-render only when the policy data changed; an open draft is rebased, never dropped (see mpOnSnapshot).
    const k2 = JSON.stringify([snap.models, snap.providers, snap.providers_rev, snap.providers_registry_error,
      snap.provider_hosts_allowed, snap.provider_hosts_dashboard, snap.provider_wires_allowed, snap.apdash_secrets, snap.codex, snap.vibe,
      snap.dashboard_write, mp.serverCur ? mp.serverCur.rev : 0]);
    if (k2 !== modelsKey) { modelsKey = k2; mpOnSnapshot(); } else updateRel();
  } catch (e) {
    fetchErr = e.message || "no answer";
    if (snap) renderHeader();
    else $("updated").textContent = `Couldn't load snapshot (${fetchErr}). Is agent-pool-dash running?`;
  }
}

// ---------- theme & start ----------
const THEMES = ["auto", "dark", "light"];
const themeBtn = $("theme");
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

try { mp.key = decodeURIComponent(location.hash.slice(1)) || null; } catch (e) { mp.key = null; }
window.addEventListener("hashchange", () => {
  let k2 = null;
  try { k2 = decodeURIComponent(location.hash.slice(1)); } catch (e) { return; }
  if (k2 && k2 !== mp.key && mp.base && mpCur().targets[k2]) mpSelectTarget(k2, false);
});
// Leaving the page (e.g. back to the dashboard) would lose the draft: let the browser ask first.
window.addEventListener("beforeunload", ev => { if (mpDirty()) { ev.preventDefault(); ev.returnValue = ""; } });

mpBuildFoot();
poll();
setInterval(poll, POLL_MS);
