#!/usr/bin/env bash
# smoke-test.sh — full functional validation of the POSIX layer (macOS/Linux).
# Portable: runs anywhere with sh/bash + node (CI: GitHub Actions macos-latest).
# Fully sandboxed via HOME + HERDR_PI_STATE_ROOT overrides — never touches real state.
# Exit 0 = all pass.
set -u
FAIL=0
say()  { printf '%s\n' "$*"; }
pass() { say "PASS: $*"; }
fail() { say "FAIL: $*"; FAIL=1; }

# BSD mktemp (macOS) requires a template; GNU mktemp accepts one too.
S=$(mktemp -d "${TMPDIR:-/tmp}/pi-smoke.XXXXXX")
trap 'rm -rf "$S"' EXIT
export HOME="$S"
export HERDR_PI_STATE_ROOT="$S/.herdr/state"

SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
REPO_ROOT=$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd)

# stub pi executable (the wrapper uses `command pi`)
mkdir -p "$HOME/stub"
printf '#!/bin/sh\necho "STUB: $*"\n' > "$HOME/stub/pi"
chmod +x "$HOME/stub/pi"
export PATH="$HOME/stub:$PATH"
# contract v3: pane identity env is TEST-CONTROLLED - clear the parent pane's
# real HERDR_WORKSPACE_ID / HERDR_TAB_ID (the v3 composite would otherwise
# mix them with the test's fake HERDR_PANE_ID)
unset HERDR_WORKSPACE_ID HERDR_TAB_ID HERDR_PANE_ID

say "== T0 install (sandbox HOME)"
sh "$SCRIPT_DIR/install.sh" > "$S/install.log" 2>&1 \
    && pass "install.sh exit 0" || fail "install.sh"
[ -f "$HOME/.zshrc" ] && grep -qF "# >>> pi Sessions States Recovery" "$HOME/.zshrc" \
    && pass "zshrc wrapper block" || fail "zshrc wrapper block"
[ -f "$HOME/.pi/agent/extensions/pi-session-pointer.ts" ] \
    && pass "extension installed" || fail "extension installed"
[ -f "$HERDR_PI_STATE_ROOT/pi_sessions.tsv" ] \
    && pass "state store initialized" || fail "state store initialized"

say "== T1 wrapper: switch + restore"
# node must exist for the extension import later; sanity-check now
command -v node >/dev/null 2>&1 && pass "node present" || fail "node present"
. "$HOME/.zshrc"
export HERDR_PANE_ID="wt:t1:p1"
# real session files under a sandbox root (PI_RESTORE_SESSIONS_ROOT test hook):
# restore resolves a full path, so the cwd / project scope never matters
SESS_ROOT="$S/sessions"
mkdir -p "$SESS_ROOT/--proj--"
export PI_RESTORE_SESSIONS_ROOT="$SESS_ROOT"
UUID_A="01a21d2f-8f93-70db-9d8f-d591751c5848"
UUID_B="01a21d30-1111-2222-3333-444455556666"
SESS_A="$SESS_ROOT/--proj--/2026-11-27T13-26-25-940Z_${UUID_A}.jsonl"
SESS_B="$SESS_ROOT/--proj--/2026-11-27T14-00-00-000Z_${UUID_B}.jsonl"
printf '{"type":"session","version":3}\n' > "$SESS_A"
printf '{"type":"session","version":3}\n' > "$SESS_B"
pi --session "$SESS_A" >/dev/null 2>&1
row=$(awk -F'\t' 'NR==2 {print $1 "\t" $6}' "$HERDR_PI_STATE_ROOT/pi_sessions.tsv")
[ "$row" = "$(printf 'wt:t1:p1\t%s' "$SESS_A")" ] \
    && pass "pointer row written (full session path)" || fail "pointer row written ($row)"
out=$(pi 2>&1)
printf '%s' "$out" | grep -q "Restoring session for pane wt:t1:p1" \
    && pass "restore banner" || fail "restore banner"
printf '%s' "$out" | grep -q "STUB: --session" \
    && pass "restore rewrites to pi --session" || fail "restore rewrites to pi --session"

say "== T1b restore by full session path / stale pointer starts fresh"
# (a) bare UUID in the pointer resolves to the full path (cwd-independent)
printf 'pane_id\tpane_name\tsession_id\tsession_name\tupdated_at\tsession_file_path\nwt:t1:p1\t\t%s\t\t2026-11-27\t%s\n' "$UUID_B" "$UUID_B" > "$HERDR_PI_STATE_ROOT/pi_sessions.tsv"
out=$(pi 2>&1)
printf '%s' "$out" | grep -qF "$SESS_B" \
    && pass "bare UUID restores by full session path" || fail "bare UUID restores by full session path ($out)"
# (b) a pointer with no such file must not block a new session
printf 'pane_id\tpane_name\tsession_id\tsession_name\tupdated_at\tsession_file_path\nwt:t1:p1\t\tmissing\t\t2026-11-27\t/nonexistent/nope.jsonl\n' > "$HERDR_PI_STATE_ROOT/pi_sessions.tsv"
out=$(pi 2>&1)
if printf '%s' "$out" | grep -q "pointer stale" && ! printf '%s' "$out" | grep -q "STUB: --session"; then
    pass "stale pointer starts a fresh session"
