// snapshot-map - enriches the session-pointer store rows for the status
// renderers (status-pane.mjs popup, status.sh / status.ps1 one-shot views).
// Plain .mjs (no type annotations): it is executed by node directly.
//
// Usage:  <herdr api snapshot> | node snapshot-map.mjs <state_file> [cache_file]
//         <herdr api snapshot> | node snapshot-map.mjs --pane-ids
//           (pane-ids mode: prints "LIVE-PANES" followed by one live pane_id
//            per line when a snapshot was reachable and non-empty; nothing
//            otherwise - prune uses this to gate the pane-gone criterion)
//
// stdin : snapshot JSON from `herdr api snapshot` (may be empty/invalid - then
//         stored names are shown as-is and live panes cannot be classified).
// stdout: one enriched row per state-file data row - the state-file row format
//         (contract v3) plus the classification and model columns:
//           pane_id \t pane_name \t session_id \t session_name \t updated_at \t session_file_path \t state \t model
//         model = the session's current model id (last `model_change` entry in
//         the session file, else the last assistant message's model); for a
//         live session that has not recorded one yet, pi's configured default
//         (`defaultModel` in <cwd>/.pi/settings.json, then
//         ~/.pi/agent/settings.json); "" when unknown (name: rows, missing
//         files, unreadable sessions, no configured default).
//         state = "live"  the pane exists in the live snapshot at the row's
//                         own position (v3: exact ws:tab:pane match)
//                 "stale" the pane exists but NOT at the row's position
//                         (moved without a successful pane.moved hook) -
//                         ANOMALY: the row no longer matches the layout
//                 "gone"  snapshot reachable but the pane does not exist at
//                         all (pane/tab/workspace closed without a successful
//                         close hook) - ANOMALY: the row can never match again
//                 ""      no snapshot available (no judgement - renderers show
//                         the stored table verbatim)
//         With hooks keeping the store exact, stale/gone are ANOMALIES, not
//         routine state: renderers surface them in a conditional
//         "STALE (operator attention)" section, never as normal rows.
//
// Enrichment rules:
//   - live panes: pane_name is rebuilt STRUCTURALLY from the live snapshot
//     ("<ws_label>:<tab_label>[:<pane_label>]" - explicit pane label last
//     segment, no session-name fallback). session_name refreshes from the
//     live terminal title for the pane's exact session. Renames show up
//     within one refresh without any store write.
//   - stale/gone/no-snapshot rows: stored values verbatim; when a row lacks a
//     session_name, the session file itself is scanned (last "session_info"
//     name; mtime-guarded cache; cache_file rows are `path\tmtimeMs\tname`).
//   - legacy 3-column rows (pane_id, session_name=path, updated) and v2
//     6-column rows keyed by the raw pane handle are upgraded in memory:
//     session_id derived from the file name, names resolved as above.
//     `prune` persists the upgrade for kept rows.
//   - pointer resolution (display only): a stored value that is not a file and
//     is not a `name:` row (bare file name, UUID, displaced path) is mapped to
//     the existing session file it identifies - by file name first, then by the
//     session's "session_info" name - so the popup shows the session a restore
//     would open (real name, id, model) instead of "(unnamed)"/"(unknown)".
//     The store is never written; `prune`/the wrapper do the persistent repair.
//   - display fallbacks: "(unresolved)" ids for `name:` rows, "(missing)" when
//     a session file is gone and the pane is not live, "(unnamed)" otherwise.
//   - non-Herdr keys (wt_..., pane_...) get state "" when a snapshot is
//     available: they are real bindings outside Herdr, never anomalies.
//
// Never exits non-zero and never fails the render.
// @ts-nocheck

import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { pathToFileURL } from "node:url";

const argv = process.argv.slice(2);
const paneIdsMode = argv[0] === "--pane-ids";
const syncMode = argv[0] === "--sync";
const stateFile = paneIdsMode || syncMode ? argv[1] : argv[0];
const cacheFile = paneIdsMode ? argv[2] : argv[1];

function readStdin() {
  try { return fs.readFileSync(0, "utf8"); } catch { return ""; }
}

/** Extract the session name from a pi terminal title: "pi - <name> - <cwd>".
 *  Only full 3-part titles count: a fresh, not-yet-named session titles as
 *  "pi - <cwd>" (one separator) and must yield "" - never the cwd itself. */
