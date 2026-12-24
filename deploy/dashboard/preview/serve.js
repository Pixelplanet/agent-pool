#!/usr/bin/env node
// Local preview of the dashboard, without the server: serves ../www and a made-up snapshot at
// /api/snapshot.json whose times move with the clock. Needs only Node, no packages.
//
//   node deploy/dashboard/preview/serve.js [--port 8091] [--freeze] [--empty]
//
//   --freeze  the snapshot stops updating when the preview starts (to see the "no new data" banner)
//   --empty   an idle pool: no jobs, no chains
//   --no-write  dashboard_write false (no Save button in the Models section)
//   --no-secrets  apdash_secrets false (the Endpoints panel is read-only)
//   --snap-lag S  the snapshot shows the policy as it was S seconds ago (default 20, like a busy
//               server whose collector needs a while per snapshot; 0 = always current)
//
// The preview also answers PUT /api/model-policy and GET /api/policy-result.json like the server's
// opt-in write path, so Save can be tried locally. The policy lives in memory only. Like agentctl,
// every write (and a refused request) puts the server's policy into the result's "current".
//
// Preview only: GET /api/_preview/server-change?target=KEY&what=note|order|target-order changes the
// policy "on the server" (a new rev by cli, as if someone ran agentctl models set), to try how an
// open draft is rebased.
//
// This directory is not mounted into the dashboard container; it is never served in production.
"use strict";
const http = require("http");
const fs = require("fs");
const path = require("path");

const args = process.argv.slice(2);
const port = Number(args[args.indexOf("--port") + 1]) || 8091;
const freeze = args.includes("--freeze"), empty = args.includes("--empty"), noWrite = args.includes("--no-write");
const noSecrets = args.includes("--no-secrets");
const snapLag = args.includes("--snap-lag") ? Math.max(0, Number(args[args.indexOf("--snap-lag") + 1]) || 0) : 20;
const WWW = path.join(__dirname, "..", "www");
const T0 = Math.floor(Date.now() / 1000);
const SIZES = { review: [1, 2], small: [2, 4], medium: [4, 8], large: [6, 14], huge: [12, 24] };
const REPO = "example-org/webapp";

function summarize(arr) {
  const rdur = j => {
    const rl = j.run_log || [];
    if (rl.length) return rl.reduce((s, r) => s + ((r.started_at && r.finished_at && r.finished_at > r.started_at) ? r.finished_at - r.started_at : 0), 0);
    return (j.started_at && j.finished_at && j.finished_at > j.started_at) ? j.finished_at - j.started_at : 0;
  };
  return {
    jobs: arr.length,
    done: arr.filter(j => j.status === "done").length,
    failed: arr.filter(j => j.status === "failed").length,
    timed_out: arr.filter(j => j.status === "timed_out").length,
    unfinished: arr.filter(j => j.status === "unfinished").length,
    other: arr.filter(j => !["done", "failed", "timed_out", "unfinished"].includes(j.status)).length,
    runs: arr.reduce((s, j) => s + (j.runs || 0), 0),
    run_s: arr.reduce((s, j) => s + rdur(j), 0),
    input_tokens: arr.reduce((s, j) => s + ((j.tokens_total && j.tokens_total.input) || 0), 0),
    output_tokens: arr.reduce((s, j) => s + ((j.tokens_total && j.tokens_total.output) || 0), 0),
    cache_read_tokens: arr.reduce((s, j) => s + ((j.tokens_total && j.tokens_total.cache_read) || 0), 0),
    cost_usd: Math.round(arr.reduce((s, j) => s + (j.cost_usd || 0), 0) * 10000) / 10000
  };
}