else
    fail "stale pointer starts a fresh session ($out)"
fi

say "== T2 wrapper: re-switch replaces row, no duplicate"
pi --session "$SESS_B" >/dev/null 2>&1
n=$(awk -F'\t' 'NR>1' "$HERDR_PI_STATE_ROOT/pi_sessions.tsv" | wc -l | tr -d ' ')
[ "$n" = "1" ] && pass "no duplicate rows" || fail "duplicate rows ($n)"

say "== T3 wrapper: --name resolution + fallback"
mkdir -p "$SESS_ROOT/--proj--"
printf '{"type":"session","version":3,"id":"id-1"}\n{"type":"x","name":"myproj"}\n' \
    > "$SESS_ROOT/--proj--/2026-01-01T00-00-00Z_id-1.jsonl"
pi --name myproj >/dev/null 2>&1
val=$(awk -F'\t' '$1=="wt:t1:p1" {print $6}' "$HERDR_PI_STATE_ROOT/pi_sessions.tsv")
case "$val" in *id-1.jsonl) pass "name resolved to file";; *) fail "name resolved ($val)";; esac
pi --name nosuchproj >/dev/null 2>&1
val=$(awk -F'\t' '$1=="wt:t1:p1" {print $6}' "$HERDR_PI_STATE_ROOT/pi_sessions.tsv")
[ "$val" = "name:nosuchproj" ] && pass "unresolved name fallback" || fail "unresolved name fallback ($val)"

say "== T3v3 event hooks + snapshot-map (contract v3)"
SNAPSHOT_MAP="$SCRIPT_DIR/../shared/snapshot-map.mjs"
HOOKS="$SCRIPT_DIR/../shared"
# seed a composite v3 row + a legacy v2 raw-handle row directly (the mac
# wrapper is still v2 - wrapper parity is tracked separately)
printf 'w4:t5:p1\therd_configs:pi\tsess-v3\t\t2026-11-18\t%s/sess-v3.jsonl\n' "$HOME" >> "$HERDR_PI_STATE_ROOT/pi_sessions.tsv"
printf 'w4:pH\t%s/legacy-v2.jsonl\t2026-01-01\n' "$HOME" >> "$HERDR_PI_STATE_ROOT/pi_sessions.tsv"
# (a) pane.moved re-keys both rows and carries the bindings
HERDR_PLUGIN_EVENT="pane.moved" \
HERDR_PLUGIN_EVENT_JSON='{"previous_pane_id":"w4:p1","previous_workspace_id":"w4","previous_tab_id":"w4:t5","pane":{"pane_id":"w4:p1","tab_id":"w4:t9","workspace_id":"w4"}}' \
node "$HOOKS/pane-moved-hook.mjs" >/dev/null 2>&1
m1=$(awk -F'\t' '$1=="w4:t9:p1" {print $6}' "$HERDR_PI_STATE_ROOT/pi_sessions.tsv")
case "$m1" in *sess-v3.jsonl) pass "pane.moved re-keys v3 row + carries binding";; *) fail "pane.moved re-keys v3 row ($m1)";; esac
HERDR_PLUGIN_EVENT="pane.moved" \
HERDR_PLUGIN_EVENT_JSON='{"previous_pane_id":"w4:pH","previous_workspace_id":"w4","previous_tab_id":"w4:t5","pane":{"pane_id":"w4:pH","tab_id":"w4:t9","workspace_id":"w4"}}' \
node "$HOOKS/pane-moved-hook.mjs" >/dev/null 2>&1
m2=$(awk -F'\t' '$1=="w4:t9:pH" {print $6}' "$HERDR_PI_STATE_ROOT/pi_sessions.tsv")
case "$m2" in *legacy-v2.jsonl) pass "pane.moved upgrades legacy v2 row";; *) fail "pane.moved upgrades legacy v2 row ($m2)";; esac
# (b) pane.closed drops the row
HERDR_PLUGIN_EVENT="pane.closed" \
HERDR_PLUGIN_EVENT_JSON='{"pane_id":"w4:p1","workspace_id":"w4"}' \
node "$HOOKS/pane-closed-hook.mjs" >/dev/null 2>&1
grep -q "^w4:t9:p1	" "$HERDR_PI_STATE_ROOT/pi_sessions.tsv" && fail "pane.closed drops the row" || pass "pane.closed drops the row"
# (c) tab.closed cascades (drops w4:t9:pH)
HERDR_PLUGIN_EVENT="tab.closed" \
HERDR_PLUGIN_EVENT_JSON='{"closed_tab_id":"w4:t9","closed_workspace_id":"w4"}' \
node "$HOOKS/pane-closed-hook.mjs" >/dev/null 2>&1
grep -q "^w4:t9:pH	" "$HERDR_PI_STATE_ROOT/pi_sessions.tsv" && fail "tab.closed cascades" || pass "tab.closed cascades"
# (c2) Herdr 0.9.5 sends the plain, nested shape - it used to be ignored
printf 'w4:tV:p1\t\t\t\t2026-01-01\t/live.jsonl\n' >> "$HERDR_PI_STATE_ROOT/pi_sessions.tsv"
HERDR_PLUGIN_EVENT="tab.closed" \
HERDR_PLUGIN_EVENT_JSON='{"tab":{"tab_id":"w4:tV","workspace_id":"w4"}}' \
node "$HOOKS/pane-closed-hook.mjs" >/dev/null 2>&1
grep -q "^w4:tV:" "$HERDR_PI_STATE_ROOT/pi_sessions.tsv" && fail "tab.closed cascade (nested tab_id payload)" || pass "tab.closed cascade (nested tab_id payload)"
# (d) incomplete payload is a no-op
before=$(awk 'NF' "$HERDR_PI_STATE_ROOT/pi_sessions.tsv" | wc -l | tr -d ' ')
HERDR_PLUGIN_EVENT="pane.moved" HERDR_PLUGIN_EVENT_JSON='{}' \
node "$HOOKS/pane-moved-hook.mjs" >/dev/null 2>&1
after=$(awk 'NF' "$HERDR_PI_STATE_ROOT/pi_sessions.tsv" | wc -l | tr -d ' ')
[ "$before" = "$after" ] && pass "incomplete hook payload is a no-op" || fail "incomplete hook payload is a no-op"
# (e) pane.updated refreshes the structural pane_name (PI_RESTORE_SNAPSHOT_FILE test hook)
snapfile="$S/snapshot.json"
printf '%s' '{"result":{"snapshot":{"workspaces":[{"workspace_id":"w4","label":"herd_configs"}],"tabs":[{"tab_id":"w4:t9","label":"renamed-tab"}],"panes":[{"pane_id":"w4:p1","tab_id":"w4:t9","workspace_id":"w4","agent":"pi"}]}}}' > "$snapfile"
printf 'w4:t9:p1\t\tsess-upd\t\t2026-11-18\t%s/sess-upd.jsonl\n' "$HOME" >> "$HERDR_PI_STATE_ROOT/pi_sessions.tsv"
HERDR_PLUGIN_EVENT="pane.updated" \
HERDR_PLUGIN_EVENT_JSON='{"pane":{"pane_id":"w4:p1","tab_id":"w4:t9","workspace_id":"w4","agent":"pi"}}' \
PI_RESTORE_SNAPSHOT_FILE="$snapfile" \
node "$HOOKS/pane-updated-hook.mjs" >/dev/null 2>&1
grep -q "$(printf 'w4:t9:p1\therd_configs:renamed-tab\t')" "$HERDR_PI_STATE_ROOT/pi_sessions.tsv" \
    && pass "pane.updated refreshes structural pane_name" || fail "pane.updated refreshes structural pane_name"