function nameFromTitle(title) {
  if (typeof title !== "string") return "";
  const i = title.indexOf(" - ");
  if (i < 0) return "";
  const j = title.lastIndexOf(" - ");
  if (j <= i) return "";
  return title.slice(i + 3, j).trim();
}

function basename(p) {
  return p.slice(Math.max(p.lastIndexOf("\\"), p.lastIndexOf("/")) + 1);
}

/** Last ':'-separated segment of a Herdr id ("w1:tG" -> "tG"). */
function idSuffix(id) {
  if (!id) return "";
  const i = id.lastIndexOf(":");
  return i < 0 ? id : id.slice(i + 1);
}

/** Session id from a stored pointer value (path or `name:<value>`). */
function sessionIdFrom(value) {
  if (value.startsWith("name:")) return "(unresolved)";
  let b = basename(value).replace(/\.(jsonl|json)$/i, "");
  // strip the "YYYY-MM-DDTHH-MM-SS-mmmZ_" prefix; the remainder is the UUID
  let u = b;
  for (;;) {
    const k = u.indexOf("_");
    if (k < 0) break;
    u = u.slice(k + 1);
  }
  const uuid =
    u.length === 36 &&
    u[8] === "-" && u[13] === "-" && u[18] === "-" && u[23] === "-";
  return uuid ? u : b;
}

const UUID_RE = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;

// ---- pointer resolution (display only) ---------------------------------------
// Sessions live under <root>/<project-scope>/<ts>_<uuid>.jsonl; a stored value
// may be a bare name/UUID (older writers) or a path from another machine/cwd.

function sessionsRoot() {
  if (process.env.PI_RESTORE_SESSIONS_ROOT) return process.env.PI_RESTORE_SESSIONS_ROOT;
  return path.join(os.homedir(), ".pi", "agent", "sessions");
}

let listingCache = { at: 0, files: [] };

/** Session files under the root, newest first (30 s process cache). */
function listSessionFiles() {
  if (listingCache.files.length && Date.now() - listingCache.at < 30000) return listingCache.files;
  const files = [];
  const walk = (dir, depth) => {
    if (depth > 4) return;
    let ents = [];
    try { ents = fs.readdirSync(dir, { withFileTypes: true }); } catch { return; }
    for (const e of ents) {
      const full = path.join(dir, e.name);
      if (e.isDirectory()) { walk(full, depth + 1); continue; }
      if (!e.isFile() || !/\.jsonl$/i.test(e.name)) continue;
      let mtime = 0;
      try { mtime = fs.statSync(full).mtimeMs; } catch { /* keep 0 */ }
      files.push({ p: full, mtime });
    }
  };
  walk(sessionsRoot(), 0);
  files.sort((a, b) => b.mtime - a.mtime);
  listingCache = { at: Date.now(), files };
  return files;
}

function readHead(p, bytes) {
  let fd = -1;
  try {
    fd = fs.openSync(p, "r");
    const buf = Buffer.alloc(bytes);
    const n = fs.readSync(fd, buf, 0, bytes, 0);
    return buf.toString("utf8", 0, n);
  } catch {
    return "";
  } finally {
    if (fd >= 0) { try { fs.closeSync(fd); } catch { /* ignore */ } }
  }
}

// ---- pi's configured default model (before a session records its own) -------

let defaultModelCache = { at: 0, value: undefined };

/** `defaultModel` from pi's settings: project `.pi/settings.json` first, then
 *  the global settings file (PI_RESTORE_SETTINGS_FILE overrides it for tests). */
function configuredDefaultModel(cwd) {
  if (defaultModelCache.value !== undefined && Date.now() - defaultModelCache.at < 30000) {
    return defaultModelCache.value;
  }
  const candidates = [];
  if (cwd) candidates.push(path.join(cwd, ".pi", "settings.json"));
  if (process.env.PI_RESTORE_SETTINGS_FILE) candidates.push(process.env.PI_RESTORE_SETTINGS_FILE);
  candidates.push(path.join(os.homedir(), ".pi", "agent", "settings.json"));
  let value = "";
  for (const p of candidates) {
    try {
      const j = JSON.parse(fs.readFileSync(p, "utf8"));
      if (j && typeof j.defaultModel === "string" && j.defaultModel) { value = j.defaultModel; break; }
    } catch { /* next candidate */ }
  }
  defaultModelCache = { at: Date.now(), value };
  return value;
}

