#!/bin/sh
# doctor.sh - verify installation health (macOS/Linux)
set -u
ok=1
CHECK() {
    if [ "$2" -eq 1 ]; then
        printf '[OK  ] %s\n' "$1"
        [ -n "${3:-}" ] && printf '      %s\n' "$3"
    else
        printf '[FAIL] %s\n' "$1"
        [ -n "${3:-}" ] && printf '      %s\n' "$3"
        ok=0
    fi
}

state_root="${HERDR_PI_STATE_ROOT:-$HOME/.herdr/state}"
state_file="$state_root/pi_sessions.tsv"

# herdr binary (plugin docs portability guidance: honor HERDR_BIN_PATH when set)
hb=${HERDR_BIN_PATH:-}
[ -n "$hb" ] || hb=$(command -v herdr 2>/dev/null || echo herdr)

# 1. state store + header (contract v3: 6-8 columns, or legacy 3-column)
_hdr="$(head -n 1 "$state_file" 2>/dev/null || true)"
if [ -f "$state_file" ] && { [ "$_hdr" = "$(printf 'pane_id\tpane_name\tsession_id\tsession_name\tupdated_at\tsession_file_path')" ] || [ "$_hdr" = "$(printf 'pane_id\tpane_name\tsession_id\tsession_name\tupdated_at\tsession_file_path\tsession_model\tproject_path')" ] || [ "$_hdr" = "$(printf 'pane_id\tsession_name\tupdated')" ]; }; then
    CHECK "state store present + header valid" 1 "$state_file"
else
    CHECK "state store present + header valid" 0 "$state_file"
fi

# 2. wrapper block in rc files (current or legacy marker)
found_rc=""
for rc in "$HOME/.zshrc" "$HOME/.bashrc"; do
    if [ -f "$rc" ] && grep -qF "# >>> pi Sessions States Recovery" "$rc"; then
        found_rc="$rc"; break
    fi
    if [ -f "$rc" ] && grep -qF "# >>> herdr pi-session-restore" "$rc"; then
        found_rc="$rc"; break
    fi
done
if [ -n "$found_rc" ]; then CHECK "shell wrapper block installed" 1 "$found_rc"; else CHECK "shell wrapper block installed" 0 "~/.zshrc | ~/.bashrc"; fi

# 3. wrapper snippet parses + defines pi()
script_dir=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
if sh -n "$script_dir/pi-wrapper-zsh.sh" 2>/dev/null && bash -c '. "'"$script_dir"'/pi-wrapper-zsh.sh"; type pi >/dev/null 2>&1' 2>/dev/null; then
    CHECK "wrapper function parses + loads in a fresh shell" 1
else
    CHECK "wrapper function parses + loads in a fresh shell" 0
fi

# 4. pi pointer extension
ext="$HOME/.pi/agent/extensions/pi-session-pointer.ts"
if [ -f "$ext" ]; then CHECK "pi pointer extension installed" 1 "$ext"; else CHECK "pi pointer extension installed" 0 "$ext"; fi

# 5. herdr native pi integration (optional layer)
if command -v "$hb" >/dev/null 2>&1 || [ -x "$hb" ]; then
    if "$hb" integration status 2>/dev/null | grep "^pi:" | grep -qv "not installed"; then
        CHECK "herdr native pi integration (W0 layer)" 1
    else
        CHECK "herdr native pi integration (W0 layer)" 0 "run: herdr integration install pi"
    fi
else
    CHECK "herdr native pi integration (W0 layer)" 0 "herdr not found in PATH"
fi

# 6. TSV rows well-formed (contract v3: 6 columns + optional session_model/project_path; legacy 3-column rows are valid)
bad=$(awk -F'\t' 'NR>1 && NF!=3 && (NF<6 || NF>8) {c++} END{print c+0}' "$state_file" 2>/dev/null || echo 0)
if [ "$bad" = "0" ]; then CHECK "TSV rows well-formed (6-8 columns or legacy 3)" 1; else CHECK "TSV rows well-formed (6-8 columns or legacy 3)" 0 "bad rows: $bad"; fi

# 7. lock dir not wedged
lock="$state_root/.pi_sessions.lock"
if [ -d "$lock" ]; then
    mtime=$(stat -c %Y "$lock" 2>/dev/null || stat -f %m "$lock" 2>/dev/null || echo 0)
    age=$(( $(date +%s) - mtime ))
    if [ "$age" -le 30 ]; then CHECK "lock dir not wedged" 1; else CHECK "lock dir not wedged" 0 "age_s=$age - auto-recovered on next write"; fi
else
    CHECK "lock dir not wedged" 1
fi

SNAPSHOT_MAP="$script_dir/../shared/snapshot-map.mjs"
plugin_root=$(CDPATH= cd -- "$script_dir/../.." && pwd)

# 8. node on PATH (runs the hook + renderer commands)
if command -v node >/dev/null 2>&1; then
    CHECK "node on PATH (runs the hook + renderer commands)" 1
else
    CHECK "node on PATH (runs the hook + renderer commands)" 0 "node not found in PATH"
fi

