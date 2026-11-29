# pi Sessions States Recovery — Handover & Backlog

> Operator handover note for continuing work in a fresh session. Everything below is
> self-contained: paths, state, decisions, and open items. Last updated: 2026-11-18
> (after the v0.5.0 / contract-v3 implementation commit).

## What this repo is

A Herdr plugin (`aivarsd.pi-sessions-states-recovery`, v0.5.0) that recovers per-pane
pi sessions across Herdr client/server restarts on Windows and macOS. Full
architecture, state-file spec (contract v3), event hooks, restore behavior and the
changelog: see `README.md` and `changelog.md`. The architecture diagram lives at
`docs/architecture.png` (source: `docs/architecture.drawio`).

## Current state (0.7.2; popup runs on the Node host)

- Public repo: `C:\repos\herdr-pi-sessions-recovery` (default branch `main`). Its
  history starts at one import commit (`2972d65`, 0.7.2): the project was published
  from a squashed snapshot, so the development trail lives in the private dev tree
  (below), not in the public repo.
- Dev tree: `C:\Users\AIVARS\.pi\scratch\herdr-pi-sessions-states-recovery-multios`
  (full history: `e3fd065` = v0.5.0 contract v3 -> `16c8935` install-and-go -> popup
  tree / model column / content-driven widths / open-path wins -> `03311ea` Node host
  + adaptive height -> `de85cb9` copy row `c` + `x x` -> `54cecdb` tag `v0.6.0` ->
  `75d150d` tag `v0.7.0` -> `2a46d21` legacy renderers deleted -> `3255981` macOS
  parity -> `cadad3a` pane-name sync -> `c4da460` tag `v0.7.1` -> `16c8d6f` tag
  `v0.7.2` -> `c04b1b8` publish prep).
- Author: `Aivars Dalderis <aiv.bars@gmail.com>` in the public repo.
- **Popup host**: `scripts/shared/status-pane.mjs` on both platforms (manifest
  panes `command = ["node", "scripts/shared/status-pane.mjs"]`). One process does
  render + enrichment (`enrichRows` from `snapshot-map.mjs` in-process, one
  `herdr api snapshot` per refresh). It is the only popup renderer - the legacy
  PowerShell/sh renderers (`status-pane.ps1` / `.cmd` / `.sh`) were deleted after
  the keyboard pass. First frame is the last enriched frame from
  `<tmp>/pi-sessions-enriched-<hash>.tsv` (1 h TTL, atomic write only on change),
  so repeat opens show `source=cache` with no stored->enriched reflow.