const resolvedMemo = new Map(); // stored value -> resolved file ("": none)

/** Map a stored pointer to an existing session file, or "" when not resolvable. */
function resolveSessionValue(value) {
  if (!value || value.startsWith("name:")) return "";
  const memo = resolvedMemo.get(value);
  if (memo !== undefined) return memo;
  let out = "";
  try { if (fs.statSync(value).isFile()) out = value; } catch { /* not a file */ }
  if (!out) {
    const leaf = basename(value).toLowerCase();
    const files = listSessionFiles();
    if (leaf) {
      const byName = files.find((f) => basename(f.p).toLowerCase().includes(leaf));
      if (byName) out = byName.p;
    }
    if (!out) {
      const lit = `"name":"${value}"`;
      for (const f of files.slice(0, 200)) {
        if (readHead(f.p, 4096).includes(lit)) { out = f.p; break; }
      }
    }
  }
  resolvedMemo.set(value, out);
  return out;
}

// ---- snapshot ----------------------------------------------------------------

function parseSnapshot(raw) {
  const snap = { ws: new Map(), tab: new Map(), pane: new Map(), raw: [], available: false };
  if (!raw) return snap;
  let json;
  try { json = JSON.parse(raw); } catch { return snap; }
  const s = (json && json.result && json.result.snapshot) || (json && json.snapshot) || json;
  if (!s || typeof s !== "object") return snap;
  snap.available = Array.isArray(s.panes) || Array.isArray(s.workspaces);
  for (const w of Array.isArray(s.workspaces) ? s.workspaces : []) {
    if (w && w.workspace_id) snap.ws.set(w.workspace_id, typeof w.label === "string" ? w.label : "");
  }
  for (const t of Array.isArray(s.tabs) ? s.tabs : []) {
    if (t && t.tab_id) snap.tab.set(t.tab_id, typeof t.label === "string" ? t.label : "");
  }
  for (const p of Array.isArray(s.panes) ? s.panes : []) {
    if (!p || !p.pane_id) continue;
    const rec = {
      wsId: typeof p.workspace_id === "string" ? p.workspace_id : "",
      tabId: typeof p.tab_id === "string" ? p.tab_id : "",
      agentProgram: typeof p.agent === "string" ? p.agent : "",
      label: typeof p.label === "string" ? p.label : "",
      titleName: nameFromTitle(p.terminal_title) || nameFromTitle(p.terminal_title_stripped),
      agentPath: p && p.agent_session && typeof p.agent_session.value === "string" ? p.agent_session.value : "",
      cwd: typeof p.cwd === "string" ? p.cwd : "",
    };
    // exact v3 position: "<ws_id>:<tab_suffix>:<pane_suffix>"
    snap.pane.set(`${rec.wsId}:${idSuffix(rec.tabId)}:${idSuffix(p.pane_id)}`, rec);
    // raw pane presence: "<ws_id>:<pane_suffix>" (v2 handle shape + move lookup)
    snap.pane.set(`${rec.wsId}:${idSuffix(p.pane_id)}`, rec);
    snap.pane.set(String(p.pane_id), rec); // live raw handle ("w1:p1G")
    snap.raw.push(String(p.pane_id));
  }
  return snap;
}

/** Structural pane name "<ws_label>:<tab_label>[:<pane_label>]". */
function structuralName(snap, p, fallback) {
  const paneLabel = typeof p.label === "string" ? p.label : "";
  const tabLabel = snap.tab.get(p.tabId) || "";
  const wsLabel = snap.ws.get(p.wsId) || p.wsId || "";
  const segments = [wsLabel, tabLabel, paneLabel].filter((x) => x !== "");
  return segments.length > 0 ? segments.join(":") : fallback;
}

// ---- session-file name/model cache (mtime-guarded, best-effort) --------------
// in-memory: path -> { mtime: number, name: string, model: string };
// mtime -1 = file missing

function loadCache(file) {
  const c = new Map();
  if (!file) return c;
  let text = "";
  try { text = fs.readFileSync(file, "utf8"); } catch { return c; }
  for (const line of text.split(/\r?\n/)) {
    const t = line.split("\t");
    if ((t.length === 3 || t.length === 4) && t[0]) c.set(t[0], { mtime: Number(t[1]), name: t[2], model: t[3] || "" });
  }
  return c;
}

