// pi-session-pointer - keeps ~/.herdr/state/pi_sessions.tsv in sync with pi's
// ACTIVE session, including in-app switches (/resume, /new, forked sessions)
// and session renames (/name, including clearing the name), which the
// PowerShell `pi` wrapper (Invoke-PiManaged) cannot see.
//
// Companion to: Invoke-PiManaged (Microsoft.PowerShell_profile.ps1)
//               herdr plugin event hooks (pane.moved / pane.closed / ...)
//
// State file contract v3 (TSV, 6 columns):
//   pane_id  pane_name  session_id  session_name  updated_at  session_file_path
//            session_model  project_path        (both optional; older rows may
//            have 3 or 6 fields - readers tolerate every shape)
//   one row per HERDR pane; "updated_at" column = YYYY-MM-DD.
//
//   pane_id          = "<workspace_id>:<tab_suffix>:<pane_suffix>", e.g.
//                      "w1:tG:p1G", built from the env Herdr injects
//                      (HERDR_WORKSPACE_ID / HERDR_TAB_ID / HERDR_PANE_ID).
//                      Deterministic across relaunches; re-keyed on moves by
//                      the pane.moved hook. Falls back to the raw pane handle
//                      when the newer env vars are absent.
//   pane_name        = "<ws_label>:<tab_label>[:<pane_label>]" — STRUCTURAL
//                      only (no session-name fallback). Empty when Herdr is
//                      unreachable; the popup live-upgrades per render.
//   session_id       = UUID from the session file name
//   session_name     = pi session name from the session file / event
//   session_file_path= the resumable session file (restore/prune key)
//
// Legacy rows (3-column v0.3.x and 6-column v0.4.x keyed by the raw pane
// handle) are accepted and upgraded on touch. `prune` upgrades the whole file.
//
// Only active when running inside a Herdr pane (HERDR_PANE_ID set) in TUI mode.
//
// Concurrency note: writes use a dir-lock + temp-file + atomic rename. The PS
// wrapper and the hook scripts use the same guard, so writers exclude each
// other. The atomic rename guarantees the file is never torn.
//
// @ts-nocheck

import fs from "node:fs";
import path from "node:path";
import os from "node:os";
import cp from "node:child_process";
import { performance } from "node:perf_hooks";

const PANE_ID = process.env.HERDR_PANE_ID;
const WORKSPACE_ID = process.env.HERDR_WORKSPACE_ID || "";
const TAB_ID = process.env.HERDR_TAB_ID || "";
const STATE_ROOT =
    process.env.HERDR_PI_STATE_ROOT ||
    path.join(os.homedir(), ".herdr", "state");

const STATE_FILE = path.join(STATE_ROOT, "pi_sessions.tsv");
const LOCK_DIR = path.join(STATE_ROOT, ".pi_sessions.lock");

const HEADER =
    "pane_id\tpane_name\tsession_id\tsession_name\tupdated_at\tsession_file_path\tsession_model\tproject_path";

/** Model id from a pi Model object (fields differ across pi versions). */
function modelIdOf(m: any): string {
    if (!m) return "";
    if (typeof m.modelId === "string" && m.modelId) return m.modelId;
    if (typeof m.id === "string" && m.id) return m.id;
    if (typeof m.name === "string" && m.name) return m.name;
    return "";
}

function enabled(): boolean {
    return !!PANE_ID && process.env.HERDR_ENV === "1";
}

