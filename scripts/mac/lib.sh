#!/bin/sh
# lib.sh - shared POSIX library for the pi Sessions States Recovery herdr plugin.
# State contract v3 (identical to the PS/Node runtime pieces; the last two
# columns are optional):
#   TSV:  ~/.herdr/state/pi_sessions.tsv
#         header: pane_id <TAB> pane_name <TAB> session_id <TAB> session_name <TAB> updated_at <TAB> session_file_path
#         (legacy 3-column rows - pane_id, session_name=path, updated - are read and kept verbatim)
#   lock:  ~/.herdr/state/.pi_sessions.lock (exclusive mkdir; 20x0.05s; TTL 30s)
#   override for tests/sandboxes: env HERDR_PI_STATE_ROOT
# Constants kept in sync with pi-session-pointer.ts and profile-wrapper-snippet.ps1.

pi_restore_state_root() {
    if [ -n "${HERDR_PI_STATE_ROOT:-}" ]; then printf '%s' "$HERDR_PI_STATE_ROOT"
    else printf '%s' "$HOME/.herdr/state"; fi
}

pi_restore_state_file() { printf '%s/%s' "$(pi_restore_state_root)" "pi_sessions.tsv"; }
pi_restore_lock_dir()   { printf '%s/%s' "$(pi_restore_state_root)" ".pi_sessions.lock"; }

pi_restore_lock_mtime() {
    
    # cross-platform mtime epoch: GNU stat first (-c %Y), then BSD stat (-f %m).
    # ORDER MATTERS: GNU stat accepts -f as "filesystem info" and prints a
    # multiline report, so BSD-first breaks Linux/git-bash (garbage mtime).
    stat -c %Y "$1" 2>/dev/null || stat -f %m "$1" 2>/dev/null || echo 0
}

# with_pi_lock <command...> - run command while holding the shared dir-lock.
# Fail-open after the retry budget; caller decides whether that is acceptable.
with_pi_lock() {
    _wpl_lock="$(pi_restore_lock_dir)"
    _wpl_acquired=0
    _wpl_i=0
    while [ "$_wpl_i" -lt 20 ]; do
        if [ -d "$_wpl_lock" ]; then
            _wpl_mtime=$(pi_restore_lock_mtime "$_wpl_lock")
            _wpl_now=$(date +%s)
            if [ "$((_wpl_now - _wpl_mtime))" -gt 30 ]; then
                rm -rf "$_wpl_lock"
                continue
            fi
            sleep 0.05
            _wpl_i=$((_wpl_i + 1))
            continue
        fi
        if mkdir "$_wpl_lock" 2>/dev/null; then
            _wpl_acquired=1
            break
        fi
        sleep 0.05
        _wpl_i=$((_wpl_i + 1))
    done
    "$@"
    _wpl_rc=$?
    if [ "$_wpl_acquired" -eq 1 ]; then rmdir "$_wpl_lock" 2>/dev/null; fi
    return $_wpl_rc
}

# pi_upsert_row <pane_id> <session_value> - upsert one TSV row under the shared lock.
# Writes the v2 6-column shape; the session id is derived from the value, the
# display names stay empty here (the pi extension enriches them at session_start,
# the popup upgrades live panes from the live snapshot).
pi_upsert_row() {
    _upr_pane="$1"
    _upr_val="$2"
    _upr_file="$(pi_restore_state_file)"
    _upr_root="$(pi_restore_state_root)"
    _upr_id="(unresolved)"
    _upr_name=""
    case "$_upr_val" in
        name:*) _upr_name="${_upr_val#name:}" ;;
        *)
            _upr_leaf=${_upr_val##*/}
            case "$_upr_leaf" in *.jsonl|*.json) _upr_leaf=${_upr_leaf%.*} ;; esac
            _upr_stem="$_upr_leaf"
            while [ "${_upr_stem#*_*}" != "$_upr_stem" ]; do _upr_stem="${_upr_stem#*_}"; done
            case "$_upr_stem" in
                ????????-????-????-????-????????????) _upr_id="$_upr_stem" ;;
                *) _upr_id="$_upr_leaf" ;;
            esac
            ;;
    esac
    with_pi_lock_pi_upsert() {
        mkdir -p "$_upr_root"
        _upr_tmp="$_upr_file.tmp"
        {
            printf 'pane_id\tpane_name\tsession_id\tsession_name\tupdated_at\tsession_file_path\n'
            if [ -f "$_upr_file" ]; then
                awk -F'\t' '(NF==3 || NF==6) && NR>1 && $1!=k {print}' k="$_upr_pane" "$_upr_file"
            fi
            printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$_upr_pane" "" "$_upr_id" "$_upr_name" "$(date +%Y-%m-%d)" "$_upr_val"
        } > "$_upr_tmp"
        mv -f "$_upr_tmp" "$_upr_file"
    }
    with_pi_lock with_pi_lock_pi_upsert
}

# pi_resolve_name <display-name> - map a pi display name to the newest session file.
# Reads only session-file headers (first 8 lines); read-only.
pi_resolve_name() {
    _rn_name="$1"
    _rn_root="$HOME/.pi/agent/sessions"
    [ -d "$_rn_root" ] || return 0
    _rn_lit="\"name\":\"${_rn_name}\""
    # newest-first scan of a bounded candidate set (macOS ls -t)
    ls -t "$_rn_root"/*/*.jsonl "$_rn_root"/*/*/*.jsonl 2>/dev/null | head -200 | while IFS= read -r _rn_f; do
        if head -n 8 "$_rn_f" 2>/dev/null | grep -qF "$_rn_lit"; then
            printf '%s' "$_rn_f"
            return 0
        fi
    done | head -1
}