# The live registration check needs the herdr binary. Without it (CI sandbox, a
# fresh machine, a PATH that does not carry herdr) fall back to the manifest: the
# hooks are declared there and Herdr subscribes at server start. Reporting a FAIL
# for "cannot verify" would flag a healthy install.
herdr_live=0
command -v "$hb" >/dev/null 2>&1 || [ -x "$hb" ] && herdr_live=1
manifest="$plugin_root/herdr-plugin.toml"

# 9. plugin event hooks registered (W3 layer)
hooks_ok=0
hooks_detail="node unavailable for the hook check"
if [ "$herdr_live" = "0" ] && [ -f "$manifest" ]; then
    hooks_detail="manifest missing events"
    if grep -q 'on = "pane.moved"' "$manifest" && grep -q 'on = "pane.closed"' "$manifest" \
        && grep -q 'on = "tab.closed"' "$manifest" && grep -q 'on = "workspace.closed"' "$manifest"; then
        hooks_ok=1
        hooks_detail="verified from herdr-plugin.toml (herdr not in PATH): pane.moved, pane.closed, tab.closed, workspace.closed"
    fi
elif command -v node >/dev/null 2>&1; then
    hooks_detail="missing/unknown events - relink the plugin (herdr plugin link) and restart Herdr"
    if "$hb" plugin list --json 2>/dev/null | node -e 'let d="";process.stdin.on("data",c=>d+=c);process.stdin.on("end",()=>{try{const p=JSON.parse(d).result.plugins.find(p=>p.plugin_id==="aivarsd.pi-sessions-states-recovery");const ev=(p&&p.events?p.events:[]).map(e=>e.on);const need=["pane.moved","pane.closed","tab.closed","workspace.closed"];const miss=need.filter(n=>!ev.includes(n));process.exit(miss.length?1:0)}catch(e){process.exit(2)}})'; then
        hooks_ok=1
        hooks_detail="pane.moved, pane.closed, tab.closed, workspace.closed registered - subscriptions load at Herdr server start (restart Herdr after relinking)"
    fi
fi
CHECK "plugin event hooks registered (W3 layer)" "$hooks_ok" "$hooks_detail"

# 9b. pane-name sync startup hook (renames have no pane.updated event in 0.9.5)
sync_ok=0
sync_detail="node unavailable for the startup-hook check"
if [ "$herdr_live" = "0" ] && [ -f "$manifest" ]; then
    sync_detail="manifest has no [[startup]] pane-name-sync hook"
    if grep -q 'pane-name-sync.mjs' "$manifest"; then
        sync_ok=1
        sync_detail="verified from herdr-plugin.toml (herdr not in PATH): pane-name-sync.mjs"
    fi
elif command -v node >/dev/null 2>&1; then
    sync_detail="startup hook missing - relink the plugin (herdr plugin link) and restart Herdr"
    if "$hb" plugin list --json 2>/dev/null | node -e 'let d="";process.stdin.on("data",c=>d+=c);process.stdin.on("end",()=>{try{const p=JSON.parse(d).result.plugins.find(p=>p.plugin_id==="aivarsd.pi-sessions-states-recovery");const st=(p&&p.startup?p.startup:[]).some(s=>(s.command||[]).some(c=>String(c).includes("pane-name-sync")));process.exit(st?0:1)}catch(e){process.exit(2)}})'; then
        sync_ok=1
        sync_detail="pane-name-sync.mjs registered - renames converge at server start / popup open / prune"
    fi
fi
CHECK "pane-name sync startup hook registered" "$sync_ok" "$sync_detail"

# 10. event hook scripts present in the plugin root
if [ -f "$plugin_root/scripts/shared/pane-moved-hook.mjs" ] && [ -f "$plugin_root/scripts/shared/pane-closed-hook.mjs" ]; then
    CHECK "event hook scripts present (pane-moved / pane-closed)" 1 "$plugin_root"
else
    CHECK "event hook scripts present (pane-moved / pane-closed)" 0 "$plugin_root"
fi

# 11. store anomalies (informational - never fails the run)
anom_detail="(herdr snapshot unavailable - skipped)"
if [ -f "$SNAPSHOT_MAP" ] && command -v node >/dev/null 2>&1 && command -v "$hb" >/dev/null 2>&1; then
    anom_count=$("$hb" api snapshot 2>/dev/null | node "$SNAPSHOT_MAP" "$state_file" 2>/dev/null | awk -F'\t' 'NF>=7 && ($7=="stale" || $7=="gone") {c++} END{print c+0}')
    if [ "${anom_count:-0}" -gt 0 ] 2>/dev/null; then
        anom_detail="$anom_count stale/gone row(s) - run prune or the popup 'c c'; check herdr plugin log if unexpected"
    else
        anom_detail="0 stale/gone rows - store matches the live layout"
    fi
fi
CHECK "store anomalies (informational)" 1 "$anom_detail"

printf '\n'
if [ "$ok" -eq 1 ]; then echo "HEALTH: all checks passed"; exit 0; else echo "HEALTH: issues found (see FAIL lines)"; exit 1; fi
