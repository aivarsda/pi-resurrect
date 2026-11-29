// status-pane - live popup pane for pi Sessions States Recovery (Windows/macOS).
// Node host for both platforms: ~40 ms start (vs ~450 ms for the PowerShell
// host, which pays startup + a ~700-line compile). Enrichment runs in-process
// (one `herdr api snapshot` spawn per refresh, no snapshot-map child process).
//
// FIXED-SIZE LAYOUT (deliberate): header + scrolling table viewport + pinned
// ACTIONS footer. The popup never re-sizes and never re-opens, so the footer is
// always visible and long lists scroll instead of growing the pane.
//
// COLUMNS: width follows the longest content in the column, capped per column
// (COL below) so pathological names truncate instead of breaking the layout.
// Below a cap the column is still content-sized. Every cell is padded to its
// column width and headers are truncated to it, so columns cannot overlap.
//
// COLOR RULE: raw ANSI foreground sequences only, so Herdr's popup background
// shows through. Source stays ASCII (glyphs built from char codes).
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { spawn, spawnSync, execFile } from "node:child_process";
import { fileURLToPath } from "node:url";
import { enrichRows } from "./snapshot-map.mjs";

const SCRIPT_DIR = path.dirname(fileURLToPath(import.meta.url));
const REPO_ROOT = path.resolve(SCRIPT_DIR, "..", "..");
const ONCE = process.argv.includes("--once");
const REFRESH = Math.max(1, parseInt(process.env.PI_SESSIONS_REFRESH || "3", 10) || 3);
const STATE_ROOT = process.env.HERDR_PI_STATE_ROOT || path.join(os.homedir(), ".herdr", "state");
const STATE_FILE = path.join(STATE_ROOT, "pi_sessions.tsv");
const HERDR = process.env.HERDR_BIN_PATH || "herdr";
const CACHE_FILE = path.join(os.tmpdir(), "pi-sessions-pane-" + process.pid + ".tsv");
const GEOM_LOG = path.join(os.tmpdir(), "pi-sessions-pane-geom.log");
// Last enriched frame (per state store): painted on open so the first frame
// already has real models/names/state and the final column widths. The refresh
// that follows only repaints if something actually changed.
const CACHE_TTL_MS = 60 * 60 * 1000;
const CACHE_LAST = path.join(os.tmpdir(), "pi-sessions-enriched-" + hashText(STATE_FILE) + ".tsv");
const STARTED_AT = process.uptime() * 1000;

const ESC = String.fromCharCode(27);
const C = {
  border: ESC + "[1;38;5;147m",
  title: ESC + "[1;38;5;147m",
  key: ESC + "[1;97m",
  muted: ESC + "[38;5;245m",
  dim: ESC + "[38;5;245m",
  warn: ESC + "[1;38;5;215m",
  ok: ESC + "[38;5;114m",
  rst: ESC + "[0m",
};
const G = {
  tc: String.fromCharCode(0x250C), // top corner
  lc: String.fromCharCode(0x2514), // bottom-left corner
  lt: String.fromCharCode(0x251C), // tee
  hz: String.fromCharCode(0x2500), // horizontal
  vt: String.fromCharCode(0x2502), // vertical
  ptr: String.fromCharCode(0x25B8), // selection pointer
  dot: String.fromCharCode(0x00B7), // footer separator
  tl: String.fromCharCode(0x256D), tr: String.fromCharCode(0x256E),
  bl: String.fromCharCode(0x2570), br: String.fromCharCode(0x256F),
};
const OP = " ";
const COL = { label: 40, name: 40, model: 40, sid: 36, upd: 10 };

const st = {
  model: null,
  rowsText: "",
  selected: 0,
  scroll: 0,
  lastMsg: "",
  msgTtl: 0,
  armedUntil: 0,
  liveCount: 0,
  goneCount: 0,
  lastFrameKey: "",
  firstPaintLogged: false,
};

const pad2 = (n) => String(n).padStart(2, "0");

function hashText(text) {
  let h = 2166136261;
  for (let i = 0; i < text.length; i++) {
    h ^= text.charCodeAt(i);
    h = Math.imul(h, 16777619);
  }
  return (h >>> 0).toString(16);
}

function diagLog(msg) {
  try {
    const d = new Date();
    const stamp = pad2(d.getHours()) + ":" + pad2(d.getMinutes()) + ":" + pad2(d.getSeconds()) + "." + String(d.getMilliseconds()).padStart(3, "0");
    fs.appendFileSync(GEOM_LOG, "[" + stamp + "] pane-node: " + msg + "\n");
  } catch { /* diagnostics are best-effort */ }
}

function trunc(s, w) {
  if (w < 6) w = 6;
  const v = s == null ? "" : String(s);
  return v.length > w ? v.slice(0, w - 3) + "..." : v;
}

function pad(s, w) {
  if (w <= 0) return "";
  const v = s == null ? "" : String(s);
  if (v.length >= w) return v.slice(0, w);
  return v + " ".repeat(w - v.length);
}

function rep(ch, n) {
  return n > 0 ? ch.repeat(n) : "";
}

