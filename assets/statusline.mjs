#!/usr/bin/env node
// Claude Code statusline. Zero external deps — pure Node built-ins, cross-platform.
// Layout (semantic groups joined by dim │):
//   model  bar %   │  dir (branch)  │  $cost  dur  │  vX.Y.Z  │  cache Xm Ys
// Visual hierarchy: context% / $cost / cache value are colored (the stars);
// dir/branch/duration/version are dim gray (background); model/bar are normal.
//
// Replaces the old assets/statusline.sh (shell + jq): a single Node process is
// faster than the old sh+jq+git multi-spawn pipeline and needs no jq / Git Bash,
// so it works the same on macOS, Linux, and Windows. Only assumption: `node` on PATH.
import { spawnSync } from "node:child_process";
import {
  closeSync,
  existsSync,
  fstatSync,
  openSync,
  readFileSync,
  readSync,
} from "node:fs";
import { homedir } from "node:os";
import { join } from "node:path";

// ---- read session JSON from stdin (fd 0); empty/bad input degrades, never throws ----
let input = {};
try {
  const raw = readFileSync(0, "utf8");
  if (raw.trim()) input = JSON.parse(raw);
} catch {
  input = {};
}

const model =
  (input.model && input.model.display_name) ? input.model.display_name : "Claude";
const cwd =
  (input.workspace && input.workspace.current_dir) || input.cwd || "";
const usedRaw = input.context_window && input.context_window.used_percentage;
const costRaw = input.cost && input.cost.total_cost_usd;
const durRaw = input.cost && input.cost.total_duration_ms;
const version = input.version || "";
const transcript = input.transcript_path || "";

// ---- config: env vars, optionally from ~/.claude/cc-api-status-line.rc ----
// The rc file is the reliable channel — Claude Code may not inherit your
// interactive shell's exported vars. Put `CCSL_BAR_WIDTH=12` etc. in it.
// (The old shell renderer `source`d this file; here we parse simple KEY=value
// lines — covers all documented usage. rc values win over the process env,
// matching the old `. rc` then `${VAR:-default}` precedence.)
function parseRc(path) {
  const out = {};
  if (!existsSync(path)) return out;
  let text;
  try {
    text = readFileSync(path, "utf8");
  } catch {
    return out;
  }
  for (const line of text.split("\n")) {
    const m = line.match(/^\s*(CCSL_[A-Z_]+)\s*=\s*(.*?)\s*$/);
    if (!m) continue;
    let v = m[2];
    if (
      (v.startsWith('"') && v.endsWith('"')) ||
      (v.startsWith("'") && v.endsWith("'"))
    ) {
      v = v.slice(1, -1);
    }
    out[m[1]] = v;
  }
  return out;
}
const rc = parseRc(join(homedir(), ".claude", "cc-api-status-line.rc"));
const cfg = (k) => (rc[k] !== undefined ? rc[k] : process.env[k]);

let BAR_W = cfg("CCSL_BAR_WIDTH");
BAR_W = BAR_W && /^[0-9]+$/.test(BAR_W) ? Number(BAR_W) : 18; // guard: non-neg int
const ORDER = (cfg("CCSL_ORDER") || "model,cost,ctx,cache,git,time,effort").replace(
  /\s/g,
  "",
);
const HIDE = (cfg("CCSL_HIDE") || "").replace(/\s/g, "");
const hidden = new Set(HIDE ? HIDE.split(",") : []);
const isHidden = (k) => hidden.has(k);

// ---- styles ----
const ESC = "\x1b";
const RST = `${ESC}[0m`;
const DIM = `${ESC}[2m`; // faint — separators only
const GRAY = `${ESC}[37m`; // light gray — secondary content (dir/branch/dur/ver/cache)
const CYAN = `${ESC}[36m`;
const GOLD = `${ESC}[33m`; // plain yellow — cost "money meter". NOT bold/bright: some
//                            iTerm2 themes map bold(1;33) & bright(93) yellow to gray.
const GSEP = ` ${DIM}│${RST} `;
const ELL = "...";

