# Pi Resurrect — Herdr plugin

Herdr plugin that provides per-pane `pi` session recovery (resurrection) across Herdr server restarts: the plugin re-attaches all `pi` sessions to the panes they lived in before Herdr server restart or crash. Adds a live session tree preview to browse, inspect and quickly jump between sessions from a keyboard-driven popup.

<p>
  <img alt="Release" src="https://img.shields.io/github/v/tag/aivarsda/pi-resurrect?sort=semver&color=5865a3&label=release">
  <img alt="Herdr" src="https://img.shields.io/badge/herdr-%E2%89%A5%200.9.5-5865a3">
  <img alt="Node" src="https://img.shields.io/badge/node-%E2%89%A5%2022-5FA04E?logo=nodedotjs&logoColor=white">
  <img alt="License" src="https://img.shields.io/github/license/aivarsda/pi-resurrect?color=blue">
  <img alt="PowerShell" src="https://img.shields.io/badge/powershell-5.1%20%C2%B7%207%2B-5391FE?logo=powershell&logoColor=white">
  <img alt="Platforms" src="https://img.shields.io/badge/Windows%20%C2%B7%20macOS%20%C2%B7%20Linux-supported-2ea44f">
  <a href="https://github.com/aivarsda/pi-resurrect/actions/workflows/smoke-macos.yml"><img alt="CI · macOS" src="https://img.shields.io/github/actions/workflow/status/aivarsda/pi-resurrect/smoke-macos.yml?label=CI%20%C2%B7%20macOS"></a>
  <a href="https://github.com/aivarsda/pi-resurrect/actions/workflows/smoke-windows.yml"><img alt="CI · Windows" src="https://img.shields.io/github/actions/workflow/status/aivarsda/pi-resurrect/smoke-windows.yml?label=CI%20%C2%B7%20Windows"></a>
  <a href="https://github.com/aivarsda/pi-resurrect/actions/workflows/smoke-linux.yml"><img alt="CI · Linux" src="https://img.shields.io/github/actions/workflow/status/aivarsda/pi-resurrect/smoke-linux.yml?label=CI%20%C2%B7%20Linux"></a>
  <a href="https://herdr.dev/plugins"><img alt="Herdr marketplace" src="https://img.shields.io/badge/herdr.dev-marketplace-5865a3"></a>

</p>

|  |  |
|:--|:--|
| **Install** | `herdr plugin install aivarsda/pi-resurrect` — then **restart Herdr once**: to subscribe for event hooks |
| **Plugin ID** | `aivarsd.pi-sessions-states-recovery` |
| **Changelog** | [`changelog.md`](changelog.md) |

---

https://github.com/user-attachments/assets/a35250a6-ca1b-4d9d-9661-20374b56cffe

**Demo clip walkthrough**

1. **The whole pi sessions tree in one view** — showing every live `pi` session with the pane hosting it (`workspace / tab:pane`), plus session name, id, model and project path.
2. **Jump straight to a session** — walk the tree with the arrows and press `Enter`:
   the popup closes and focus lands on that exact pane, splits included.
3. **All pi sessions resurrected after Herdr server restart** — after shutting Herdr server down and starting it again, the pi sessions state resurrected and each `pi` session is re-attached to the pane it lived before.
4. **Copy anything you need** — `c` copies the whole row, `i` / `n` the session id or
   name, and a mouse drag copies any text region of the tree cell-accurately (handy
   for pasting a session id or path into another tool). `x x` clears a stale row,
   `Esc` closes instantly.

---

## Intro

After Herdr server crashes/restarts, it can restore layouts and tabs, but not the 
state of the programs inside the panes.

This is, in fact, a known and fundamental problem of every terminal multiplexer: tmux
keeps nothing — when its server dies, the whole environment dies with it 
(community's plugins can restore layouts and re-launch commands, but not the state 
of the programs inside the panes;) zellij's built-in session resurrection does the same
— re-runs the commands, not the conversations. Herdr restores the grid faithfully,
but the programs inside it face the same wall. 

This was my frustration, every computer restart meant the same ritual, every single time: open Herdr, stare at the beautifully restored grid of project tabs, and try to reconstruct which conversation lived where, which of the pi sessions belonged to which running project? Each project had its own thread of work going — and after every reboot, every crash, every update, that thread had to be re-found by hand. The work itself was never lost — it was all sitting on disk. What was lost was the *context*: the connection between each pane and its conversation, wiped at every restart, and re-earned every time with a tax of clicks, guesses and small mistakes.


## 1. PI sessions recovery problem

Herdr is a terminal workspace manager: it keeps workspaces, tabs and panes alive and
restores their **layout** after a Herdr client/server restart. But the layout is only
half of the operator's state.

When the Herdr server is stopped (`herdr server stop` / computer restart / crashes), the
operating system kills every native PTY child process inside the panes — including
interactive `pi` coding-agent sessions. On relaunch, Herdr faithfully re-creates the
window/tab/pane grid, but **every pane boots an empty shell without pi session**: the
running AI conversations are gone and each session must be found and re-opened by hand.

Without this plugin, after every restart the operator has to:
1. remember which pane was running which pi session,
2. locate each session among many session files,
3. manually resume each one (`pi --resume` picker, one pane at a time).

This is slow, error-prone (easy to attach the wrong conversation to a pane), and does
not scale beyond a handful of panes. Session names cannot be hardcoded into Herdr's
static configuration because sessions are switched dynamically, per pane, during the
usual operator workflows.

### Plugin features

- **Zero-touch recovery** — after a Herdr restart, a bare `pi` in any pane re-attaches
  to that pane's last active conversation. No pickers, no hunting through session
  files, no lost context.
- **Deterministic pane identity (contract v3)** — rows are keyed by the composite
  pane id `<workspace_id>:<tab_suffix>:<pane_suffix>` (e.g. `w1:tG:p1G`), built from
  the env vars Herdr injects into every pane process. Herdr persists the numbers
  these ids are derived from, so the key survives renames **and** relaunches.