/** Structural pane_name -> display parts (same rules as the PS/sh renderers). */
function splitName(paneId, paneName) {
  const nameSegs = String(paneName || "").split(":");
  const idSegs = String(paneId || "").split(":");
  const wsKey = (idSegs.length >= 1 && idSegs[0]) ? idSegs[0] : "(unknown)";
  const wsLabel = (nameSegs.length >= 2 && nameSegs[0]) ? nameSegs[0] : wsKey;
  let tabLabel = "";
  let paneLabel = "";
  if (nameSegs.length === 2) {
    tabLabel = nameSegs[1];
  } else if (nameSegs.length >= 3) {
    paneLabel = nameSegs[nameSegs.length - 1];
    tabLabel = nameSegs.slice(1, -1).join(":");
  }
  if (!tabLabel && idSegs.length >= 2) tabLabel = idSegs[1];
  if (!tabLabel) tabLabel = "(unknown)";
  const label = paneLabel ? tabLabel + " : " + paneLabel : tabLabel;
  return { wsKey, wsLabel, tabLabel, paneLabel, label };
}

/** Build the display model: live rows grouped by workspace, then anomalies. */
function parseItems(rows, enriched) {
  const live = [];
  const gone = [];
  for (const line of rows) {
    if (!line || !line.trim()) continue;
    const f = line.split("\t");
    if (f.length < 5) continue;
    const paneId = f[0] || "";
    const paneName = f[1] || "";
    const state = enriched && f.length >= 7 ? f[6] : "";
    const item = {
      paneId,
      paneName,
      sid: f[2] || "",
      sname: f[3] || "",
      updated: f[4] || "",
      model: enriched && f.length >= 8 && f[7] ? f[7] : "(unknown)",
      project: enriched && f.length >= 9 ? f[8] || "" : "",
      state,
      ...splitName(paneId, paneName),
    };
    if (state === "stale" || state === "gone") gone.push(item);
    else live.push(item);
  }
  const byWs = new Map();
  for (const it of live) {
    if (!byWs.has(it.wsKey)) byWs.set(it.wsKey, { key: it.wsKey, label: it.wsLabel, rows: [] });
    byWs.get(it.wsKey).rows.push(it);
  }
  const groups = Array.from(byWs.values()).sort((a, b) => {
    const al = a.label.toLowerCase();
    const bl = b.label.toLowerCase();
    return al < bl ? -1 : al > bl ? 1 : (a.key < b.key ? -1 : a.key > b.key ? 1 : 0);
  });
  const sortKey = (x) => (x.tabLabel.toLowerCase() + "\t" + x.paneLabel.toLowerCase() + "\t" + x.paneId);
  for (const g of groups) g.rows.sort((a, b) => (sortKey(a) < sortKey(b) ? -1 : sortKey(a) > sortKey(b) ? 1 : 0));
  const flat = [];
  for (const g of groups) for (const it of g.rows) flat.push(it);
  for (const it of gone) flat.push(it);
  return { groups, live, gone, flat };
}

/** Column widths: longest content per column, capped, then shrink to fit. */
function columnLayout(m, W) {
  const CW = W - 2;
  let maxLabel = 0, maxWs = 0, maxName = 0, maxModel = 0, maxSid = 0, maxUpd = 0;
  for (const it of m.live) {
    if (it.label.length > maxLabel) maxLabel = it.label.length;
    if (it.wsLabel.length > maxWs) maxWs = it.wsLabel.length;
    if (it.sname.length > maxName) maxName = it.sname.length;
    if (it.model.length > maxModel) maxModel = it.model.length;
    if (it.sid.length > maxSid) maxSid = it.sid.length;
    if (it.updated.length > maxUpd) maxUpd = it.updated.length;
  }
  let labelW = Math.min(Math.max(maxLabel, maxWs - 4, 14), COL.label);
  let nameW = Math.min(Math.max(maxName, 12), COL.name);
  let modelW = Math.min(Math.max(maxModel, 5), COL.model);
  let sidW = Math.min(Math.max(maxSid, 10), COL.sid);
  const updW = Math.min(Math.max(maxUpd, 7), COL.upd);
  let over = Math.max(0, (8 + labelW + 2 + nameW + 2 + modelW + 2 + sidW + 2 + updW) - CW);
  const shrink = (w, floor) => {
    const cut = Math.min(over, Math.max(w - floor, 0));
    over -= cut;
    return w - cut;
  };
  nameW = shrink(nameW, 12);
  labelW = shrink(labelW, 14);
  sidW = shrink(sidW, 24);
  sidW = shrink(sidW, 16);
  modelW = shrink(modelW, 5);
  labelW = shrink(labelW, 6);
  nameW = shrink(nameW, 6);
  modelW = shrink(modelW, 6);
  sidW = shrink(sidW, 6);
  return { CW, labelW, nameW, modelW, sidW, updW };
}