// ---------- model policy sample (Models section) ----------
const AGY_LIVE = [
  "gemini-4-neon-low", "gemini-4-neon-medium", "gemini-4-neon-high", "gemini-4-neon-xhigh",
  "gemini-4-hydrogen-low", "gemini-4-hydrogen-medium", "gemini-4-hydrogen-high",
  "gemini-4-carbon-medium", "gemini-4-carbon-high", "gemini-4-carbon-xhigh",
  "gemini-pro-orchestrator", "gemini-pro-orchestrator-high",
  "claude-sonnet-5-5-low", "claude-sonnet-5-5-medium", "claude-sonnet-5-5-high",
  "claude-opus-5-5-medium", "claude-opus-5-5-high",
  "gemini-4-flash-lite", "gemini-4-flash", "gpt-oss-120b-medium"
];
// About 600 made-up OpenRouter ids, to show that the lists stay fast and the filters help.
const OPENROUTER = (() => {
  const vendors = { acme: ["atlas", "beacon", "comet"], nimbus: ["cirrus", "stratus"], orbit: ["lumen", "vega", "rigel"],
    quill: ["ink", "nib"], tensorworks: ["tw", "tw-coder"], zephyr: ["breeze", "gale"], meridian: ["noon", "dusk"], fable: ["myth", "saga"] };
  const sizes = ["mini", "small", "medium", "large", "xl"];
  const tags = ["", "-instruct", "-chat", "-coder", "-vision", ":free", "-preview", "-long", "-fast"];
  const out = [];
  Object.entries(vendors).forEach(([v, fams]) => fams.forEach(f => [3, 4].forEach(g => sizes.forEach(sz => tags.forEach(t => {
    if (out.length < 600 && (g + sz.length + t.length + f.length) % 3 !== 0) out.push(`${v}/${f}-${g}-${sz}${t}`);
  })))));
  let i = 0;
  while (out.length < 600) out.push(`community/model-${String(++i).padStart(3, "0")}`);
  return out;
})();
const MODEL_TARGETS = {
  claude: { label: "Claude", start: "", catalog: ["sonnet", "haiku", "opus"].map(n => ({ name: n, source: "alias" })), locked: [], fallback: "sonnet" },
  agy: { label: "Antigravity (agy)", start: "--harness agy", catalog: AGY_LIVE.map(n => ({ name: n, source: "live" })),
    locked: [{ name: "gpt-oss-120b-medium", reason: "not in AGY_MODELS (root config)" }], fallback: "gemini-4-neon-medium" },
  vibe: { label: "Mistral Vibe (API key)", start: "--harness vibe",
    catalog: [{ name: "mistral-5-flash", source: "config" }, { name: "mistral-5-nano", source: "config" }, { name: "devstral-latest", source: "live" }],
    list: { at: T0 - 2 * 3600, n: 3, error: null },
    locked: [{ name: "devstral-latest", reason: "not in VIBE_MODELS (root config)" }], fallback: "mistral-5-flash" },
  "provider:deepseek": { label: "DeepSeek", start: "--provider deepseek",
    catalog: ["deepseek-flash", "deepseek-flash[1m]", "deepseek-v4-pro", "deepseek-v4-pro[1m]"].map(n => ({ name: n, source: "config" })),
    locked: [], fallback: "deepseek-flash" },
  "provider:openrouter": { label: "OpenRouter (sample)", start: "--provider openrouter", catalog: OPENROUTER.map((n, i) => Object.assign({ name: n, source: "live" },
      n.endsWith(":free") ? { free: true } : { prices: { in: (i % 17 + 1) / 4, out: (i % 17 + 1) * 1.25, cr: (i % 17 + 1) / 40 } }, i % 11 === 0 ? { tiered: true } : {})),
    list: { at: T0 - 5 * 3600, n: 600, error: "truncated" },
    locked: [{ name: OPENROUTER[599], reason: "not in PROVIDER_openrouter_MODELS (root config)" }], fallback: OPENROUTER[12] }
};
const MODEL_PINS = { avoid: ["claude:opus"], block: ["provider:deepseek:deepseek-v4-pro*"] };
let policy = {
  schema: 1, rev: 1, updated_at: new Date((T0 - 86400) * 1000).toISOString(), updated_by: "cli",
  target_order: ["claude", "agy", "vibe", "provider:deepseek", "provider:openrouter"],
  targets: {
    claude: { order: ["sonnet", "haiku", "opus"], avoid: ["opus"], blocked: [], unlisted: "allow", note: "opus only when really needed; say why" },
    agy: { order: ["gemini-4-neon-medium", "gemini-4-neon-high", "gemini-4-neon-low", "gemini-4-hydrogen-*", "gemini-4-neon-xhigh",
      "gemini-pro-orchestrator*", "claude-sonnet-5-5-*", "gemini-4-carbon-*", "claude-opus-5-5-*"],
    avoid: ["gemini-4-carbon-*", "claude-opus-5-5-*"], blocked: [], unlisted: "allow",
    note: "Example note: default family first; the avoided family only when really needed" },
    vibe: { order: ["mistral-5-flash", "mistral-5-nano"], avoid: [], blocked: [], unlisted: "allow", note: "" },
    "provider:deepseek": { order: ["deepseek-flash", "deepseek-flash[1m]"], avoid: [], blocked: ["deepseek-v4-pro", "deepseek-v4-pro[1m]"],
      unlisted: "block", note: "flash only: pro is worse and pricier" },
    "provider:openrouter": { order: [OPENROUTER[12], OPENROUTER[140], OPENROUTER[77]], avoid: [OPENROUTER[140]],
      blocked: [], unlisted: "block", note: "" }
  }
};
let policyResult = null;
// Every revision with the time it was written: the snapshot shows the newest one older than snapLag.
const policyHist = [{ at: 0, p: policy }];
function setPolicy(p) { policy = p; policyHist.push({ at: Date.now(), p }); }
function snapPolicy() {
  const cut = Date.now() - snapLag * 1000;
  let p = policyHist[0].p;
  policyHist.forEach(h => { if (h.at <= cut) p = h.p; });
  return p;
}
function currentPolicy() {
  return { rev: policy.rev, updated_at: policy.updated_at, updated_by: policy.updated_by,
    policy: { schema: 1, target_order: policy.target_order, targets: policy.targets } };
}
function writeResult(rid, ok, rev, error) {
  policyResult = { request_id: rid || null, ok, rev: ok ? rev : null, error: ok ? null : error, at: Math.floor(Date.now() / 1000), current: currentPolicy() };
}
// Preview only: a change made "on the server" by someone else.
function serverChange(target, what) {
  const p = JSON.parse(JSON.stringify(policy));
  const key = p.targets[target] ? target : p.target_order[0];
  const t = p.targets[key];
  if (what === "order") t.order = t.order.slice().reverse();
  else if (what === "target-order") p.target_order = p.target_order.slice(1).concat(p.target_order.slice(0, 1));
  else t.note = `changed on the server at ${new Date().toLocaleTimeString()}`;
  setPolicy(Object.assign(p, { rev: policy.rev + 1, updated_at: new Date().toISOString(), updated_by: "cli" }));
  // Like agentctl's CLI writes: the last dashboard request's outcome stays, "current" and "at" change.
  if (policyResult && typeof policyResult.request_id === "string")
    policyResult = Object.assign({}, policyResult, { at: Math.floor(Date.now() / 1000), current: currentPolicy() });
  else writeResult(null, true, policy.rev, null);
  return { rev: policy.rev, target: key, what: what || "note" };
}
const FAMILIES = ["opus", "sonnet", "haiku"];
const family = n => FAMILIES.find(f => n.includes(f)) || null;
// Same as agentctl: case-insensitive; a claude entry that is exactly a family word matches the family.
function entryMatch(key, entry, name) {
  const e = entry.toLowerCase(), n = name.toLowerCase();
  if (e.endsWith("*")) return n.startsWith(e.slice(0, -1));
  return e === n || (key === "claude" && FAMILIES.includes(e) && family(n) === e);
}
function modelsSection(policy) {
  const keys = policy.target_order.filter(k => MODEL_TARGETS[k]);
  const targets = keys.map(key => {
    const c = MODEL_TARGETS[key], p = policy.targets[key] || { order: [], avoid: [], blocked: [], unlisted: "block", note: "" };
    const pins = kind => MODEL_PINS[kind].filter(x => x.startsWith(key + ":")).map(x => x.slice(key.length + 1));
    const any = (list, n) => list.some(e => entryMatch(key, e, n));
    const st = n => {
      if (c.locked.some(l => l.name === n)) return { state: "notallowed", rank: null };
      if (any(pins("block"), n) || any(p.blocked, n)) return { state: "blocked", rank: null };
      const r = p.order.findIndex(e => entryMatch(key, e, n));
      if (any(pins("avoid"), n) || any(p.avoid, n)) return { state: "avoid", rank: r < 0 ? null : r + 1 };
      if (r >= 0) return { state: "ok", rank: r + 1 };
      return { state: p.unlisted === "allow" ? "ok" : "blocked", rank: null };
    };
    const models = c.catalog.map(m => Object.assign({ name: m.name }, st(m.name)));
    const def = (p.order.map(e => e.endsWith("*") ? (c.catalog.find(m => m.name.startsWith(e.slice(0, -1))) || {}).name : e)
      .find(n => n && st(n).state === "ok")) || c.fallback;
    // locked as agentctl builds it: root config first, then pins (entries and the catalog names they match).
    const rpb = "pinned block (MODEL_PINNED_BLOCK, root config)", rpa = "pinned avoid (MODEL_PINNED_AVOID, root config)";
    const locked = [];
    const lock = (name, reason, kind) => { if (!locked.some(l => l.name === name)) locked.push({ name, reason, kind }); };
    c.locked.forEach(l => lock(l.name, l.reason, "config"));
    pins("block").forEach(e => lock(e, rpb, "pin_block"));
    pins("avoid").forEach(e => lock(e, rpa, "pin_avoid"));
    c.catalog.forEach(m => {
      if (any(pins("block"), m.name)) lock(m.name, rpb, "pin_block");
      else if (any(pins("avoid"), m.name)) lock(m.name, rpa, "pin_avoid");
    });
    const list = c.list ? { list_fetched_at: c.list.at, list_count: c.list.n, list_error: c.list.error } : {};
    return Object.assign({ key, label: c.label, enabled: true, start: c.start, default: def, unlisted: p.unlisted, note: p.note,
      order: p.order, avoid: p.avoid, blocked: p.blocked, allowlist: key !== "claude", catalog: c.catalog,
      locked: locked.sort((a, b) => a.name.localeCompare(b.name)), models }, list);
  });
  return { enabled: true, rev: policy.rev, updated_at: policy.updated_at, updated_by: policy.updated_by, policy_error: null,
    agy_list_fetched_at: T0 - 3 * 3600, vibe_list_fetched_at: T0 - 2 * 3600, pins: MODEL_PINS, target_order: policy.target_order, targets };
}
// Stands in for "agentctl models apply-inbox": checks the base rev and stores the policy.
function applyPolicyRequest(body) {
  let req;
  try { req = JSON.parse(body); } catch (e) { return { ok: false, error: "request is not valid JSON" }; }
  const pol = req && req.policy;
  if (!pol || pol.schema !== 1 || !Array.isArray(pol.target_order) || typeof pol.targets !== "object") return { ok: false, error: "policy has the wrong shape", rid: req && req.request_id };
  if (req.base_rev !== policy.rev) return { ok: false, error: `stale base revision ${req.base_rev} (the policy is at rev ${policy.rev} now): reload it and try again`, rid: req.request_id };
  for (const [k, t] of Object.entries(pol.targets)) {
    if (!MODEL_TARGETS[k]) return { ok: false, error: `unknown target ${k}`, rid: req.request_id };
    if ([t.order, t.avoid, t.blocked].some(l => !Array.isArray(l) || l.length > 200)) return { ok: false, error: `${k}: lists must be arrays of at most 200 entries`, rid: req.request_id };
    if (typeof t.note !== "string" || t.note.length > 200) return { ok: false, error: `${k}: note too long`, rid: req.request_id };
  }
  setPolicy(Object.assign({}, pol, { rev: policy.rev + 1, updated_at: new Date().toISOString(), updated_by: "dashboard" }));
  return { ok: true, rev: policy.rev, rid: req.request_id };
}