// small helpers
const pad2 = (n) => String(n).padStart(2, "0");
function git(args) {
  const r = spawnSync("git", ["-C", cwd, ...args], { encoding: "utf8" });
  if (r.error || r.status !== 0) return null;
  return r.stdout;
}

// ===== compute each segment =====

// model (cyan) — always at least "Claude"
let s_model = model ? `${CYAN}${model}${RST}` : "";

// effort (label gray, value color-scaled to intensity). Source priority:
//   1. CCSL_EFFORT env/rc override (tests / manual pin)
//   2. stdin `effort.level` — live session value, CC v2.1.119+ sends it when the
//      model supports reasoning effort; reflects runtime /effort switching
//   3. settings.json `effortLevel` (persisted config) merged user → project →
//      project-local, later wins, matching CC's own precedence
function readEffort() {
  const files = [join(homedir(), ".claude", "settings.json")];
  if (cwd) {
    files.push(join(cwd, ".claude", "settings.json"));
    files.push(join(cwd, ".claude", "settings.local.json"));
  }
  let e = "";
  for (const p of files) {
    if (!existsSync(p)) continue;
    try {
      const j = JSON.parse(readFileSync(p, "utf8"));
      if (typeof j.effortLevel === "string" && j.effortLevel) e = j.effortLevel;
    } catch { /* skip malformed */ }
  }
  return e;
}
const stdinEffort =
  input.effort && typeof input.effort.level === "string" ? input.effort.level : "";
const EFFORT_COLOR = {
  low: 32, medium: 32, high: 33, xhigh: 33, max: 31, ultracode: 31, auto: 37,
};
const effort = (cfg("CCSL_EFFORT") || stdinEffort || readEffort()).toLowerCase();
let s_effort = "";
if (effort) {
  const ec = EFFORT_COLOR[effort] || 37;
  s_effort = `${GRAY}effort${RST} ${ESC}[${ec}m${effort}${RST}`;
}

// context bar + % — always renders (absent context → 0%)
// bar = background-color spaces (no glyphs → identical on every font/terminal)
let used = Number(usedRaw);
if (!Number.isFinite(used)) used = 0;
const used_int = Math.round(used);
const cc = used_int < 50 ? 32 : used_int < 80 ? 33 : 31;
let bar_filled = Math.floor((used_int * BAR_W) / 100);
if (bar_filled > BAR_W) bar_filled = BAR_W;
if (used_int > 0 && bar_filled < 1) bar_filled = 1;
const bar_empty = BAR_W - bar_filled;
// filled bg = threshold color + 10 (42/43/41); empty track bg = 100 (dark gray)
let s_ctx =
  `${ESC}[${cc + 10}m${" ".repeat(bar_filled)}${ESC}[100m${" ".repeat(bar_empty)}${RST}` +
  ` ${ESC}[${cc}m${used_int}%${RST}`;

// $cost (gold) — the money meter
const cost = Number(costRaw);
let s_cost = Number.isFinite(cost) && costRaw !== "" && costRaw != null
  ? `${GOLD}$ ${cost.toFixed(4)}${RST}`
  : "";

// dir (gray) — basename, tolerant of both / and \ separators (Windows paths)
const base = cwd ? cwd.split(/[\\/]/).pop() : "";
let s_dir = base ? `${GRAY}${base}${RST}` : "";

// git branch (gray, yellow when dirty) — degrades to "" with no git / not a repo
let s_branch = "";
if (cwd && git(["rev-parse", "--git-dir"]) !== null) {
  let branch = (git(["branch", "--show-current"]) || "").trim();
  if (!branch) branch = (git(["rev-parse", "--short", "HEAD"]) || "").trim();
  if (branch) {
    if (branch.length > 24) branch = ELL + branch.slice(branch.length - 23);
    const st = git(["status", "--porcelain"]);
    const bcol = st && st.trim().length > 0 ? 33 : 37; // yellow dirty / gray clean
    s_branch = `${ESC}[${bcol}m(${branch})${RST}`;
  }
}