/** Anomaly box (scrolls with the table): compact 5-column bindr box. */
function pushAnomalyBox(gone, W, startIdx, push) {
  const boxW = W - 2;
  const inner = boxW - 2;
  const maxOf = (fn) => gone.reduce((a, g) => Math.max(a, fn(g).length), 0);
  const pidW = Math.min(Math.max(maxOf((g) => g.paneId), 7), 10);
  let sidW = Math.min(Math.max(maxOf((g) => g.sid), 12), COL.sid);
  const updW = COL.upd;
  const contentW = boxW - 6;
  let room = contentW - 8 - pidW - sidW - updW;
  let paneW = 10;
  let nameW = Math.max(room - 10, 8);
  if (room >= 20) {
    const total = maxOf((g) => g.paneName) + maxOf((g) => g.sname);
    paneW = total > 0 ? Math.max(Math.round((room * maxOf((g) => g.paneName)) / total), 8) : Math.floor(room / 2);
    nameW = room - paneW;
    if (nameW < 12) {
      nameW = 12;
      paneW = Math.max(room - 12, 8);
    }
  }
  let plainLen = pidW + paneW + sidW + nameW + updW + 8;
  let over = Math.max(0, plainLen - (boxW - 4));
  const shrink = (w, floor) => {
    const cut = Math.min(over, Math.max(w - floor, 0));
    over -= cut;
    return w - cut;
  };
  nameW = shrink(nameW, 6);
  paneW = shrink(paneW, 6);
  sidW = shrink(sidW, 8);
  plainLen = pidW + paneW + sidW + nameW + updW + 8;
  // A very narrow popup cannot fit the column floors: clamp the content to the
  // box width so the row/header lines never overflow (they used to wrap, which
  // broke the right border and hid the bottom edge).
  const avail = Math.max(1, inner - 2);
  plainLen = Math.min(plainLen, avail);

  // narrow popups: the title itself must fit inside the box
  const title = trunc("Stale Rows - Anomaly (Total: " + gone.length + ")", Math.max(4, inner - 4));
  push(OP + C.border + G.tl + G.hz + " " + C.title + title + C.rst + C.border + " " + rep(G.hz, inner - title.length - 3) + G.tr + C.rst);
  // blank filler: │ + inner spaces + │ (same width as the title/rule/row lines)
  push(OP + C.border + G.vt + C.rst + " ".repeat(Math.max(inner, 0)) + C.border + G.vt + C.rst);
  const hdr = (pad("pane id", pidW) + "  " + pad("pane", paneW) + "  " + pad("session id", sidW) + "  " + pad("session name", nameW) + "  " + pad("updated", updW)).slice(0, plainLen);
  push(OP + C.border + G.vt + C.rst + "  " + C.title + hdr + C.rst + " ".repeat(Math.max(inner - 2 - plainLen, 0)) + C.border + G.vt + C.rst);
  push(OP + C.border + G.vt + C.rst + "  " + C.border + rep(G.hz, plainLen) + C.rst + " ".repeat(Math.max(inner - 2 - plainLen, 0)) + C.border + G.vt + C.rst);
  for (let i = 0; i < gone.length; i++) {
    const g = gone[i];
    const gi = startIdx + i;
    const isSel = gi === st.selected;
    const cells = (pad(trunc(g.paneId, pidW), pidW) + "  " + pad(trunc(g.paneName, paneW), paneW) + "  " +
      pad(trunc(g.sid, sidW), sidW) + "  " + pad(trunc(g.sname, nameW), nameW) + "  " + pad(trunc(g.updated, updW), updW)).slice(0, plainLen);
    const leftPad = isSel ? paintBg(G.ptr + " ", SEL_ROW) : "  ";
    const styled = isSel ? paintBg(C.dim + cells, SEL_ROW) : C.dim + cells + C.rst;
    push(OP + C.border + G.vt + C.rst + leftPad + styled + " ".repeat(Math.max(inner - 2 - plainLen, 0)) + C.border + G.vt + C.rst, gi);
  }
  // no blank filler between the last row and the closing border
  push(OP + C.border + G.bl + rep(G.hz, inner) + G.br + C.rst);
}

/** Content lines (scrollable): tree, optional placeholder, anomaly box. */
function buildContent(m, W, lay) {
  const lines = [];
  const itemLine = [];
  const itemAnchor = []; // line of the owning workspace root, per item
  const itemTail = []; // true when a project-path line follows the item's row
  let row = 0;
  const push = (text, item) => {
    if (item != null) itemLine[item] = lines.length;
    lines.push(text);
  };

  const groups = m.groups;
  for (let gi = 0; gi < groups.length; gi++) {
    const g = groups[gi];
    const isLastGroup = gi === groups.length - 1;
    const rootConn = (groups.length === 1 || isLastGroup) ? G.lc : (gi === 0 ? G.tc : G.lt);
    const rootLine = lines.length;
    push(OP + C.title + rootConn + G.hz + G.hz + " " + trunc(g.label, lay.labelW + 4) + C.rst);
    const gutter = isLastGroup ? "    " : G.vt + "   ";
    for (let ci = 0; ci < g.rows.length; ci++) {
      const it = g.rows[ci];
      const conn = (ci === g.rows.length - 1 ? G.lc : G.lt) + G.hz + G.hz + " ";
      const isSel = row === st.selected;
      const prefix = isSel ? G.ptr + "   " + conn : gutter + conn;
      const a = pad(trunc(it.label, lay.labelW), lay.labelW);
      const b = pad(trunc(it.sname, lay.nameW), lay.nameW);
      const mm = pad(trunc(it.model, lay.modelW), lay.modelW);
      const cc = pad(trunc(it.sid, lay.sidW), lay.sidW);
      const dd = pad(trunc(it.updated, lay.updW), lay.updW);
      const plain = C.border + prefix + C.rst + C.key + a + "  " + b + "  " + mm + "  " + cc + "  " + dd + C.rst;
      // Selected row: dark purple background wrapping the row's normal colours
      // (the background is re-asserted after each SGR so it cannot drop out).
      const text = isSel ? OP + paintBg(plain, SEL_ROW) : OP + plain;
      push(text, row);
      itemAnchor[row] = rootLine;
      row++;
      // Second line: the session's project directory, dull grey and free of the
      // Session Name column width, aligned with the name column.
      if (it.project) {
        const indent = 8 + lay.labelW + 2; // tree prefix + label column + gap
        const room = Math.max(16, W - indent - 1);
        // keep both tree spines: the workspace gutter and, unless this is the
        // group's last tab pane, the child's own continuation column; then indent
        // to the name column. The path itself is dull grey and free of the width.
        const gutterSpine = isLastGroup ? "    " : G.vt + "   ";
        const childSpine = ci === g.rows.length - 1 ? "    " : G.vt + "   ";
        push(OP + C.border + gutterSpine + childSpine + C.rst +
          " ".repeat(Math.max(0, Math.min(indent - 8, W - 16))) +
          C.dim + trunc(it.project, room) + C.rst);
        itemTail[row] = true;
      }
    }
  }

  if (m.live.length === 0) push(OP + C.muted + "  no pi session bindings recorded yet" + C.rst);
  let box = null;
  if (m.gone.length > 0) {
    push("");
    const start = lines.length;
    pushAnomalyBox(m.gone, W, m.live.length, push);
    box = { start, end: lines.length - 1 };
  }
  return { lines, itemLine, itemAnchor, itemTail, box };
}

