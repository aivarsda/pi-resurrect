// popup-open - opens the status popup with a height fitted to the store's
// content, capped at 60% of the terminal height. Shorter content shrinks the
// popup to fit; taller content keeps the 60% cap and the renderer scrolls the
// table (the ACTIONS footer stays pinned).
// Plain .mjs: executed by node directly, on both platforms.
//
// Usage:  node popup-open.mjs <plugin_id> <entrypoint> [state_file] [desired_cells] [term_rows] [--height-only]
//
// Why a raw socket request: `herdr plugin pane open` (CLI) exposes no size
// flags, but the plugin.pane.open socket request does ("optional width and
// height fields set their outer size as terminal cells or percentages").
// Transport: newline-delimited JSON over HERDR_SOCKET_PATH - a Unix domain
// socket on macOS/Linux, a named pipe on Windows (pipe name = "\\.\pipe\" +
// the full HERDR_SOCKET_PATH value, as Herdr names it).
//
// Height model (matches scripts/shared/status-pane.mjs):
//   content = rows + 2*workspaces + 6   (empty store: 8)
//   natural = content + 2               (popup chrome)
//   height  = clamp(natural, 8, floor(termRows * 0.60))
// termRows comes from the focused tab's area in `herdr api snapshot` (or
// PI_RESTORE_SNAPSHOT_FILE / the term_rows argument in tests).
// `--height-only` prints the computed height and exits (no socket, no popup).
//
// Exits 0 when the popup opened; ANY failure exits non-zero so the caller can
// fall back to the plain CLI open (manifest dimensions).
// @ts-nocheck

import net from "node:net";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { spawnSync } from "node:child_process";
import { syncStructuralNames } from "./snapshot-map.mjs";

const HEIGHT_ONLY = process.argv.includes("--height-only");
const [pluginId, entrypoint, stateFileArg, desiredArg, termArg] = process.argv.slice(2).filter((a) => a !== "--height-only");
const socketPath = process.env.HERDR_SOCKET_PATH || "";
const HERDR = process.env.HERDR_BIN_PATH || "herdr";
const isWin = process.platform === "win32";
const connectPath = isWin ? "\\\\.\\pipe\\" + socketPath : socketPath;

/** rows + distinct workspace groups of the store (matches the renderer). */
function storeLayout(file) {
  let lines = [];
  try {
    lines = fs.readFileSync(file, "utf8").split(/\r?\n/).filter((l) => l.trim().length > 0);
  } catch { return { rows: 0, groups: 0 }; }
  if (lines[0] && lines[0].startsWith("pane_id\t")) lines.shift();
  const groups = new Set();
  let rows = 0;
  for (const line of lines) {
    const f = line.split("\t");
    if (f.length < 5) continue;
    rows++;
    groups.add((f[0] || "").split(":")[0] || "(unknown)");
  }
  return { rows, groups: groups.size };
}

/** Terminal rows of the focused tab (snapshot file, else herdr, else arg/50). */
function readSnapshotText() {
  const snapFile = process.env.PI_RESTORE_SNAPSHOT_FILE;
  if (snapFile) {
    try { return fs.readFileSync(snapFile, "utf8"); } catch { return ""; }
  }
  try {
    const r = spawnSync(HERDR, ["api", "snapshot"], { encoding: "utf8", timeout: 3000, windowsHide: true });
    return r && r.status === 0 && r.stdout ? r.stdout : "";
  } catch { return ""; }
}

function termRows(text) {
  let h = 0;
  try {
    const j = JSON.parse(text);
    const s = (j.result && j.result.snapshot) || j.snapshot || j;
    const tab = s && s.focused_tab_id;
    const lay = s && Array.isArray(s.layouts) ? s.layouts.find((l) => l && l.tab_id === tab) : null;
    if (lay && lay.area && lay.area.height) h = lay.area.height;
  } catch { /* fall through */ }
  if (!h) h = parseInt(termArg, 10) || 0;
  if (!h || h < 20) h = 50;
  return h;
}

function fail(msg) {
  process.stderr.write("popup-open: " + msg + "\n");
  process.exit(1);
}