/** Skip subagent/run-scoped session files - only the pane's top-level session counts. */
function isTopLevelSessionFile(file: string): boolean {
    if (!file) return false;

    const norm = file.replace(/\//g, "\\").toLowerCase();

    if (norm.includes("\\run-")) return false;
    if (norm.includes("\\subagent")) return false;

    return /\.(jsonl|json)$/.test(norm);
}

/** Last ':'-separated segment of a Herdr id ("w1:tG" -> "tG"). */
function idSuffix(id: string): string {
    if (!id) return "";

    const i = id.lastIndexOf(":");
    return i < 0 ? id : id.slice(i + 1);
}

/**
 * Composite pane key: "<workspace_id>:<tab_suffix>:<pane_suffix>".
 * Falls back to the raw pane handle when tab/workspace env ids are absent
 * (older Herdr, non-Herdr fallback panes).
 */
function buildPaneId(): string {
    if (!PANE_ID) return "";

    // Composite only for a real Herdr handle whose workspace matches the env -
    // a partial env override (test harness, stale env) must not produce a
    // mixed key; it falls back to the raw handle.
    if (
        WORKSPACE_ID &&
        TAB_ID &&
        PANE_ID.startsWith(WORKSPACE_ID + ":")
    ) {
        return [WORKSPACE_ID, idSuffix(TAB_ID), idSuffix(PANE_ID)].join(":");
    }

    return PANE_ID;
}

/** Same pane in the same workspace, any tab (post-move leftovers). */
function samePaneRegex(): RegExp | null {
    if (!PANE_ID || !WORKSPACE_ID) return null;

    return new RegExp(
        `^${WORKSPACE_ID}:[^:]*:${idSuffix(PANE_ID)}$`
    );
}

function sleepSync(ms: number): void {
    const until = performance.now() + ms;

    while (performance.now() < until) {
        /* bounded busy-wait (main thread) */
    }
}

function withLock<T>(fn: () => T, attemptsEnv?: number): T {
    // PI_RESTORE_LOCK_RETRIES overrides the budget (CI smoke tests use a larger one);
    // default 20 kept in sync with the PowerShell wrapper and hook scripts.
    const attempts =
        attemptsEnv ??
        (process.env.PI_RESTORE_LOCK_RETRIES
            ? Number(process.env.PI_RESTORE_LOCK_RETRIES)
            : 20);

    let acquired = false;

    for (let i = 0; i < attempts; i++) {
        try {
            // Parent recursively (may exist), lock dir EXCLUSIVELY:
            // recursive mkdir would silently succeed on an existing lock.
            fs.mkdirSync(path.dirname(LOCK_DIR), { recursive: true });
            fs.mkdirSync(LOCK_DIR);
            acquired = true;
            break;
        } catch {
            try {
                // TTL stale-lock recovery: 30s.
                const st = fs.statSync(LOCK_DIR);

                if (Date.now() - st.mtimeMs > 30000) {
                    fs.rmSync(LOCK_DIR, {
                        recursive: true,
                        force: true,
                    });
                }
            } catch {
                /* vanished or unreadable; just retry */
            }

            sleepSync(50);
        }
    }

    if (!acquired) {
        throw new Error(
            `Could not acquire pi session state lock: ${LOCK_DIR}`
        );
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

/**
 * "<workspace_label>:<tab_label>[:<pane_label>]" for this pane, from the live
 * Herdr snapshot. STRUCTURAL ONLY - the session name never appears here.
 *
 * Falls back to the composite pane id when Herdr is unavailable (the popup
 * live-upgrades pane_name per render; stale rows keep their last value).
 */
function resolvePaneDisplay(): string {
    const fallback = buildPaneId();

    try {
        const bin = process.env.HERDR_BIN_PATH || "herdr";

        const out = cp.execFileSync(bin, ["api", "snapshot"], {
            timeout: 2000,
            maxBuffer: 32 * 1024 * 1024,
            encoding: "utf8",
        });

        const json = JSON.parse(out);

        const s =
            (json && json.result && json.result.snapshot) ||
            (json && json.snapshot) ||
            json;

        if (!s || !Array.isArray(s.panes)) return fallback;

        const ws = new Map<string, string>();

        for (const w of Array.isArray(s.workspaces) ? s.workspaces : []) {
            if (w && w.workspace_id) {
                ws.set(
                    w.workspace_id,
                    typeof w.label === "string" ? w.label : ""
                );
            }
        }

        const tabs = new Map<string, string>();

        for (const t of Array.isArray(s.tabs) ? s.tabs : []) {
            if (t && t.tab_id) {
                tabs.set(
                    t.tab_id,
                    typeof t.label === "string" ? t.label : ""
                );
            }
        }

        const me = s.panes.find(
            (p: any) => p && p.pane_id === PANE_ID
        );

        if (!me) return fallback;

        const paneLabel =
            typeof me.label === "string" ? me.label : "";
        const tabLabel =
            (me.tab_id && tabs.get(me.tab_id)) || "";
        const wsLabel =
            ws.get(me.workspace_id) ||
            me.workspace_id ||
            "";

        const segments = [wsLabel, tabLabel, paneLabel].filter(
            (x) => x !== ""
        );

        return segments.length > 0
            ? segments.join(":")
            : fallback;
    } catch {
        return fallback;
    }
}

/**
 * Update this pane's row in pi_sessions.tsv.
 *
 * When overrideSessionName is true, sessionNameOverride is authoritative.
 * This is used by session_info_changed because Pi supplies the normalized
 * current name directly in event.name. An undefined name means it was cleared.
 *
 * When overrideSessionName is false, the name is read from the session file.
 * This is used during session_start and session resume.
 */
function updatePointerRow(
    sessionFile: string,
    ctx?: any,
    sessionNameOverride?: string,
    overrideSessionName = false,
    modelOverride?: string
): void {
    // Resolve everything BEFORE taking the lock (the snapshot call can take
    // ~100-300ms; holding the lock during it would starve concurrent writers).
    const paneDisplay = resolvePaneDisplay();
    const paneId = buildPaneId();
    const sessionId = sessionIdFrom(sessionFile);

    const sessionName = overrideSessionName
        ? (sessionNameOverride ?? "")
        : readSessionName(sessionFile);

    const today = new Date().toISOString().slice(0, 10);
    const newModel = modelOverride || modelIdOf(ctx?.model);
    const newProject = typeof ctx?.cwd === "string" ? ctx.cwd : "";

    withLock(() => {
        fs.mkdirSync(path.dirname(STATE_FILE), {
            recursive: true,
        });

        let lines: string[] = [];

        try {
            lines = fs
                .readFileSync(STATE_FILE, "utf8")
                .split(/\r?\n/)
                .filter((l) => l.trim().length > 0);
        } catch {
            /* first write */
        }

        // Normalise the header: an older file may still carry the 6-column
        // header while rows gain the optional session_model/project_path
        // columns. Drop any previous header line and put the canonical one first.
        lines = [HEADER, ...lines.filter((l) => !l.startsWith("pane_id\t"))];

        // Self-heal: drop malformed rows (torn reads must not propagate).
        // Legacy 3-column rows, v2 6-column rows (raw pane handle key) and
        // v3 6-column rows (composite key) are all valid; every variant of
        // THIS pane's row is replaced by the fresh v3 row.
        const [head, ...data] = lines;

        const samePane = samePaneRegex();

        // Keep the previously recorded model/project when this write has no
        // fresh value (e.g. a /name rename must not clear the model).
        const prev = data
            .map((l) => l.split("\t"))
            .find(
                (f) =>
                    f.length >= 6 &&
                    (f[0] === paneId ||
                        f[0] === PANE_ID ||
                        (samePane && samePane.test(f[0])))
            );
        const sessionModel = newModel || (prev && prev.length >= 7 ? prev[6] || "" : "");
        const projectPath = newProject || (prev && prev.length >= 8 ? prev[7] || "" : "");

        const keptData = data.filter((l) => {
            const n = l.split("\t").length;
            const isRow = n === 3 || n === 6 || n === 7 || n === 8;

            if (!isRow) return false;

            const key = l.split("\t")[0];

            return (
                key !== paneId &&
                key !== PANE_ID &&
                !(samePane && samePane.test(key))
            );
        });

        keptData.push(
            `${paneId}\t${paneDisplay}\t${sessionId}\t${sessionName}\t${today}\t${sessionFile}\t${sessionModel}\t${projectPath}`
        );

        const tmp = STATE_FILE + ".tmp";

        fs.writeFileSync(
            tmp,
            [head, ...keptData].join("\n") + "\n",
            "utf8"
        );

        fs.renameSync(tmp, STATE_FILE); // atomic on NTFS
    });
}

/**
 * Last session_info name from the session file via a bounded head+tail read.
 *
 * session_info sits near the top on creation and near renames later.
 * Used for session startup/resume; rename events use event.name directly.
 */
function readSessionName(file: string): string {
    let fd = -1;

    try {
        fd = fs.openSync(file, "r");

        const st = fs.fstatSync(fd);
        const win = 262144;
        const parts: string[] = [];

        const headLen = Math.min(st.size, win);
        const head = Buffer.alloc(headLen);

        fs.readSync(fd, head, 0, headLen, 0);
        parts.push(head.toString("utf8"));

        if (st.size > win) {
            const tailLen = Math.min(st.size - win, win);
            const tail = Buffer.alloc(tailLen);

            fs.readSync(fd, tail, 0, tailLen, st.size - tailLen);
            parts.push(tail.toString("utf8"));
        }

        let name = "";

        for (const line of parts.join("\n").split(/\r?\n/)) {
            const k = line.indexOf('"type":"session_info"');
            if (k < 0) continue;

            const m = /"name":"((?:[^"\\]|\\.)*)"/.exec(line.slice(k));

            if (m) {
                try {
                    name = JSON.parse(`"${m[1]}"`);
                } catch {
                    name = m[1];
                }
            }
        }

        return name;
    } catch {
        return "";
    } finally {
        if (fd >= 0) {
            try {
                fs.closeSync(fd);
            } catch {
                /* ignore */
            }
        }
    }
}