function footer(W) {
  const sep = " " + C.dim + G.dot + C.rst + " ";
  const armed = st.armedUntil > Date.now();
  const clear = st.goneCount > 0 ? sep + C.muted + "clear stale " + C.key + "x (twice)" + C.rst : "";
  let body;
  if (armed) {
    body = C.warn + "press " + C.key + "x" + C.rst + C.warn + " again to confirm clearing " + st.goneCount + " stale rows" + C.rst;
  } else if (st.msgTtl > 0 && st.lastMsg) {
    body = C.ok + st.lastMsg + C.rst;
  } else if (W < 95) {
    body = C.muted + "select " + C.key + "up/dn" + C.rst + sep + C.muted + "go to session " + C.key + "enter" + C.rst +
      sep + C.muted + "row " + C.key + "c" + C.rst + sep + C.muted + "id " + C.key + "i" + C.rst + sep + C.muted + "name " + C.key + "n" + C.rst +
      clear + sep + C.muted + "close " + C.key + "esc/q" + C.rst;
  } else {
    body = C.muted + "select " + C.key + "up/down" + C.rst + sep + C.muted + "go to session " + C.key + "enter" + C.rst +
      sep + C.muted + "copy row " + C.key + "c" + C.rst + sep + C.muted + "copy id " + C.key + "i" + C.rst + sep + C.muted + "copy name " + C.key + "n" + C.rst +
      clear + sep + C.muted + "close " + C.key + "esc/q" + C.rst;
  }
  return OP + C.title + "ACTIONS" + C.rst + " " + body;
}

function viewport(W, H) {
  const m = st.model || { groups: [], live: [], gone: [], flat: [] };
  const lay = columnLayout(m, W);
  const content = buildContent(m, W, lay);
  // --once renders only the content (no fixed viewport padding) so the
  // output is comparable to the PS/sh one-shot views and smoke tests.
  const viewH = ONCE ? Math.max(content.lines.length, 1) : Math.max(H - 7, 1);
  const selLine = content.itemLine[st.selected];
  const anchor = content.itemAnchor[st.selected];
  // a session row may have a project-path line right under it: keep both visible
  const tail = content.itemTail[st.selected] ? 1 : 0;
  if (selLine != null) {
    if (selLine < st.scroll) st.scroll = selLine;
    else if (selLine + tail >= st.scroll + viewH) st.scroll = selLine + tail - viewH + 1;
    // Scrolling back up to a group's first session must also reveal that
    // group's workspace root line (the line above the selection).
    if (anchor != null && anchor < st.scroll && selLine - anchor < viewH) st.scroll = anchor;
    // Pointer inside the anomaly box: show its closing border too (a short popup
    // otherwise ends on the stale row and the box looks unclosed).
    const box = content.box;
    if (box && selLine >= box.start) {
      const want = box.end - viewH + 1;
      if (want > st.scroll && want <= selLine) st.scroll = want;
    }
  }
  st.scroll = Math.max(0, Math.min(st.scroll, Math.max(0, content.lines.length - viewH)));
  return { lay, content, viewH };
}

function termW() {
  return process.stdout.columns || parseInt(process.env.COLUMNS || "", 10) || 100;
}

function termH() {
  return process.stdout.rows || parseInt(process.env.LINES || "", 10) || 30;
}

/** Skip one ANSI escape sequence starting at i (SGR only); returns the next index. */
function skipAnsi(str, i) {
  let j = i + 2;
  while (j < str.length && !/[A-Za-z]/.test(str[j])) j++;
  return j < str.length ? j + 1 : str.length;
}

function stripAnsi(str) {
  let out = "";
  for (let i = 0; i < str.length;) {
    if (str[i] === ESC) { i = skipAnsi(str, i); continue; }
    out += str[i];
    i++;
  }
  return out;
}

const FIRST_CONTENT_ROW = 5; // 1-based: blank, header, rule, blank, then rows

function contentRowLimit() {
  return FIRST_CONTENT_ROW + Math.max(termH() - 7, 1) - 1;
}

function selectionSpan() {
  const sel = st.sel;
  if (!sel) return null;
  const r1 = Math.min(sel.r1, sel.r2);
  const r2 = Math.max(sel.r1, sel.r2);
  const down = sel.r2 >= sel.r1;
  const c1 = down ? sel.c1 : Math.min(sel.c1, sel.c2);
  const c2 = down ? sel.c2 : Math.max(sel.c1, sel.c2);
  return { r1, r2, c1, c2 };
}