function sendRequest(req, timeoutMs) {
  return new Promise((resolve) => {
    const sock = net.connect(connectPath);
    let buf = "";
    const done = (v) => { try { sock.destroy(); } catch { /* ignore */ } clearTimeout(timer); resolve(v); };
    const timer = setTimeout(() => done(null), timeoutMs);
    sock.on("connect", () => {
      sock.write(JSON.stringify(req) + "\n");
    });
    sock.on("data", (d) => {
      buf += d.toString("utf8");
      const nl = buf.indexOf("\n");
      if (nl >= 0) {
        const line = buf.slice(0, nl);
        try {
          const parsed = JSON.parse(line);
          if (parsed.id === req.id) done(parsed);
        } catch { /* keep waiting for a parseable line */ }
      }
    });
    sock.on("error", () => done(null));
  });
}

async function main() {
  if (!pluginId || !entrypoint) fail("usage: node popup-open.mjs <plugin_id> <entrypoint> [state_file]");

  const stateFile = stateFileArg || (process.env.HERDR_PI_STATE_ROOT
    ? path.join(process.env.HERDR_PI_STATE_ROOT, "pi_sessions.tsv")
    : path.join(os.homedir(), ".herdr", "state", "pi_sessions.tsv"));
  const lay = storeLayout(stateFile);
  // content lines (header block + tree + one project-path line per row + two
  // blanks + footer) + 2 popup chrome
  const natural = (lay.rows === 0 ? 8 : 2 * lay.rows + lay.groups + 7) + 2;
  // one snapshot for both purposes: the height cap and the pane_name sync
  const snapText = readSnapshotText();
  const termH = termRows(snapText);
  if (!HEIGHT_ONLY && snapText) {
    // Pane renames have no Herdr event (0.9.5 rejects pane.updated): converge the
    // stored structural pane_name on every open. No-op when the file is in sync.
    try { syncStructuralNames(stateFile, snapText); } catch { /* best effort */ }
  }
  // Max 60% of the terminal: shorter content shrinks the popup to fit, taller
  // content keeps the cap and the renderer scrolls the table.
  const cap = Math.max(8, Math.floor(termH * 0.60));
  let height;
  if (desiredArg) {
    // legacy caller-supplied height (kept for direct/manual callers)
    const maxH = Math.floor(termH * 0.85);
    height = Math.max(12, Math.min(Math.max(parseInt(desiredArg, 10) || 0, 12), maxH));
  } else {
    height = Math.max(8, Math.min(natural, cap));
  }
  if (HEIGHT_ONLY) {
    process.stdout.write(String(height) + "\n");
    process.exit(0);
  }
  if (!socketPath) fail("HERDR_SOCKET_PATH not set");

  const openRequest = {
    id: "popup_open_" + Date.now(),
    method: "plugin.pane.open",
    params: {
      plugin_id: pluginId,
      entrypoint: entrypoint,
      placement: "popup",
      width: "80%",
      height: height,
      focus: true,
      env: {
        PI_SESSIONS_DEBUG: "1",
        PI_SESSIONS_REQUESTED_HEIGHT: String(height),
        PI_SESSIONS_AUTORESIZE: "1",
      },
    },
  };

  let resp = await sendRequest(openRequest, 3000);
  if (!resp) fail("no response from herdr socket");
  if (resp.error) {
    // Popups are EXCLUSIVE and live until closed: a stale/hidden popup from an
    // earlier open blocks every new one with `ui_busy`. Without this retry the
    // alt+s action dies silently (the shortcut looks broken). Close whatever
    // popup is open and try once more.
    if (resp.error.code === "ui_busy") {
      const closed = await sendRequest({ id: "popup_close_" + Date.now(), method: "popup.close", params: {} }, 3000);
      if (closed && !closed.error) {
        resp = await sendRequest(openRequest, 3000);
        if (resp && !resp.error) {
          process.stdout.write("popup opened (" + height + " rows of " + termH + "; replaced an already-open popup)\n");
          process.exit(0);
        }
      }
      fail("popup.open error after closing the stale popup: " + JSON.stringify((resp && resp.error) || "no response"));
    }
    fail("popup.open error: " + JSON.stringify(resp.error));
  }
  process.stdout.write("popup opened (" + height + " rows of " + termH + ")\n");
  process.exit(0);
}

main().catch(() => process.exit(1));