function saveCache(c, file) {
  if (!file) return;
  try {
    const out = [...c.entries()].map(([p, e]) => `${p}\t${e.mtime}\t${e.name}\t${e.model || ""}`);
    fs.writeFileSync(file, out.join("\n") + "\n", "utf8");
  } catch { /* cache is best-effort */ }
}

/** Last session_info name + current model from the session file.
 *  model = last `model_change` (`modelId`); falls back to the last assistant
 *  message's `model` when the session never recorded a model change. */
function scanSessionFile(p) {
  let text = "";
  try { text = fs.readFileSync(p, "utf8"); } catch { return { name: "", model: "" }; }
  let name = "";
  let model = "";
  for (const line of text.split(/\r?\n/)) {
    if (line.includes('"type":"session_info"')) {
      const k = line.indexOf('"type":"session_info"');
      const m = /"name":"((?:[^"\\]|\\.)*)"/.exec(line.slice(k));
      if (m) {
        try { name = JSON.parse(`"${m[1]}"`); } catch { name = m[1]; }
      }
      continue;
    }
    if (line.includes('"type":"model_change"')) {
      try {
        const j = JSON.parse(line);
        if (typeof j.modelId === "string" && j.modelId) model = j.modelId;
      } catch { /* keep the previous model */ }
      continue;
    }
    if (!model && line.includes('"role":"assistant"')) {
      try {
        const j = JSON.parse(line);
        const m = j && j.message && j.message.model;
        if (typeof m === "string" && m) model = m;
      } catch { /* ignore malformed line */ }
    }
  }
  return { name, model };
}

/** Cached, mtime-guarded name+model lookup. Returns empty strings for missing files. */
function cachedSessionInfo(p, cache) {
  let mtime = -1;
  try { mtime = fs.statSync(p).mtimeMs; } catch { mtime = -1; }
  const hit = cache.get(p);
  if (hit && (mtime === -1 || hit.mtime === mtime)) return hit; // unchanged (or vanished after a good scan)
  const info = mtime === -1 ? { name: "", model: "" } : scanSessionFile(p);
  cache.set(p, { mtime, name: info.name, model: info.model });
  return cache.get(p);
}

function samePath(a, b) {
  return a === b || a.toLowerCase() === b.toLowerCase();
}

/** Herdr-shaped row key: "<ws>:<tab>:<pane>" (v3) or "<ws>:<pane>" (v2).
 *  NEVER the outside-Herdr fallback keys (wt: / pane_) - those are real
 *  bindings outside Herdr and must not be classified as gone/anomalies. */
function isHerdrKey(key) {
  return /^[A-Za-z0-9_.-]+:[^:]+(:[^:]+)?$/.test(key) &&
         /^[a-z]/i.test(key.split(":")[0]) &&
         !/^(wt:|pane_)/.test(key);
}

function classify(pane, snap) {
  // returns { state, p }
  if (!snap.available) return { state: "", p: snap.pane.get(pane) || null };
  if (!isHerdrKey(pane)) return { state: "", p: null }; // outside Herdr: no judgement
  const parts = pane.split(":");
  if (parts.length === 3) {
    // v3 composite: exact position, else pane exists elsewhere = moved
    const exact = snap.pane.get(pane);
    if (exact) return { state: "live", p: exact };
    const byPane = snap.pane.get(`${parts[0]}:${parts[2]}`);
    if (byPane) return { state: "stale", p: byPane };
    return { state: "gone", p: null };
  }
  // v2 raw handle: direct live lookup only
  const p = snap.pane.get(pane);
  if (p) return { state: "live", p };
  return { state: "gone", p: null };
}

function sleepSync(ms) {
  const until = performance.now() + ms;
  while (performance.now() < until) {
    /* bounded busy-wait (main thread) */
  }
}

/** Run fn under the shared state-dir lock (same constants as the hooks/writers). */
function withStateLock(stateRoot, fn) {
  const lockDir = path.join(stateRoot, ".pi_sessions.lock");
  let acquired = false;
  for (let i = 0; i < 20; i++) {
    try {
      fs.mkdirSync(path.dirname(lockDir), { recursive: true });
      fs.mkdirSync(lockDir);
      acquired = true;
      break;
    } catch {
      try {
        const st = fs.statSync(lockDir);
        if (Date.now() - st.mtimeMs > 30000) {
          fs.rmSync(lockDir, { recursive: true, force: true });
        }
      } catch {
        /* vanished: retry */
      }
      sleepSync(50);
    }
  }
  if (!acquired) return null; // fail-open: the next trigger retries
  try {
    return fn();
  } finally {
    try { fs.rmdirSync(lockDir); } catch { /* best effort */ }
  }
}

