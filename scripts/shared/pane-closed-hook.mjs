// pane-closed-hook - Herdr event hook for "pane.closed", "tab.closed" and
// "workspace.closed".
//
// Drops rows from ~/.herdr/state/pi_sessions.tsv whose pane binding can no
// longer exist, so the store stays exact and the popup's stale section only
// ever shows genuine anomalies (crash leftovers, failed hooks, deleted files).
//
// Event payloads (HERDR_PLUGIN_EVENT_JSON):
//   pane_closed      { pane_id, workspace_id }  (may also nest {"pane":{...}})
//   tab_closed       { closed_tab_id, closed_workspace_id }  - or {tab_id, workspace_id},
//                    also nested {"tab":{"tab_id":...}}; the plain "tab_id" form is
//                    what Herdr 0.9.5 sends and what used to be ignored
//   workspace_closed { closed_workspace_id }
//
// Removal predicates on the composite v3 key "<ws>:<tab>:<pane>":
//   pane_closed      -> "^<ws>:[^:]*:<paneSuffix>$"
//   tab_closed       -> "^<ws>:<tabSuffix>:"   (all panes of that tab)
//   workspace_closed -> "^<ws>:"               (all panes of that workspace)
//
// Idempotent; writes under the shared dir-lock + tmp + atomic rename.

import fs from "node:fs";
import path from "node:path";
import os from "node:os";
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

function escapeRe(s) {
    return s.replace(/[.*+?^${}()|[\]\\]/g, "\\$&");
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
    const eventName = process.env.HERDR_PLUGIN_EVENT || "";

    let ev;
    try {
        ev = JSON.parse(raw);
    } catch {
        console.error("[pane-closed-hook] unparseable HERDR_PLUGIN_EVENT_JSON");
        process.exit(0);
    }

    // Herdr has shipped more than one payload shape for these events, so look
    // for both the "closed_*" fields and the plain ones (also nested under the
    // entity object, e.g. {"tab":{"tab_id":...}}). pane.closed payloads may carry
    // a tab_id too - the event name decides which entity is authoritative.
    const paneId = deepFind(ev, "pane_id") || deepFind(ev, "closed_pane_id");
    const tabId = deepFind(ev, "closed_tab_id") || deepFind(ev, "tab_id");
    const wsId = deepFind(ev, "closed_workspace_id") || deepFind(ev, "workspace_id");
    const wsOf = (id) => String(wsId || String(id || "").split(":")[0] || "");

    let predicate = null;

    if (eventName === "workspace.closed") {
        if (wsId) predicate = new RegExp(`^${escapeRe(String(wsId))}:`);
    } else if (eventName === "tab.closed") {
        if (tabId) {
            predicate = new RegExp(
                `^${escapeRe(wsOf(tabId))}:${escapeRe(idSuffix(String(tabId)))}:`
            );
        }
    } else if (paneId) {
        predicate = new RegExp(
            `^${escapeRe(wsOf(paneId))}:[^:]*:${escapeRe(idSuffix(String(paneId)))}$`
        );
    } else if (tabId) {
        predicate = new RegExp(
            `^${escapeRe(wsOf(tabId))}:${escapeRe(idSuffix(String(tabId)))}:`
        );
    }

    if (!predicate) {
        console.error(
            "[pane-closed-hook] no close event recognized; ignored: " + raw.slice(0, 300)
        );
        process.exit(0);
    }

    withLock(() => {
        let lines = [];

        try {
            lines = fs
                .readFileSync(STATE_FILE, "utf8")
                .split(/\r?\n/)
                .filter((l) => l.trim().length > 0);
        } catch {
            return; // no store yet
        }

        const [head, ...data] = lines;

        const kept = data.filter((l) => {
            const n = l.split("\t").length;

            if (!(n === 3 || n >= 6)) return false; // drop malformed (6-8 cols valid)

            return !predicate.test(l.split("\t")[0]);
        });

        if (kept.length === data.length) return; // nothing to drop

        fs.mkdirSync(path.dirname(STATE_FILE), { recursive: true });

        const tmp = STATE_FILE + ".tmp";

        fs.writeFileSync(
            tmp,
            [head, ...kept].join("\n") + "\n",
            "utf8"
        );

        fs.renameSync(tmp, STATE_FILE); // atomic
    });
}

main();
