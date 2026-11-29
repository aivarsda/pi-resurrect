# >>> pi Sessions States Recovery (aivarsd.pi-sessions-states-recovery) >>>
# pi() wrapper - per-pane pi session persistence across Herdr restarts (macOS/Linux).
# Logic mirrors the Windows Invoke-PiManaged wrapper; constants kept in sync:
#   lock .pi_sessions.lock (20x0.05s retries, TTL 30s), tmp + atomic rename, upsert by pane_id.
# Pane identity (contract v3): composite key "<workspace_id>:<tab_suffix>:<pane_suffix>"
# built from HERDR_WORKSPACE_ID / HERDR_TAB_ID / HERDR_PANE_ID (with the env-leak
# guard: composite only when the workspace matches the handle's own prefix; partial
# env overrides fall back to the raw handle). Deterministic across relaunches; the
# pane.moved hook re-keys rows on moves.
# State contract v3 (6 columns): pane_id, pane_name, session_id, session_name,
# updated_at, session_file_path. The wrapper writes what it knows cheaply (no
# snapshot call on the launch hot path): pane_name stays empty - STRUCTURAL names
# are resolved by the pi extension at session_start and by event hooks; the popup
# upgrades live panes from the live snapshot either way. Legacy 3-column rows and
# v2 raw-handle rows are upgraded on touch.
pi_sessions_recovery_pane_key() {
    _pk_pane="${HERDR_PANE_ID:-}"
    _pk_ws="${HERDR_WORKSPACE_ID:-}"
    _pk_tab="${HERDR_TAB_ID:-}"
    [ -n "$_pk_pane" ] || { printf '%s' "$_pk_pane"; return; }
    # composite only for a real Herdr handle whose workspace matches the env -
    # a partial env override (test harness, stale env) must not produce a
    # mixed key; it falls back to the raw handle
    case "$_pk_pane" in
        "$_pk_ws":*)
            if [ -n "$_pk_ws" ] && [ -n "$_pk_tab" ]; then
                printf '%s:%s:%s' "$_pk_ws" "${_pk_tab##*:}" "${_pk_pane##*:}"
                return
            fi
            ;;
    esac
    printf '%s' "$_pk_pane"
}
pi_sessions_recovery_session_id() {
    # session UUID from a session file value; "(unresolved)" for name: rows
    case "$1" in
        name:*) printf '(unresolved)'; return ;;
    esac
    _sid_leaf=${1##*/}
    case "$_sid_leaf" in
        *.jsonl|*.json) _sid_leaf=${_sid_leaf%.*} ;;
    esac
    _sid_stem="$_sid_leaf"
    while [ "${_sid_stem#*_*}" != "$_sid_stem" ]; do _sid_stem="${_sid_stem#*_}"; done
    case "$_sid_stem" in
        ????????-????-????-????-????????????) printf '%s' "$_sid_stem" ;;
        *) printf '%s' "$_sid_leaf" ;;
    esac
}
pi_sessions_recovery_resolve_name() {
    _rn_name="$1"
    _rn_root="${PI_RESTORE_SESSIONS_ROOT:-$HOME/.pi/agent/sessions}"
    [ -d "$_rn_root" ] || return 0
    _rn_lit="\"name\":\"${_rn_name}\""
    ls -t "$_rn_root"/*/*.jsonl "$_rn_root"/*/*/*.jsonl 2>/dev/null | head -200 | while IFS= read -r _rn_f; do
        if head -n 8 "$_rn_f" 2>/dev/null | grep -qF "$_rn_lit"; then
            printf '%s' "$_rn_f"
            return 0
        fi
    done | head -1
}

pi_sessions_recovery_resolve_file() {
    # Map a stored pointer / launcher argument to a FULL session file path.
    # Handles an absolute path, a bare file name, a full/partial UUID and a
    # "name:<display>" pointer. Prints nothing when nothing resolves, so the
    # caller can start a fresh session; a path is cwd-independent, so restore
    # works from any tab/pane.
    _rf_v="$1"
    [ -n "$_rf_v" ] || return 0
    case "$_rf_v" in
        name:*) pi_sessions_recovery_resolve_name "${_rf_v#name:}"; return 0 ;;
    esac
    if [ -f "$_rf_v" ]; then printf '%s' "$_rf_v"; return 0; fi
    _rf_root="${PI_RESTORE_SESSIONS_ROOT:-$HOME/.pi/agent/sessions}"
    [ -d "$_rf_root" ] || return 0
    _rf_leaf=$(basename "$_rf_v")
    [ -n "$_rf_leaf" ] || return 0
    _rf_hit=$(find "$_rf_root" -type f -name "*$_rf_leaf*" 2>/dev/null |
        while IFS= read -r _rf_f; do
            _rf_m=$(stat -c %Y "$_rf_f" 2>/dev/null || stat -f %m "$_rf_f" 2>/dev/null || echo 0)
            printf '%s	%s
' "$_rf_m" "$_rf_f"
        done | sort -rn | head -1 | cut -f2-)
    if [ -n "$_rf_hit" ]; then printf '%s' "$_rf_hit"; return 0; fi
    pi_sessions_recovery_resolve_name "$_rf_v"
}
pi() {
    _pi_root="${HERDR_PI_STATE_ROOT:-$HOME/.herdr/state}"
    _pi_file="$_pi_root/pi_sessions.tsv"
    _pi_lock="$_pi_root/.pi_sessions.lock"
    _pi_pane="${HERDR_PANE_ID:-}"
    [ -z "$_pi_pane" ] && [ -n "${WT_SESSION:-}" ] && _pi_pane="wt_$WT_SESSION"
    [ -z "$_pi_pane" ] && _pi_pane="pane_$$"
    _pi_key=$(pi_sessions_recovery_pane_key)   # v3 composite (or raw fallback)
    _pi_ws="${HERDR_WORKSPACE_ID:-}"
    _pi_psuf="${_pi_pane##*:}"

    # detect session selection flags
    _pi_val=""
    _pi_pending=""
    for _a in "$@"; do
        if [ -n "$_pi_pending" ]; then
            case "$_pi_pending" in
                session)    _pi_val="$_a" ;;
                sessionid)  _pi_val="$_a" ;;
                name)       _pi_val="name:$_a" ;;
            esac
            _pi_pending=""
            continue
        fi
        case "$_a" in
            --session)    _pi_pending="session" ;;
            --session-id) _pi_pending="sessionid" ;;
            --name|-n)    _pi_pending="name" ;;
        esac
        [ -n "$_pi_val" ] && break
    done

    # resolve display names to session files (fallback stored as name: and re-resolved at restore)
    case "$_pi_val" in
        name:*)
            _pi_resolved=$(pi_sessions_recovery_resolve_name "${_pi_val#name:}")
            [ -n "$_pi_resolved" ] && _pi_val="$_pi_resolved"
            ;;
    esac
    # normalise to a FULL session file path (partial UUID / bare name / relative
    # path). Unresolvable values are not stored: a bogus pointer would block bare
    # 'pi' in that pane at restore time.
    case "$_pi_val" in
        ""|name:*) ;;
        *)
            _pi_val=$(pi_sessions_recovery_resolve_file "$_pi_val")
            ;;
    esac

    # record the switch (shared dir-lock + tmp + atomic rename; fail-open after budget)
    if [ -n "$_pi_val" ]; then
        mkdir -p "$_pi_root"
        _pi_acq=0
        _pi_i=0
        # same knob as the Windows wrapper (CI / cold-start contention)
        _pi_retries=${PI_RESTORE_LOCK_RETRIES:-20}
        while [ "$_pi_i" -lt "$_pi_retries" ]; do
            if [ -d "$_pi_lock" ]; then
                _pi_mtime=$(stat -c %Y "$_pi_lock" 2>/dev/null || stat -f %m "$_pi_lock" 2>/dev/null || echo 0)
                if [ "$(($(date +%s) - _pi_mtime))" -gt 30 ]; then rm -rf "$_pi_lock"; continue; fi
                sleep 0.05; _pi_i=$((_pi_i + 1)); continue
            fi
            if mkdir "$_pi_lock" 2>/dev/null; then _pi_acq=1; break; fi
            sleep 0.05; _pi_i=$((_pi_i + 1))
        done
        _pi_id=$(pi_sessions_recovery_session_id "$_pi_val")
        _pi_sname=""
        case "$_pi_val" in
            name:*) _pi_sname="${_pi_val#name:}" ;;
        esac
        _pi_write_rows() {
            # self-heal: replace EVERY variant of this pane's row (v3 composite
            # key, v2 raw-handle key, post-move leftovers in the same workspace)
            printf 'pane_id\tpane_name\tsession_id\tsession_name\tupdated_at\tsession_file_path\tsession_model\tproject_path\n'
            awk -F'\t' '(NF==3 || NF>=6) && NR>1 && $1!=k1 && $1!=k2 && $1 !~ rx {print}' \
                k1="$_pi_key" k2="$_pi_pane" rx="^${_pi_ws}:[^:]*:${_pi_psuf}$" "$_pi_file" 2>/dev/null
            printf '%s\t%s\t%s\t%s\t%s\t%s\t\t%s\n' "$_pi_key" "" "$_pi_id" "$_pi_sname" "$(date +%Y-%m-%d)" "$_pi_val" "$PWD"
        }
        _pi_write_rows > "$_pi_file.tmp"
        mv -f "$_pi_file.tmp" "$_pi_file"
        # verify-then-retry: guards against filesystems where mv degrades to a
        # non-atomic copy (e.g. MSYS/git-bash on Windows); harmless on POSIX where
        # rename(2) is atomic. The row must survive, or the write is redone once.
        if ! awk -F'\t' -v k="$_pi_key" '$1==k && (NF==3 || NF>=6) {found=1} END{exit found?0:1}' "$_pi_file" 2>/dev/null; then
            _pi_write_rows > "$_pi_file.tmp"
            mv -f "$_pi_file.tmp" "$_pi_file"
        fi
        [ "$_pi_acq" -eq 1 ] && rmdir "$_pi_lock" 2>/dev/null
    fi

    # restore path: bare pi after a Herdr relaunch - three match tiers:
    #   (1) v3 exact composite key rebuilt from env
    #   (2) v3 same-pane regex ^ws:[^:]*:paneSuffix$ (pane moved after this
    #       shell spawned, before any hook/write re-keyed)
    #   (3) legacy v2 raw-handle row (pre-upgrade stores)
    if [ $# -eq 0 ] && [ -f "$_pi_file" ]; then
        _pi_row=""
        [ -n "$_pi_key" ] && _pi_row=$(awk -F'\t' -v k="$_pi_key" '$1==k { if (NF>=6) print $6; else print $2; exit }' "$_pi_file")
        if [ -z "$_pi_row" ] && [ -n "$_pi_ws" ] && [ "$_pi_key" != "$_pi_pane" ]; then
            _pi_row=$(awk -F'\t' -v ws="$_pi_ws" -v ps="${_pi_pane##*:}" '$1 ~ ("^" ws ":[^:]*:" ps "$") { if (NF>=6) print $6; else print $2; exit }' "$_pi_file" 2>/dev/null)
        fi
        if [ -z "$_pi_row" ] && [ "$_pi_pane" != "$_pi_key" ]; then
            _pi_row=$(awk -F'\t' -v k="$_pi_pane" '$1==k { if (NF>=6) print $6; else print $2; exit }' "$_pi_file")
        fi
        if [ -n "$_pi_row" ]; then
            # Restore by the FULL session file path (cwd-independent, so a new
            # tab/pane in any project resolves the same session). A pointer that
            # no longer resolves must not block a fresh session.
            _pi_resolved=$(pi_sessions_recovery_resolve_file "$_pi_row")
            if [ -n "$_pi_resolved" ]; then
                echo "[herdr-state] Restoring session for pane $_pi_pane -> $_pi_resolved"
                command pi --session "$_pi_resolved"
                return $?
            fi
            echo "[herdr-state] pointer stale (no session file): $_pi_row - starting a fresh session" >&2
        fi
    fi

    command pi "$@"
}
# <<< pi Sessions States Recovery <<<
