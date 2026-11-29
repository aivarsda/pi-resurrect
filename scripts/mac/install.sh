#!/bin/sh
# install.sh - macOS/Linux setup for pi Sessions States Recovery.
# Installs: (1) the pi() wrapper into ~/.zshrc (and ~/.bashrc when present),
#           (2) pi-session-pointer.ts into ~/.pi/agent/extensions/,
#           (3) initializes ~/.herdr/state/pi_sessions.tsv.
# Idempotent; backs up each rc file first. Test/sandbox override: HOME env.
set -eu

SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
MARK="# >>> pi Sessions States Recovery (aivarsd.pi-sessions-states-recovery) >>>"
ENDM="# <<< pi Sessions States Recovery <<<"
LEGACY_MARK="# >>> herdr pi-session-restore (aivars.pi-session-restore) >>>"
LEGACY_ENDM="# <<< herdr pi-session-restore <<<"
INFO() { printf '[pi-sessions-states-recovery] %s\n' "$1"; }

# ---------- 1. shell rc wrapper ----------
snippet="$SCRIPT_DIR/pi-wrapper-zsh.sh"
[ -f "$snippet" ] || { echo "missing $snippet" >&2; exit 1; }

for rc in "$HOME/.zshrc" "$HOME/.bashrc"; do
    if [ "$rc" = "$HOME/.bashrc" ] && [ ! -f "$rc" ]; then
        continue  # only touch .bashrc when it already exists
    fi
    touch "$rc"
    if grep -qF "$MARK" "$rc" || grep -qF "$LEGACY_MARK" "$rc"; then
        cp "$rc" "$rc.bak-pi-restore"
        awk -v m="$MARK" -v e="$ENDM" -v lm="$LEGACY_MARK" -v le="$LEGACY_ENDM" -v repl="$snippet" '
            index($0, lm) { inblk=1; next }
            inblk && index($0, le) { inblk=0; next }
            index($0, m) {
                if (!done) {
                    while ((getline line < repl) > 0) print line
                    close(repl)
                    done=1
                }
                next
            }
            inblk && index($0, e) { inblk=0; next }
            !inblk { print }
        ' "$rc" > "$rc.tmp"
        mv -f "$rc.tmp" "$rc"
        INFO "wrapper block refreshed in $rc (backup: $rc.bak-pi-restore)"
    else
        cp "$rc" "$rc.bak-pi-restore"
        { printf '\n%s\n' "$MARK"; cat "$snippet"; printf '%s\n' "$ENDM"; } >> "$rc"
        INFO "wrapper block appended to $rc (backup: $rc.bak-pi-restore)"
    fi
done

# ---------- 2. pi pointer extension ----------
ext_dir="$HOME/.pi/agent/extensions"
mkdir -p "$ext_dir"
cp "$SCRIPT_DIR/../shared/pi-session-pointer.ts" "$ext_dir/pi-session-pointer.ts"
INFO "pi extension installed: $ext_dir/pi-session-pointer.ts"

# ---------- 3. state store ----------
state_root="${HERDR_PI_STATE_ROOT:-$HOME/.herdr/state}"
mkdir -p "$state_root"
state_file="$state_root/pi_sessions.tsv"
if [ ! -f "$state_file" ]; then
    printf 'pane_id\tpane_name\tsession_id\tsession_name\tupdated_at\tsession_file_path\tsession_model\tproject_path\n' > "$state_file"
    INFO "state store initialized: $state_file"
else
    INFO "state store already present: $state_file"
fi

INFO "Done. New shells get the pi() wrapper; new pi sessions report in-app switches."
INFO "Verify with the doctor action; inspect state with the status action."