updB=$(cat "$HERDR_PI_STATE_ROOT/pi_sessions.tsv")
HERDR_PLUGIN_EVENT="pane.updated" \
HERDR_PLUGIN_EVENT_JSON='{"pane":{"pane_id":"w4:p1","tab_id":"w4:t9","workspace_id":"w4","agent":"pi"}}' \
PI_RESTORE_SNAPSHOT_FILE="$snapfile" \
node "$HOOKS/pane-updated-hook.mjs" >/dev/null 2>&1
updA=$(cat "$HERDR_PI_STATE_ROOT/pi_sessions.tsv")
[ "$updB" = "$updA" ] && pass "pane.updated no-op when name unchanged" || fail "pane.updated no-op when name unchanged"
# (f) snapshot-map: --pane-ids raw handles, --upgrade composite+structural name,
#     classification live vs stale (fake snapshot via stdin)
snap='{"result":{"snapshot":{"workspaces":[{"workspace_id":"w4","label":"herd_configs"}],"tabs":[{"tab_id":"w4:t5","label":"pi"}],"panes":[{"pane_id":"w4:p1","tab_id":"w4:t5","workspace_id":"w4","agent":"pi"}]}}}'
printf '%s' "$snap" | node "$SNAPSHOT_MAP" --pane-ids 2>/dev/null | grep -qx "w4:p1" \
    && pass "--pane-ids prints raw live handles" || fail "--pane-ids prints raw live handles"
up=$(printf '%s' "$snap" | node "$SNAPSHOT_MAP" --upgrade 2>/dev/null)
[ "$up" = "$(printf 'w4:p1	w4:t5:p1	herd_configs:pi')" ] \
    && pass "--upgrade emits composite + structural name" || fail "--upgrade emits composite + structural name ($up)"
