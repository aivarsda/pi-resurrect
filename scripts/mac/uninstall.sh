#!/bin/sh
# uninstall.sh - remove the shell wrapper block and pi extension (macOS/Linux).
# The state store is KEPT (user data: pane-to-session bindings survive removal).
set -eu
INFO() { printf '[pi-sessions-states-recovery] %s\n' "$1"; }
MARK="# >>> pi Sessions States Recovery (aivarsd.pi-sessions-states-recovery) >>>"
ENDM="# <<< pi Sessions States Recovery <<<"
LEGACY_MARK="# >>> herdr pi-session-restore (aivars.pi-session-restore) >>>"
LEGACY_ENDM="# <<< herdr pi-session-restore <<<"

removed_any=0
for rc in "$HOME/.zshrc" "$HOME/.bashrc"; do
    [ -f "$rc" ] || continue
    if grep -qF "$MARK" "$rc" || grep -qF "$LEGACY_MARK" "$rc"; then
        cp "$rc" "$rc.bak-pi-restore-uninstall"
        awk -v m="$MARK" -v e="$ENDM" -v lm="$LEGACY_MARK" -v le="$LEGACY_ENDM" '
            index($0, m) { inblk=1; removed=1; next }
            index($0, lm) { inblk=1; removed=1; next }
            inblk && (index($0, e) || index($0, le)) { inblk=0; next }
            !inblk { print }
        ' "$rc" > "$rc.tmp"
        mv -f "$rc.tmp" "$rc"
        INFO "wrapper block removed from $rc (backup: $rc.bak-pi-restore-uninstall)"
        removed_any=1
    fi
done
[ "$removed_any" -eq 0 ] && INFO "no wrapper block found in ~/.zshrc | ~/.bashrc"

ext="$HOME/.pi/agent/extensions/pi-session-pointer.ts"
if [ -f "$ext" ]; then
    rm -f "$ext"
    INFO "pi extension removed: $ext"
fi

state_root="${HERDR_PI_STATE_ROOT:-$HOME/.herdr/state}"
INFO "state store KEPT: $state_root/pi_sessions.tsv"
