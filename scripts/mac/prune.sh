#!/bin/sh
# prune.sh - remove stale pointer rows (macOS/Linux) - contract v3
# A row is removed when:
#   - its session file no longer exists; name: rows are always kept (they
#     self-heal at restore time), or
#   - the live Herdr snapshot is reachable and the row's pane no longer exists
#     ANYWHERE in the layout (closed without a successful close hook - an
#     anomaly cleanup). Pane existence is judged by the "<ws>:<pane_suffix>"
#     probe, so rows for panes that MOVED (stale position, hook missed) are
#     KEPT: their pane is alive and the anomaly stays visible until fixed.
#   Gated on a non-empty reachable snapshot so a Herdr restart/outage can
#   never cause mass deletion.
# Legacy rows (3-column v0.3.x, v2 6-column keyed by the raw pane handle) for
# live panes are upgraded in place to v3 composite keys + structural names.
set -eu
. "$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)/lib.sh"

state_root="${HERDR_PI_STATE_ROOT:-$HOME/.herdr/state}"
state_file="$state_root/pi_sessions.tsv"
SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
SNAPSHOT_MAP="$SCRIPT_DIR/../shared/snapshot-map.mjs"
if [ ! -f "$state_file" ]; then
    printf '[pi-sessions-states-recovery] no state store at %s\n' "$state_file"
    exit 0
fi

# live pane handles from the reachable snapshot
live_panes=""
hb=${HERDR_BIN_PATH:-}
[ -n "$hb" ] || hb=$(command -v herdr 2>/dev/null || true)
if [ -n "$hb" ] && command -v node >/dev/null 2>&1 && [ -f "$SNAPSHOT_MAP" ]; then
    live_panes=$("$hb" api snapshot 2>/dev/null | node "$SNAPSHOT_MAP" --pane-ids 2>/dev/null || true)
fi
live_active=""
if [ -n "$live_panes" ] && [ "$(printf '%s\n' "$live_panes" | head -n 1)" = "LIVE-PANES" ]; then
    n_live=$(printf '%s\n' "$live_panes" | tail -n +2 | awk 'NF { c++ } END { print c + 0 }')
    if [ "$n_live" -gt 0 ] 2>/dev/null; then live_active=1; fi
fi

upg_map=""
probe_list=""
if [ "$live_active" = "1" ]; then
    upg_map="$state_root/.prune-upg.$$"
    probe_list="$state_root/.prune-probes.$$"
    # probe set: "<ws>:<pane_suffix>" for every live Herdr pane
    printf '%s\n' "$live_panes" | tail -n +2 | awk -F: 'NF >= 2 { print $1 ":" $NF }' > "$probe_list"
    # raw handle -> composite key + structural pane name (legacy upgrades)
    "$hb" api snapshot 2>/dev/null | node "$SNAPSHOT_MAP" --upgrade 2>/dev/null > "$upg_map" || :
fi