const SEL_BG = ESC + "[48;5;24m"; // dark blue background, like a native selection
// Same lavender tone as the column-name colour (147 = cube 3,3,5 -> 175,175,255),
// darker (60 = cube 1,1,2 -> rgb 95,95,135). Going below that (17 = 0,0,95) drops
// red/green and turns the tone into indigo; a 24-bit value would allow any darkness.
// 256-colour fallback first, then a 24-bit value in the SAME lavender tone but
// darker (rgb 60,60,95) - a renderer without truecolor support keeps the 256 one.
const SEL_ROW = ESC + "[48;5;60m" + ESC + "[48;2;60;60;95m";

/** Wrap a styled line in a background colour, re-asserting it after every SGR so
 *  the row's own colour changes / resets cannot wipe it. */
function paintBg(line, bg) {
  let out = bg;
  for (let i = 0; i < line.length;) {
    if (line[i] === ESC) {
      const j = skipAnsi(line, i);
      out += line.slice(i, j) + bg;
      i = j;
      continue;
    }
    out += line[i];
    i++;
  }
  return out + SEL_OFF;
}
const SEL_OFF = ESC + "[49m"; // default background only (keeps the row colours)

function withSelection(line, row) {
  const span = selectionSpan();
  if (!span || row < span.r1 || row > span.r2) return line;
  // Cell-accurate: only the columns between the press and the pointer are marked
  // (first row from c1, middle rows full width, last row up to c2). Tokens are
  // walked once so a row's own SGR codes cannot clear the background mid-range.
  const from = row === span.r1 ? span.c1 - 1 : 0;
  const to = row === span.r2 ? span.c2 - 1 : Number.MAX_SAFE_INTEGER;
  const toks = [];
  for (let i = 0; i < line.length;) {
    if (line[i] === ESC) {
      const j = skipAnsi(line, i);
      toks.push({ ansi: line.slice(i, j) });
      i = j;
      continue;
    }
    let k = i;
    while (k < line.length && line[k] !== ESC) k++;
    toks.push({ text: line.slice(i, k) });
    i = k;
  }
  let out = "";
  let col = 0;
  let open = false;
  for (const t of toks) {
    if (t.ansi !== undefined) {
      out += t.ansi;
      if (open) out += SEL_BG; // re-assert the background after the row's own codes
      continue;
    }
    const text = t.text;
    for (let i = 0; i < text.length; i++) {
      const c = col + i;
      const inside = c >= from && c <= to;
      if (inside && !open) { out += SEL_BG; open = true; }
      else if (!inside && open) { out += SEL_OFF; open = false; }
      out += text[i];
    }
    col += text.length;
  }
  if (open) out += SEL_OFF;
  return out;
}

function copySelection() {
  const span = selectionSpan();
  if (!span) return;
  const out = [];
  // A single-column selection is a vertical run of glyphs (e.g. the tree spine):
  // copy exactly that column per row instead of whole lines.
  const singleCol = span.c1 === span.c2;
  for (let r = span.r1; r <= span.r2; r++) {
    const plain = (st.framePlain && st.framePlain[r]) || "";
    const a = singleCol ? span.c1 - 1 : (r === span.r1 ? span.c1 - 1 : 0);
    const b = singleCol ? span.c1 : (r === span.r2 ? span.c2 : plain.length);
    out.push(plain.slice(a, b).replace(/\s+$/, ""));
  }
  // A drag often starts or ends on a blank row (the project-path line, the tree
  // gutter, the empty tail of a narrow column): those must not add empty lines,
  // so a one-character selection really copies one character.
  while (out.length && !out[0].trim()) out.shift();
  while (out.length && !out[out.length - 1].trim()) out.pop();
  const text = out.join("\n").replace(/\n+$/, "");
  st.sel = null;
  if (!text.trim()) { render(); return; }
  copyToClipboard(text);
  st.lastMsg = "copied " + text.length + (text.length === 1 ? " char" : " chars");
  st.msgTtl = 2;
  render();
}

/** SGR mouse: press / drag / release over the table rows, wheel scrolls. */
function handleMouse(b, x, y, press) {
  if (b & 64) { // wheel: 64 = up, 65 = down
    move(b === 65 ? 1 : -1);
    render();
    return;
  }
  const lastRow = contentRowLimit();
  const width = termW();
  const yy = Math.max(FIRST_CONTENT_ROW, Math.min(y, lastRow));
  const xx = Math.max(1, Math.min(x, width));
  const motion = (b & 32) !== 0; // SGR sets bit 32 on moves with a button held
  if ((b & 3) === 0 && press && !motion) { // left press: start a selection
    st.sel = { r1: yy, c1: xx, r2: yy, c2: xx };
    render();
    return;
  }
  if ((b & 3) === 0 && press && motion) { // left drag: extend
    if (st.sel) {
      st.sel.r2 = yy;
      st.sel.c2 = xx;
      render();
    }
    return;
  }
  if (!press && (b & 3) === 0) { // left release: copy the range, then clear it
    if (!st.sel) return;
    // The release coordinates close the range (hosts that forward no motion
    // events still copy the whole drag, not just the pressed cell).
    st.sel.r2 = yy;
    st.sel.c2 = xx;
    // Even a plain click copies its single character (a 1-char selection is a
    // real selection); a whitespace-only pick copies nothing (see copySelection).
    copySelection();
  }
}

/** Parse an SGR mouse report in keyBuf; null when the sequence is incomplete. */
function parseMouseSeq() {
  const nums = [];
  let cur = "";
  for (let i = 3; i < keyBuf.length; i++) {
    const ch = keyBuf[i];
    if (ch >= "0" && ch <= "9") { cur += ch; continue; }
    if (ch === ";") { nums.push(Number(cur)); cur = ""; continue; }
    if (ch === "M" || ch === "m") {
      nums.push(Number(cur));
      if (nums.length !== 3) return null;
      return { b: nums[0], x: nums[1], y: nums[2], press: ch === "M", len: i + 1 };
    }
    return null;
  }
  return null;
}

