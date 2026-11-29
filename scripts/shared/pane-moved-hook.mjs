// pane-moved-hook - Herdr event hook for "pane.moved".
//
// Re-keys the pane's row in ~/.herdr/state/pi_sessions.tsv when a pane moves
// between tabs or workspaces, so the binding (session file) FOLLOWS the pane
// and no stale window exists. Herdr does not emit fake close/create events
// for a moved terminal process - only this event carries previous_* ids.
//
// Receives HERDR_PLUGIN_EVENT_JSON with the pane_moved payload:
//   { type: "pane_moved", previous_pane_id, previous_workspace_id,
//     previous_tab_id, pane: { pane_id, tab_id, workspace_id, ... } }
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

const HEADER =
    "pane_id\tpane_name\tsession_id\tsession_name\tupdated_at\tsession_file_path\tsession_model\tproject_path";

function idSuffix(id) {
    if (!id) return "";
    const i = id.lastIndexOf(":");
    return i < 0 ? id : id.slice(i + 1);
}

function composePaneId(wsId, tabId, paneId) {
    if (!wsId || !tabId || !paneId) return "";
    return [wsId, idSuffix(tabId), idSuffix(paneId)].join(":");
}

/** Find a key by name anywhere in a parsed JSON payload. */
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

/**
 * "<ws_label>:<tab_label>[:<pane_label>]" for the moved pane, from the live
 * snapshot. Falls back to the previous stored pane_name when Herdr cannot be
 * reached (hook stays best-effort).
 */
function resolvePaneDisplay(newPaneId, fallback) {
    try {
        const json = JSON.parse(readSnapshot());
        const s =
            (json && json.result && json.result.snapshot) ||
            (json && json.snapshot) ||
            json;

        if (!s || !Array.isArray(s.panes)) return fallback;

        const ws = new Map();
        for (const w of Array.isArray(s.workspaces) ? s.workspaces : []) {
            if (w && w.workspace_id) {
                ws.set(w.workspace_id, typeof w.label === "string" ? w.label : "");
            }
        }

        const tabs = new Map();
        for (const t of Array.isArray(s.tabs) ? s.tabs : []) {
            if (t && t.tab_id) {
                tabs.set(t.tab_id, typeof t.label === "string" ? t.label : "");
            }
        }

        const me = s.panes.find((p) => p && p.pane_id === newPaneId);
        if (!me) return fallback;

        const paneLabel = typeof me.label === "string" ? me.label : "";
        const tabLabel = (me.tab_id && tabs.get(me.tab_id)) || "";
        const wsLabel = ws.get(me.workspace_id) || me.workspace_id || "";

        const segments = [wsLabel, tabLabel, paneLabel].filter((x) => x !== "");
        return segments.length > 0 ? segments.join(":") : fallback;
    } catch {
        return fallback;
    }
}

function main() {
    const raw = process.env.HERDR_PLUGIN_EVENT_JSON || "";

    let ev;
    try {
        ev = JSON.parse(raw);
    } catch {
        console.error("[pane-moved-hook] unparseable HERDR_PLUGIN_EVENT_JSON");
        process.exit(0);
    }

    const prevPane = deepFind(ev, "previous_pane_id");
    const prevWs = deepFind(ev, "previous_workspace_id");
    const prevTab = deepFind(ev, "previous_tab_id");
    const pane = deepFind(ev, "pane") || {};

    const newPaneId =
        (typeof pane.pane_id === "string" && pane.pane_id) || "";
    const newTabId =
        (typeof pane.tab_id === "string" && pane.tab_id) || "";
    const newWsId =
        (typeof pane.workspace_id === "string" && pane.workspace_id) || "";

    if (!prevPane || !newPaneId || !newTabId || !newWsId) {
        // Incomplete payload: a subsequent session event or prune reconciles.
        console.error("[pane-moved-hook] incomplete pane_moved payload; ignored");
        process.exit(0);
    }

    const oldComposite = composePaneId(
        typeof prevWs === "string" ? prevWs : "",
        typeof prevTab === "string" ? prevTab : "",
        typeof prevPane === "string" ? prevPane : ""
    );

    const newComposite = composePaneId(newWsId, newTabId, newPaneId);

    if (!oldComposite || oldComposite === newComposite) process.exit(0);

    const oldPaneSuffix = idSuffix(String(prevPane));
    const oldWsId = typeof prevWs === "string" ? prevWs : "";
    const samePane = oldWsId
        ? new RegExp(`^${oldWsId}:[^:]*:${oldPaneSuffix}$`)
        : null;

    withLock(() => {
        let lines = [];

        try {
            lines = fs
                .readFileSync(STATE_FILE, "utf8")
                .split(/\r?\n/)
                .filter((l) => l.trim().length > 0);
        } catch {
            return; // no store yet: no binding to move
        }

        const [head, ...data] = lines;

        let moved = null;

        const kept = data.filter((l) => {
            const n = l.split("\t").length;
            if (!(n === 3 || n >= 6)) return false; // drop malformed (6-8 cols valid)

            const key = l.split("\t")[0];

            if (key === newComposite) return false; // dedupe target key

            // Same physical pane: v3 same-workspace-suffix match, or a legacy
            // v2 row keyed by the raw pane handle (upgraded in place).
            if (
                key === oldComposite ||
                key === String(prevPane) ||
                (samePane && samePane.test(key))
            ) {
                moved = l;
                return false;
            }

            return true;
        });

        if (!moved) {
            // No binding yet for this pane (write-lag): nothing to move.
            // The pane's next pi session event writes a fresh v3 row.
            if (head) writeAll([head, ...kept]);
            return;
        }

        const f = moved.split("\t");

        // Row shapes: v3/v2 [pane_id, pane_name, session_id, session_name,
        // updated_at, session_file_path, (session_model), (project_path)] and
        // legacy 3-col [pane_id, pointer, updated]. Extra columns are carried
        // over unchanged (columns 7/8 are optional).
        let sessionFile, sessionId, sessionName, oldName, keepModel = "", keepProject = "";

        if (f.length === 3) {
            sessionFile = f[1];
            oldName = "";
            sessionName = "";
            sessionId = /^name:/.test(sessionFile)
                ? "(unresolved)"
                : path
                      .basename(sessionFile)
                      .replace(/\.(jsonl|json)$/i, "")
                      .split("_")
                      .pop() || "";
        } else {
            sessionFile = f[5];
            sessionId = f[2] || "";
            sessionName = f[3] || "";
            oldName = f[1] || "";
            keepModel = f[6] || "";
            keepProject = f[7] || "";
        }

        const paneName = resolvePaneDisplay(newComposite, oldName);
        const today = new Date().toISOString().slice(0, 10);

        kept.push(
            `${newComposite}\t${paneName}\t${sessionId}\t${sessionName}\t${today}\t${sessionFile}\t${keepModel}\t${keepProject}`
        );

        writeAll([head, ...kept]);
    });
}

function writeAll(rows) {
    fs.mkdirSync(path.dirname(STATE_FILE), { recursive: true });

    const body = rows.filter((l) => l.trim().length > 0);

    const tmp = STATE_FILE + ".tmp";

    fs.writeFileSync(
        tmp,
        [HEADER, ...body.filter((l) => !l.startsWith("pane_id\t"))].join("\n") + "\n",
        "utf8"
    );

    fs.renameSync(tmp, STATE_FILE); // atomic
}

main();