- **Event-driven store maintenance** — Herdr plugin event hooks keep the table exact:
  `pane.moved` re-keys the row (the binding follows the pane), `pane.closed`,
  `tab.closed` and `workspace.closed` drop rows. No write lag, no stale window.
- **Structural pane names** — `pane_name` is always
  `<workspace_label>:<tab_label>[:<pane_label>]` (e.g. `.pi:pi` or `.pi:pi:Sidebar`).
  It is purely positional/structural: the session name never leaks into it.
- **Dynamic, not static** — session bindings are recorded at runtime per pane
  (`HERDR_PANE_ID`), so switching sessions on the fly just works; nothing to
  configure per session.
- **In-app switches are captured too** — resuming a different session *inside* pi
  (`/resume`, `/new`, forks) updates the binding automatically via the pi extension;
  `/name` renames (and clearing the name) refresh the row's session name in place.
- **Multi-session safety** — every pane has its own row in a single state table; two
  panes can never cross-attach each other's conversations, and panes in different
  workspaces with identical pane suffixes (e.g. `w4:pH` and `w8:pH`) stay independent
  because the workspace is part of the key.
- **Transparent and reversible** — one visible TSV file, `doctor` / `status` / `prune`
  actions, and an `uninstall` that never touches your recorded state.

### Supported session update operations

Every supported way of (re)pointing a pane at a pi session updates the state table
automatically — no manual bookkeeping:

| Operation | Layer | Binding effect |
|---|---|---|
| `pi --session <file-or-id>` at launch | W1 wrapper | Resolves the value to the **full session-file path** (a partial UUID or bare name is normalised) and stores that — the most explicit, always-resolvable binding. Writes a v3 row keyed by the composite pane id with an empty `pane_name`. |
| `pi --session-id <exact-id>` at launch | W1 wrapper | Stores the exact session id. |
| `pi --name <display-name>` at launch | W1 wrapper | Resolves the display name to the newest matching session file; if not resolvable yet, stores `name:<display>` and re-resolves at restore. |
| `pi --resume` (interactive picker) at launch | W1 wrapper + W2 | Once pi resumes/creates the session, the extension records the resolved session file and enriches `pane_name`. |
| `/resume <name-or-id>` inside pi | W2 extension | The pane's binding is rewritten to the resumed session's file — in-app switching is fully tracked. |
| `/new` inside pi | W2 extension | The new session replaces the pane's binding. |
| Forked sessions inside pi (`/fork`) | W2 extension | The fork (child session) replaces the binding once it becomes the pane's active session. The CLI twin `pi --fork [id]` is caught below. |
| `/name [name]` inside pi | W2 extension | The binding (session *file*) cannot change, so no rebind; the row's `session_name` (and `updated_at`) are refreshed in place — `/name` is a **native pi command** ("set the session display name, or show the current name when omitted"); a cleared name stores an empty `session_name`. |
| `/rename` inside pi *(optional plugin)* | W2 extension | Same effect as `/name`: the third-party `@vanillagreen/pi-qol` plugin's friendly-name editor calls pi's `setSessionName` API → `session_info_changed` fires → the row's `session_name` (and `updated_at`) refresh in place. Works only while pi-qol is installed; without it the command does not exist. Note: pi-qol's **auto-rename** (default-enabled) may also rename sessions automatically — the extension tracks whatever lands in `session_info_changed`. |
| `/clone` inside pi | W2 extension | The duplicate session replaces the binding once it becomes the pane's active session. |
| `/import <path>` inside pi | W2 extension | The imported session replaces the binding. |
| `/tree` navigation inside pi | W2 extension | Switching to another session node in the session tree loads that session — the binding follows it (same as `/resume`); pure browsing changes nothing. |
| `pi --continue` at launch | W1 pass-through + W2 | Continues the most recent project session; the wrapper does not intercept it — the extension records the binding at `session_start`. |
| `pi --fork [id]` at launch | W1 pass-through + W2 | Forks an existing session into a new one; the extension records the fork. Cannot be combined with `--session` / `--continue` / `--resume` / `--no-session`. |
| `pi --session-dir <dir>` at launch | W1 pass-through + W2 | Overrides session storage and lookup. Caveat: the wrapper's `name:` fallback resolution scans the default sessions root only. |
| `pi --no-session` at launch | — | In-memory, not persisted: the extension records no binding (nothing to restore later). |
| Pane moved to another tab/workspace (`herdr pane move`) | W3 hook (`pane.moved`) | The row is re-keyed in place to the new composite id — the binding follows the pane. |
| Pane/tab/workspace closed | W3 hooks (`pane.closed` / `tab.closed` / `workspace.closed`) | The row (rows) is dropped immediately — the binding cannot match a closed pane. |
| Bare `pi` after a Herdr relaunch | R (restore path) | Reads the pane's binding and re-attaches; never writes. |