// duration (gray)
let s_dur = "";
const dur = Number(durRaw);
if (Number.isFinite(dur) && durRaw !== "" && durRaw != null) {
  const secs = Math.floor(Math.round(dur) / 1000);
  let dtxt;
  if (secs >= 3600) dtxt = `${Math.floor(secs / 3600)}h${pad2(Math.floor((secs % 3600) / 60))}m`;
  else if (secs >= 60) dtxt = `${Math.floor(secs / 60)}m`;
  else dtxt = `${secs}s`;
  s_dur = `${GRAY}${dtxt}${RST}`;
}

// version (gray)
let s_ver = version ? `${GRAY}v${version}${RST}` : "";

// cache TTL (label/tag gray, value colored). Source priority:
//   1. stdin `prompt_cache` — live main-conversation cache state, CC v2.1.251+
//      sends `ttl`, `expires_at` (epoch seconds), `warm`, `caching_observed`
//   2. transcript_path fallback (older CC / resumed session before first turn)
let s_cache = "";
let cacheState = cacheFromStdin(input.prompt_cache);
if (cacheState === undefined && transcript && existsSync(transcript)) {
  cacheState = lastCacheRow(transcript);
}
if (cacheState) {
  const { remaining, tag } = cacheState;
  if (remaining <= 0) {
    s_cache = `${GRAY}cache${RST} ${ESC}[31mCOLD${RST} ${GRAY}(${tag})${RST}`;
  } else {
    let ctxt;
    if (remaining >= 3600)
      ctxt = `${Math.floor(remaining / 3600)}h${pad2(Math.floor((remaining % 3600) / 60))}m`;
    else if (remaining >= 60)
      ctxt = `${Math.floor(remaining / 60)}m${pad2(remaining % 60)}s`;
    else ctxt = `${remaining}s`;
    const ccol = remaining < 60 ? 31 : 32;
    s_cache = `${GRAY}cache${RST} ${ESC}[${ccol}m${ctxt}${RST} ${GRAY}(${tag})${RST}`;
  }
}

// Parse CC's native stdin `prompt_cache` object. Returns:
//   - undefined: field absent (caller may fall back to transcript_path)
//   - null: field present but caching not observed / no active expiry (hide segment)
//   - { remaining, tag }: seconds remaining (<=0 means COLD) and TTL tag
function cacheFromStdin(pc) {
  if (!pc || typeof pc !== "object") return undefined;
  if (pc.caching_observed === false) return null;
  const tag = typeof pc.ttl === "string" && pc.ttl ? pc.ttl : "5m";
  if (pc.expires_at != null) {
    const exp = Number(pc.expires_at);
    if (Number.isFinite(exp)) {
      const remaining = pc.warm === false ? 0 : Math.floor(exp - Date.now() / 1000);
      return { remaining, tag };
    }
  }
  if (pc.warm === false) return { remaining: 0, tag };
  return null;
}

// Read the tail of the transcript (expanding 320KB -> 1MB -> 4MB if large trailing
// user/tool rows push the last assistant row out), find the last real main-thread
// assistant row, and compute the prompt-cache TTL remaining. Returns null if none.
function lastCacheRow(path) {
  const tailSizes = [327680, 1048576, 4194304];
  let fd;
  try {
    fd = openSync(path, "r");
  } catch {
    return null;
  }
  try {
    const size = fstatSync(fd).size;
    if (size === 0) return null;
    for (const want of tailSizes) {
      const len = Math.min(size, want);
      const buf = Buffer.alloc(len);
      const n = readSync(fd, buf, 0, len, size - len);
      let text = buf.toString("utf8", 0, n);
      if (len < size) {
        const nl = text.indexOf("\n");
        if (nl === -1) continue;
        text = text.slice(nl + 1);
      }
      const res = parseCacheFromChunk(text);
      if (res !== undefined) return res;
      if (len === size) return null;
    }
    return null;
  } catch {
    return null;
  } finally {
    closeSync(fd);
  }
}

