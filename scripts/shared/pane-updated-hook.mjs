// pane-updated-hook - Herdr event hook for "pane.updated".
//
// Refreshes the row's STRUCTURAL pane_name (<ws_label>:<tab_label>[:<pane_label>])
// when Herdr reports pane property changes (tab/pane/workspace renames), so the
// store itself stays current between pi session events. Renames of the session
// are NOT handled here (session_name updates via the pi extension /name events).
//
// Event payload (HERDR_PLUGIN_EVENT_JSON): pane_updated { pane: PaneInfo } with
// pane_id, tab_id, workspace_id, label, terminal_title, ...
//
// Cheap paths first: no row for the pane (no binding yet) -> exit without
// touching anything; computed structural name unchanged -> exit without a lock.
// Only an actual name change takes the shared lock and rewrites the row.
//
// Test hook: PI_RESTORE_SNAPSHOT_FILE - read the snapshot from a file instead of
// spawning herdr (sandboxed smoke tests).
//
// Writes under the shared dir-lock + tmp + atomic rename (contract v3).

import fs from "node:fs";
import path from "node:path";
import os from "node:os";
import cp from "node:child_process";
import { performance } from "node:perf_hooks";

const STATE_ROOT =
    process.env.HERDR_PI_STATE_ROOT ||
    path.join(os.homedir(), ".herdr", "state");
const STATE_FILE = path.join(STATE_ROOT, "pi_sessions.tsv");
const LOCK_DIR = path.join(STATE_ROOT, ".pi_sessions.lock");

function idSuffix(id) {
    if (!id) return "";
    const i = id.lastIndexOf(":");
    return i < 0 ? id : id.slice(i + 1);
}

function composePaneId(wsId, tabId, paneId) {
    if (!wsId || !tabId || !paneId) return "";
    return [wsId, idSuffix(tabId), idSuffix(paneId)].join(":");
}

function deepFind(obj, key) {
    if (!obj || typeof obj !== "object") return undefined;
    if (obj[key] !== undefined) return obj[key];

    for (const v of Object.values(obj)) {
        if (v && typeof v === "object") {
            const found = deepFind(v, key);
            if (found !== undefined) return found;
        }
    }

    return undefined;
}

/** Snapshot JSON: PI_RESTORE_SNAPSHOT_FILE override, else `herdr api snapshot`. */
function readSnapshot() {
    const override = process.env.PI_RESTORE_SNAPSHOT_FILE;
    if (override) {
        try { return fs.readFileSync(override, "utf8"); } catch { return ""; }
    }
    const bin = process.env.HERDR_BIN_PATH || "herdr";
    try {
        return cp.execFileSync(bin, ["api", "snapshot"], {
            timeout: 2000,
            maxBuffer: 32 * 1024 * 1024,
            encoding: "utf8",
        });
    } catch {
        return "";
    }
}

function parseSnapshot(raw) {
    const snap = { ws: new Map(), tab: new Map(), pane: new Map(), raw: [] };
    if (!raw) return snap;
    let json;
    try { json = JSON.parse(raw); } catch { return snap; }
    const s =
        (json && json.result && json.result.snapshot) ||
        (json && json.snapshot) ||
        json;
    if (!s || typeof s !== "object") return snap;
    for (const w of Array.isArray(s.workspaces) ? s.workspaces : []) {
        if (w && w.workspace_id) {
            snap.ws.set(w.workspace_id, typeof w.label === "string" ? w.label : "");
        }
    }
    for (const t of Array.isArray(s.tabs) ? s.tabs : []) {
        if (t && t.tab_id) {
            snap.tab.set(t.tab_id, typeof t.label === "string" ? t.label : "");
        }
    }
    for (const p of Array.isArray(s.panes) ? s.panes : []) {
        if (!p || !p.pane_id) continue;
        snap.pane.set(String(p.pane_id), {
            wsId: typeof p.workspace_id === "string" ? p.workspace_id : "",
            tabId: typeof p.tab_id === "string" ? p.tab_id : "",
            label: typeof p.label === "string" ? p.label : "",
        });
        snap.raw.push(String(p.pane_id));
    }
    return snap;
}

/** Structural pane name "<ws_label>:<tab_label>[:<pane_label>]", "" if unresolvable. */
function structuralName(snap, paneId, fallback) {
    const me = snap.pane.get(String(paneId));
    if (!me) return fallback;
    const wsLabel = snap.ws.get(me.wsId) || me.wsId || "";
    const tabLabel = snap.tab.get(me.tabId) || "";
    const segments = [wsLabel, tabLabel, me.label].filter((x) => x !== "");
    return segments.length > 0 ? segments.join(":") : fallback;
}