- **Size**: width 80%; height fitted to the content (`2*rows + workspaces + 7` -
  every session row has a second, project-path line, and groups are no longer
  separated by a stand-alone gutter line)
  +2 popup chrome) capped at **60% of the terminal**. Short content shrinks the
  popup, taller content keeps the cap and the table scrolls; header and ACTIONS
  footer stay pinned; nothing re-sizes or re-opens. Terminal rows come from the
  focused tab's `area.height` in `herdr api snapshot`; `popup-open.mjs
  --height-only` prints the computed height for the smoke tests (short fixture
  -> 15, 30-row store on a 100-row terminal -> 40).
- **Keys**: `up/down` (`j/k`), `PgUp`/`PgDn`, `Home`/`End`; Enter -> `herdr agent
  focus <pane id>` (exact pane, `tab focus` fallback) then close; `c` copies the
  selected row as one plain-text line (visible cells, truncated, right-trimmed);
  `i`/`n` copy id/name; `x` twice within 5 s prunes stale rows (arm, then
  confirm); `Esc`/`q` close. Repaint is in place (one buffered write, `ESC[H`,
  `ESC[K` per line, no leading clear) - that clear plus per-line writes was the
  flicker. Two blank lines before ACTIONS; the anomaly box scrolls with the table
  and is signalled by the footer's `clear stale x (twice)` item.
- **Columns**: content-driven widths (longest cell incl. headers; workspace root
  labels count toward column 1), capped at label/name/model 40, session id 36,
  updated 10; every cell truncates to its width so columns cannot overlap; the
  shrink ladder starts with the session id (36 -> 24 -> 16). The Model column
  sits after Session Name (`modelId` from the last `model_change`,
  assistant-message fallback, then pi's configured `defaultModel` for live
  sessions that have not recorded one; `(unknown)` only when none apply), an 8th
  enriched field - the TSV store
  is unchanged.
- **Open path** (measured, warm, Windows): direct `type = "shell"` binding
  `herdr plugin pane open ... --width 80% --height 60%` ~210 ms to first pixels,
  but fixed height and no ui_busy retry; the default `type = "plugin_action"`
  binding ~320 ms and gets the adaptive height plus the ui_busy self-heal
  (`popup-open.mjs` closes the stale popup and retries once - root cause: a popup
  from an earlier open made every later `plugin.pane.open` fail silently, found
  live on 2026-11-26). README documents both; the operator config keeps the
  action (adaptive height), so `%APPDATA%\herdr\config.toml` needs no edit.
  Old PowerShell host measured ~735 ms to first pixels.
- Install-and-go (committed `16c8935`): herdr config auto-config in `install.ps1`
  (`[terminal] default_shell = "pwsh.exe"` when unset, `config.toml.bak-pi-install`
  backup, explicit non-pwsh warned never overridden), doctor check #12, config
  disclosure + revert hint (README trust / configuration-boundary, `uninstall.ps1`),
  and smoke T0b/T5 (`PI_RESTORE_HERDR_CONFIG_OVERRIDE`). Live doctor: 13 checks on Windows, 11 on
  macOS (no pwsh pane-shell check there) - all passing.
- Contract v3 is fully implemented and committed:
  - composite pane key `<workspace_id>:<tab_suffix>:<pane_suffix>` (e.g. `w1:tG:p1G`)
    built from `HERDR_WORKSPACE_ID` / `HERDR_TAB_ID` / `HERDR_PANE_ID` (no snapshot
    needed for identity);
  - structural `pane_name` `<ws_label>:<tab_label>[:<pane_label>]` (no session-name
    fallback anywhere);
  - four event hooks in the manifest (`pane.moved` → re-key, `pane.closed` /
    `tab.closed` / `workspace.closed` → drop rows), scripts
    `scripts/shared/pane-moved-hook.mjs` / `pane-closed-hook.mjs`, same shared guard;
  - popup renders the stale/anomaly box ONLY when a stale/gone row exists
    (anomaly = hook miss or failed restore), one-shot status matches;
  - prune is a safety net: `<ws>:<pane_suffix>` probe keeps moved-pane rows, removes
    pane-gone / file-gone rows, upgrades legacy rows in place;
  - **store contract v3 (0.7.0): 8 columns** - `pane_id · pane_name · session_id ·
    session_name · updated_at · session_file_path · session_model · project_path`
    (the last two optional). The extension writes `session_model` on
    `session_start` and on pi's `model_select` event (so `/model` shows up before
    the session file exists) and `project_path` from `ctx.cwd`; wrappers write
    `project_path` from the launch dir with an empty model; hooks/prune carry both
    over; `doctor` accepts 6-8-field rows. MODEL precedence in the popup:
    store column → session file `model_change`/assistant → configured
    `defaultModel` (project then global settings);
  - restore matches by exact env-built composite key → same-pane regex fallback →
    legacy raw-handle row, then resolves the stored value to a **full session-file
    path** (path, bare name, UUID, `name:`); an unresolvable pointer logs
    `pointer stale … starting a fresh session` and boots plain pi instead of failing
    every launch. Writes are normalised to full paths; `PI_RESTORE_SESSIONS_ROOT`
    is the test hook (smoke T2b / T1b). The popup resolves the same pointer for
    **display** (`snapshot-map.mjs` enrich; 30 s listing cache + memo), so a row
    written by an older writer renders its real name/id/model without a store
    write (smoke T5e).
- Plugin linked locally for testing (edits apply without reinstall):
  `herdr plugin link <repo>` — linked, enabled, v0.5.0 manifest re-linked live and
  all four event names accepted with zero warnings.
- Live installations (outside the repo):
  - PS wrapper block in `Documents\PowerShell\Microsoft.PowerShell_profile.ps1` —
    v3 (composite key build + 3-tier restore), marker-delimited with the current
    lib markers; pre-splice backup at `Microsoft.PowerShell_profile.ps1.bak-pi-v3-hooks-2026-11-16`.
    (The older `Documents\WindowsPowerShell\` 5.1 profile and the macOS `~/.zshrc`
    function are still on earlier content — see Backlog.)
  - pi extension: `~/.pi/agent/extensions/pi-session-pointer.ts` (synced to the v3
    shared source; also committed in the `~/.pi` repo together with the design
    diagrams under `scratch/pi-sessions-tsv-v3-design/`).
  - herdr config (`%APPDATA%\herdr\config.toml`): `[terminal] default_shell = "pwsh.exe"`,
    `[session] resume_agents_on_restore = true`, and
    `alt+s` → `plugin_action aivarsd.pi-sessions-states-recovery.open-status-windows`.
  - State store: `~/.herdr/state/pi_sessions.tsv` — still v2-shaped rows (raw-handle
    keys); migrates to v3 on the first prune run after restart, and every writer
    self-heals its own row on touch either way.
- Windows-only predecessor (v0.2.0, superseded): `~/.pi/scratch/herdr-pi-sessions-states-recovery`
  (kept as history).

## Verified on this machine (2026-11-27/28)

- Herdr restarted after linking: the `[[startup]]` pane-name sync ran (one
  `succeeded` entry in `herdr plugin log`), so the manifest subscriptions are live.
- Store upgraded to the 8-column contract; every row carries `session_model` /
  `project_path` (the pi extension reports them on `session_start` / `model_select`;
  a `/model` switch shows up in the row within one refresh).
- Popup keyboard pass: Esc/q close in ~40-50 ms, arrows / `PgUp` / `PgDn` /
  `Home` / `End`, Enter lands on the exact pane in a split tab, `c` / `i` / `n`
  copy, `x x` clears stale rows, mouse drag-select copies cell-accurate text
  (single character and single column included), project-path lines and tree
  spines render, the anomaly box closes with `╰──╯` right under the last row.
- `prune` (action and `x x`) removed a stale row (a closed tab left behind before
  the `tab.closed` payload fix).

## Still open (operator)

1. **Live event re-check after the `tab.closed` fix** - close a tab and move a pane
   (`herdr pane move`), then look for the hook entries in `herdr plugin log`. Both
   are smoke-tested (T3h) and the payload bug was found this way, but the fixed
   build has not been exercised live yet.
2. **macOS on real Apple hardware** - the worktree copy runs the POSIX suite under
   git-bash here; CI (`.github/workflows/smoke-macos.yml`) has never executed on a
   real Mac.
3. **Publish** - the public tree is ready at `C:\repos\herdr-pi-sessions-recovery`
   (one commit + tag `v0.7.2`, internal docs excluded). Remaining: create the GitHub
   repo, add the `herdr-plugin` topic, push, then the marketplace checklist in README.
4. **Re-link Herdr** to the public tree
   (`herdr plugin link C:\repos\herdr-pi-sessions-recovery`) - the running plugin
   still points at the dev tree.

## Backlog (agreed, not yet implemented)

Declined by decision: a `[[startup]]` auto-heal hook (auto-prune at Herdr start).
Rationale: v3 event hooks keep the store exact for moves/closes, the popup flags any
residual anomalies (crash leftovers, missed hooks) for operator attention, and the
popup `x x` / prune covers the cleanup — an automatic startup mutation adds no value
over that.

3. **Plugin config file** (optional) — overrides from `HERDR_PLUGIN_CONFIG_DIR` for
   plugin-invoked actions only; the wrapper and extension run outside plugin context
   and must keep using `~/.herdr/state/` (documented boundary, not an oversight).

Rename convergence (no Herdr event in 0.9.5): `syncStructuralNames()` in
`shared/snapshot-map.mjs` patches drifted `pane_name` values of live rows only, under
the shared lock, when the file is out of sync. Callers: `popup-open.mjs` (per open,
reusing its snapshot), `prune.ps1/.sh`, and the `[[startup]]` hook
`shared/pane-name-sync.mjs` (polls ≤5 s for a restored snapshot; quiet no-op
otherwise). The renderer stays read-only; T3s covers both suites.

Also prepared, blocked on Herdr: `scripts/shared/pane-updated-hook.mjs` (refreshes
structural `pane_name` on renames) is implemented + smoke-tested, but Herdr 0.9.5
does not recognize `pane.updated` as a plugin event — register it in the manifest
once Herdr exposes it. The mac wrapper source is v3; a reinstall (`install` action)
redeploys the zshrc function.

## Known limitations (documented in README, keep in mind)

- Pointers are recorded only for sessions started/switched through the wrapper or the
  pi extension; sessions that predate installation have no pointer until re-switched.
- Hooks are best-effort: if one misses (Herdr restarting, plugin disabled, lock lost),
  the store keeps the pre-event row — the popup flags it `stale`/`gone` (anomaly) and
  bare-`pi` restore still works via the same-pane regex fallback; `prune` cleans up
  what is irrecoverable. Staleness is an anomaly signal, never a routine state.
- Env vars are fixed at pane-process spawn: a live pane moved after its shell spawned
  has stale `HERDR_TAB_ID` — the wrapper's exact-match restore relies on hooks having
  re-keyed; the regex fallback covers the rest.
- Legacy renderers (`status-pane.ps1` / `.cmd` / `status-pane.sh`, 1,412 lines) were
  deleted in 0.7.1 (`T5b` block + the POSIX sh-renderer calls retired; the same
  assertions now run against `status-pane.mjs`). Restore from tag `v0.7.0` only if a
  ConPTY key regression ever needs the old popup back.
- The sh wrapper targets macOS/Linux. Under git-bash/MSYS on Windows, coreutils `mv`
  can fall back to a non-atomic copy under contention (torn rows are impossible —
  writers self-heal — but rows can be lost); Windows uses the PowerShell wrapper.
- Fail-open after the lock budget (default 20 × 50 ms, `PI_RESTORE_LOCK_RETRIES`
  tunable): worst case one lost row until the pane's next event; never torn.

## Test hooks (for smoke tests / CI)

- `HERDR_PI_STATE_ROOT` — redirect the whole state store (sandboxing; hooks honor it).
- `HERDR_PLUGIN_EVENT` / `HERDR_PLUGIN_EVENT_JSON` — drive the hook scripts directly
  with fake payloads (the v3 test pattern; see Backlog #3).
- `PI_RESTORE_PROFILE_OVERRIDE`, `PI_RESTORE_PI_EXTENSIONS_OVERRIDE` — sandbox installs.
- `PI_RESTORE_HERDR_CONFIG_OVERRIDE` — point the installer/doctor pane-shell
  (`[terminal] default_shell`) check at a synthetic herdr config; smoke T0b covers
  insert after `[terminal]`, append when the section is missing, explicit non-pwsh
  warn-only, and the `config.toml.bak-pi-install` backup.
- `PI_RESTORE_PI_BIN` — stub the launcher (restore-path tests).
- `PI_RESTORE_SESSIONS_ROOT` — session files used by the wrapper resolver and by
  `snapshot-map` enrichment (pointer → full path, real name/id/model), so tests and
  sandboxes never touch `~/.pi/agent/sessions`.
- `PI_RESTORE_SETTINGS_FILE` — pi settings file used for the configured
  `defaultModel` fallback in the MODEL column (tests).
- `PI_RESTORE_LOCK_RETRIES` — extend the lock budget under cold-start contention.
- `PI_RESTORE_SNAPSHOT_FILE` — hooks read the snapshot from a file instead of
  spawning herdr (sandboxed hook tests: pane.updated refresh + move re-key).
- `PI_SESSIONS_REFRESH`, `-Once` / `--once` — popup refresh rate / render-once mode.
- Windows smoke suite: `scripts/win/smoke-test.ps1`; POSIX suite: `scripts/mac/smoke-test.sh`
  (v3-aware: hooks, composite keys, env-leak guard, anomaly classification — all passing).
- **Windows-layer parse checks must run under `powershell` (5.1)** — the pane/action
  host — not pwsh 7 (5.1 reads UTF-8-no-BOM as ANSI; keep `.ps1` files pure ASCII).

## Validation gotchas learned the hard way

- PowerShell unrolls single-element arrays on return → always `@(Wrap-Value ...)` at
  call sites.
- `"$var:"` is a PowerShell parse error (`':' was not followed by...`) — use
  `"${var}:"` inside expandable strings (bit the composite-key build).
- GNU `stat -f %m` succeeds printing a filesystem report → mtime detection must try
  `stat -c %Y` (GNU) **before** `stat -f %m` (BSD/macOS).
- `fs.mkdirSync(dir, { recursive: true })` never fails on existing dirs → the shared
  dir-lock must create the parent recursively but the lock dir exclusively.
- `printf` processes `\b` / `\a` escapes → heredoc-quoted (or node-written) seed files
  for sandbox TSVs; printf-grown fixtures corrupt paths silently.
- Windows python cannot read git-bash `/tmp` paths (separate /tmp namespaces) — write
  fixtures to `$TEMP` when a Windows runtime must read them.
- snapshot-map `--pane-ids` must print **raw** live handles (`w1:p1G`), never the
  derived composite keys — prune's probe parity (`<ws>:<pane_suffix>`) depends on it;
  the enriched map intentionally carries all three key shapes.
- Herdr validates event-hook `on` names at link time (unknown names → warning in
  `plugin.link`/`plugin.list`, not a hard block) and emits dotted names
  (`pane.focused`, `pane.moved`, ...) while the JSON schema types are underscored.
- Herdr persists pane/tab public numbers in `session.json`; public handles are
  Crockford-base32 of those numbers — verified 8/8 — so composite keys are stable
  across relaunches; `herdr pane move` re-keys cross-workspace moves (new public
  number from the destination pool) and does not emit fake close/create events.
- Herdr pane ids must be unique per plugin even across platform variants (`status` /
  `status-win`); action ids are platform-gated with the item-level `platforms` key.
- `plugin pane open` resolves relative commands from the plugin root on Windows too
  (verified live).
- Marker mismatch note: the shared lib's profile marker says `aivars.` while the
  manifest id is `aivarsd.` — the installer matches its own marker, but blocks
  written by pre-rename versions (like the old hand-edited one) are not recognized;
  they must be replaced manually (done for this profile).