/** Session UUID from a session file name (falls back to the full basename). */
function sessionIdFrom(file: string): string {
    const b = path.basename(file).replace(/\.(jsonl|json)$/i, "");
    let u = b;

    for (;;) {
        const k = u.indexOf("_");
        if (k < 0) break;

        u = u.slice(k + 1);
    }

    const uuid =
        u.length === 36 &&
        u[8] === "-" &&
        u[13] === "-" &&
        u[18] === "-" &&
        u[23] === "-";

    return uuid ? u : b;
}

export default function (pi: any) {
    if (!enabled()) return;

    pi.on("session_start", (event: any, ctx: any) => {
        if (ctx?.mode !== "tui") return;

        try {
            const file = ctx?.sessionManager?.getSessionFile?.();

            if (
                typeof file === "string" &&
                isTopLevelSessionFile(file)
            ) {
                updatePointerRow(file, ctx);
            }
        } catch {
            /* never break pi over pointer bookkeeping */
        }
    });

    // /name rename or clear:
    // Pi emits session_info_changed with event.name containing the current
    // normalized name, or undefined when the name has been cleared.
    //
    // Use event.name directly instead of rereading the session file. This
    // ensures the TSV is updated immediately and handles clearing explicitly.
    //
    // The binding (pane_id, session_file_path) does not change here, but
    // session_name and updated_at are refreshed in place.
    pi.on("session_info_changed", (event: any, ctx: any) => {
        if (ctx?.mode !== "tui") return;

        try {
            const file = ctx?.sessionManager?.getSessionFile?.();

            if (
                typeof file === "string" &&
                isTopLevelSessionFile(file)
            ) {
                updatePointerRow(file, ctx, event?.name, true);
            }
        } catch {
            /* never break pi over pointer bookkeeping */
        }
    });

    // /model (and the model cycle keys / restore): persist the model in the
    // store immediately, so the popup reflects it before the session file is
    // written (a fresh session's file is created lazily, on the first turn).
    pi.on("model_select", (event: any, ctx: any) => {
        if (ctx?.mode !== "tui") return;

        try {
            const file = ctx?.sessionManager?.getSessionFile?.();

            if (
                typeof file === "string" &&
                isTopLevelSessionFile(file)
            ) {
                updatePointerRow(
                    file,
                    ctx,
                    undefined,
                    false,
                    modelIdOf(event?.model)
                );
            }
        } catch {
            /* never break pi over pointer bookkeeping */
        }
    });
}