// ---------- endpoints sample (Endpoints panel; shapes follow agentctl's provider_entry_json) ----------
// No key material anywhere: only a made-up last4, like the real snapshot.
let endpointsRev = 3;
let endpoints = [
  { name: "deepseek", source: "registry", usable: true, enabled: true, preset: "deepseek", wire: "anthropic", harness: "claude",
    base_url: "https://api.deepseek.com/anthropic", host: "api.deepseek.com", host_state: "allowed",
    default: "deepseek-flash[1m]", small: "deepseek-flash", prices: null, max_jobs: 4, models: null,
    discovery: { mode: "key", url: "https://api.deepseek.com/models", shape: "openai" }, catalog: null,
    key: { set: true, last4: "ab12", updated_at: new Date((T0 - 3 * 86400) * 1000).toISOString(), test: "ok", tested_at: null, note: null, drift: null, limit_usd: null, usage_usd: null },
    net: { allowed: true }, also_in_config: false },
  { name: "openrouter", source: "registry", usable: true, enabled: true, preset: "openrouter", wire: "anthropic", harness: "claude",
    base_url: "https://openrouter.ai/api", host: "openrouter.ai", host_state: "allowed",
    default: "anthropic/claude-sonnet-5.5", small: "anthropic/claude-haiku-5.5", prices: "auto", max_jobs: 2, models: null,
    discovery: { mode: "public", url: "https://openrouter.ai/api/v1/models?supported_parameters=tools", shape: "openrouter" },
    catalog: { count: 312, fetched_at: T0 - 5 * 3600, error: null },
    key: { set: true, last4: "9f8e", updated_at: new Date((T0 - 86400) * 1000).toISOString(), test: "ok", tested_at: null, note: null, drift: null, limit_usd: 50, usage_usd: 3.2 },
    net: { allowed: true }, also_in_config: false },
  { name: "shiny-new-vendor", source: "registry", usable: false, enabled: true, preset: "custom", wire: "anthropic", harness: "claude",
    base_url: "https://api.shiny.example/v1", host: "api.shiny.example", host_state: "pending",
    default: null, small: null, prices: null, max_jobs: 2, models: null,
    discovery: { mode: "none", url: null, shape: null }, catalog: null,
    key: { set: false, last4: null, updated_at: null, test: "untested", tested_at: null, note: null, drift: null, limit_usd: null, usage_usd: null },
    net: { allowed: false }, also_in_config: false },
  { name: "legacyfort", source: "config", usable: true, enabled: true, preset: null, wire: "anthropic", harness: "claude",
    base_url: "https://api.legacy.example", host: "api.legacy.example", host_state: "config",
    default: "legacy-1", small: null, prices: null, max_jobs: 2, models: null,
    discovery: { mode: "none", url: null, shape: null }, catalog: null, key: null, net: null, also_in_config: false }
];
let providerResult = null;
const PROVIDER_HOSTS_ALLOWED = ["openrouter.ai", "api.deepseek.com", "api.moonshot.ai", "api.z.ai", "api.minimax.io", "dashscope-intl.aliyuncs.com"];
function hostOfUrl(u) { try { return new URL(u).hostname.toLowerCase(); } catch (e) { return ""; } }
// Stands in for "agentctl provider apply-inbox": rev check, fixed codes, no key kept (last4 only).
function applyProviderRequest(body) {
  let req;
  try { req = JSON.parse(body); } catch (e) { return { ok: false, code: "bad_request", rid: null }; }
  const rid = req && req.request_id, fail = code => ({ ok: false, code, rid });
  if (!req || typeof req.op !== "string") return fail("bad_request");
  if (req.base_rev !== endpointsRev) return fail("stale");
  const key = typeof req.key === "string" ? req.key : "";
  if (key && /[\s\r\n]/.test(key)) return fail("bad_key");
  const find = () => endpoints.find(p => p.name === req.name);
  const pub = p => p ? JSON.parse(JSON.stringify(p)) : null;
  const touch = () => { endpointsRev++; };
  switch (req.op) {
    case "add": {
      if (!/^[a-z0-9_]{1,32}$/.test(req.name || "")) return fail("bad_name");
      if (find()) return fail("exists");
      const pr = req.provider || {}, host = hostOfUrl(pr.url || "");
      if (!host) return fail("bad_url");
      const st = PROVIDER_HOSTS_ALLOWED.includes(host) ? "allowed" : "pending";
      const e = { name: req.name, source: "registry", usable: st === "allowed", enabled: true, preset: pr.preset || "custom",
        wire: pr.wire || "anthropic", harness: "claude", base_url: pr.url, host, host_state: st, default: pr.default || null,
        small: pr.small || null, prices: pr.prices || null, max_jobs: pr.max_jobs != null ? pr.max_jobs : 2, models: null,
        discovery: { mode: "none", url: null, shape: null }, catalog: null,
        key: { set: false, last4: null, updated_at: null, test: "untested", tested_at: null, note: null, drift: null, limit_usd: null, usage_usd: null },
        net: { allowed: false }, also_in_config: false };
      endpoints.push(e); touch();
      return { ok: true, code: "ok", rid, provider: pub(e) };
    }
    case "set_key": case "test": {
      const p = find(); if (!p) return fail("not_found");
      if (!key || key.length < 8) return fail("bad_key");
      if (key.includes("wrong")) return fail(req.op === "test" ? "untested" : "auth_failed");
      if (req.op === "set_key") {
        p.key = Object.assign({}, p.key, { set: true, last4: key.slice(-4), updated_at: new Date().toISOString(), test: "ok" });
        p.net = { allowed: true };
      } else p.key = Object.assign({}, p.key, { test: "ok" });
      touch();
      return { ok: true, code: "ok", rid, provider: pub(p) };
    }
    case "refresh": { const p = find(); if (!p) return fail("not_found"); touch(); return { ok: true, code: "ok", rid, provider: pub(p) }; }
    case "edit": {
      const p = find(); if (!p) return fail("not_found");
      const pr = req.provider || {};
      if (pr.url) { p.base_url = pr.url; p.host = hostOfUrl(pr.url) || p.host; }
      ["default", "small"].forEach(f => { if (pr[f] !== undefined) p[f] = pr[f] || null; });
      if (pr.max_jobs != null) p.max_jobs = pr.max_jobs;
      if (pr.enabled !== undefined) p.enabled = pr.enabled !== false;
      touch();
      return { ok: true, code: "ok", rid, provider: pub(p) };
    }
    case "approve_host": {
      const p = find(); if (!p) return fail("not_found");
      if (req.confirm !== p.host) return fail("bad_request");
      p.host_state = "approved"; p.usable = true; touch();
      return { ok: true, code: "ok", rid, provider: pub(p) };
    }
    case "rm_key": {
      const p = find(); if (!p) return fail("not_found");
      p.key = Object.assign({}, p.key, { set: false, last4: null, test: "untested" }); p.net = { allowed: false }; touch();
      return { ok: true, code: "ok", rid, provider: pub(p) };
    }
    case "rm": {
      const i = endpoints.findIndex(p => p.name === req.name);
      if (i < 0) return fail("not_found");
      endpoints.splice(i, 1); touch();
      return { ok: true, code: "ok", rid, provider: null };
    }
    default: return fail("bad_request");
  }
}