Subagent/run-scoped session files (`\run-0\`, `\subagent`) are ignored by design — a
pane's binding always tracks its top-level conversation.

**Validation note — native pi surface (checked against pi `docs/slash-commands.md` and
`docs/cli.md`)**: the table above is the complete session-relevant set for the current
release. Every other native command and flag intentionally never touches the store —
they neither switch/rename a session nor persist one: `/session`, `/compact`, `/copy`,
`/export`, `/share`, `/bug`, `/trust`, `/reload`, `/hotkeys`, `/changelog`, `/settings`,
`/model`, `/thinking`, `/scoped-models`, `/login`, `/logout`, `/llama`, `/quit`, and the
CLI `--export` flag. Extensions (like pi-qol's `/rename`) add commands on top; those are
tracked when they land in `session_info_changed`.

---

## 2. State Write/Read Unified-Guard Architecture

### The challenge

Four independent pieces of software write to the same small state file:

| Writer | Runtime | Trigger |
|---|---|---|
| **W1** `Invoke-PiManaged` (PowerShell profile wrapper) / `pi()` (zsh function) | pwsh / zsh | `pi --session/--session-id/--name` at launch |
| **W2** `pi-session-pointer.ts` (pi extension) | Node (in-process with pi) | in-app session switches (`/resume`, `/new`, forks) and renames (`/name`, incl. clear) |
| **W3** event hooks (`pane-moved-hook.mjs`, `pane-closed-hook.mjs`) | Node (spawned by Herdr) | layout events: `pane.moved`, `pane.closed`, `tab.closed`, `workspace.closed` |
| **R** the restore path | pwsh / zsh | Herdr relaunch → bare `pi` (reads, never writes) |

Two writers mutating one file concurrently risks the classic corruption patterns:

- **Torn reads** — a reader opens the file while a writer is mid-truncate/mid-write and
  sees partial or merged rows.
- **Lost updates** — both writers do read-modify-write: W1 reads the table, W2 reads it,
  W1 writes its row, W2 writes its row and silently erases W1's.

The reader runs at Herdr relaunch, exactly when several panes may be writing at once —
so the guard has to hold in every runtime (PowerShell, POSIX shell and Node) **without
a shared library**, since the writers live in different ecosystems.

### The solution

A single lock primitive and a single write discipline, implemented identically in every
runtime (constants kept in sync across all four implementations):

1. **Exclusive directory lock** — `.pi_sessions.lock` is created atomically
   (`New-Item -ItemType Directory` in PS, `mkdirSync` in Node, `mkdir` in sh — all
   atomic on NTFS / POSIX). Losers retry (20 x 50 ms). A directory is used because
   directory creation is atomic cross-runtime, unlike file-based locks.
2. **Stale-lock TTL recovery** — if a writer crashes while holding the lock, the lock
   directory remains; any contender older than 30 s removes it and retries. No wedged
   state, no admin intervention.
3. **Temp file + atomic rename** — writers never edit the TSV in place: they write
   `pi_sessions.tsv.tmp` and rename it over the target. Readers therefore always see a
   complete file and need **no lock at all** (worst case: they read the previous
   snapshot — a benign, self-correcting miss).
4. **Fail-open after budget** — if the lock cannot be acquired within the retry budget,
   the write proceeds anyway. The atomic rename still guarantees no tearing; the worst
   outcome remains one lost row until that pane's next event.
5. **Upsert discipline** — rows are keyed by `pane_id`; every writer replaces **every
   variant of its own pane's row** (v3 composite key, v2 raw-handle key, post-move
   leftovers in the same workspace), never appends duplicates, never strips the header.

### Architecture diagram

The full data plane — sources of truth, writers, the shared guard, the state store and
the readers:

![pi_sessions.tsv contract v3 architecture](docs/architecture.png)

Reading it left to right: Herdr's server (source of truth for ids/labels/events) and
its injected pane env produce the composite `pane_id`; the three writer groups (pi
extension, shell wrappers, event hooks) upsert rows through the shared guard into
`~/.herdr/state/pi_sessions.tsv`; the readers (restore path, live popup, prune/doctor)
consume the store, with the live popup re-deriving names and the live/stale/gone
classification from `herdr api snapshot` at render time.

---

## Useful files for operator observation

### `~/.herdr/state/pi_sessions.tsv` — the state store

One tab-separated table, UTF-8 without BOM, one row per Herdr pane. The store is
**display-shaped** (contract v3, since 0.6.0; two optional columns since 0.7.0): the
status renderers read it verbatim — the only runtime additions are the
live/stale/gone classification and rename refreshes, both derived from
`herdr api snapshot` at render time:

| Column | Meaning |
|---|---|
| `pane_id` | The key, contract v3: `<workspace_id>:<tab_suffix>:<pane_suffix>` (e.g. `w1:tG:p1G`), built from `HERDR_WORKSPACE_ID` / `HERDR_TAB_ID` / `HERDR_PANE_ID`. Herdr persists the numbers behind these ids (`session.json` → `public_pane_numbers` / `public_tab_numbers`), so the key is deterministic across relaunches. The `pane.moved` hook re-keys rows when a pane changes tabs/workspaces. The composite is built only when `HERDR_WORKSPACE_ID` matches the pane handle's own workspace prefix — partial env overrides (test harnesses, stale env) fall back to the raw handle. Fallback forms outside Herdr: `wt_<guid>` (Windows Terminal) or `pane_<pid>`; on Herdr < 0.9.5 the raw pane handle (`w1:p1G`) is used as the key. |
| `pane_name` | The popup's tree label: `<workspace_label>` becomes the workspace root, `<tab_label>[:<pane_label>]` the row under it — e.g. `.pi:pi` (unlabeled pane in the default `pi` tab) or `.pi:pi:Sidebar` (labeled pane). Purely structural: the session name **never** appears here. The pi extension resolves it at write time from a snapshot; the wrapper leaves it empty; the popup rebuilds it for live panes per render. |
| `session_id` | The pi session UUID from the session file name (e.g. `01a1e331-...`); `(unresolved)` for `name:` rows. |
| `session_name` | The pi session name as of the last write (`""` for brand-new, not-yet-named sessions — the popup shows `(unnamed)` and picks the name up live for running panes). |
| `updated_at` | ISO date (`YYYY-MM-DD`) of the last switch recorded for that pane — useful to spot stale bindings. |
| `session_file_path` | The resumable session reference for that pane — **never rendered** in the popup; it is the restore/prune key. One of: an absolute session-file path (`C:\...\<id>.jsonl`), a session id, or `name:<display>` when a `--name` value could not be resolved to a file yet (re-resolved automatically at restore time). A value that is not a file is also resolved **for display** (file name first, then the session's own `session_info` name), so the popup shows the session a restore would open. Legacy 3-column files keep this in the old `session_name` column. |
| `session_model` *(optional, 0.7.0)* | The model the session is using, as last reported by pi itself: the pi extension writes it on `session_start` and on every `/model` selection (`model_select`), so it is correct **before** the session file exists and before the first message. The popup prefers this column over the session file and over pi's configured default. Empty when no pi process has reported it yet. |
| `project_path` *(optional, 0.7.0)* | The working directory pi runs in (`ctx.cwd` at session start) — e.g. `C:\repos\shop-api`. **Rendered in the popup** on a second, dull-grey line under the Session Name (free of that column's width, so long paths stay readable); also used to resolve a project-local `.pi/settings.json` for the MODEL fallback; carried over unchanged by prune and the hooks. |

A `name:...` value is not an error: it is the self-healing fallback. Restore retries
the resolution against pi's session files; if it still fails, that pane boots plain
`pi` (never a wrong session).

**Restore always resolves to a full session-file path.** The wrapper maps the stored
value — absolute path, bare file name, full/partial UUID, or `name:<display>` — to an
existing `<ts>_<uuid>.jsonl` and passes *that path* to `pi --session`. Paths are
cwd-independent, while pi's own name/id lookups are scoped to the current project
directory, so this is what makes the restore work from any tab/pane, including a new
folder. When nothing resolves the wrapper prints
`pointer stale (no session file): … - starting a fresh session` and launches plain
`pi`: a dead pointer can never block a new session. `PI_RESTORE_SESSIONS_ROOT`
redirects the lookup (sandboxes / smoke tests).

**Why the composite key is safe.** Herdr's public handles (`w1:p1G`, `w1:tG`) are
Crockford-base32 encodings of pane/tab numbers persisted in Herdr's own
`session.json` — verified 8/8 against live panes — so the composite is stable across
relaunches. The only event that changes it is a real pane move (`herdr pane move` /
`swap`), and the `pane.moved` hook re-keys the row in the same moment.

**Migrating from 0.3.x / 0.4.x / 0.6.x stores**: nothing to do — readers accept
every row shape (legacy 3-column, v2 raw-handle, v3 composite, and the optional 7th/8th
`session_model` / `project_path` columns), the popup upgrades legacy rows in memory,
every writer upgrades the row it touches, and `prune` upgrades the whole file to the
canonical 8-column header in one pass (run it once after installing 0.7.0, or let the
popup's `x x` clear action do it). A row whose session file does not exist yet is kept
while its pane is live (pi creates the session file lazily, on the first turn) and only
dropped when the pane is confirmed gone.

Transient siblings, present only during a write:

- `pi_sessions.tsv.tmp` — the in-flight temp file (renamed atomically over the target)
- `.pi_sessions.lock/` — the shared guard directory (removed on release; auto-recovered
  after 30 s if a writer crashed)

### Inspect at any time

- Plugin action `status` — pretty-printed table, no lock needed.
- Plugin action `doctor` — validates all layers end to end.
- `herdr plugin log` — per-hook execution records (event, exit code, stderr).
- `Get-Content ~/.herdr/state/pi_sessions.tsv` — raw view.
- pi's own sessions remain in `~/.pi/agent/sessions/<project-dir>/` — the TSV only
  stores *references*, never copies.

---

## 3. Event hooks (contract v3)

The plugin registers four Herdr event hooks plus one `[[startup]]` hook in
`herdr-plugin.toml`:

```toml
[[events]]
on = "pane.moved"
command = ["node", "scripts/shared/pane-moved-hook.mjs"]

[[events]]
on = "pane.closed"
command = ["node", "scripts/shared/pane-closed-hook.mjs"]

[[events]]
on = "tab.closed"
command = ["node", "scripts/shared/pane-closed-hook.mjs"]

[[events]]
on = "workspace.closed"
command = ["node", "scripts/shared/pane-closed-hook.mjs"]

# once per Herdr server start: converge pane/tab/workspace renames into the store
# (0.9.5 has no pane.updated event); polls briefly for a restored snapshot
[[startup]]
command = ["node", "scripts/shared/pane-name-sync.mjs"]
```

Herdr validates the `on` values at link time and spawns the commands with
`HERDR_PLUGIN_EVENT` (dotted event name) and `HERDR_PLUGIN_EVENT_JSON` (full payload)
plus the normal runtime env. What each hook does:

| Event | Payload highlights | Hook action on `pi_sessions.tsv` |
|---|---|---|
| `pane.moved` | `previous_pane_id`, `previous_workspace_id`, `previous_tab_id`, new `pane` record (Herdr never emits fake close/create events for a moved terminal) | Re-keys the pane's row: old composite id → new composite id; binding (`session_id`, `session_name`, `session_file_path`) carried over; `pane_name` re-resolved from the snapshot; `updated_at` refreshed. |
| `pane.closed` | `pane_id`, `workspace_id` (nested or plain) | Drops the row (`^<ws>:[^:]*:<pane_suffix>$`). |
| `tab.closed` | `closed_tab_id` / `tab_id` (Herdr 0.9.5 sends `{"tab":{"tab_id":…}}`), `closed_workspace_id` / `workspace_id` | Drops every row of that tab (`^<ws>:<tab_suffix>:`) — a tab close cascades to its panes. |
| `workspace.closed` | `closed_workspace_id` | Drops every row of that workspace (`^<ws>:`). |
| `pane.updated` *(prepared — not registered)* | full pane record | Would refresh the row's structural `pane_name` from the live snapshot on tab/pane renames (no-op when unchanged). **Not yet registered**: `pane.updated` is not a recognized plugin event in Herdr 0.9.5 (link-time warning), so the manifest ships without it — `scripts/shared/pane-updated-hook.mjs` is implemented + smoke-tested and activates with one manifest line once Herdr exposes the event. Meanwhile renames converge through `syncStructuralNames()` at three triggers: **popup open** (`popup-open.mjs`), **prune** (both platforms) and a **`[[startup]]` hook** (`shared/pane-name-sync.mjs`, once per Herdr server start, after panes are restored) — only drifted `pane_name` values are rewritten, never rows. |

All hooks are idempotent, best-effort, and use the same shared guard (dir-lock +
tmp + atomic rename) as every other writer. If a hook cannot run (plugin disabled,
node missing, lock lost), its effect is deferred: the store keeps the pre-event row,
the popup classifies it as a **stale/gone anomaly**, and `prune` cleans up what is
irrecoverable.

**Activation note**: event subscriptions are loaded when the Herdr server starts —
after linking the plugin (or changing `[[events]]`), restart Herdr once. The wrapper
and the pi extension activate per pane process, so relaunch panes after installing.

---

## 4. Install & actions

From a pane inside Herdr (the build step runs the installer for your platform):

```
herdr plugin install aivarsda/pi-resurrect
```

### What the installer does (per platform)

| Step | Windows | macOS (zsh/bash) |
|---|---|---|
| Wrapper | `scripts/win/install.ps1` — appends `Invoke-PiManaged` (aliased to `pi`) to the PowerShell profile (marker-delimited, backs up `$PROFILE`) | `scripts/mac/install.sh` — appends a `pi()` shell function to `~/.zshrc` (and `~/.bashrc` when present; backs up each rc file) |
| Extension | both copy `scripts/shared/pi-session-pointer.ts` into `~/.pi/agent/extensions/` | same |
| State store | initializes `~/.herdr/state/pi_sessions.tsv` | same |

The wrapper logic is identical on both platforms: session flags record the pane's
binding (v3 composite key); bare `pi` restores it; anything else passes through. The
shared guard (exclusive dir-lock, 20 retries, 30 s TTL stale recovery, temp+atomic
rename) is implemented natively per runtime — PowerShell, POSIX shell, and Node.

Then **restart Herdr** (event hooks subscribe at server start) and relaunch the panes:
new panes get the wrapper, new pi sessions get the extension.

| Action (macOS/Linux) | Action (Windows) | Purpose |
|---|---|---|
| `install` | `install-windows` | (re)install wrapper + extension + state store |
| `status` | `status-windows` | print the session-pointer table (one-shot) |
| `open-status` | `open-status-windows` | open the **live status popup** (refreshes every 3s, q/Esc closes). The popup host is the cross-platform Node renderer (`scripts/shared/status-pane.mjs`): ~40 ms start, one process for rendering + enrichment (in-process `snapshot-map`, one `herdr api snapshot` per refresh), width 80% and a height fitted to the content up to 60% of the terminal (taller content scrolls) with a pinned ACTIONS footer. Its first frame is the **last enriched frame** when a cache is available
(<= 1 h old), so models and column widths are already final and repeat
opens do not reflow; otherwise it paints the stored rows immediately and
repaints with the enriched frame on the first refresh. The cache is written
atomically and only when the content changed. Both actions call `scripts/shared/popup-open.mjs` directly (one node process) and self-heal an already-open popup via `ui_busy` close + retry; a `type = "shell"` direct-open keybinding skips the action entirely (see below) |
| `doctor` | `doctor-windows` | verify all layers (13 checks on Windows, 11 on macOS — incl. W3 event-hook registration, the pane-name sync `[[startup]]` hook, node availability, hook scripts, and an informational stale/gone anomaly scan) |
| `prune` | `prune-windows` | safety net: drop rows whose session file is gone or whose pane no longer exists anywhere in the live Herdr layout (moved-pane rows are **kept** — the pane is alive and the anomaly stays visible until fixed); upgrade legacy rows in place; the pane check is gated on a non-empty reachable snapshot so a restart/outage can never cause mass deletion |
| `uninstall` | `uninstall-windows` | remove wrapper + extension; **keeps** the state store (user data) |

### Live status popup pane

The plugin ships a native Herdr popup pane showing the session pointers as a
live dashboard (re-renders every 3s; `q` or Esc closes; a popup is a transient
session resource - it never disturbs your layout). Both platforms are supported.

The live view is a **hybrid tree + table**: one row per binding, grouped under
tree roots for its workspace, with the session columns aligned like a table
(hierarchy and table reading at once):

```
    Workspace/Tab:Pane            Session Name                    Model                           Session Id                          Updated
─────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────
┌── herd_configs
│   ├── pi                        herd_configs_main               deepseek/deepseek-v4.1-flash    01a1e5cb-d12b-7337-bed9-cd24d26c9165  2026-11-21
│   └── tools : Sidebar           tools_sidebar_session           z-ai/glm-5.3-flash              01a20e62-078b-74aa-b615-5ddd9d9cd058  2026-11-24
│
└── workspace_C
    └── tab_c1                    workspace_c_session             gemini-3.1-pro-preview          01a21463-685f-733a-b788-d874fe151609  2026-11-21
```

The selection pointer (`▸`) replaces the first tree gutter column of the
selected row, so all columns stay aligned. Session values are resolved live by
`scripts/shared/snapshot-map.mjs` via `herdr api snapshot` + the session files
themselves:

| Column | Shows |
|---|---|
| `WORKSPACE / TAB:PANE` | The workspace label as a tree root; one child row per binding, labelled `<tab_label>` or `<tab_label> : <pane_label>` (structural, rebuilt from the live snapshot - tab/pane/workspace renames show within one refresh). Falls back to the stored value and to raw pane-id segments when a label is unavailable. |
| `SESSION NAME` | The pi session name: the pane's live terminal title first (full `pi - <name> - <cwd>` titles only), else the last `session_info` name inside the session file. `(unnamed)` = the session has no name yet (fresh session — appears automatically once pi names it), `(missing)` = the file is gone and the pane is not live. |
| `MODEL` | The model the session is using, in this precedence: **(1)** the store's `session_model` column (written by the pi extension on `session_start` and on every `/model` — so a switch shows up even before the session file is written); **(2)** the session file (last `model_change`, else the last assistant message's `model`); **(3)** for a live session that has recorded nothing, pi's configured `defaultModel` (`<project_path>/.pi/settings.json`, then `~/.pi/agent/settings.json`); `(unknown)` only when none apply. An open popup picks the change up on its next 3 s refresh; a fresh open corrects within a few hundred ms. |
| `SESSION ID` | The pi session UUID from the session file name (e.g. `01a1e331-b8a4-76eb-8fd1-2e207465c954`). `name:` rows show `(unresolved)`. |
| `UPDATED` | `YYYY-MM-DD` of the last pointer switch. |

**Anomaly section (contract v3).** Only live bindings sit in the tree. A
compact `╭─ Stale Rows - Anomaly (Total: M) ─╮` table appears **below it only
when at least one row is stale or gone**:

- `stale` — the pane exists but not at the row's stored position (a move happened
  without a successful `pane.moved` hook): the row's tab segment no longer matches.
- `gone` — the pane does not exist anywhere in the live layout (closed without a
  successful close hook, or the pane failed to restore after a crash): the binding
  can never match again.

With hooks running, both are anomalies that need operator attention (check
`herdr plugin log`), not routine states. Anomaly rows cannot be placed in the
hierarchy (their stored position is wrong or the pane is gone), so they keep the
plain table. The one-shot
`status` views print the same conditional "stale pointers" section. Without a
snapshot (server down, mid-restart) everything renders verbatim as tree rows —
no staleness is assumed while the source of truth is unreachable.

Column widths follow the **longest content** in each column (header text
included), **capped per column** (label 40, session name 40, model 40, session
id 36, updated 10): below a cap a column is content-sized, above it the cell
truncates with `...`. Workspace roots count toward the first column (a root
connector is 4 columns narrower than a child row), so a long workspace name
widens the tree column instead of running into Session Name. If the popup is
still narrower than the columns they shrink in a fixed order - session name,
label, session id (36 -> 24 -> 16), then the model - and headers truncate to
the same width, so columns can never overlap or wrap.

**Height (max 60%, no re-open).** `popup-open` asks for the content's natural
height (`2 per row + 1 per workspace + frame`) capped at **60% of the terminal**:
short content shrinks the popup to fit, taller content keeps the 60% cap and the
table scrolls vertically. The table is a **scrolling viewport**: `up/down` (and
`PgUp`/`PgDn`, `Home`/`End`) move the selection and scroll it into view, while
the header and the ACTIONS footer stay pinned. The anomaly box scrolls with the
table and its presence is signalled by the footer's `clear stale x (twice)` item.
The size is decided before the pane opens, so nothing re-sizes or re-opens. Width
stays 80%. The `type = "plugin_action"` binding (the default, and what the
keybinding snippet below recommends) gets this adaptive height. An operator who
prefers a fixed size can use the direct-open variant documented below instead:
~100 ms faster, but always exactly 60% tall and without the ui_busy retry.

**Jump to session (Enter)**: pressing **Enter** on the selected row closes the popup
and focuses **that exact pane** via `herdr agent focus <pane id>` — that call switches
workspace and tab *and* lands on the pane, so a split tab goes to the split you
selected (`tab focus` alone only activates the tab’s active pane, i.e. the wrong one).
If `agent focus` is unavailable, the fallback focuses the tab. The pane handle is
derived from the stored row (v3 composite `ws:tab:pane` → `ws:pane`; legacy raw
handles pass through), so both row shapes work. **Nothing is copied to the
clipboard** — Enter is a pure navigation action. Rows that cannot be located
(anomaly/outside-Herdr) leave the popup open with a `could not focus: <pane id>`
toast. `c` copies the selected row as one plain-text line (the visible values:
label, session name, model, session id, updated), while `i`/`n` copy just the
session id/name when you need a single field. **The mouse works too**: press and drag across the table — the marked range is
cell-accurate (from the press column on the first row, to the pointer column on the
last, full width in between), drawn with a background colour like a native terminal
selection. **Releasing the left button copies the range straight away and clears the
marking** (footer confirms `copied N chars`), so `Esc` always closes the popup in one
press. A single character counts too: a plain click on a glyph copies just that
character. The wheel scrolls the table. Copied text is UTF-8, so the box-drawing glyphs
arrive intact (`┌ ├ └ │ ─`).

**Clear anomalies** — the ACTIONS footer carries the `clear stale x (twice)` item
(and the `x` key does anything at all) **only while anomaly rows are shown**. With a
healthy store (the usual v3 case) the footer omits it entirely. Pressing **`x` twice
within 5 seconds** (arm, then confirm) runs `prune` through the same locked logic
(shared dir-lock + atomic rename); the popup re-renders immediately and the ACTIONS
footer confirms with `cleared N stale row(s)`. An equivalent one-press shortcut
outside the popup:

```toml
# %APPDATA%\herdr\config.toml — one-press clear from anywhere
[[keys.command]]
key = "alt+c"
type = "plugin_action"
command = "aivarsd.pi-sessions-states-recovery.prune-windows"
description = "clear stale pi session pointers"
```

```
herdr plugin pane open --plugin aivarsd.pi-sessions-states-recovery --entrypoint status
```

or the `open-status` / `open-status-windows` action, which is keybindable:

```toml
# %APPDATA%\herdr\config.toml (Windows) / ~/.config/herdr/config.toml (macOS)
# Recommended (default): the action computes the height at open - the popup
# shrinks to short content and never grows past 60% of the terminal (taller
# content scrolls), and a leftover/hidden popup is closed and retried on
# ui_busy, so the shortcut never silently does nothing.
[[keys.command]]
key = "alt+s"
type = "plugin_action"
command = "aivarsd.pi-sessions-states-recovery.open-status-windows"
description = "pi session states popup"

# Optional fixed-size variant: Herdr opens the pane directly (no action process
# in the path, ~100 ms faster). Trade-offs: the height is always exactly 60% of
# the terminal - short content does not shrink the popup - and the direct open
# has no ui_busy close+retry.
# [[keys.command]]
# key = "alt+s"
# type = "shell"
# command = "herdr plugin pane open --plugin aivarsd.pi-sessions-states-recovery --entrypoint status-win --width 80% --height 60%"
# description = "pi session states popup (fixed 60%)"
# macOS: same with --entrypoint status
```

### Install-and-go notes

Installing the plugin is enough — after `herdr plugin install` and one **Herdr
restart** (event hooks and the popup register at server start; new panes pick up
the wrapper and the extension), everything in this README works without further
configuration:

- **Windows**: the installer auto-configures the one setting that matters — if your
  herdr `config.toml` has no explicit `[terminal] default_shell`, it sets it to
  `pwsh.exe` (Herdr panes must boot pwsh for the wrapper profile function to load).
  It backs up `config.toml` first (`config.toml.bak-pi-install`) and **never
  overrides an explicit setting** — if you configured a different shell it prints a
  warning with the exact fix instead (`doctor` check "herdr pane shell boots pwsh"
  verifies this).
- **macOS**: zero config — Herdr boots zsh, and the wrapper is a shell function in
  `~/.zshrc`.
- `[session] resume_agents_on_restore = true` and `herdr integration install pi`
  are **optional** Layer-0 enhancements (native resume), not plugin requirements.

### Trust — what runs on your machine

Everything is plain-text source (ASCII PowerShell / POSIX shell / ESM JavaScript —
no binaries, no obfuscation), reviewed in this repository. Execution inventory:

| Component | When it runs | What it does |
|---|---|---|
| Build/install (`install.ps1` / `install.sh`) | at install | appends the wrapper block to the shell profile (marker-delimited, **backs up the profile first**), copies the pi extension, initializes the state store; the **Windows** installer also sets `default_shell = "pwsh.exe"` in herdr's `config.toml` when unset (`config.toml.bak-pi-install` backup first) |
| Event hooks (W3) | on `pane.moved`, `pane.closed`, `tab.closed`, `workspace.closed` | re-key / drop rows in `~/.herdr/state/pi_sessions.tsv` |
| Startup hook | once per Herdr server start | converge drifted structural `pane_name` values of live rows into the store (polls briefly for a restored snapshot; quiet no-op otherwise) |
| Actions (status / doctor / prune / open-status) | when invoked (alt+s, `x x`) | `status` / `doctor` are read-only; `open-status` syncs drifted pane names (write only on drift) then opens the popup; `prune` rewrites the store through the shared lock |
| Popup pane | while open | renders the tree/table dashboard (read-only) |

Nothing here makes network calls, copies session content, or writes anything
outside the paths listed in §5 — with one deliberate exception, disclosed here:
the **Windows installer** adds `[terminal] default_shell = "pwsh.exe"` to
herdr's own `config.toml` when, and only when, no `default_shell` is set, after
backing the file up to `config.toml.bak-pi-install`. An explicit setting is never
overridden (install warns instead; `doctor` verifies the result). Revert by
restoring that backup — see "Configuration boundary" below. `uninstall` removes
the wrapper block and the extension and **keeps** the state store; the
profile/config backups (`*.bak-*`) are kept on disk and `uninstall` prints the
revert step.

### Configuration boundary

Herdr injects `HERDR_PLUGIN_CONFIG_DIR` only into plugin-invoked commands (hooks,
actions, popup). The shell wrapper (W1) and the pi extension (W2) run **outside**
plugin context and never see it — by design. All writers must resolve the **same**
store (`~/.herdr/state/pi_sessions.tsv`), so the state location is deliberately not
configurable per component: a plugin-context-only override would split the store
(wrapper writes file A, hooks read file B → bindings silently vanish). The single
escape hatch is the global, operator-wide `HERDR_PI_STATE_ROOT` env var (set it in
your shell so every runtime agrees — the smoke suites use it for sandboxing).

Herdr's own config is the one file outside the plugin's paths that install writes:
on Windows, when `[terminal] default_shell` is unset, it adds
`default_shell = "pwsh.exe"` (the wrapper is a pwsh-profile function — without this
the plugin silently does nothing), backing the file up first to
`config.toml.bak-pi-install`. An explicit value is **never** overridden (install
warns with the fix; `doctor` check "herdr pane shell boots pwsh" verifies it), and
macOS installs change nothing here (Herdr already boots zsh). To revert:

```powershell
Copy-Item "$env:APPDATA\herdr\config.toml.bak-pi-install" "$env:APPDATA\herdr\config.toml" -Force
```

then restart Herdr (or simply delete the `default_shell` line the installer added).

### Marketplace listing checklist

For publishing to the herdr.dev plugin marketplace:

1. Public GitHub repo `pi-resurrect`, default branch `main`, pushed
   with the tag (`v0.7.2`).
2. GitHub topic `herdr-plugin` → the marketplace auto-indexes within ~30 min
   (requires `herdr-plugin.toml` on the default branch — already at the repo root).
3. Repo description on the card; do not fork or archive.
4. CI green on real runners: `.github/workflows/smoke-macos.yml` on `macos-latest`
   and `.github/workflows/smoke-windows.yml` on `windows-latest` run the sandboxed
   suites on every push.
5. Version agreement per release: `herdr-plugin.toml` `version`, the `### <version>`
   heading in `changelog.md`, and the git tag must all match (`0.7.2` / `v0.7.2`).

## 5. Privacy & data

Everything stays local: one TSV under `~/.herdr/state/`. No network calls, no
telemetry, no session content is copied — only references.

What exactly is stored, for security review:

- **Layout identity**: the Herdr pane id (`<workspace>:<tab>:<pane>`) and the
  structural label (`<workspace_label>:<tab_label>[:<pane_label>]`), so a row can be
  matched to a live pane after a restart.
- **Session reference**: the pi session UUID, the session's display name, and the
  full path of its `.jsonl` file under `~/.pi/agent/sessions/`.
- **Context**: the last write timestamp, the model identifier the session is using
  (e.g. `z-ai/glm-5.3-flash`) and the project directory pi runs in.
- **No secrets**: no tokens, API keys, conversation content, prompts or tool output.
  A session path reveals only that a session exists and where pi stores it; the model
  identifier and the project directory name are already visible in any pi session
  listing.
- **No third parties**: the file is read/written exclusively by the wrapper (your
  shell), the pi extension (your agent process), and the event hooks (spawned by
  Herdr on your machine).
- **Deletion is safe**: removing the TSV loses only the pane-to-session bindings;
  pi's actual conversations in `~/.pi/agent/sessions/` are untouched, and the table
  regenerates on the next switch.

## 6. Restore behavior spec

Exact behavior at pane relaunch (bare `pi` after a Herdr restart). The wrapper looks
up the pane's row in three tiers:

1. **v3 exact match** — the composite key rebuilt from the injected env
   (`<ws>:<tab_suffix>:<pane_suffix>`).
2. **v3 same-pane fallback** — regex `^<ws>:[^:]*:<pane_suffix>$`: the pane exists but
   the row's tab segment is stale (the pane was moved after this shell spawned, before
   any hook/write could re-key).