# clean synthetic w4: rows so each classification assert matches exactly one row
awk -F'\t' '!/^w4:/' "$HERDR_PI_STATE_ROOT/pi_sessions.tsv" > "$HERDR_PI_STATE_ROOT/pi_sessions.tsv.tmp"
mv -f "$HERDR_PI_STATE_ROOT/pi_sessions.tsv.tmp" "$HERDR_PI_STATE_ROOT/pi_sessions.tsv"
printf 'w4:t5:p1\therd_configs:pi\tsess-live\t\t2026-11-18\t%s/sess-live.jsonl\n' "$HOME" >> "$HERDR_PI_STATE_ROOT/pi_sessions.tsv"
st=$(printf '%s' "$snap" | node "$SNAPSHOT_MAP" "$HERDR_PI_STATE_ROOT/pi_sessions.tsv" 2>/dev/null | awk -F'\t' '$1=="w4:t5:p1" {print $7}')
[ "$st" = "live" ] && pass "classification: live" || fail "classification: live ($st)"
printf 'w4:tX:p1\therd_configs:pi\tsess-stale\t\t2026-11-18\t%s/sess-stale.jsonl\n' "$HOME" >> "$HERDR_PI_STATE_ROOT/pi_sessions.tsv"
st=$(printf '%s' "$snap" | node "$SNAPSHOT_MAP" "$HERDR_PI_STATE_ROOT/pi_sessions.tsv" 2>/dev/null | awk -F'\t' '$1=="w4:tX:p1" {print $7}')
[ "$st" = "stale" ] && pass "classification: stale (moved without hook)" || fail "classification: stale ($st)"
st=$(printf '%s' "$snap" | node "$SNAPSHOT_MAP" "$HERDR_PI_STATE_ROOT/pi_sessions.tsv" 2>/dev/null | awk -F'\t' '$1=="wt:t1:p1" {print $7}')
[ -z "$st" ] && pass "classification: outside-Herdr key never pane-judged" || fail "classification: outside-Herdr key judged ($st)"
# pointer resolution (display only): a bare name in session_file_path resolves to
# the real session file, so the popup shows name/id/model instead of (unnamed)
RES_ROOT="$S/resolve"
mkdir -p "$RES_ROOT/--proj--"
printf '%s\n' '{"type":"session_info","name":"resolved-name"}' '{"type":"model_change","modelId":"vendor/model-x"}' \
    > "$RES_ROOT/--proj--/2026-11-27T00-00-00-000Z_01a21d2f-8f93-70db-9d8f-d591751c5848.jsonl"
printf 'pane_id\tpane_name\tsession_id\tsession_name\tupdated_at\tsession_file_path\nw4:t5:p1\t\tresolved-name\t\t2026-11-27\tresolved-name\n' \
    > "$RES_ROOT/store.tsv"
rs=$(printf '%s' "$snap" | PI_RESTORE_SESSIONS_ROOT="$RES_ROOT" node "$SNAPSHOT_MAP" "$RES_ROOT/store.tsv" 2>/dev/null | awk -F'\t' '$1=="w4:t5:p1" {print $3 "|" $4 "|" $8}')
[ "$rs" = "01a21d2f-8f93-70db-9d8f-d591751c5848|resolved-name|vendor/model-x" ] \
    && pass "pointer resolution: bare name -> real id/name/model" || fail "pointer resolution ($rs)"
# live session with no model record yet -> pi's configured default model
printf 'pane_id\tpane_name\tsession_id\tsession_name\tupdated_at\tsession_file_path\nw4:t5:p1\t\t01a21d2f-8f93-70db-9d8f-d591751c5848\t\t2026-11-27\t/nonexistent/nope.jsonl\n' \
    > "$RES_ROOT/store.tsv"
printf '{"defaultModel":"vendor/default-x"}\n' > "$RES_ROOT/settings.json"
dm=$(printf '%s' "$snap" | PI_RESTORE_SESSIONS_ROOT="$RES_ROOT" PI_RESTORE_SETTINGS_FILE="$RES_ROOT/settings.json" node "$SNAPSHOT_MAP" "$RES_ROOT/store.tsv" 2>/dev/null | awk -F'\t' '$1=="w4:t5:p1" {print $8}')
[ "$dm" = "vendor/default-x" ] \
    && pass "model falls back to pi's configured default (no model_change yet)" || fail "configured default model ($dm)"
# the store's session_model column (written by the extension on /model) wins
printf 'pane_id\tpane_name\tsession_id\tsession_name\tupdated_at\tsession_file_path\tsession_model\tproject_path\nw4:t5:p1\t\t01a21d2f-8f93-70db-9d8f-d591751c5848\t\t2026-11-27\t%s\t%s\t/proj\n' "$SESS_A" "vendor/store-model" \
    > "$RES_ROOT/store.tsv"
sm=$(printf '%s' "$snap" | PI_RESTORE_SESSIONS_ROOT="$RES_ROOT" node "$SNAPSHOT_MAP" "$RES_ROOT/store.tsv" 2>/dev/null | awk -F'\t' '$1=="w4:t5:p1" {print $8}')
[ "$sm" = "vendor/store-model" ] \
    && pass "session_model column wins (live /model value)" || fail "session_model column ($sm)"
# clean the synthetic v3 rows so T4 status counts stay deterministic
awk -F'\t' '!/^w4:/' "$HERDR_PI_STATE_ROOT/pi_sessions.tsv" > "$HERDR_PI_STATE_ROOT/pi_sessions.tsv.tmp"
mv -f "$HERDR_PI_STATE_ROOT/pi_sessions.tsv.tmp" "$HERDR_PI_STATE_ROOT/pi_sessions.tsv"


