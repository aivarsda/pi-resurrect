// pane-name-sync - Herdr [[startup]] hook.
//
// Herdr 0.9.5 has no `pane.updated` plugin event (registering it yields
// "unknown event"), so a pane/tab/workspace rename made while the popup was
// closed stays in the store until the next trigger. This hook runs once per
// Herdr server start and converges the stored structural pane_name of LIVE rows
// against the restored layout - as long as the popup is opened or prune runs,
// that is the only moment a rename needs catching.
//
// The server may fire startup hooks before panes are restored, so the snapshot
// is polled briefly (bounded); with nothing restored it exits as a quiet no-op.
// Only pane_name is rewritten, only when it drifted, under the shared lock.

import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { spawnSync } from "node:child_process";
import { syncStructuralNames } from "./snapshot-map.mjs";

const HERDR = process.env.HERDR_BIN_PATH || "herdr";
const STATE_ROOT =
  process.env.HERDR_PI_STATE_ROOT || path.join(os.homedir(), ".herdr", "state");
const STATE_FILE = path.join(STATE_ROOT, "pi_sessions.tsv");
const POLL_MS = 250;
const MAX_MS = 5000;

function readSnapshot() {
  const snapFile = process.env.PI_RESTORE_SNAPSHOT_FILE;
  if (snapFile) {
    try { return fs.readFileSync(snapFile, "utf8"); } catch { return ""; }
  }
  try {
    const r = spawnSync(HERDR, ["api", "snapshot"], {
      encoding: "utf8",
      timeout: 3000,
      windowsHide: true,
    });
    return r && r.status === 0 && r.stdout ? r.stdout : "";
  } catch {
    return "";
  }
}

function paneCount(text) {
  try {
    const j = JSON.parse(text);
    const s = (j.result && j.result.snapshot) || j.snapshot || j;
    return s && Array.isArray(s.panes) ? s.panes.length : 0;
  } catch {
    return 0;
  }
}

const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

(async () => {
  const started = Date.now();
  let text = "";
  for (;;) {
    text = readSnapshot();
    if (paneCount(text) > 0) break;
    if (Date.now() - started >= MAX_MS) break;
    await sleep(POLL_MS);
  }
  if (paneCount(text) === 0) process.exit(0); // panes not restored yet: no-op
  if (!fs.existsSync(STATE_FILE)) process.exit(0);
  try {
    const n = syncStructuralNames(STATE_FILE, text);
    if (n > 0) process.stdout.write(`[pane-name-sync] refreshed ${n} pane name(s)\n`);
  } catch {
    /* never fail a server start over a display name */
  }
})();