3. **legacy match** — the v2 raw-handle key (`w1:p1G`) for pre-upgrade stores.

| Binding value found for the pane | Restore behavior |
|---|---|
| Session file path (exists) | Re-attaches: `pi --session <file>` — full conversation context. |
| Session file path (file no longer exists) | Falls back to plain `pi` boot (never attaches a wrong session). `prune` removes such rows. |
| `name:<display>` resolvable | Re-resolves to the newest matching session file at restore time, then re-attaches. |
| `name:<display>` not resolvable | Warns (`[herdr-state] pointer unresolved`) and boots plain `pi`. |
| No row for the pane | Plain `pi` boot. Common when the session predates the plugin install. |
| Herdr native resume (Layer 0) already re-attached the pane | Native layer takes precedence; the wrapper restore is not triggered (the pane does not boot a bare `pi`). |

Precedence summary: **W0 native resume > wrapper restore (R) > plain boot**.

## 7. FAQ

**Does it conflict with Herdr's native resume (`herdr integration install pi`)?**
No — they are complementary layers. W0 (native) re-attaches agent panes automatically
on server restart; the wrapper covers bare-`pi` relaunches and records bindings W0
does not store. Running both is the recommended setup.

**What if I delete `pi_sessions.tsv`?**
It regenerates with just the header on the next switch. Bindings recorded so far are
lost (panes boot plain `pi`); conversations themselves are untouched.