function parseCacheFromChunk(text) {
  const reqTs = new Map();
  const firstMsgTs = new Map();
  const lastTtlByModel = new Map();
  let last = null;

  for (const line of text.split("\n")) {
    if (!line) continue;
    let row;
    try {
      row = JSON.parse(line);
    } catch {
      continue;
    }
    if (!row || typeof row !== "object") continue;

    if (row.type === "api-request" && row.id && row.timestamp != null) {
      const rt = Date.parse(row.timestamp);
      if (!Number.isNaN(rt)) reqTs.set(row.id, rt);
      continue;
    }

    if (row.type !== "assistant" || row.timestamp == null) continue;
    if (row.isSidechain || row.isApiErrorMessage) continue;
    const msg = row.message;
    if (!msg || typeof msg !== "object" || msg.model === "<synthetic>") continue;

    const u = msg.usage;
    if (!u || typeof u !== "object") continue;
    const cc = u.cache_creation && typeof u.cache_creation === "object" ? u.cache_creation : {};
    const e1h = Number(cc.ephemeral_1h_input_tokens || 0);
    const e5m = Number(cc.ephemeral_5m_input_tokens || 0);
    const cr = Number(u.cache_read_input_tokens || 0);
    const ccTot = Number(u.cache_creation_input_tokens || 0);
    const inTok = Number(u.input_tokens || 0);
    const outTok = Number(u.output_tokens || 0);
    if (e1h <= 0 && e5m <= 0 && cr <= 0 && ccTot <= 0 && inTok <= 0 && outTok <= 0) continue;

    const ts = Date.parse(row.timestamp);
    if (Number.isNaN(ts)) continue;

    if (msg.id && !firstMsgTs.has(msg.id)) firstMsgTs.set(msg.id, ts);

    const modelKey = typeof msg.model === "string" ? msg.model : "";
    const rowTtl =
      e1h > 0 ? "1h" :
      e5m > 0 ? "5m" :
      (row.promptCacheRequested === "1h" || row.promptCacheRequested === "5m") ? row.promptCacheRequested :
      "";
    if (rowTtl) lastTtlByModel.set(modelKey, rowTtl);

    last = {
      ts,
      msgId: msg.id || "",
      requestRef: row.requestRef || "",
      modelKey,
      hasCache: e1h > 0 || e5m > 0 || cr > 0 || ccTot > 0,
      rowTtl,
    };
  }

  if (!last) return undefined;
  if (!last.hasCache) return null;

  const tag = last.rowTtl || lastTtlByModel.get(last.modelKey) || "5m";
  const baseMs =
    last.requestRef && reqTs.has(last.requestRef)
      ? reqTs.get(last.requestRef)
      : last.msgId && firstMsgTs.has(last.msgId)
        ? firstMsgTs.get(last.msgId)
        : last.ts;
  const ttl = tag === "1h" ? 3600 : 300;
  const remaining = Math.floor(ttl - (Date.now() - baseMs) / 1000);
  return { remaining, tag };
}

// ===== apply CCSL_HIDE (atoms; git=dir+branch, time=dur+ver) =====
if (isHidden("model")) s_model = "";
if (isHidden("effort")) s_effort = "";
if (isHidden("cost")) s_cost = "";
if (isHidden("ctx")) s_ctx = "";
if (isHidden("cache")) s_cache = "";
if (isHidden("dir")) s_dir = "";
if (isHidden("branch")) s_branch = "";
if (isHidden("git")) {
  s_dir = "";
  s_branch = "";
}
if (isHidden("duration")) s_dur = "";
if (isHidden("version")) s_ver = "";
if (isHidden("time")) {
  s_dur = "";
  s_ver = "";
}

// ===== assemble in CCSL_ORDER (unknown tokens ignored; empty segments skipped) =====
const segMap = {
  model: [s_model],
  effort: [s_effort],
  cost: [s_cost],
  ctx: [s_ctx],
  cache: [s_cache],
  git: [s_dir, s_branch],
  time: [s_dur, s_ver],
};
const groups = [];
for (const tok of ORDER.split(",")) {
  const segs = segMap[tok];
  if (!segs) continue;
  const g = segs.filter((x) => x).join("  ");
  if (g) groups.push(g);
}

process.stdout.write(groups.join(GSEP));