prune_locked() {
    tmp="$state_file.tmp"
    rows="$state_file.prune-rows"
    removed_file=0
    removed_pane=0
    upgraded=0
    kept=0
    removed_log=""
    # canonical header: a 6-column file gains the optional session_model /
    # project_path columns here, exactly like prune.ps1
    printf 'pane_id\tpane_name\tsession_id\tsession_name\tupdated_at\tsession_file_path\tsession_model\tproject_path\n' > "$tmp"
    awk -F'\t' 'NR>1 && NF>=2 {print}' "$state_file" > "$rows"
    while IFS= read -r row; do
        # contract v2/v3: session_file_path is column 6; legacy rows keep it in column 2
        val=$(printf '%s' "$row" | awk -F'\t' '{ if (NF>=6) print $6; else print $2 }')
        pane=$(printf '%s' "$row" | awk -F'\t' '{print $1}')
        keep=1
        reason=""
        case "$val" in
            name:*) keep=1 ;;
            *)
                if [ ! -f "$val" ]; then
                    # A live pane may not have written its session file yet (new
                    # session, first turn pending): keep the binding. Only a
                    # confirmed gone pane (or no snapshot at all) drops it.
                    pane_live=0
                    if [ "$live_active" = "1" ]; then
                        case "$pane" in
                            [A-Za-z0-9_.-]*:*:*)
                                ws=$(printf '%s' "$pane" | cut -d: -f1)
                                sf=$(printf '%s' "$pane" | awk -F: '{print $NF}')
                                grep -Fqx "$ws:$sf" "$probe_list" 2>/dev/null && pane_live=1
                                ;;
                        esac
                    fi
                    if [ "$pane_live" = "0" ]; then
                        keep=0; reason="session file gone"
                    fi
                elif [ "$live_active" = "1" ]; then
                    case "$pane" in
                        # Herdr-shaped key: v3 composite or v2 raw handle
                        [A-Za-z0-9_.-]*:*:*)
                            ws=$(printf '%s' "$pane" | cut -d: -f1)
                            sf=$(printf '%s' "$pane" | awk -F: '{print $NF}')
                            if ! grep -Fqx "$ws:$sf" "$probe_list" 2>/dev/null; then
                                keep=0; reason="pane no longer in Herdr"
                            fi
                            ;;
                        *) : ;; # outside-Herdr binding (wt_/pane_): never pane-judged
                    esac
                fi
                ;;
        esac
        if [ "$keep" = "1" ]; then
            nfields=$(printf '%s' "$row" | awk -F'\t' '{print NF}')
            if [ "$nfields" -ge 6 ]; then
                # v2 raw-handle 6-column row for a live pane: upgrade key + name
                newkey=$(awk -F'\t' -v k="$pane" '$1==k {print $2; exit}' "$upg_map" 2>/dev/null || true)
                newname=$(awk -F'\t' -v k="$pane" '$1==k {print $3; exit}' "$upg_map" 2>/dev/null || true)
                if [ -n "$newkey" ]; then
                    row=$(printf '%s' "$row" | awk -F'\t' -v k="$newkey" -v n="$newname" 'BEGIN{OFS="\t"} {$1=k; $2=n; print}')
                    upgraded=$((upgraded + 1))
                fi
            else
                # legacy 3-column: pane_id, pointer, updated -> v3 6-column
                sid=$(printf '%s' "$val" | sed -n 's/^name:/(unresolved)/p')
                if [ -z "$sid" ]; then
                    sid=$(basename "$val" | sed -e 's/\.[jJ][sS][oO][nN][lL]$//' -e 's/\.[jJ][sS][oO][nN]$//' | awk -F_ '{print $NF}')
                fi
                sname=$(printf '%s' "$val" | sed -n 's/^name://p')
                newkey=$(awk -F'\t' -v k="$pane" '$1==k {print $2; exit}' "$upg_map" 2>/dev/null || true)
                newname=$(awk -F'\t' -v k="$pane" '$1==k {print $3; exit}' "$upg_map" 2>/dev/null || true)
                updated=$(printf '%s' "$row" | awk -F'\t' '{print $3}')
                if [ -n "$newkey" ]; then
                    row="$newkey	$newname	$sid	$sname	$updated	$val		"
                else
                    row="$pane		$sid	$sname	$updated	$val		"
                fi
                upgraded=$((upgraded + 1))
            fi
            printf '%s\n' "$row" >> "$tmp"
            kept=$((kept + 1))
        else
            case "$reason" in
                "session file gone") removed_file=$((removed_file + 1)) ;;
                *) removed_pane=$((removed_pane + 1)) ;;
            esac
            removed_log="${removed_log}[pi-sessions-states-recovery]   removed (${reason}): ${row}
"
        fi
    done < "$rows"
    mv -f "$tmp" "$state_file"
    rm -f "$rows"
    [ -n "$upg_map" ] && rm -f "$upg_map"
    [ -n "$probe_list" ] && rm -f "$probe_list"
    printf '[pi-sessions-states-recovery] pruned %s stale row(s) (file gone: %s, pane/workspace gone: %s), upgraded %s legacy row(s), kept %s\n' \
        "$((removed_file + removed_pane))" "$removed_file" "$removed_pane" "$upgraded" "$kept"
    if [ -n "$removed_log" ]; then printf '%s' "$removed_log"; fi
}
with_pi_lock prune_locked

# Converge the stored structural pane_name of live rows (pane renames have no
# Herdr event in 0.9.5). No-op when the file is already in sync.
if command -v node >/dev/null 2>&1 && [ -f "$SNAPSHOT_MAP" ] && [ -n "${hb:-}" ]; then
    "$hb" api snapshot 2>/dev/null | node "$SNAPSHOT_MAP" --sync "$state_file" >/dev/null 2>&1 || :
fi