/** Refresh the stored structural pane_name of LIVE rows against the snapshot.
 *
 *  A pane rename never changes the composite pane_id, so the only thing that can
 *  drift is the display name in column 2 (Herdr 0.9.5 has no `pane.updated`
 *  event). Only live rows are touched - a stale row's key does not match its
 *  pane's current position, so its labels must not be copied over. Idempotent:
 *  no drift means no lock and no write.
 *
 *  Returns the number of rows patched (0 when the file is already in sync). */
export function syncStructuralNames(stateFile, snapshotText) {
  if (!stateFile || !snapshotText) return 0;
  const snap = parseSnapshot(snapshotText);
  if (!snap.available || snap.raw.length === 0) return 0; // nothing to compare against

  // pass 1 (lock-free): find the drifted keys
  let lines = [];
  try {
    lines = fs.readFileSync(stateFile, "utf8").split(/\r?\n/).filter((l) => l.trim().length > 0);
  } catch {
    return 0;
  }
  const header = lines[0] && lines[0].startsWith("pane_id\t") ? lines[0] : null;
  const data = header ? lines.slice(1) : lines;

  const wanted = new Map(); // pane_id -> structural name
  for (const line of data) {
    const f = line.split("\t");
    if (f.length < 6) continue;
    const { state, p } = classify(f[0], snap);
    if (state !== "live" || !p) continue;
    const rebuilt = structuralName(snap, p, "");
    if (!rebuilt) continue;
    if (rebuilt !== (f[1] || "")) wanted.set(f[0], rebuilt);
  }
  if (wanted.size === 0) return 0;

  // pass 2 (locked): re-read, patch column 2 only, atomic write
  const patched = withStateLock(path.dirname(stateFile), () => {
    let rows = [];
    try {
      rows = fs.readFileSync(stateFile, "utf8").split(/\r?\n/).filter((l) => l.trim().length > 0);
    } catch {
      return 0;
    }
    let n = 0;
    const out = rows.map((line, i) => {
      if (i === 0 && line.startsWith("pane_id\t")) return line;
      const f = line.split("\t");
      if (f.length < 6) return line;
      const name = wanted.get(f[0]);
      if (name === undefined || name === (f[1] || "")) return line;
      f[1] = name;
      n++;
      return f.join("\t");
    });
    if (n === 0) return 0;
    const tmp = stateFile + "." + process.pid + ".sync.tmp";
    fs.writeFileSync(tmp, out.join("\n") + "\n", "utf8");
    fs.renameSync(tmp, stateFile); // atomic
    return n;
  });
  return typeof patched === "number" ? patched : 0;
}

/** Enrich state-file rows against a snapshot text. Exported for in-process
 *  popup renderers (status-pane.mjs); the CLI below uses the same function. */