say "== T5c tree render (hybrid workspace -> tab[:pane] + table) - Node renderer"
tree_root="$S/tree_state"; mkdir -p "$tree_root"
printf 'pane_id\tpane_name\tsession_id\tsession_name\tupdated_at\tsession_file_path\n' > "$tree_root/pi_sessions.tsv"
# a real session file so the Model column can be resolved (last model_change wins)
model_session="$S/sess_model.jsonl"
printf '%s\n' '{"type":"session_info","name":"sess_a1"}' '{"type":"model_change","provider":"p","modelId":"deepseek/old-model"}' '{"type":"model_change","provider":"p","modelId":"deepseek/test-model-1"}' > "$model_session"
# node is a native binary: under git-bash/MSYS the /tmp path must be handed to
# it Windows-shaped (pwd -W), while on macOS/Linux pwd -W is unavailable and
# the POSIX path is already correct.
model_session_path="$model_session"
ms_dir=$(cd "$S" 2>/dev/null && pwd -W 2>/dev/null || true)
[ -n "$ms_dir" ] && model_session_path="$ms_dir/sess_model.jsonl"
printf 'w1:t1:p1\tworkspace_A:tab_a1\t01a1\tsess_a1\t2026-11-21\t%s\n' "$model_session_path" >> "$tree_root/pi_sessions.tsv"
printf 'w1:t2:p1\tworkspace_A:tab_a2:pane_a2_1\t01a2\tsess_a2\t2026-11-21\t%s/b.jsonl\n' "$HOME" >> "$tree_root/pi_sessions.tsv"
printf 'w3:t1:p1\therdr_pi_sessions_recover_plugin:main_session\t01a3\tsess_b1\t2026-11-24\t%s/c.jsonl\n' "$HOME" >> "$tree_root/pi_sessions.tsv"
tree_out=$(HERDR_PI_STATE_ROOT="$tree_root" HERDR_BIN_PATH="/nonexistent/herdr" COLUMNS=100 node "$SCRIPT_DIR/../shared/status-pane.mjs" --once 2>&1)
if printf '%s' "$tree_out" | grep -q "Workspace/Tab:Pane" && printf '%s' "$tree_out" | grep -q "Session Name" && printf '%s' "$tree_out" | grep -q "workspace_A"; then
    pass "tree header + workspace roots"
else
    fail "tree header + workspace roots"
fi
printf '%s' "$tree_out" | grep -qF "tab_a2 : pane_a2_1" && pass "tab[:pane] row labels" || fail "tab[:pane] row labels"
if printf '%s' "$tree_out" | grep -q "Model" && printf '%s' "$tree_out" | grep -qF "deepseek/test-model-1"; then
    pass "model column (last model_change)"
else
    fail "model column (last model_change)"
fi
printf '%s' "$tree_out" | grep -qF "(unknown)" && pass "model column placeholder for missing session files" || fail "model column placeholder for missing session files"
# column integrity: every cell is padded to its column width, so all data rows
# must have the SAME display width. Node counts characters (the box glyphs are
# BMP, 1 column each), unlike awk which counts UTF-8 bytes in the C locale.
cat > "$S/colcheck.mjs" <<'COL'
let d = "";
process.stdin.on("data", (c) => (d += c)).on("end", () => {
  const esc = String.fromCharCode(27);
  const clean = d.replace(new RegExp(esc + "\\[[0-9;]*[A-Za-z]", "g"), "");
  const lines = clean.split(/\r?\n/);
  const widths = [...new Set(lines.filter((l) => l.includes("sess_")).map((l) => [...l].length))];
  const headerOk = lines.some((l) => /Workspace\/Tab:Pane.*Session Name.*Model.*Session Id.*Updated/.test(l));
  const hdr = lines.find((l) => l.includes("Workspace/Tab:Pane")) || "";
  const boundary = hdr.indexOf("Session Name");
  const wsLine = lines.find((l) => l.includes("herdr_pi_sessions_recover_plugin"));
  const wsOk = !!wsLine && boundary > 0 && wsLine.length <= boundary;
  const act = lines.findIndex((l) => l.trimStart().startsWith("ACTIONS"));
  const sepOk = act >= 2 && lines[act - 1].trim() === "" && lines[act - 2].trim() === "";
  process.stdout.write(widths.join(",") + "|" + (headerOk ? "1" : "0") + "|" + (wsOk ? "1" : "0") + "|" + (sepOk ? "1" : "0") + "\n");
});
COL
col=$(printf '%s' "$tree_out" | node "$S/colcheck.mjs")
col_widths=${col%%|*}
col_header=$(printf '%s' "$col" | cut -d'|' -f2)
col_ws=$(printf '%s' "$col" | cut -d'|' -f3)
col_sep=$(printf '%s' "$col" | cut -d'|' -f4)
if [ -n "$col_widths" ] && [ "$(printf '%s\n' "$col_widths" | tr ',' '\n' | wc -l | tr -d ' ')" = "1" ]; then
    pass "columns align (all data rows have one display width)"
else
    fail "columns align (widths: ${col_widths:-none})"