**Does it work outside Herdr?**
Partially. The wrapper falls back to `wt_<guid>` / `pane_<pid>` pane keys, so pointer
recording works in any terminal — but the automatic restore path only triggers when a
pane re-runs bare `pi`, which is the Herdr relaunch flow. Outside-Herdr rows are never
pane-judged by `prune` and never flagged as anomalies.

**Do tab/pane/workspace renames break bindings?**
No. Bindings key on Herdr's ids (workspace id + pane/tab numbers persisted by Herdr),
which survive renames and relaunches; renames only change the displayed
`pane_name`, which the popup refreshes live.

**What exactly happens when a pane is moved between tabs?**
Herdr emits `pane.moved` (it never fakes close/create for a moved terminal), the hook
re-keys the row in place — same binding, new composite id. If the hook misses (Herdr
was restarting, plugin disabled), the popup flags the row `stale` (anomaly) and bare
`pi` still restores correctly via the same-pane regex fallback; the next write fixes
the key.

**Why do moved panes keep their rows in `prune`?**
Pane existence is judged by the `<ws>:<pane_suffix>` probe, not the full composite:
a moved pane is alive, so its binding stays recoverable. Prune only removes rows whose
pane is gone everywhere or whose session file is missing.

**Does the plugin read or modify pi's session files?**
Never. It only stores references. Name resolution reads session-file headers to map a
display name to a file — read-only.