function render() {
  const W = termW();
  const H = termH();
  const { lay, content, viewH } = viewport(W, H);
  const header = pad(trunc("    Workspace/Tab:Pane", 8 + lay.labelW), 8 + lay.labelW) + "  " +
    pad(trunc("Session Name", lay.nameW), lay.nameW) + "  " +
    pad(trunc("Model", lay.modelW), lay.modelW) + "  " +
    pad(trunc("Session Id", lay.sidW), lay.sidW) + "  " +
    pad(trunc("Updated", lay.updW), lay.updW);

  let out = ESC + "[H";
  const emit = (s) => { out += s + ESC + "[K\r\n"; };
  emit("");
  emit(OP + C.title + header + C.rst);
  emit(OP + C.border + rep(G.hz, W - 2) + C.rst);
  emit("");
  st.framePlain = [];
  for (let i = 0; i < viewH; i++) {
    const raw = content.lines[st.scroll + i] || "";
    const row = FIRST_CONTENT_ROW + i;
    st.framePlain[row] = stripAnsi(raw);
    emit(withSelection(raw, row));
  }
  emit("");
  emit("");
  out += footer(W);
  out += ESC + "[0J";
  process.stdout.write(out);

  if (!st.firstPaintLogged) {
    st.firstPaintLogged = true;
    diagLog("first paint " + Math.round(process.uptime() * 1000) + " ms after process start (startedAt=" + Math.round(STARTED_AT) + " ms, w=" + W + " h=" + H + " source=" + (st.firstPaintSource || "?") + ")");
  } else {
    diagLog("render w=" + W + " h=" + H + " live=" + st.liveCount + " gone=" + st.goneCount + " sel=" + st.selected + " scroll=" + st.scroll);
  }
}

function readLastEnriched() {
  try {
    const st = fs.statSync(CACHE_LAST);
    if (Date.now() - st.mtimeMs > CACHE_TTL_MS) return null;
    const rows = fs.readFileSync(CACHE_LAST, "utf8").split(/\r?\n/).filter((l) => l.trim().length > 0);
    return rows.length ? rows : null;
  } catch { return null; }
}

function writeLastEnriched(rows) {
  if (!rows || !rows.length) return;
  try {
    const tmp = CACHE_LAST + "." + process.pid + ".tmp";
    fs.writeFileSync(tmp, rows.join("\n") + "\n", "utf8");
    fs.renameSync(tmp, CACHE_LAST);
  } catch { /* best effort */ }
}

function readRows() {
  try {
    const lines = fs.readFileSync(STATE_FILE, "utf8").split(/\r?\n/).filter((l) => l.trim().length > 0);
    return lines[0] && lines[0].startsWith("pane_id\t") ? lines.slice(1) : lines;
  } catch { return []; }
}

async function snapshotText() {
  // PI_RESTORE_SNAPSHOT_FILE test hook (shared with the event hooks): read a
  // snapshot from disk instead of spawning herdr - used by the smoke suites.
  const snapFile = process.env.PI_RESTORE_SNAPSHOT_FILE;
  if (snapFile) {
    try { return fs.readFileSync(snapFile, "utf8"); } catch { return ""; }
  }
  // ASYNC on purpose: a synchronous spawn blocks the event loop for the whole
  // herdr round-trip (~40-150 ms), which delayed Escape-to-close by that much.
  return await new Promise((resolve) => {
    try {
      execFile(HERDR, ["api", "snapshot"], { encoding: "utf8", timeout: 4000, windowsHide: true, maxBuffer: 16 << 20 },
        (err, stdout) => resolve(!err && stdout ? stdout : ""));
    } catch { resolve(""); }
  });
}

async function refresh() {
  const raw = readRows();
  let rows = raw;
  let enriched = false;
  try {
    const out = enrichRows(raw, await snapshotText(), CACHE_FILE);
    if (out && out.length) {
      rows = out;
      enriched = true;
    }
  } catch { /* keep the stored rows */ }
  st.model = parseItems(rows, enriched);
  const text = rows.join("\n");
  const changed = text !== st.rowsText;
  st.rowsText = text;
  // Refresh the first-frame cache only when the enriched content changed (one
  // small atomic file write, not one per 3 s tick).
  if (!ONCE && enriched && changed) writeLastEnriched(rows);
  st.liveCount = st.model.live.length;
  st.goneCount = st.model.gone.length;
  const n = st.model.flat.length;
  if (n === 0) st.selected = 0;
  else if (st.selected >= n) st.selected = n - 1;
  else if (st.selected < 0) st.selected = 0;
}

function frameKey() {
  return st.rowsText + "|w=" + termW() + "|sel=" + st.selected + "|armed=" + (st.armedUntil > Date.now()) +
    "|msg=" + (st.msgTtl > 0 ? st.lastMsg : "") + "|live=" + st.liveCount + "|gone=" + st.goneCount;
}