function snapshot() {
  const now = freeze ? T0 : Math.floor(Date.now() / 1000);
  const jobs = [], chains = [], archived = [];
  const jid = (hms, sfx) => `j-20261208-${hms}-${sfx}`;
  const hours = s => (s % 3600 ? `${Math.round(s / 60)}m` : `${s / 3600}h`);

  function job(id, profile, o) {
    const [cpus, mem_gb] = SIZES[profile];
    const j = Object.assign({
      id, description: null, description_auto: false, status: "waiting", waiting_for: null, pending: null, prev_status: null, owner: "laptop", label: "demo-app", repo: REPO,
      branch: `agent/${id}`, branch_pushed: false, pr_url: null, profile, cpus, mem_gb, sandbox: `ap-${id}`, chain: null, step: null,
      priority: "normal", stalled_since: null, stalled_reason: null,
      model: null, effort: null, provider: null, after: [], after_any: false, base_job: null, condition: null,
      created_at: now - 600, queued_at: now - 600, started_at: null, finished_at: null, error: null, effort_note: null,
      runs: 0, tokens_total: null, cost_usd: 0, run_log: [], followups: [],
      run_started_at: null, deadline: null, queue_position: null, eta: null, limit: 10800
    }, o);
    jobs.push(j);
    return j;
  }
  function run(j, n, kind, status, startedAgo, o) {
    const r = Object.assign({
      run: n, kind, status, model_requested: j.model, model_used: j.model ? `claude-${j.model}-5-5` : "claude-sonnet-5-5",
      effort_requested: j.effort, effort_used: j.effort, started_at: now - startedAgo, finished_at: null,
      deadline: now - startedAgo + j.limit, timeout_secs: j.limit, timed_out: false, wrapup: false, usage: null,
      mem: { peak_used_mib: Math.round(j.mem_gb * 520), total_mib: j.mem_gb * 1024, oom_kills: 0, cpu_avg_pct: 64 }
    }, o);
    j.run_log.push(r);
    j.runs = n;
    return r;
  }
  function running(j, startedAgo) {
    run(j, 1, "start", "running", startedAgo);
    Object.assign(j, { status: "running", started_at: now - startedAgo, run_started_at: now - startedAgo, deadline: now - startedAgo + j.limit });
  }
  const sizeText = j => `${j.profile} ${j.cpus} cpu / ${j.mem_gb} GB`;
  const stepLine = (name, j, st) => `${name} | ${j.id} | ${sizeText(j)} | ${j.model || "default"}${j.effort ? `/${j.effort}` : ""} | limit ${hours(j.limit)} | ${st}`;

  function chain(cid, name, ago, b, withMeasure) {
    // Most flows carry a description; "clean-iso" has none (its lane falls back to its steps' own).
    const desc = name === "clean-iso" ? null : `Build, review and fix the ${name} change in the scanner pipeline`;
    const steps = [], c = { id: cid, name, description: desc, owner: "laptop", label: "demo-app", repo: REPO, created_at: now - ago, steps };
    const stepDesc = { build: `Implement ${name}`, review_code: `Review the ${name} diff for correctness`, review_measure: `Measure the ${name} change on sample scans`,
      rereview: `Re-review the ${name} fixes` };
    const mk = (step, hms, sfx, profile, o) => job(jid(hms, sfx), profile, Object.assign({ chain: cid, step, created_at: now - ago, queued_at: now - ago, effort: "high", model: "sonnet",
      description: stepDesc[step] || null }, o));
    const build = mk("build", b.hms, b.sfx, "large", { model: b.model, limit: b.limit, status: "queued" });
    const add = (j, state) => steps.push({ step: j.step, ref: j.id, job: j.id, state: state || j.status, run: j.runs || null,
      model: null, usage: null, findings: null, line: stepLine(j.step, j, j.status), reason: null });
    add(build);
    const reviews = [mk("review_code", b.r1[0], b.r1[1], "review", { limit: 3600, after: [build.id], base_job: build.id, waiting_for: `after ${build.id}` })];
    if (withMeasure) reviews.push(mk("review_measure", b.r2[0], b.r2[1], "large", { after: [build.id], base_job: build.id, waiting_for: `after ${build.id}` }));
    reviews.forEach(r => add(r));
    const cond = reviews.map(r => `findings(${r.id}) > 0`).join(" or ");
    build.followups.push({ n: 1, status: "pending", step: "fix", after: reviews.map(r => r.id), condition: cond, model: null, effort: null, run: null, reason: null });
    steps.push({ step: "fix", ref: `${build.id}#f1`, job: build.id, state: "waiting", run: null, model: null, usage: null, findings: null, reason: null,
      line: `fix | followup of ${build.id} | same sandbox (${sizeText(build)}) | ${build.model}/high | limit 3h | waiting: after ${reviews.map(r => r.id).join(", ")} if ${cond}` });
    const rr = mk("rereview", b.rr[0], b.rr[1], "review", { limit: 3600, after: [`${build.id}#f1`, build.id], base_job: build.id,
      waiting_for: `after ${build.id}#f1, ${build.id}`, condition: reviews.map(r => `findings_high(${r.id}) > 0`).join(" or ") });
    add(rr);
    chains.push(c);
    return { c, build, reviews, rr };
  }

  function archJob(id, profile, startedAgo, durSec, o) {
    const [cpus, mem_gb] = SIZES[profile];
    const sa = now - startedAgo, fa = sa + durSec;
    const toks = o.tokens_total || { input: 2400, output: 14500, cache_write: 42000, cache_read: 920000 };
    const cost = o.cost_usd !== undefined ? o.cost_usd : Math.round((durSec / 600) * 0.42 * 100) / 100;
    const mod = o.model || "sonnet";
    archived.push(Object.assign({
      id, owner: "laptop", label: "demo-app", repo: REPO,
      branch: `agent/${id}`, branch_pushed: true, pr_url: null,
      chain: null, chain_name: null, step: null,
      profile, cpus, mem_gb, provider: null, model: mod, models_used: [mod], effort: "high", priority: "normal",
      stalled_since: null, stalled_reason: null,
      subagents: false, ultracode: false, script: false, status: "done", error: null,
      created_at: sa - 120, queued_at: sa - 90, started_at: sa, finished_at: fa, deleted_at: fa + 600,
      runs: 1, tokens_total: toks, cost_usd: cost, findings: null, followups: [],
      run_log: [{
        run: 1, kind: "start", step: o.step || null, status: o.status || "done",
        model_requested: mod, model_used: o.provider ? mod : `claude-${mod}-5-5`,
        effort_requested: "high", effort_used: "high", started_at: sa, finished_at: fa,
        timeout_secs: 10800, timed_out: (o.status === "timed_out"), wrapup: false,
        usage: Object.assign({ cost_usd: cost }, toks),
        mem: { peak_used_mib: Math.round(mem_gb * 680), total_mib: mem_gb * 1024, oom_kills: 0, cpu_avg_pct: 71 }
      }]
    }, o));
  }

  if (!empty) {
    const a = chain("c-20261208-142318-b9ca", "solid-tilt", 1420, { hms: "142319", sfx: "e95d", model: "sonnet", limit: 7200, r1: ["142320", "87f6"], r2: ["142321", "a13c"], rr: ["142321", "fec9"] }, true);
    const b = chain("c-20261208-142333-57d7", "relief", 1100, { hms: "142333", sfx: "639e", model: "opus", limit: 10800, r1: ["142334", "0e3e"], r2: ["142335", "a187"], rr: ["142336", "d3be"] }, true);
    const c = chain("c-20261208-142347-2cf3", "align-all", 590, { hms: "142347", sfx: "7116", model: "sonnet", limit: 7200, r1: ["142348", "0c0d"], rr: ["142349", "9c64"] }, false);
    const d = chain("c-20261208-142359-6ddf", "clean-iso", 480, { hms: "142359", sfx: "4348", model: "sonnet", limit: 7200, r1: ["142400", "80c5"], rr: ["142401", "089e"] }, false);
    running(a.build, 1415);
    running(b.build, 995);
    [a, b].forEach(x => { x.c.steps[0].state = "running"; x.c.steps[0].run = 1; x.c.steps[0].model = x.build.run_log[0].model_used; x.c.steps[0].line = stepLine("build", x.build, "running"); });
    const etaBasis = "estimate if running jobs use their full run limits";
    Object.assign(c.build, { priority: "high", waiting_for: "pool budget (needs 6 cores / 14 GB; free 2 cores / 0 GB)", queue_position: 1, eta: { no_later_than: a.build.deadline, basis: etaBasis } });
    Object.assign(d.build, { waiting_for: "pool budget (needs 6 cores / 14 GB; free 2 cores / 0 GB)", queue_position: 2, eta: { no_later_than: b.build.deadline, basis: etaBasis } });

    const s = chain("c-20261208-140840-a482", "smoke", 5400, { hms: "140841", sfx: "1f0a", model: "haiku", limit: 3600, r1: ["140842", "22bc"], rr: ["140843", "9d01"] }, false);
    const u1 = { input: 5200, output: 18400, cache_write: 61000, cache_read: 1250000, cost_usd: 0.94 };
    const u2 = { input: 900, output: 6100, cache_write: 21000, cache_read: 310000, cost_usd: 0.31 };
    run(s.build, 1, "start", "done", 5390, { finished_at: now - 3700, usage: u1 });
    run(s.build, 2, "followup", "done", 2300, { finished_at: now - 1900, usage: u2 });
    Object.assign(s.build, { status: "done", started_at: now - 5390, finished_at: now - 1900, branch_pushed: true, cost_usd: 1.25,
      tokens_total: { input: 6100, output: 24500, cache_write: 82000, cache_read: 1560000 } });
    s.build.followups[0] = Object.assign(s.build.followups[0], { status: "done", run: 2 });
    const rv = s.reviews[0];
    run(rv, 1, "start", "done", 3500, { finished_at: now - 2800, usage: u2 });
    Object.assign(rv, { status: "done", waiting_for: null, started_at: now - 3500, finished_at: now - 2800, tokens_total: u2, cost_usd: 0.31 });
    Object.assign(s.rr, { status: "skipped", waiting_for: null, finished_at: now - 1895, error: `condition false: findings_high(${rv.id}) > 0` });
    Object.assign(s.c.steps[0], { state: "done", run: 1, model: "claude-haiku-5-5", usage: u1, line: stepLine("build", s.build, "done") });
    Object.assign(s.c.steps[1], { state: "done", run: 1, model: "claude-sonnet-5-5", usage: u2, findings: "FINDINGS: 2 (medium 1, low 1)", line: stepLine("review_code", rv, "done") });
    Object.assign(s.c.steps[2], { state: "done", run: 2, model: "claude-haiku-5-5", usage: u2 });
    Object.assign(s.c.steps[3], { state: "skipped", reason: s.rr.error, line: stepLine("rereview", s.rr, "skipped") });

    const x = chain("c-20261208-120102-77aa", "edge-fill", 12000, { hms: "120103", sfx: "5b20", model: "sonnet", limit: 3600, r1: ["120104", "c3d1"], rr: ["120105", "e8f2"] }, false);
    run(x.build, 1, "start", "timed_out", 11990, { finished_at: now - 8390, timed_out: true, usage: u1 });
    Object.assign(x.build, { status: "timed_out", started_at: now - 11990, finished_at: now - 8390, branch_pushed: true, tokens_total: u1, cost_usd: 0.94 });
    x.build.followups[0] = Object.assign(x.build.followups[0], { status: "cancelled", reason: "a predecessor didn't end done" });
    [x.reviews[0], x.rr].forEach(j => Object.assign(j, { status: "cancelled", waiting_for: null, finished_at: now - 8385, error: `predecessor ${x.build.id} ended timed_out` }));
    Object.assign(x.c.steps[0], { state: "timed_out", run: 1, model: "claude-sonnet-5-5", usage: u1, line: stepLine("build", x.build, "timed_out") });
    x.c.steps.slice(1).forEach(st => Object.assign(st, { state: "cancelled", reason: `predecessor ${x.build.id} ended timed_out` }));

    const un = chain("c-20261208-130102-31cd", "parser-parts", 9000, { hms: "130103", sfx: "7d41", model: "sonnet", limit: 3600, r1: ["130104", "a7c2"], rr: ["130105", "f013"] }, false);
    const chk = { again: 3, again_max: 3, until_ok: false };
    const why = "not finished: the check still fails (exit code 1) after 3 extra turn(s); no extra turns left";
    run(un.build, 1, "start", "unfinished", 8990, Object.assign({ finished_at: now - 6200, usage: u1 }, chk));
    Object.assign(un.build, { status: "unfinished", error: why, started_at: now - 8990, finished_at: now - 6200, branch_pushed: true, tokens_total: u1, cost_usd: 0.42 });
    un.build.followups[0] = Object.assign(un.build.followups[0], { status: "cancelled", reason: "a predecessor didn't end done" });
    [un.reviews[0], un.rr].forEach(j => Object.assign(j, { status: "cancelled", waiting_for: null, finished_at: now - 6195, error: `predecessor ${un.build.id} ended unfinished` }));
    Object.assign(un.c.steps[0], Object.assign({ state: "unfinished", reason: why, run: 1, model: "claude-sonnet-5-5", usage: u1, line: stepLine("build", un.build, "unfinished") }, chk));
    un.c.steps.slice(1).forEach(st => Object.assign(st, { state: "cancelled", reason: `predecessor ${un.build.id} ended unfinished` }));

    const solo = job(jid("150210", "4c1e"), "small", { label: "agent-pool", repo: "Pixelplanet/agent-pool", model: "haiku", limit: 3600, queued_at: now - 330, created_at: now - 330,
      description: "Add usage-limit hold parsing to the Codex harness" });
    running(solo, 300);
    job(jid("150215", "9a0b"), "medium", { label: "agent-pool", repo: "Pixelplanet/agent-pool", model: "sonnet", effort: "high", after: [solo.id],
      description: "Fix the flaky scheduler test", description_auto: true, waiting_for: `after ${solo.id}`, condition: `status(${solo.id}) == done`, created_at: now - 320, queued_at: now - 320 });
    const p = job(jid("101500", "ab12"), "medium", { model: "sonnet", effort: "medium", status: "done", label: "agent-pool", repo: "Pixelplanet/agent-pool",
      started_at: now - 16000, finished_at: now - 14500, branch_pushed: true, pr_url: "https://github.com/Pixelplanet/agent-pool/pull/12", cost_usd: 1.48,
      tokens_total: { input: 3000, output: 41200, cache_write: 90000, cache_read: 4100000 } });
    run(p, 1, "start", "done", 16000, { finished_at: now - 14500, usage: Object.assign({ cost_usd: 1.48 }, p.tokens_total),
      mem: { peak_used_mib: 1800, total_mib: 8192, oom_kills: 0, cpu_avg_pct: 24 } });
    const f = job(jid("093347", "a647"), "small", { status: "failed", started_at: now - 20000, finished_at: now - 19800, error: "worker exited without a result event", cost_usd: 0.05,
      tokens_total: { input: 100, output: 900, cache_write: 4000, cache_read: 20000 } });
    run(f, 1, "start", "failed", 20000, { finished_at: now - 19800, model_used: null, usage: Object.assign({ cost_usd: 0.05 }, f.tokens_total) });

    // Archived deleted jobs (kept in history.jsonl after `ap delete` / `ap chain delete`)
    archJob("j-20261208-081200-c101", "large", 25200, 3100, { chain: "c-20261208-081150-d001", chain_name: "add-search", step: "build", model: "opus", cost_usd: 4.12, pr_url: "https://github.com/example-org/webapp/pull/88" });
    archJob("j-20261208-081205-c102", "review", 22000, 620, { chain: "c-20261208-081150-d001", chain_name: "add-search", step: "review", provider: "deepseek", model: "deepseek-v4-pro[1m]", cost_usd: 0.09, findings: "FINDINGS: 1 (medium 1)" });
    archJob("j-20261207-211400-b411", "medium", 52000, 1850, { label: "agent-pool", repo: "Pixelplanet/agent-pool", model: "sonnet", cost_usd: 1.72, pr_url: "https://github.com/Pixelplanet/agent-pool/pull/9",
      run_log: [{ run: 1, kind: "start", status: "done", model_requested: "sonnet", model_used: "claude-sonnet-5-5", started_at: now - 52000, finished_at: now - 50150, timeout_secs: 10800, timed_out: false, wrapup: false, usage: { cost_usd: 1.72, output: 14500 }, mem: { peak_used_mib: 1850, total_mib: 8192, oom_kills: 0, cpu_avg_pct: 22 } }] });
    archJob("j-20261207-173000-a922", "large", 65000, 5400, { label: "render-engine", repo: "example-org/render-engine", model: "opus", cost_usd: 6.84,
      run_log: [{ run: 1, kind: "start", status: "done", model_requested: "opus", model_used: "claude-opus-5-5", started_at: now - 65000, finished_at: now - 59600, timeout_secs: 10800, timed_out: false, wrapup: false, usage: { cost_usd: 6.84, output: 28000 }, mem: { peak_used_mib: 13200, total_mib: 14336, oom_kills: 1, cpu_avg_pct: 89 } }] });
    archJob("j-20261207-140500-9f12", "small", 79000, 420, { label: "render-engine", repo: "example-org/render-engine", provider: "deepseek", model: "deepseek-flash", cost_usd: 0.03, status: "failed", error: "cargo test exited with code 101" });
    archJob("j-20261206-190000-7d04", "large", 150000, 2900, { chain: "c-20261206-185950-a771", chain_name: "uv-pack", step: "build", model: "sonnet", cost_usd: 2.35 });
    archJob("j-20261206-195000-7d05", "review", 147000, 510, { chain: "c-20261206-185950-a771", chain_name: "uv-pack", step: "review", model: "haiku", cost_usd: 0.24, findings: "FINDINGS: none" });
    archJob("j-20261205-110200-3e19", "medium", 250000, 2100, { label: "agent-pool", repo: "Pixelplanet/agent-pool", model: "sonnet", cost_usd: 1.56, status: "done",
      run_log: [{ run: 1, kind: "start", status: "done", model_requested: "sonnet", model_used: "claude-sonnet-5-5", started_at: now - 250000, finished_at: now - 247900, timeout_secs: 10800, timed_out: false, wrapup: false, usage: { cost_usd: 1.56, output: 14500 }, mem: { peak_used_mib: 1920, total_mib: 8192, oom_kills: 0, cpu_avg_pct: 25 } }] });
    archJob("j-20261204-164500-2a88", "large", 335000, 3600, { label: "demo-app", repo: REPO, model: "opus", cost_usd: 4.95, status: "timed_out" });
    archJob("j-20261203-102000-1b42", "small", 425000, 780, { label: "demo-app", repo: REPO, provider: "deepseek", model: "deepseek-flash", cost_usd: 0.04, status: "done" });
  }

  const live = jobs.filter(j => j.status === "running");
  const cu = live.reduce((n, j) => n + j.cpus, 0), mu = live.reduce((n, j) => n + j.mem_gb, 0);
  const profiles = {};
  Object.entries(SIZES).forEach(([name, [cpus, mem_gb]]) => {
    const fits = cu + cpus <= 16 && mu + mem_gb <= 32;
    profiles[name] = { cpus, mem_gb, starts_now: fits, blocked_by: fits ? null : "pool budget" };
  });
  const wobble = Math.sin(Date.now() / 7000);
  const vmList = live.map((j, i) => ({
    vnum: `v-${i + 1}`, pid: 4000 + i,
    rss_mib: Math.round(j.mem_gb * 1024 * (j.mem_gb <= 2 ? 1.25 : 0.62 + 0.02 * wobble)),
    pss_mib: Math.round(j.mem_gb * 1024 * (j.mem_gb <= 2 ? 1.08 : 0.55)),
    cpu_pct: Math.round(j.cpus * (75 + 20 * wobble - 10 * i) * 10) / 10,
    started_at: j.started_at + 4, job: j.id, sandbox: j.sandbox, attribution: "heuristic"
  }));
  const usage = {
    cpus_used: cu, cpus_total: 16, mem_gb_used: mu, mem_gb_total: 32, running: live.length,
    queued: jobs.filter(j => j.status === "queued").length,
    waiting: jobs.filter(j => j.status === "waiting").length + jobs.reduce((n, j) => n + j.followups.filter(x => x.status === "pending").length, 0)
  };
  jobs.forEach(j => { delete j.limit; });

  const liveFin = jobs.filter(j => ["done", "unfinished", "failed", "timed_out", "stopped", "cancelled", "skipped"].includes(j.status));
  const allFin = archived.concat(liveFin);
  const tsOf = j => j.finished_at || j.deleted_at || j.created_at || 0;
  const rdur = j => {
    const rl = j.run_log || [];
    if (rl.length) return rl.reduce((s, r) => s + ((r.started_at && r.finished_at && r.finished_at > r.started_at) ? r.finished_at - r.started_at : 0), 0);
    return (j.started_at && j.finished_at && j.finished_at > j.started_at) ? j.finished_at - j.started_at : 0;
  };

  // Historical p75 duration table & live/queued ETA enrichment
  const p75 = arr => { const s = arr.slice().sort((a, b) => a - b); return s[Math.min(s.length - 1, Math.floor(s.length * 0.75))]; };
  const grp = (arr, kfn) => {
    const m = {};
    arr.forEach(x => { const key = kfn(x); (m[key] = m[key] || []).push(x.d); });
    const out = {};
    Object.entries(m).forEach(([key, ds]) => { if (ds.length >= 2) out[key] = { p75: p75(ds), n: ds.length }; });
    return out;
  };
  const doneRows = allFin.filter(j => j.status === "done").map(j => ({ repo: j.repo || "", prof: j.profile || "", step: j.step || "", d: rdur(j) })).filter(r => r.d > 0);
  const byRps = grp(doneRows.filter(r => r.step), r => `${r.repo}|${r.prof}|${r.step}`);
  const byRp = grp(doneRows, r => `${r.repo}|${r.prof}`);
  const byP = grp(doneRows, r => `${r.prof}`);
  jobs.forEach(j => {
    const hit = byRps[`${j.repo || ""}|${j.profile || ""}|${j.step || ""}`] || byRp[`${j.repo || ""}|${j.profile || ""}`] || byP[j.profile || ""];
    j.est_duration_s = hit ? hit.p75 : null;
    j.est_samples = hit ? hit.n : 0;
    j.est_basis = hit ? `p75 of ${hit.n} runs` : null;
    if ((j.status === "running" || j.status === "starting") && hit) {
      j.est_finish_at = Math.max(now + 60, Math.min(j.deadline || (now + 10800), (j.run_started_at || j.started_at || now) + hit.p75));
    } else {
      j.est_finish_at = null;
    }
  });
  const firstRunEnd = Math.min(...live.map(j => j.est_finish_at || j.deadline || (now + 10800)), now + 10800);
  jobs.filter(j => j.status === "queued" && j.eta).forEach((j, idx) => {
    if (j.eta.no_later_than) {
      const cand = firstRunEnd + idx * 600;
      if (cand <= j.eta.no_later_than) {
        j.eta.likely = cand;
        j.eta.likely_basis = "p75 historical duration estimate";
      }
    }
  });

  // Insights (by_repo, by_model, sizing_hints)
  const repoMap = {};
  allFin.forEach(j => {
    const r = repoMap[j.repo || "-"] = repoMap[j.repo || "-"] || { repo: j.repo || "-", jobs: 0, done: 0, failed: 0, timed_out: 0, run_s: 0, output_tokens: 0, cost_usd: 0 };
    r.jobs++; if (j.status === "done") r.done++; if (j.status === "failed") r.failed++; if (j.status === "timed_out") r.timed_out++;
    r.run_s += rdur(j); r.output_tokens += (j.tokens_total && j.tokens_total.output) || 0; r.cost_usd += j.cost_usd || 0;
  });
  const modMap = {};
  allFin.forEach(j => {
    const pv = j.provider || "claude", rl = j.run_log || [], m = (rl.length && (rl[rl.length - 1].model_used || rl[rl.length - 1].model_requested)) || j.model || "default";
    const key = `${pv}|${m}`, r = modMap[key] = modMap[key] || { provider: pv, model: m, jobs: 0, done: 0, failed: 0, _dur: 0, avg_run_s: 0, output_tokens: 0, cost_usd: 0 };
    r.jobs++; if (j.status === "done") r.done++; if (j.status === "failed" || j.status === "timed_out") r.failed++;
    r._dur += rdur(j); r.output_tokens += (j.tokens_total && j.tokens_total.output) || 0; r.cost_usd += j.cost_usd || 0;
  });
  Object.values(modMap).forEach(r => { r.avg_run_s = r.jobs ? Math.round(r._dur / r.jobs) : 0; r.cost_usd = Math.round(r.cost_usd * 10000) / 10000; delete r._dur; });
  Object.values(repoMap).forEach(r => { r.cost_usd = Math.round(r.cost_usd * 10000) / 10000; });

  const nextUp = { review: "small", small: "medium", medium: "large", large: "huge" };
  const nextDn = { huge: "large", large: "medium", medium: "small" };
  const hintMap = {};
  allFin.forEach(j => (j.run_log || []).forEach(r => {
    if (!r.mem || r.mem.peak_used_mib == null || !r.mem.total_mib) return;
    const key = `${j.repo}|${j.profile}`;
    const h = hintMap[key] = hintMap[key] || { repo: j.repo, profile: j.profile, pcts: [], cpus: [], ooms: 0 };
    h.pcts.push(100 * r.mem.peak_used_mib / r.mem.total_mib);
    if (typeof r.mem.cpu_avg_pct === "number") h.cpus.push(r.mem.cpu_avg_pct);
    h.ooms += r.mem.oom_kills || 0;
  }));
  const sizing_hints = [];
  Object.values(hintMap).forEach(h => {
    const n = h.pcts.length, pk = Math.round(Math.max(...h.pcts)), ac = h.cpus.length ? Math.round(h.cpus.reduce((a, b) => a + b, 0) / h.cpus.length) : null;
    if ((pk >= 88 || h.ooms > 0) && nextUp[h.profile]) sizing_hints.push({ repo: h.repo, profile: h.profile, suggested: nextUp[h.profile], kind: "undersized", samples: n, peak_mem_pct: pk, avg_cpu_pct: ac, oom_kills: h.ooms });
    else if (n >= 2 && pk < 35 && (ac === null || ac < 40) && nextDn[h.profile]) sizing_hints.push({ repo: h.repo, profile: h.profile, suggested: nextDn[h.profile], kind: "oversized", samples: n, peak_mem_pct: pk, avg_cpu_pct: ac, oom_kills: h.ooms });
  });

  const history = {
    total_count: archived.length,
    summary: {
      last_24h: summarize(allFin.filter(j => tsOf(j) >= now - 86400)),
      last_7d: summarize(allFin.filter(j => tsOf(j) >= now - 7 * 86400)),
      all_time: summarize(allFin)
    },
    insights: {
      by_repo: Object.values(repoMap).sort((a, b) => b.cost_usd - a.cost_usd),
      by_model: Object.values(modMap).sort((a, b) => b.cost_usd - a.cost_usd),
      sizing_hints
    },
    jobs: archived.sort((a, b) => tsOf(b) - tsOf(a))
  };

  return {
    schema: 1, generated_at: now, version: { git_sha: "preview" },
    capacity: Object.assign({}, usage, { host: { min_free_mem_gb: 8, max_load_pct: 85, ncpu: 20 }, run_limit_secs: { default: 10800, max: 43200 }, profiles,
      harnesses: { claude: { enabled: true }, agy: { enabled: true, auth: "apikey", max_jobs: 2, running: 0 }, codex: { enabled: true, max: 1, max_jobs: 1, running: 0, held_until: null }, vibe: { enabled: true, max: 0, max_jobs: 0, running: 0 } } }),
    disk: { total_gb: 436.2, used_gb: 174.4, free_gb: 241.3, vms_gb: 124.2, jobs_gb: 0.2 },
    usage, host: { mem_total_gb: 62.7, mem_avail_gb: Math.round((41.2 - mu) * 10) / 10, load1: 6.4, load5: 5.9, load15: 3.1 },
    jobs, chains, history,
    sandboxes: jobs.filter(j => j.started_at).map(j => ({ name: j.sandbox, status: j.status === "running" ? "running" : "stopped", cpus: j.cpus, memory_mib: j.mem_gb * 1024, created_at: j.started_at, last_used_at: j.finished_at || now })),
    vms: {
      list: vmList,
      totals: { rss_mib: vmList.reduce((n, v) => n + v.rss_mib, 0), pss_mib: vmList.reduce((n, v) => n + v.pss_mib, 0), cpu_pct: Math.round(vmList.reduce((n, v) => n + v.cpu_pct, 0)) },
      daemon_cgroup: live.length ? { mem_current_mib: 19000, anon_mib: 11000, cpu_pct: 690 } : null,
      interval_s: 1
    },
    warnings: [],
    models: modelsSection(snapPolicy()),
    codex: { enabled: true, login: "unknown", credential_type: "oauth", max_jobs: 1, running: 0,
      models_count: 11, list_fetched_at: T0 - 3 * 3600, list_source: "remote-or-bundled", last_error: null,
      held_until: null, held_kind: null, held_by: null },
    vibe: { enabled: true, key: "stored", kit: "docker.io/sbx/vibe:2.25.5", template: "docker.io/sbx/vibe-image@sha256:26ffb93a…", version: "3.2.7", efforts: ["low", "medium", "high", "xhigh", "max"], default_effort: null, last_version: "3.2.7", default_model: "mistral-5-flash", models: ["mistral-5-flash", "mistral-5-nano"],
      max_jobs: 0, running: 0, models_count: 3, list_fetched_at: T0 - 2 * 3600, list_source: "api", last_error: null },
    providers: endpoints, providers_rev: endpointsRev,
    providers_updated_at: new Date(T0 * 1000).toISOString(), providers_updated_by: "cli",
    providers_registry_error: null,
    provider_hosts_allowed: PROVIDER_HOSTS_ALLOWED, provider_hosts_dashboard: "approve",
    provider_wires_allowed: ["anthropic"],
    apdash_secrets: !noSecrets,
    dashboard_write: !noWrite
  };
}

