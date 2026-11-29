#!/bin/sh
# status.sh - print the pi session-pointer table (macOS/Linux)
# Clean aligned columns (bindr style: no grid lines), fed from the
# display-shaped store (contract v3, optional session_model/project_path columns);
# scripts/shared/snapshot-map.mjs classifies live vs stale against the live Herdr
# layout, exactly like status.ps1 on Windows.
# session_file_path is never printed (restore/prune key).
set -eu
state_root="${HERDR_PI_STATE_ROOT:-$HOME/.herdr/state}"
state_file="$state_root/pi_sessions.tsv"
SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd) 2>/dev/null || SCRIPT_DIR=.
SNAPSHOT_MAP="$SCRIPT_DIR/../shared/snapshot-map.mjs"
printf 'pi Sessions States Recovery - state store\n'
printf 'file: %s\n\n' "$state_file"
if [ ! -f "$state_file" ]; then
    echo "(not initialized yet - run the install action)"
    exit 0
fi
hb=${HERDR_BIN_PATH:-}
[ -n "$hb" ] || hb=$(command -v herdr 2>/dev/null || true)
rows=""
if [ -n "$hb" ] && command -v node >/dev/null 2>&1 && [ -f "$SNAPSHOT_MAP" ]; then
    rows=$("$hb" api snapshot 2>/dev/null | node "$SNAPSHOT_MAP" "$state_file" 2>/dev/null || true)
fi

row_line() { awk -F'\t' '
    function trunc(s, w) { if (length(s) > w) return substr(s, 1, w - 3) "..."; return s }
    { printf "  %-10s  %-24s  %-36s  %-28s  %-10s\n", trunc($1, 10), trunc($2, 24), trunc($3, 36), trunc($4, 28), $5 }
'; }
header_line() { printf '  %-10s  %-24s  %-36s  %-28s  %-10s\n' "pane id" "pane" "session id" "session name" "updated"; }

if [ -n "$rows" ]; then
    live=$(printf '%s\n' "$rows" | awk -F'\t' '$7 == "live"')
    gone=$(printf '%s\n' "$rows" | awk -F'\t' '$7 == "stale" || $7 == "gone"')
    if [ -n "$live" ]; then
        echo "sessions:"
        header_line
        printf '%s\n' "$live" | cut -f1-5 | row_line
    else
        echo "sessions: (no tracked pointer matches the live Herdr layout)"
    fi
    if [ -n "$gone" ]; then
        gn=$(printf '%s\n' "$gone" | wc -l | tr -d ' ')
        echo
        echo "stale pointers ($gn) - anomaly: moved/closed without a successful hook:"
        header_line
        printf '%s\n' "$gone" | cut -f1-5 | row_line
    fi
else
    # helper unavailable (no node/herdr) - show the store verbatim
    echo "stored rows (unresolved names require node + herdr):"
    awk -F'\t' 'NR>1 && NF>=2 {
        printf "  %-10s  %-58s  %-10s\n", $1, substr($2, 1, 58), $3
    }' "$state_file"
fi
n=$(awk -F'\t' 'NR>1 && NF>=2' "$state_file" | wc -l | tr -d ' ')
if [ "$n" = "0" ]; then
    echo "(no sessions tracked yet - run pi -s <session> in a Herdr pane)"
fi
printf '\npanes tracked: %s\n' "$n"