function copyToClipboard(text) {
  if (!text) return false;
  // ASYNC on purpose: the PowerShell path takes ~0.5 s, and blocking the event
  // loop there delayed the next key (Esc) by that much right after a copy.
  const run = (cmd, args, input) => {
    try {
      const p = spawn(cmd, args, { stdio: ["pipe", "ignore", "ignore"], windowsHide: true });
      p.on("error", () => { /* helper missing: ignore */ });
      p.stdin.on("error", () => { /* ignore */ });
      p.stdin.end(input);
    } catch { /* ignore */ }
  };
  if (process.platform === "win32") {
    // Plain ASCII (session ids/names/models): clip.exe keeps the code page out
    // of the picture. Anything else may contain box-drawing glyphs, which
    // clip.exe would turn into mojibake (Γöé …), so those go base64 -> PowerShell
    // -> Set-Clipboard (UTF-8 decoded).
    if (/^[\x20-\x7E\r\n\t]*$/.test(text)) {
      run("clip", [], text);
      return true;
    }
    run("powershell", [
      "-NoProfile", "-NonInteractive", "-Command",
      "$b=[Console]::In.ReadToEnd().Trim(); Set-Clipboard -Value ([Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($b)))",
    ], Buffer.from(text, "utf8").toString("base64"));
    return true;
  }
  run("pbcopy", [], text);
  return true;
}

function focusPane(paneId) {
  const segs = String(paneId).split(":");
  const handle = segs.length >= 3 ? segs[0] + ":" + segs[segs.length - 1] : paneId;
  let r = null;
  try { r = spawnSync(HERDR, ["agent", "focus", handle], { encoding: "utf8", timeout: 4000, windowsHide: true }); } catch { r = null; }
  if (r && r.status === 0) return true;
  try {
    const g = spawnSync(HERDR, ["pane", "get", handle], { encoding: "utf8", timeout: 4000, windowsHide: true });
    if (g && g.status === 0) {
      const j = JSON.parse(g.stdout);
      const pane = j && j.result && j.result.pane;
      if (pane && pane.tab_id) {
        if (pane.workspace_id) spawnSync(HERDR, ["workspace", "focus", pane.workspace_id], { timeout: 4000, windowsHide: true });
        const t = spawnSync(HERDR, ["tab", "focus", pane.tab_id], { timeout: 4000, windowsHide: true });
        return !!t && t.status === 0;
      }
    }
  } catch { /* fall through */ }
  return false;
}

function prune() {
  const r = process.platform === "win32"
    ? spawnSync("powershell", ["-NoProfile", "-ExecutionPolicy", "Bypass", "-File", path.join(REPO_ROOT, "scripts", "win", "prune.ps1")], { encoding: "utf8", timeout: 30000, windowsHide: true })
    : spawnSync("sh", [path.join(REPO_ROOT, "scripts", "mac", "prune.sh")], { encoding: "utf8", timeout: 30000 });
  return (r && (r.stdout || "")) + (r && (r.stderr || "") ? r.stderr : "");
}

function quit(code) {
  try {
    process.stdout.write(ESC + "[?1006l" + ESC + "[?1002l" + ESC + "[?25h" + ESC + "[H");
  } catch { /* ignore */ }
  try { if (process.stdin.isTTY && process.stdin.setRawMode) process.stdin.setRawMode(false); } catch { /* ignore */ }
  // The enriched first-frame cache is kept (1 h TTL): deleting it here made the
  // next open repaint from raw rows, and the sync unlink added to the close path.
  process.exit(code || 0);
}

function selectedItem() {
  return st.model && st.model.flat[st.selected] ? st.model.flat[st.selected] : null;
}

/** The selected row as plain text: the visible cells, right-trimmed. */
function rowLine(it, lay) {
  const cells = [it.label, it.sname, it.model, it.sid, it.updated];
  const widths = [lay.labelW, lay.nameW, lay.modelW, lay.sidW, lay.updW];
  return cells.map((v, i) => trunc(v, widths[i])).join("  ").replace(/\s+$/, "");
}

function move(delta) {
  const n = st.model ? st.model.flat.length : 0;
  if (!n) return;
  st.selected = ((st.selected + delta) % n + n) % n;
}

function handleKey(str, key) {
  if (!key) return;
  if (key.ctrl && key.name === "c") { quit(0); return; }
  if (key.name === "escape" || key.name === "q") { quit(0); return; }
  if (key.name === "up" || key.name === "k") {
    move(-1);
  } else if (key.name === "down" || key.name === "j") {
    move(1);
  } else if (key.name === "pageup") {
    move(-Math.max(1, termH() - 7));
  } else if (key.name === "pagedown") {
    move(Math.max(1, termH() - 7));
  } else if (key.name === "home") {
    st.selected = 0;
  } else if (key.name === "end") {
    const n = st.model ? st.model.flat.length : 0;
    st.selected = Math.max(0, n - 1);
  } else if (key.name === "return" || key.name === "enter") {
    const it = selectedItem();
    if (it) {
      if (focusPane(it.paneId)) quit(0);
      else { st.lastMsg = "could not focus: " + it.paneId; st.msgTtl = 2; }
    }
  } else if (key.name === "i") {
    const it = selectedItem();
    if (it) { copyToClipboard(it.sid); st.lastMsg = "copied session id: " + it.sid; st.msgTtl = 2; }
  } else if (key.name === "n") {
    const it = selectedItem();
    if (it) { copyToClipboard(it.sname); st.lastMsg = "copied session name: " + it.sname; st.msgTtl = 2; }
  } else if (key.name === "c") {
    const it = selectedItem();
    if (it) {
      const lay = columnLayout(st.model, termW());
      const line = rowLine(it, lay);
      copyToClipboard(line);
      st.lastMsg = "copied row: " + (line.length > 72 ? line.slice(0, 71) + "~" : line);
      st.msgTtl = 2;
    }
  } else if (key.name === "x" && st.goneCount > 0) {
    const now = Date.now();
    if (st.armedUntil && now < st.armedUntil) {
      st.armedUntil = 0;
      const out = prune();
      const m = /pruned (\d+) stale/.exec(out || "");
      st.lastMsg = "cleared " + (m ? m[1] : "0") + " stale row(s)";
      st.msgTtl = 2;
      refresh().then(render);
    } else {
      st.armedUntil = now + 5000;
    }
  }
  render();
  st.lastFrameKey = frameKey();
}