const TYPES = { ".html": "text/html; charset=utf-8", ".js": "text/javascript; charset=utf-8", ".css": "text/css; charset=utf-8" };
http.createServer((req, res) => {
  const url = req.url.split("?")[0];
  if (url === "/api/model-policy") {
    if (req.method !== "PUT" || noWrite || req.headers["x-apdash-write"] !== "1" || !/^application\/json/.test(req.headers["content-type"] || "")) {
      res.writeHead(403); return res.end("forbidden");
    }
    let body = "";
    req.on("data", c => { body += c; if (body.length > 32768) { res.writeHead(413); res.end("too large"); req.destroy(); } });
    req.on("end", () => {
      if (res.writableEnded) return;
      res.writeHead(204); res.end();
      // The real applier runs from a systemd path unit a moment later.
      setTimeout(() => {
        const r = applyPolicyRequest(body);
        writeResult(r.rid, r.ok, r.rev, r.error);
      }, 2000);
    });
    return;
  }
  if (url === "/api/provider") {
    if (req.method !== "PUT" || noWrite || noSecrets || req.headers["x-apdash-write"] !== "1" || !/^application\/json/.test(req.headers["content-type"] || "")) {
      res.writeHead(403); return res.end("forbidden");
    }
    let body = "";
    req.on("data", c => { body += c; if (body.length > 4096) { res.writeHead(413); res.end("too large"); req.destroy(); } });
    req.on("end", () => {
      if (res.writableEnded) return;
      res.writeHead(204); res.end();
      setTimeout(() => {
        const r = applyProviderRequest(body);
        providerResult = { request_id: r.rid || null, ok: r.ok, code: r.code, provider: r.provider || null,
          rev: endpointsRev, at: Math.floor(Date.now() / 1000) };
      }, 2000);
    });
    return;
  }
  if (url === "/api/provider-result.json") {
    if (!providerResult) { res.writeHead(404); return res.end("not found"); }
    res.writeHead(200, { "Content-Type": "application/json", "Cache-Control": "no-store" });
    return res.end(JSON.stringify(providerResult));
  }
  if (url === "/api/_preview/server-change") {
    const q = new URL(req.url, "http://x").searchParams;
    const r = serverChange(q.get("target") || "", q.get("what") || "note");
    res.writeHead(200, { "Content-Type": "application/json", "Cache-Control": "no-store" });
    return res.end(JSON.stringify(r));
  }
  if (url === "/api/policy-result.json") {
    if (!policyResult) { res.writeHead(404); return res.end("not found"); }
    res.writeHead(200, { "Content-Type": "application/json", "Cache-Control": "no-store" });
    return res.end(JSON.stringify(policyResult));
  }
  if (url === "/api/snapshot.json") {
    res.writeHead(200, { "Content-Type": "application/json", "Cache-Control": "no-store" });
    return res.end(JSON.stringify(snapshot()));
  }
  const file = path.join(WWW, url === "/" ? "index.html" : path.normalize(url));
  if (!file.startsWith(WWW + path.sep) || !fs.existsSync(file) || !fs.statSync(file).isFile()) { res.writeHead(404); return res.end("not found"); }
  res.writeHead(200, {
    "Content-Type": TYPES[path.extname(file)] || "application/octet-stream",
    "Cache-Control": "no-cache",
    "Content-Security-Policy": "default-src 'self'; img-src 'self' data:; style-src 'self'; script-src 'self'; connect-src 'self'; frame-ancestors 'none'; base-uri 'none'; form-action 'none'"
  });
  fs.createReadStream(file).pipe(res);
}).listen(port, "127.0.0.1", () => console.log(`dashboard preview: http://127.0.0.1:${port}${freeze ? " (frozen snapshot)" : ""}${empty ? " (empty pool)" : ""}${snapLag ? ` (snapshot ${snapLag} s behind the policy)` : ""}`));