fi
[ "$col_header" = "1" ] && pass "header column order" || fail "header column order"
[ "$col_ws" = "1" ] && pass "long workspace label fits column 1 (no overlap)" || fail "long workspace label fits column 1 (no overlap)"
[ "$col_sep" = "1" ] && pass "two blank lines before the ACTIONS footer" || fail "two blank lines before the ACTIONS footer"
corner=$(printf '\342\224\224')   # bottom-left corner glyph
tee=$(printf '\342\224\234')      # tee glyph
if printf '%s' "$tree_out" | grep -qF "$corner" && printf '%s' "$tree_out" | grep -qF "$tee"; then
    pass "tree connectors render"
else
    fail "tree connectors render"
fi
printf '%s' "$tree_out" | grep -q "Stale Rows" && fail "no anomaly box on a healthy store" || pass "no anomaly box on a healthy store"
# flicker guard: the frame must repaint IN PLACE - home the cursor, erase each
# line to end-of-line, and never clear the screen before drawing
esc=$(printf '')
if printf '%s' "$tree_out" | grep -qF "$esc[H" && printf '%s' "$tree_out" | grep -qF "$esc[K" && ! printf '%s' "$tree_out" | grep -qF "$esc[H$esc[0J"; then
    pass "repaint homes the cursor and erases per line (no screen clear)"
else
    fail "repaint homes the cursor and erases per line (no screen clear)"
fi
# Enter is pure navigation: the footer advertises the jump, not a row copy
if printf '%s' "$tree_out" | grep -q "go to session" && printf '%s' "$tree_out" | grep -q "copy row"; then
    pass "footer advertises go to session + copy row"
# Enter must focus the EXACT pane: `agent focus` is the primary path and must be
# attempted before the tab-focus fallback (tab focus lands on the active pane)
ag_line=$(grep -nF '"agent", "focus"' "$SCRIPT_DIR/../shared/status-pane.mjs" 2>/dev/null | head -1 | cut -d: -f1)
tb_line=$(grep -nF '"tab", "focus"' "$SCRIPT_DIR/../shared/status-pane.mjs" 2>/dev/null | head -1 | cut -d: -f1)
if [ -n "$ag_line" ] && [ -n "$tb_line" ] && [ "$ag_line" -lt "$tb_line" ] 2>/dev/null; then
    pass "Enter focuses the exact pane (agent focus before tab fallback)"
else
    fail "Enter focuses the exact pane (agent focus before tab fallback)"
fi
else
    fail "footer advertises go to session + copy row"
fi
# anomaly box: a reachable EMPTY snapshot classifies every stored row as gone
fake="$S/fake-herdr"
cat > "$fake" <<'FH'
#!/usr/bin/env node
if (process.argv[2] === "api" && process.argv[3] === "snapshot") {
  process.stdout.write(JSON.stringify({ result: { snapshot: { workspaces: [], tabs: [], panes: [] } } }) + "\n");
  process.exit(0);
}
process.exit(1);
FH
chmod +x "$fake"
empty_snap="$S/empty-snap-t5c.json"
printf '%s' '{"result":{"snapshot":{"workspaces":[],"tabs":[],"panes":[]}}}' > "$empty_snap"
anom_out=$(HERDR_PI_STATE_ROOT="$tree_root" PI_RESTORE_SNAPSHOT_FILE="$empty_snap" COLUMNS=100 node "$SCRIPT_DIR/../shared/status-pane.mjs" --once 2>&1)
printf '%s' "$anom_out" | grep -q "Stale Rows - Anomaly (Total: 3)" && pass "anomaly box renders when rows are gone" || fail "anomaly box renders when rows are gone"
printf '%s' "$anom_out" | grep -q "no pi session bindings recorded yet" && pass "empty live tree placeholder" || fail "empty live tree placeholder"

say "== T5d Node renderer (fixed viewport, in-process enrichment)"
node_pane="$SCRIPT_DIR/../shared/status-pane.mjs"
node_out=$(HERDR_PI_STATE_ROOT="$tree_root" HERDR_BIN_PATH="/nonexistent/herdr" COLUMNS=100 node "$node_pane" --once 2>&1)
if printf '%s' "$node_out" | grep -q "Workspace/Tab:Pane" && printf '%s' "$node_out" | grep -q "Model" && printf '%s' "$node_out" | grep -qF "deepseek/test-model-1" && printf '%s' "$node_out" | grep -qF "herdr_pi_sessions_recover_plugin"; then
    pass "node: tree header + model + long workspace label"
else
    fail "node: tree header + model + long workspace label"
fi
printf '%s' "$node_out" | grep -q "Stale Rows" && fail "node: no anomaly box on a healthy store" || pass "node: no anomaly box on a healthy store"
if printf '%s' "$node_out" | grep -qF "$esc[H" && printf '%s' "$node_out" | grep -qF "$esc[K" && ! printf '%s' "$node_out" | grep -qF "$esc[H$esc[0J"; then
    pass "node: in-place repaint (no screen clear)"
else
    fail "node: in-place repaint (no screen clear)"