async function tick() {
  if (st.refreshing) return; // never stack refreshes; keys stay responsive
  st.refreshing = true;
  try {
    if (st.msgTtl > 0) st.msgTtl -= 1;
    await refresh();
    const key = frameKey();
    if (key !== st.lastFrameKey) {
      st.lastFrameKey = key;
      render();
    }
  } finally {
    st.refreshing = false;
  }
}

// --once: one enriched frame for smoke tests / manual inspection.
if (ONCE) {
  await refresh();
  render();
  try { fs.rmSync(CACHE_FILE, { force: true }); } catch { /* ignore */ }
  process.exit(0);
}

// Interactive popup: paint the last enriched frame when available (same
// columns/models/state as the refresh, so nothing reflows), else the stored
// rows; then refresh and repaint ONLY if the content actually changed.
const cached = readLastEnriched();
const firstRows = cached || readRows();
st.firstPaintSource = cached ? "cache" : "stored";
st.model = parseItems(firstRows, !!cached);
st.rowsText = firstRows.join("\n");
st.liveCount = st.model.live.length;
st.goneCount = st.model.gone.length;
render();
st.lastFrameKey = frameKey();
await refresh();
if (frameKey() !== st.lastFrameKey) {
  st.lastFrameKey = frameKey();
  render();
}

process.stdout.on("resize", () => { render(); });
process.on("SIGINT", () => quit(0));
process.on("SIGTERM", () => quit(0));

if (process.stdin.isTTY && process.stdin.setRawMode) process.stdin.setRawMode(true);
if (process.stdin.isTTY) process.stdout.write(ESC + "[?25l");
// Mouse: BUTTON-EVENT tracking (1002 = press/release *and* motion while a button
// is held; 1000 would only report press/release, so a drag could never extend
// the selection) + SGR extended coordinates. Wheel scrolls, drag selects.
if (!ONCE && process.stdin.isTTY) process.stdout.write(ESC + "[?1002h" + ESC + "[?1006h");
// Raw key decoder. readline's keypress decoder waits ~500 ms before it decides a
// lone ESC is the Escape key (it cannot know yet whether an arrow/Alt sequence
// follows), which made closing the popup feel sluggish. Decode the bytes here: a
// bare ESC counts after a 25 ms grace, complete sequences are recognised at once.
const ESC_GRACE = 25;
const SEQ = {
  [ESC + "[A"]: "up",
  [ESC + "[B"]: "down",
  [ESC + "[C"]: "right",
  [ESC + "[D"]: "left",
  [ESC + "[H"]: "home",
  [ESC + "[F"]: "end",
  [ESC + "OH"]: "home",
  [ESC + "OF"]: "end",
  [ESC + "[1~"]: "home",
  [ESC + "[4~"]: "end",
  [ESC + "[5~"]: "pageup",
  [ESC + "[6~"]: "pagedown",
  [ESC + "[Z"]: "", // shift+tab: unused
};
const SEQ_BY_LEN = Object.keys(SEQ).sort((a, b) => b.length - a.length);
let keyBuf = "";
let escTimer = null;

function emitKey(name, extra) {
  handleKey(name, Object.assign({ name }, extra));
}

function feedKeys(chunk) {
  keyBuf += chunk;
  for (;;) {
    if (!keyBuf.length) return;
    const code = keyBuf.charCodeAt(0);
    if (code === 27) {
      if (keyBuf.startsWith(ESC + "[<")) {
        const ev = parseMouseSeq();
        if (!ev) return; // incomplete report: wait for the rest
        if (escTimer) { clearTimeout(escTimer); escTimer = null; }
        keyBuf = keyBuf.slice(ev.len);
        handleMouse(ev.b, ev.x, ev.y, ev.press);
        continue;
      }
      const hit = SEQ_BY_LEN.find((s) => keyBuf.startsWith(s));
      if (hit) {
        if (escTimer) { clearTimeout(escTimer); escTimer = null; }
        keyBuf = keyBuf.slice(hit.length);
        if (SEQ[hit]) emitKey(SEQ[hit]);
        continue;
      }
      if (keyBuf.length === 1) {
        // Bare ESC: give a complete sequence ~25 ms to arrive, then it is the
        // Escape key (readline waited ~500 ms here, which felt broken).
        if (!escTimer) {
          escTimer = setTimeout(() => {
            escTimer = null;
            keyBuf = "";
            emitKey("escape");
          }, ESC_GRACE);
        }
        return;
      }
      if (escTimer) { clearTimeout(escTimer); escTimer = null; }
      keyBuf = keyBuf.slice(2); // Alt+<key> / unknown sequence: ignore
      continue;
    }
    const ch = keyBuf[0];
    keyBuf = keyBuf.slice(1);
    if (code === 13 || code === 10) { emitKey("return"); continue; }
    if (code === 3) { emitKey("c", { ctrl: true }); continue; }
    if (code < 32) continue;
    emitKey(ch);
  }
}

process.stdin.setEncoding("binary");
process.stdin.on("data", (d) => feedKeys(String(d)));
process.stdin.resume();

const timer = setInterval(tick, REFRESH * 1000);
timer.unref?.();
