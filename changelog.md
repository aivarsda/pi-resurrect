# Changelog — Pi Resurrect

All notable changes to the `aivarsd.pi-sessions-states-recovery` Herdr plugin.
Versions map to the plugin manifest version in `herdr-plugin.toml`.

### 0.7.3

- **Rebrand: the plugin is now Pi Resurrect, the popup is the Pi Sessions Tree.**
  The manifest `name` and every action title carry the new name, and both popup
  panes are titled `Pi Sessions Tree`, so the second half of the plugin - the live
  session browser - finally has a name of its own in the frame Herdr draws. The
  plugin id is unchanged (`aivarsd.pi-sessions-states-recovery`), so profile
  markers, keybindings and existing installs keep working; the id rename is scoped
  as 0.8.0 with profile-marker migration.
- **Manifest description shortened 557 -> 288 characters.** Every manifest in the
  herdr.dev index carries a description of at most 455 characters (median 85, p99
  283), so the old text sat outside the range their parser demonstrably accepts -
  the likeliest reason the repository was not listed despite a valid topic and
  manifest.

### 0.7.2

- README and HANDOVER aligned with the shipped behaviour (doctor check count, both
  platforms open the popup through `popup-open.mjs`, the `[[startup]]` hook,
  close-event payload shapes, `x x` prune chord). No code changes.

### 0.7.1

- **Pane renames reach the store.** Herdr 0.9.5 has no `pane.updated` event, so
  `syncStructuralNames()` patches only the drifted `pane_name` of live rows, under
  the shared lock and only on drift, at three triggers: popup open, prune, and a
  new `[[startup]]` hook.
- **macOS parity.** `install.sh` and `prune.sh` write the canonical 8-column
  header, the zsh wrapper honours `PI_RESTORE_LOCK_RETRIES`, and both
  `open-status` actions call `popup-open.mjs` directly.
- **One renderer, one opener.** The legacy popup renderers
  (`status-pane.ps1` / `.cmd` / `.sh`, ~1,400 lines) and the opener wrappers are
  deleted; `status-pane.mjs` and `popup-open.mjs` are the only implementations.

### 0.7.0

- **Two optional store columns: `session_model` and `project_path`.** Readers
  accept 3/6/7/8-field rows; the extension writes the model on `session_start`
  and on `/model` (before the session file exists), the wrappers fill the project
  path.
- **Popup.** Project path under each session row with both tree spines kept, a
  dark-purple pointer row whose background is re-asserted after every SGR, and an
  anomaly box of uniform width that always shows its closure.
- **Mouse selection.** Drag-select copies the visible text on release,
  cell-accurate (single column and single character included); the clipboard write
  is asynchronous and UTF-8 safe for box-drawing glyphs.
- **Instant close.** Snapshot fetch is asynchronous, the key decoder is raw
  (Esc 544 ms → ~45 ms), and the enriched first frame is cached between opens.
- **Fixes.** `tab.closed` accepts Herdr's nested payload, `prune` keeps a live
  pane's row while its session file does not exist yet, and every writer
  canonicalises an older header.

### 0.6.1

- **Restore by session-file path.** The wrapper resolves the stored pointer
  (path, file name, UUID, `name:<display>`) to a real session file and passes
  that path to `pi --session`; an unresolvable pointer logs a stale-pointer
  message and starts a fresh session instead of failing on every launch.
- **Popup display.** A non-file pointer renders as the session it identifies, and
  a session without a recorded model shows pi's configured `defaultModel`.

### 0.6.0

- **Node popup host.** `status-pane.mjs` renders, enriches and reads keys in one
  process (~210 ms to first pixels, was ~735 ms): hybrid tree + table,
  content-driven column widths, model column, flicker-free repaint, pinned
  ACTIONS footer.
- **Fitted height.** Natural content capped at 60% of the terminal, decided once
  when the popup opens; `alt+s` closes and retries an already-open popup
  (`ui_busy` self-heal).
- **Go to session.** Enter focuses the exact pane (`herdr agent focus`), including
  the right split of a split tab.
- **Copy and prune keys.** `c` copies the selected row; clear-stale moved to `x`
  twice.

### 0.5.0

- **Store contract v3.** Composite `pane_id` = `<workspace>:<tab>:<pane>` built
  from Herdr's env, structural `pane_name` =
  `<workspace_label>:<tab_label>[:<pane_label>]`, restore matched by exact key
  first and by the same-pane regex fallback after a move.
- **Hooks drive the store.** `pane.moved` re-keys the row, `pane.closed` /
  `tab.closed` / `workspace.closed` drop rows, `prune` is the safety net, and
  stale or gone rows appear in an anomaly box only when they exist.
- **Herdr-aware tooling.** `doctor` checks node, hook registration and hook
  scripts; the Windows installer configures Herdr's pane shell (with a backup,
  never overriding an explicit setting) and the one file written outside the
  plugin's own paths is disclosed in the README. `pane.updated` ships
  implemented and smoke-tested but unregistered, because Herdr 0.9.5 rejects it.

### Earlier releases

- **0.4.0** – display-shaped store (contract v2), live popup pane, prune aware of
  gone panes and workspaces.
- **0.3.x** – macOS/POSIX support, per-platform actions, sandboxed smoke suites
  and CI.
- **0.2.0** – single dir-lock guard, pi extension for in-app session switches,
  ASCII-only scripts.
- **0.1.0** – initial Windows release: profile wrapper, state store,
  install/status/doctor/prune/uninstall.