fi
plain_node=$(printf '%s' "$node_out" | node -e 'let d="";process.stdin.on("data",c=>d+=c).on("end",()=>{const e=String.fromCharCode(27);process.stdout.write(d.replace(new RegExp(e+"\[[0-9;?]*[A-Za-z]","g"),""))})')
# Same rule as the T5c check, computed in node: trim() tolerates ANSI residue and
# trailing padding, which the earlier awk ($0 == "") comparison did not on macOS.
two_blank=$(printf '%s' "$plain_node" | node -e 'let d="";process.stdin.on("data",c=>d+=c).on("end",()=>{const l=d.split(/\r?\n/);const i=l.findIndex(x=>x.trimStart().startsWith("ACTIONS"));process.stdout.write(i>=2&&l[i-1].trim()===""&&l[i-2].trim()===""?"1":"0")})')
[ "$two_blank" = "1" ] && pass "node: two blank lines before ACTIONS" || fail "node: two blank lines before ACTIONS"
case "$plain_node" in
    *"copy row c"*"copy id i"*) pass "node: copy row c listed before copy id i" ;;
    *) fail "node: copy row c listed before copy id i" ;;
esac
empty_snap="$S/empty-snap.json"
printf '%s\n' '{"result":{"snapshot":{"workspaces":[],"tabs":[],"panes":[]}}}' > "$empty_snap"
node_anom=$(HERDR_PI_STATE_ROOT="$tree_root" PI_RESTORE_SNAPSHOT_FILE="$empty_snap" COLUMNS=100 node "$node_pane" --once 2>&1)
printf '%s' "$node_anom" | grep -q "Stale Rows - Anomaly (Total: 3)" && pass "node: anomaly box renders when rows are gone" || fail "node: anomaly box renders when rows are gone"
printf '%s' "$node_anom" | grep -q "no pi session bindings recorded yet" && pass "node: empty live tree placeholder" || fail "node: empty live tree placeholder"
plain_anom=$(printf '%s' "$node_anom" | node -e 'let d="";process.stdin.on("data",c=>d+=c).on("end",()=>{const e=String.fromCharCode(27);process.stdout.write(d.replace(new RegExp(e+"\[[0-9;?]*[A-Za-z]","g"),""))})')
case "$plain_anom" in
    *"clear stale x (twice)"*) pass "node: clear-stale on x (twice) when anomalies are shown" ;;
    *) fail "node: clear-stale on x (twice) when anomalies are shown" ;;
esac

popup_pane="$SCRIPT_DIR/../shared/popup-open.mjs"
h_short=$(node "$popup_pane" "aivarsd.pi-sessions-states-recovery" "status-win" "$tree_root/pi_sessions.tsv" "" "" "--height-only" 2>&1)
[ "$h_short" = "17" ] && pass "popup height fits short content (17: row + project-path line)" || fail "popup height fits short content ($h_short)"
tall_root="$S/tall_store"; mkdir -p "$tall_root"
printf 'pane_id\tpane_name\tsession_id\tsession_name\tupdated_at\tsession_file_path\n' > "$tall_root/pi_sessions.tsv"
i=0
while [ "$i" -lt 30 ]; do
    g=$((i % 3))
    printf 'w%s:t%s:p%s\tws_%s:tab_%s\tid_%s\tsess_%s\t2026-11-21\tC:/none/x%s.jsonl\n' "$g" "$i" "$i" "$g" "$i" "$i" "$i" "$i" >> "$tall_root/pi_sessions.tsv"
    i=$((i + 1))
done
tall_snap="$S/tall-snap.json"
printf '%s\n' '{"result":{"snapshot":{"focused_tab_id":"w1:t1","layouts":[{"tab_id":"w1:t1","area":{"height":100,"width":200}}]}}}' > "$tall_snap"
h_tall=$(PI_RESTORE_SNAPSHOT_FILE="$tall_snap" node "$popup_pane" "aivarsd.pi-sessions-states-recovery" "status-win" "$tall_root/pi_sessions.tsv" "" "" "--height-only" 2>&1)
[ "$h_tall" = "60" ] && pass "popup height capped at 60% for tall content (60 of 100)" || fail "popup height capped at 60% ($h_tall)"

say "== T3s pane-name sync (renames have no Herdr event; startup hook / popup-open)"
sync_root="$S/sync_state"; mkdir -p "$sync_root"
printf 'pane_id	pane_name	session_id	session_name	updated_at	session_file_path
w4:tC:p29	ws:deep_seek:pane_b	01a21d77		2026-11-28	/live.jsonl
' > "$sync_root/pi_sessions.tsv"
printf '%s' '{"result":{"snapshot":{"workspaces":[{"workspace_id":"w4","label":"herdr_pi_sessions_recovery_plugin"}],"tabs":[{"tab_id":"w4:tC","label":"deep_seek"}],"panes":[{"pane_id":"w4:p29","tab_id":"w4:tC","workspace_id":"w4","label":"pane_b_new"}]}}}' > "$S/sync-snap.json"
HERDR_PI_STATE_ROOT="$sync_root" PI_RESTORE_SNAPSHOT_FILE="$S/sync-snap.json" node "$SCRIPT_DIR/../shared/pane-name-sync.mjs" >/dev/null 2>&1
synced_name=$(awk -F'	' '$1=="w4:tC:p29" {print $2}' "$sync_root/pi_sessions.tsv")
[ "$synced_name" = "herdr_pi_sessions_recovery_plugin:deep_seek:pane_b_new" ]     && pass "pane-name sync rewrites a renamed pane" || fail "pane-name sync ($synced_name)"
out2=$(HERDR_PI_STATE_ROOT="$sync_root" PI_RESTORE_SNAPSHOT_FILE="$S/sync-snap.json" node "$SCRIPT_DIR/../shared/pane-name-sync.mjs" 2>&1)
printf '%s' "$out2" | grep -q "refreshed" && fail "pane-name sync is idempotent" || pass "pane-name sync is idempotent (no write when in sync)"