export function enrichRows(rows, snapshotText, cacheFileArg) {
  const snap = parseSnapshot(snapshotText);
  const cache = loadCache(cacheFileArg);

  const out = [];
  for (const line of rows) {
    const f = line.split("\t");
    let pane, paneName, id, name, updated, value, storedModel = "", projectPath = "";
    if (f.length >= 6) {
      // contract v3 row; columns 7/8 (session_model, project_path) are optional
      pane = f[0]; paneName = f[1]; id = f[2]; name = f[3]; updated = f[4]; value = f[5];
      storedModel = (f[6] || "").trim();
      projectPath = (f[7] || "").trim();
    } else if (f.length >= 2) {
      // legacy 3-column row: pane_id, session_name=path, updated
      pane = f[0]; paneName = ""; id = ""; name = ""; updated = f[2] || ""; value = f[1];
    } else {
      continue;
    }

    const { state, p } = classify(pane, snap);

    if (state === "live" && p) {
      // live refresh (renames show up here without any store write);
      // pane_name is STRUCTURAL (v3) - rebuild from snapshot labels
      const rebuilt = structuralName(snap, p, "");
      if (rebuilt) paneName = rebuilt;
    } else if (snap.available && state !== "") {
      if (!paneName) paneName = pane; // workspace gone: prefix impossible
    }

    // A stored value that is not a file (bare name/UUID, displaced path) is
    // mapped to the session file it identifies, so the row shows what restore
    // would open. Display only - the store is never written here.
    const resolved = resolveSessionValue(value);
    const lookup = resolved || value;
    if (!id || !UUID_RE.test(id)) {
      const sid = sessionIdFrom(lookup);
      if (sid) id = sid;
    }
    // one mtime-guarded scan per session file: fresh name + current model
    const info = lookup && !lookup.startsWith("name:") ? cachedSessionInfo(lookup, cache) : { name: "", model: "" };
    if (name) {
      // stored name stands, unless the live title has a fresher one
      if (p && p.agentPath && samePath(p.agentPath, lookup) && p.titleName) name = p.titleName;
    } else {
      if (p && p.agentPath && samePath(p.agentPath, lookup) && p.titleName) {
        name = p.titleName; // live title for the exact session this pane runs
      } else if (info.name) {
        name = info.name;
      } else if (value.startsWith("name:")) name = value.slice(5);
      else if (p) name = "(unnamed)"; // live pane, session not yet on disk/named
      else if (!fs.existsSync(lookup)) name = "(missing)";
      else name = "(unnamed)";
    }
    // Model precedence: the store's session_model (written by the extension on
    // session_start and on every /model select - the live truth, even before
    // the session file exists), then the session file, then pi's configured
    // default for a live session that has recorded nothing yet.
    let model = storedModel || info.model || "";
    if (!model && state === "live") {
      model = configuredDefaultModel((p && p.cwd) || projectPath);
    }
    paneName = paneName.replace(/[\t\r\n]+/g, " ").trim() || pane;
    name = name.replace(/[\t\r\n]+/g, " ").trim();
    id = id.replace(/[\t\r\n]+/g, " ").trim();
    model = model.replace(/[\t\r\n]+/g, " ").trim();

    out.push(`${pane}\t${paneName}\t${id}\t${name}\t${updated}\t${value}\t${state}\t${model}\t${projectPath}`);
  }
  saveCache(cache, cacheFileArg);
  return out;
}

function main() {
  if (paneIdsMode) {
    const snap = parseSnapshot(readStdin());
    if (snap.available && snap.raw.length > 0) {
      // RAW live pane handles only ("w1:p1G") - prune normalizes row keys
      // to "<ws>:<pane_suffix>" probes and matches against these.
      process.stdout.write(["LIVE-PANES", ...snap.raw].join("\n") + "\n");
    }
    return;
  }
  if (syncMode) {
    // --sync <state_file>: refresh drifted pane_name values (snapshot on stdin)
    const n = syncStructuralNames(argv[1], readStdin());
    process.stdout.write(String(n) + "\n");
    return;
  }
  if (stateFile === "--upgrade") {
    // --upgrade <state_file>: one line per LIVE Herdr pane:
    //   rawHandle \t compositeKey \t structuralPaneName
    // prune uses this to upgrade v2 raw-handle and legacy 3-col rows in place.
    const snap = parseSnapshot(readStdin());
    const out = [];
    for (const rawHandle of snap.raw) {
      const rec = snap.pane.get(rawHandle);
      if (!rec) continue;
      const composite = `${rec.wsId}:${idSuffix(rec.tabId)}:${idSuffix(rawHandle)}`;
      out.push(`${rawHandle}\t${composite}\t${structuralName(snap, rec, composite)}`);
    }
    if (out.length) process.stdout.write(out.join("\n") + "\n");
    return;
  }
  if (!stateFile) return;
  let rows = [];
  try {
    rows = fs.readFileSync(stateFile, "utf8").split(/\r?\n/).filter((l) => l.trim().length > 0);
  } catch { return; }
  rows = rows[0] && rows[0].startsWith("pane_id\t") ? rows.slice(1) : rows;

  const out = enrichRows(rows, readStdin(), cacheFile);
  if (out.length) process.stdout.write(out.join("\n") + "\n");
}

// CLI: only run when executed directly - the popup renderer imports
// enrichRows and must not trigger the CLI path.
let isCli = false;
try {
  isCli = !!(process.argv[1] && pathToFileURL(process.argv[1]).href === import.meta.url);
} catch { isCli = false; }
if (isCli) { try { main(); } catch { /* never fail the render */ } }