function sleepSync(ms) {
    const until = performance.now() + ms;
    while (performance.now() < until) {
        /* bounded busy-wait (main thread) */
    }
}

function withLock(fn) {
    let acquired = false;

    for (let i = 0; i < 20; i++) {
        try {
            fs.mkdirSync(path.dirname(LOCK_DIR), { recursive: true });
            fs.mkdirSync(LOCK_DIR);
            acquired = true;
            break;
        } catch {
            try {
                const st = fs.statSync(LOCK_DIR);
                if (Date.now() - st.mtimeMs > 30000) {
                    fs.rmSync(LOCK_DIR, { recursive: true, force: true });
                }
            } catch {
                /* vanished or unreadable; just retry */
            }
            sleepSync(50);
        }
    }

    if (!acquired) {
        throw new Error(`Could not acquire pi session state lock: ${LOCK_DIR}`);
    }

    try {
        return fn();
    } finally {
        try {
            fs.rmdirSync(LOCK_DIR);
        } catch {
            /* best effort */
        }
    }
}

function main() {
    const raw = process.env.HERDR_PLUGIN_EVENT_JSON || "";

    let ev;
    try {
        ev = JSON.parse(raw);
    } catch {
        console.error("[pane-updated-hook] unparseable HERDR_PLUGIN_EVENT_JSON");
        process.exit(0);
    }

    const pane = deepFind(ev, "pane") || {};
    const paneId = typeof pane.pane_id === "string" ? pane.pane_id : "";
    const tabId = typeof pane.tab_id === "string" ? pane.tab_id : "";
    const wsId = typeof pane.workspace_id === "string" ? pane.workspace_id : "";
    const key = composePaneId(wsId, tabId, paneId);
    const paneSuffix = idSuffix(paneId);

    if (!key) {
        console.error("[pane-updated-hook] incomplete pane_updated payload; ignored");
        process.exit(0);
    }

    // ---- cheap pass: no lock, read-only ----
    let lines = [];
    try {
        lines = fs
            .readFileSync(STATE_FILE, "utf8")
            .split(/\r?\n/)
            .filter((l) => l.trim().length > 0);
    } catch {
        return; // no store yet: no binding to refresh
    }

    const samePane = new RegExp(`^${wsId}:[^:]*:${paneSuffix}$`);
    let rowIndex = -1;
    let storedName = null;
    let isLegacy = false;

    for (let i = 1; i < lines.length; i++) {
        const f = lines[i].split("\t");
        if (f.length !== 3 && f.length !== 6) continue;
        const k = f[0];
        const match =
            k === key ||
            k === paneId || // legacy v2 raw-handle row
            samePane.test(k); // post-move leftovers, same workspace
        if (match) {
            rowIndex = i;
            storedName = f.length === 6 ? f[1] : "";
            isLegacy = f.length === 3;
            break;
        }
    }

    if (rowIndex < 0) return; // no binding yet: the next session event writes the row
    if (isLegacy) return; // legacy rows upgrade via prune / other hooks

    // ---- resolve the structural name (snapshot; test-overridable) ----
    const snap = parseSnapshot(readSnapshot());
    const newName = structuralName(snap, paneId, storedName || "");

    if (!newName || newName === storedName) return; // nothing changed: no write

    // ---- take the lock only for the actual write ----
    withLock(() => {
        let cur = [];
        try {
            cur = fs
                .readFileSync(STATE_FILE, "utf8")
                .split(/\r?\n/)
                .filter((l) => l.trim().length > 0);
        } catch {
            return; // store vanished: nothing to refresh
        }

        for (let i = 1; i < cur.length; i++) {
            const f = cur[i].split("\t");
            if (f.length !== 6) continue;
            const k = f[0];
            if (
                k === key ||
                k === paneId ||
                samePane.test(k)
            ) {
                if (f[1] === newName) return; // another writer got it first
                f[1] = newName;
                cur[i] = f.join("\t");
                break;
            }
        }

        fs.mkdirSync(path.dirname(STATE_FILE), { recursive: true });

        const tmp = STATE_FILE + ".tmp";
        fs.writeFileSync(tmp, cur.join("\n") + "\n", "utf8");
        fs.renameSync(tmp, STATE_FILE); // atomic
    });
}

main();