say "== T4 management actions"
out=$(sh "$SCRIPT_DIR/status.sh" 2>&1)
printf '%s' "$out" | grep -q "panes tracked: 1" && pass "status counts" || fail "status counts"
# stale row (missing file) + valid row
printf 'wt:t4:p1\t\t\t\t2026-01-01\t%s/gone.jsonl\n' "$HOME" >> "$HERDR_PI_STATE_ROOT/pi_sessions.tsv"
sh "$SCRIPT_DIR/prune.sh" > /dev/null 2>&1
grep -q "wt:t4:p1" "$HERDR_PI_STATE_ROOT/pi_sessions.tsv" && fail "prune removes stale" || pass "prune removes stale"
# doctor: W0 (herdr integration) may legitimately fail where herdr is absent;
# require all other checks green
dout=$(sh "$SCRIPT_DIR/doctor.sh" 2>&1); drc=$?
dfails=$(printf '%s' "$dout" | grep -c "^\[FAIL" || true)
if [ "$drc" = "0" ] || { [ "$dfails" = "1" ] && printf '%s' "$dout" | grep -q "native pi integration"; }; then
    pass "doctor (W0 failure tolerated without herdr)"
else
    fail "doctor ($dfails failures)"
    printf '%s\n' "$dout"
fi

say "== T5 uninstall keeps state"
sh "$SCRIPT_DIR/uninstall.sh" > /dev/null 2>&1
grep -qF "# >>> pi Sessions States Recovery" "$HOME/.zshrc" && fail "wrapper removed" || pass "wrapper removed"
[ ! -f "$HOME/.pi/agent/extensions/pi-session-pointer.ts" ] && pass "extension removed" || fail "extension removed"
[ -f "$HERDR_PI_STATE_ROOT/pi_sessions.tsv" ] && pass "state kept" || fail "state kept"

say "== T6 cross-writer stress: 3x shell wrapper x 3x node extension, simultaneous"
sh "$SCRIPT_DIR/install.sh" > /dev/null 2>&1
cat > "$S/nodewriter.mjs" <<NW
process.env.HERDR_PI_STATE_ROOT = process.argv[2];
process.env.HERDR_ENV = "1";
process.env.PI_RESTORE_LOCK_RETRIES = "120";
process.env.HERDR_PANE_ID = process.argv[3];
const { pathToFileURL } = await import("node:url");
const nodePath = (await import("node:path")).default;
const m = await import(pathToFileURL(nodePath.resolve(process.argv[5])).href);
let h = null; m.default({ on: (e, f) => { if (e === "session_start") h = f; } });
await h({}, { mode: "tui", sessionManager: { getSessionFile: () => process.argv[4] } });
NW
EXT_ABS="$SCRIPT_DIR/../shared/pi-session-pointer.ts"
for i in 1 2 3; do
  ( . "$HOME/.zshrc"; export PI_RESTORE_LOCK_RETRIES=120; export HERDR_PANE_ID="wt:cc:sh$i"; pi --session "$HOME/cc/sh$i.jsonl" >/dev/null 2>&1 ) &
  node --experimental-strip-types "$S/nodewriter.mjs" "$HERDR_PI_STATE_ROOT" "wt:cc:nd$i" "$HOME/cc/nd$i.jsonl" "$EXT_ABS" 2>/dev/null &
done
wait
malformed=$(awk -F'\t' 'NR>1 && NF<6' "$HERDR_PI_STATE_ROOT/pi_sessions.tsv" | wc -l | tr -d ' ')
[ "$malformed" = "0" ] && pass "no malformed rows after concurrent writes" || fail "malformed rows: $malformed"
[ ! -d "$HERDR_PI_STATE_ROOT/.pi_sessions.lock" ] && pass "lock cleaned up" || fail "lock left behind"
present=0
for i in 1 2 3; do
  grep -q "^wt:cc:sh$i	" "$HERDR_PI_STATE_ROOT/pi_sessions.tsv" && present=$((present+1))
  grep -q "^wt:cc:nd$i	" "$HERDR_PI_STATE_ROOT/pi_sessions.tsv" && present=$((present+1))
done
say "  (writer rows present: $present/6 — a lost row is tolerated on exotic filesystems; torn rows are not)"
say "  rows: $(awk -F'	' 'NR>1 {print $1}' "$HERDR_PI_STATE_ROOT/pi_sessions.tsv" | sort | tr '
' ' ')"
[ "$malformed" = "0" ] || FAIL=1

say ""
if [ "$FAIL" = "0" ]; then say "SMOKE-TEST: ALL PASS"; exit 0; else say "SMOKE-TEST: FAILURES PRESENT"; exit 1; fi