## 8. Full uninstall & cleanup

Removing the plugin directory alone leaves the installed pieces behind. Full removal:

1. From a Herdr pane: `herdr plugin action invoke uninstall --plugin aivarsd.pi-sessions-states-recovery`
   — removes the profile wrapper block and the pi extension (state store is kept).
2. Optional, remove recorded bindings: delete `~/.herdr/state/pi_sessions.tsv`
   (or the whole `~/.herdr/state/` folder). Conversations in
   `~/.pi/agent/sessions/` are never touched.
3. Remove the plugin registration: `herdr plugin uninstall aivarsd.pi-sessions-states-recovery`
4. Optional, remove Layer 0: `herdr integration uninstall pi`
   (this only removes the integration file; Herdr settings remain).
5. Optional, revert companion settings in `%APPDATA%\herdr\config.toml`
   (`[terminal] default_shell`, `[session] resume_agents_on_restore`).

Every profile-modifying step creates a timestamped `.bak` backup first.

## 9. Versioning & compatibility

| Component | Tested with | Notes |
|---|---|---|
| Herdr | 0.9.5 (plugin requires >= 0.9.5) | plugin link/install, actions, plugin logs, **plugin event hooks** (`pane.moved`, `pane.closed`, `tab.closed`, `workspace.closed`) |
| pi | current stable (session schema v3) | `--session`, `--session-id`, `--name`, in-app `/resume` |
| Windows | 10/11, PowerShell 7+ (pwsh) panes; 5.1 parses plugin scripts | NTFS assumed (atomic rename, exclusive mkdir); actions run under `powershell` (5.1) |
| macOS | 12+ (zsh default; bash 3.2 ok) | POSIX `rename(2)` is atomic; guard semantics identical |
| Linux | not tested, expected to work | sh scripts are POSIX; feedback welcome |

Multi-OS note: the POSIX wrapper and sh actions target macOS/Linux. Do not use the
sh wrapper under git-bash/MSYS on Windows (coreutils `mv` can fall back to a
non-atomic copy on contention); Windows ships the PowerShell wrapper for that reason.
All writers self-heal malformed rows, so a torn read can never propagate.

## 10. Troubleshooting

| Symptom | Check |
|---|---|
| Pane boots plain pi after restart | `doctor`; is `HERDR_PANE_ID` set? was pi launched through the wrapper at least once? |
| `[herdr-state] pointer unresolved (name not found)` | the `name:` value's display name matches no session; re-switch with `pi --session <file>` or wait for a pi-side switch |
| Row for a pane is missing | was that pane's session ever started via wrapper or pi-extension? `status` shows what is tracked |
| Stale anomaly appears after moving a pane | did the Herdr server restart after linking (hooks subscribe at server start)? `herdr plugin log` — look for the `pane.moved` hook execution and its stderr |
| Rows linger after closing a pane/tab/workspace | same hook check; `prune` removes them (safety net) |
| Suspect a wedged lock | `doctor` reports it; recovery is automatic after 30 s TTL |
