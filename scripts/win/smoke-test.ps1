# smoke-test.ps1 - full functional validation of the Windows layer.
# Portable: runs under pwsh 7 (CI: GitHub Actions windows-latest) or Windows PowerShell 5.1.
# Fully sandboxed via HERDR_PI_STATE_ROOT + PI_RESTORE_*_OVERRIDE overrides - never touches
# real state. Exit 0 = all pass.
$ErrorActionPreference = "Continue"
$script:FAIL = 0
function pass { param($m) Write-Output "PASS: $m" }
function fail { param($m) Write-Output "FAIL: $m"; $script:FAIL = 1 }

$S = Join-Path ([IO.Path]::GetTempPath()) ("psmoke_" + [guid]::NewGuid().ToString("N"))
New-Item -ItemType Directory -Force -Path $S | Out-Null
$env:HERDR_PI_STATE_ROOT = Join-Path $S "state"
$env:PI_RESTORE_PROFILE_OVERRIDE = Join-Path $S "profile.ps1"
$env:PI_RESTORE_PI_EXTENSIONS_OVERRIDE = Join-Path $S "extensions"

# contract v3: pane identity env is TEST-CONTROLLED. The parent Herdr pane's
# real HERDR_WORKSPACE_ID / HERDR_TAB_ID would leak into the v3 composite-key
# build (the v2 suite only ever overrode HERDR_PANE_ID) - clear them here;
# the v3 block (T3v3/T3h) sets exactly what it needs, per test.
Remove-Item Env:HERDR_WORKSPACE_ID, Env:HERDR_TAB_ID, Env:HERDR_PANE_ID -ErrorAction SilentlyContinue

$repo = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)   # scripts/win -> repo root

function Say($m) { Write-Output "== $m" }

Say "T0 install (sandbox overrides)"
& powershell -NoProfile -ExecutionPolicy Bypass -File (Join-Path $PSScriptRoot "install.ps1") *> "$S\install.log"
if ($LASTEXITCODE -eq 0) { pass "install.ps1 exit 0" } else { fail "install.ps1"; Get-Content "$S\install.log" }
$prof = $env:PI_RESTORE_PROFILE_OVERRIDE
if ((Test-Path $prof) -and (Get-Content $prof -Raw).Contains("# >>> pi Sessions States Recovery")) { pass "profile wrapper block" } else { fail "profile wrapper block" }
if (Test-Path (Join-Path $env:PI_RESTORE_PI_EXTENSIONS_OVERRIDE "pi-session-pointer.ts")) { pass "extension installed" } else { fail "extension installed" }
if (Test-Path "$env:HERDR_PI_STATE_ROOT\pi_sessions.tsv") { pass "state store initialized" } else { fail "state store initialized" }

Say "T0b install auto-config: herdr pane shell (synthetic configs, sandboxed)"
$cfgDir = Join-Path $S "herdr_cfg"
New-Item -ItemType Directory -Force -Path $cfgDir | Out-Null
$installPs1 = Join-Path $PSScriptRoot "install.ps1"
function Run-InstallAutoCfg($cfgPath) {
    $env:PI_RESTORE_HERDR_CONFIG_OVERRIDE = $cfgPath
    & powershell -NoProfile -ExecutionPolicy Bypass -File $installPs1 *> ($cfgPath + ".install.log")
    return $LASTEXITCODE
}
# (a) [terminal] exists without default_shell -> inserted right after the header, backup kept
$cfgA = Join-Path $cfgDir "a.toml"
[System.IO.File]::WriteAllText($cfgA, "[terminal]`nscrollback = 10000`n`n[session]`nresume_agents_on_restore = true`n")
$origA = [System.IO.File]::ReadAllText($cfgA)
$rc = Run-InstallAutoCfg $cfgA
$linesA = @([System.IO.File]::ReadAllLines($cfgA))
$tiA = [array]::IndexOf($linesA, "[terminal]")
if ($rc -eq 0 -and $tiA -ge 0 -and $linesA[$tiA + 1] -eq 'default_shell = "pwsh.exe"' -and $linesA[$tiA + 2] -eq "scrollback = 10000") { pass "auto-config inserts default_shell after [terminal]" } else { fail "auto-config inserts default_shell after [terminal] ($($linesA -join ' | '))" }
if ((Test-Path "$cfgA.bak-pi-install") -and ([System.IO.File]::ReadAllText("$cfgA.bak-pi-install") -eq $origA)) { pass "config backup matches the pre-install file" } else { fail "config backup matches the pre-install file" }
$afterFirst = [System.IO.File]::ReadAllText($cfgA)
$null = Run-InstallAutoCfg $cfgA
if ([System.IO.File]::ReadAllText($cfgA) -eq $afterFirst -and @($linesA | Where-Object { $_ -match '^\s*default_shell\s*=' }).Count -eq 1) { pass "auto-config idempotent (no duplicate key)" } else { fail "auto-config idempotent (no duplicate key)" }
# (b) explicit non-pwsh default_shell is never overridden (warn only, no backup)
$cfgB = Join-Path $cfgDir "b.toml"
[System.IO.File]::WriteAllText($cfgB, "[terminal]`ndefault_shell = `"cmd.exe`"`n")
$origB = [System.IO.File]::ReadAllText($cfgB)
$rc = Run-InstallAutoCfg $cfgB
if ($rc -eq 0 -and ([System.IO.File]::ReadAllText($cfgB) -eq $origB) -and -not (Test-Path "$cfgB.bak-pi-install")) { pass "explicit non-pwsh shell left untouched" } else { fail "explicit non-pwsh shell left untouched" }
if ((Get-Content ($cfgB + ".install.log") -Raw) -match "default_shell = 'cmd.exe'" -and (Get-Content ($cfgB + ".install.log") -Raw) -match "Fix: set") { pass "explicit non-pwsh shell warns with the fix" } else { fail "explicit non-pwsh shell warns with the fix" }
# (b2) single quotes + inline comment: value parsed as cmd.exe, not 'cmd.exe # ...'
$cfgB2 = Join-Path $cfgDir "b2.toml"
[System.IO.File]::WriteAllText($cfgB2, "[terminal]`ndefault_shell = 'cmd.exe'  # switch to pwsh later`n")
$origB2 = [System.IO.File]::ReadAllText($cfgB2)
$rc = Run-InstallAutoCfg $cfgB2
$logB2 = Get-Content ($cfgB2 + ".install.log") -Raw
if ($rc -eq 0 -and ([System.IO.File]::ReadAllText($cfgB2) -eq $origB2) -and $logB2 -match "default_shell = 'cmd.exe'\." -and $logB2 -notmatch "switch to pwsh later'") { pass "quoted + commented value parsed correctly" } else { fail "quoted + commented value parsed correctly" }
# (c) no [terminal] section at all -> appended with a backup
$cfgC = Join-Path $cfgDir "c.toml"
[System.IO.File]::WriteAllText($cfgC, "[session]`nresume_agents_on_restore = true`n")
$rc = Run-InstallAutoCfg $cfgC
$rawC = [System.IO.File]::ReadAllText($cfgC)
if ($rc -eq 0 -and $rawC -match "(?m)^\[terminal\]\r?\ndefault_shell = `"pwsh\.exe`"") { pass "auto-config appends missing [terminal] section" } else { fail "auto-config appends missing [terminal] section ($rawC)" }
if (Test-Path "$cfgC.bak-pi-install") { pass "append path creates a backup" } else { fail "append path creates a backup" }
# (d) doctor reports on the same override: pwsh OK, non-pwsh FAIL, and a
# comment containing "pwsh" must not turn a cmd.exe setting into an OK
$cfgD = Join-Path $cfgDir "d.toml"
[System.IO.File]::WriteAllText($cfgD, "[terminal]`ndefault_shell = `"cmd.exe`"`n")
$cfgD2 = Join-Path $cfgDir "d2.toml"
[System.IO.File]::WriteAllText($cfgD2, "[terminal]`ndefault_shell = `"cmd.exe`"  # use pwsh later`n")
$cfgD3 = Join-Path $cfgDir "d3.toml"
[System.IO.File]::WriteAllText($cfgD3, "[terminal]`ndefault_shell = `"pwsh.exe`"  # spawn pwsh`n")
$env:PI_RESTORE_HERDR_CONFIG_OVERRIDE = $cfgA
$docPwsh = (& powershell -NoProfile -ExecutionPolicy Bypass -File (Join-Path $PSScriptRoot "doctor.ps1") 2>&1) | Out-String
$env:PI_RESTORE_HERDR_CONFIG_OVERRIDE = $cfgD
$docCmd = (& powershell -NoProfile -ExecutionPolicy Bypass -File (Join-Path $PSScriptRoot "doctor.ps1") 2>&1) | Out-String
$env:PI_RESTORE_HERDR_CONFIG_OVERRIDE = $cfgD2
$docCmd2 = (& powershell -NoProfile -ExecutionPolicy Bypass -File (Join-Path $PSScriptRoot "doctor.ps1") 2>&1) | Out-String
$env:PI_RESTORE_HERDR_CONFIG_OVERRIDE = $cfgD3
$docPwsh2 = (& powershell -NoProfile -ExecutionPolicy Bypass -File (Join-Path $PSScriptRoot "doctor.ps1") 2>&1) | Out-String
if ($docPwsh -match "\[OK  \] herdr pane shell boots pwsh" -and $docCmd -match "\[FAIL\] herdr pane shell boots pwsh") { pass "doctor checks pane shell on the override" } else { fail "doctor checks pane shell on the override" }
if ($docCmd2 -match "\[FAIL\] herdr pane shell boots pwsh" -and $docCmd2 -match "default_shell = cmd\.exe -") { pass "doctor ignores 'pwsh' inside a comment (FAIL, no comment echoed)" } else { fail "doctor ignores 'pwsh' inside a comment (FAIL, no comment echoed)" }
if ($docPwsh2 -match "\[OK  \] herdr pane shell boots pwsh" -and $docPwsh2 -match "default_shell = pwsh\.exe\r?\n") { pass "doctor accepts quoted pwsh + comment" } else { fail "doctor accepts quoted pwsh + comment" }
Remove-Item Env:PI_RESTORE_HERDR_CONFIG_OVERRIDE -ErrorAction SilentlyContinue

Say "T1 wrapper loads (fresh pwsh, dot-sourced from the sandbox profile)"
$null = pwsh -NoProfile -NonInteractive -Command ". '$prof'; if ((Get-Command Invoke-PiManaged -EA SilentlyContinue) -and (Get-Command Get-PiLauncher -EA SilentlyContinue)) { 'LOAD-OK' } else { exit 1 }"
if ($LASTEXITCODE -eq 0) { pass "wrapper + launcher resolve" } else { fail "wrapper + launcher resolve" }

Say "T2 wrapper: switch + restore (stubbed launcher via PI_RESTORE_PI_BIN)"
$stub = Join-Path $S "stub.cmd"
Set-Content -LiteralPath $stub -Value "@echo off`r`necho STUB %*"
$env:PI_RESTORE_PI_BIN = $stub
$env:PI_RESTORE_LOCK_RETRIES = "120"
$src = Get-Content $prof -Raw
$start = $src.IndexOf("function Get-PiLauncher")
$block = $src.Substring($start)
. ([scriptblock]::Create($block))
$env:HERDR_PANE_ID = "wt:t2:p1"
# real session files under a sandbox root (PI_RESTORE_SESSIONS_ROOT test hook):
# restore resolves a full path, so the cwd / project scope never matters
$sessRoot = Join-Path $S "sessions"
New-Item -ItemType Directory -Force -Path (Join-Path $sessRoot "--proj--") | Out-Null
$env:PI_RESTORE_SESSIONS_ROOT = $sessRoot
$uuidA = "01a21d2f-8f93-70db-9d8f-d591751c5848"
$uuidB = "01a21d30-1111-2222-3333-444455556666"
$uuidC = "01a21d31-aaaa-bbbb-cccc-ddddeeeeffff"
$sessA = Join-Path (Join-Path $sessRoot "--proj--") "2026-11-27T13-26-25-940Z_$uuidA.jsonl"
$sessB = Join-Path (Join-Path $sessRoot "--proj--") "2026-11-27T14-00-00-000Z_$uuidB.jsonl"
$sessC = Join-Path (Join-Path $sessRoot "--proj--") "2026-11-27T15-00-00-000Z_$uuidC.jsonl"
foreach ($f in @($sessA, $sessB, $sessC)) { Set-Content -LiteralPath $f -Value '{"type":"session","version":3}' }
Invoke-PiManaged --session $sessA *> $null
$row = (Get-Content "$env:HERDR_PI_STATE_ROOT\pi_sessions.tsv" | Select-Object -Skip 1 -First 1)
if ($row -eq "wt:t2:p1`t`t$uuidA`t`t$((Get-Date -Format 'yyyy-MM-dd'))`t$sessA`t`t$((Get-Location).Path)") { pass "pointer row written (full session path + project path)" } else { fail "pointer row written ($row)" }
$out = (Invoke-PiManaged) 6>&1 2>&1 | Out-String
if ($out -match "Restoring session for pane wt:t2:p1") { pass "restore banner" } else { fail "restore banner" }
if ($out -match "STUB --session") { pass "restore rewrites to launcher --session" } else { fail "restore rewrites to launcher --session ($out)" }

Say "T2b restore by full session path / stale pointer starts fresh"
# (a) bare UUID in the pointer resolves to the full path (cwd-independent)
Set-Content -LiteralPath "$env:HERDR_PI_STATE_ROOT\pi_sessions.tsv" -Value @(
    "pane_id`tpane_name`tsession_id`tsession_name`tupdated_at`tsession_file_path",
    "wt:t2:p1`t`t$uuidB`t`t2026-11-27`t$uuidB")
$out = (Invoke-PiManaged) 6>&1 2>&1 | Out-String
if ($out -match "Restoring session for pane wt:t2:p1" -and $out.Contains($sessB)) { pass "bare UUID restores by full session path" } else { fail "bare UUID restores by full session path ($out)" }
# (b) a pointer with no such file must not block a new session
Set-Content -LiteralPath "$env:HERDR_PI_STATE_ROOT\pi_sessions.tsv" -Value @(
    "pane_id`tpane_name`tsession_id`tsession_name`tupdated_at`tsession_file_path",
    "wt:t2:p1`t`tmissing`t`t2026-11-27`tC:\nope\missing.jsonl")
$out = (Invoke-PiManaged) 6>&1 2>&1 | Out-String
if ($out -notmatch "STUB --session" -and $out -match "pointer stale") { pass "stale pointer starts a fresh session" } else { fail "stale pointer starts a fresh session ($out)" }
# (c) --session <partial UUID> is stored as the full session path
Invoke-PiManaged --session $uuidB *> $null
$val = ((Get-Content "$env:HERDR_PI_STATE_ROOT\pi_sessions.tsv" | Where-Object { $_ -match "^wt:t2:p1\t" }) -split "`t")[5]
if ($val -eq $sessB) { pass "partial UUID stored as the full session path" } else { fail "partial UUID stored as the full session path ($val)" }

Say "T3 wrapper: re-switch, --name fallback, pass-through"
Invoke-PiManaged --session $sessB *> $null
$n = @(Get-Content "$env:HERDR_PI_STATE_ROOT\pi_sessions.tsv" | Where-Object { $_ -match "\S" } | Select-Object -Skip 1).Count
if ($n -eq 1) { pass "no duplicate rows" } else { fail "duplicate rows ($n)" }
Invoke-PiManaged --name nosuchproj *> $null
$val = (Get-Content "$env:HERDR_PI_STATE_ROOT\pi_sessions.tsv" | Where-Object { $_ -match "^wt:t2:p1\t" } | ForEach-Object { ($_ -split "`t")[5] })
if ($val -eq "name:nosuchproj") { pass "unresolved name fallback" } else { fail "unresolved name fallback ($val)" }
$pt = (Invoke-PiManaged --theme zener 2>&1) | Out-String
if ($pt -match "STUB --theme zener") { pass "pass-through args untouched" } else { fail "pass-through args untouched" }

Say "T3v3 composite keys + env-leak guard (contract v3)"
# (a) partial env override (foreign WS/TAB + non-Herdr pane id) must NOT produce
# a mixed composite key - the raw handle wins (regression for the Herdr-pane leak)
$env:HERDR_WORKSPACE_ID = "w4"; $env:HERDR_TAB_ID = "w4:t5"
$env:HERDR_PANE_ID = "wt:t2:p1"
Invoke-PiManaged --session $sessC *> $null
if (Get-Content "$env:HERDR_PI_STATE_ROOT\pi_sessions.tsv" | Where-Object { $_ -match "^wt:t2:p1\t" }) { pass "partial env override falls back to raw pane key (leak guard)" } else { fail "partial env override falls back to raw pane key (leak guard)" }
# (b) full consistent composite env -> composite key row
$env:HERDR_PANE_ID = "w4:p1"
Invoke-PiManaged --session $sessC *> $null
if (Get-Content "$env:HERDR_PI_STATE_ROOT\pi_sessions.tsv" | Where-Object { $_ -match "^w4:t5:p1\t" }) { pass "composite key row written from env" } else { fail "composite key row written from env" }
# restore via exact composite match
$out = (Invoke-PiManaged) 6>&1 2>&1 | Out-String
if ($out -match "Restoring session for pane w4:p1") { pass "restore exact composite match" } else { fail "restore exact composite match ($out)" }
# (c) moved pane: env tab stale -> same-pane regex fallback still restores
$env:HERDR_TAB_ID = "w4:tX"
$out = (Invoke-PiManaged) 6>&1 2>&1 | Out-String
if ($out -match "Restoring session for pane w4:p1") { pass "restore same-pane regex fallback" } else { fail "restore same-pane regex fallback" }

Say "T3h event hooks (pane.moved re-key, closes drop) - sandbox store"
$sharedDir = Join-Path $PSScriptRoot "..\shared"
# current binding: w4:t5:p1 (sessC). Move the pane to tab t9:
$env:HERDR_PLUGIN_EVENT = "pane.moved"
$env:HERDR_PLUGIN_EVENT_JSON = '{"previous_pane_id":"w4:p1","previous_workspace_id":"w4","previous_tab_id":"w4:t5","pane":{"pane_id":"w4:p1","tab_id":"w4:t9","workspace_id":"w4"}}'
& node (Join-Path $sharedDir "pane-moved-hook.mjs") *> $null
$moved = Get-Content "$env:HERDR_PI_STATE_ROOT\pi_sessions.tsv" | Where-Object { $_ -match "^w4:t9:p1\t" }
if ($moved -and $moved -match ([regex]::Escape($uuidC))) { pass "pane.moved re-keys row + carries binding" } else { fail "pane.moved re-keys row + carries binding" }
# legacy v2 raw-handle row upgrades in place on move
Add-Content "$env:HERDR_PI_STATE_ROOT\pi_sessions.tsv" ("w4:pH`tC:\smoke\sess-d.jsonl`t2026-01-01")
$env:HERDR_PLUGIN_EVENT_JSON = '{"previous_pane_id":"w4:pH","previous_workspace_id":"w4","previous_tab_id":"w4:t5","pane":{"pane_id":"w4:pH","tab_id":"w4:t9","workspace_id":"w4"}}'
& node (Join-Path $sharedDir "pane-moved-hook.mjs") *> $null
if (Get-Content "$env:HERDR_PI_STATE_ROOT\pi_sessions.tsv" | Where-Object { $_ -match "^w4:t9:pH\t.*sess-d\.jsonl" }) { pass "pane.moved upgrades legacy v2 row" } else { fail "pane.moved upgrades legacy v2 row" }
# pane.closed drops the re-keyed row
$env:HERDR_PLUGIN_EVENT = "pane.closed"
$env:HERDR_PLUGIN_EVENT_JSON = '{"pane_id":"w4:p1","workspace_id":"w4"}'
& node (Join-Path $sharedDir "pane-closed-hook.mjs") *> $null
if (Get-Content "$env:HERDR_PI_STATE_ROOT\pi_sessions.tsv" | Where-Object { $_ -match "^w4:t9:p1\t" }) { fail "pane.closed drops the row" } else { pass "pane.closed drops the row" }
# tab.closed cascades (drops w4:t9:pH)
$env:HERDR_PLUGIN_EVENT = "tab.closed"
$env:HERDR_PLUGIN_EVENT_JSON = '{"closed_tab_id":"w4:t9","closed_workspace_id":"w4"}'
& node (Join-Path $sharedDir "pane-closed-hook.mjs") *> $null
if (Get-Content "$env:HERDR_PI_STATE_ROOT\pi_sessions.tsv" | Where-Object { $_ -match "^w4:t9:" }) { fail "tab.closed cascade (closed_tab_id)" } else { pass "tab.closed cascade (closed_tab_id)" }
# Herdr 0.9.5 sends the plain, nested shape - it used to be ignored
Add-Content "$env:HERDR_PI_STATE_ROOT\pi_sessions.tsv" ("w4:tV:p1`t`t`t`t2026-01-01`tC:\live.jsonl")
$env:HERDR_PLUGIN_EVENT_JSON = '{"tab":{"tab_id":"w4:tV","workspace_id":"w4"}}'
& node (Join-Path $sharedDir "pane-closed-hook.mjs") *> $null
if (Get-Content "$env:HERDR_PI_STATE_ROOT\pi_sessions.tsv" | Where-Object { $_ -match "^w4:tV:" }) { fail "tab.closed cascade (nested tab_id payload)" } else { pass "tab.closed cascade (nested tab_id payload)" }
if (Get-Content "$env:HERDR_PI_STATE_ROOT\pi_sessions.tsv" | Where-Object { $_ -match "^w4:t9:pH\t" }) { fail "tab.closed cascades" } else { pass "tab.closed cascades" }
# incomplete payload is a no-op
$before = @(Get-Content "$env:HERDR_PI_STATE_ROOT\pi_sessions.tsv" | Where-Object { $_ -match "\S" }).Count
$env:HERDR_PLUGIN_EVENT_JSON = '{}'
& node (Join-Path $sharedDir "pane-moved-hook.mjs") *> $null
$after = @(Get-Content "$env:HERDR_PI_STATE_ROOT\pi_sessions.tsv" | Where-Object { $_ -match "\S" }).Count
if ($before -eq $after) { pass "incomplete hook payload is a no-op" } else { fail "incomplete hook payload is a no-op" }
# pane.updated refreshes the structural pane_name (PI_RESTORE_SNAPSHOT_FILE test hook)
$snapFile = Join-Path $S "snapshot.json"
Set-Content -LiteralPath $snapFile -Value '{"result":{"snapshot":{"workspaces":[{"workspace_id":"w4","label":"herd_configs"}],"tabs":[{"tab_id":"w4:t9","label":"renamed-tab"}],"panes":[{"pane_id":"w4:p1","tab_id":"w4:t9","workspace_id":"w4","agent":"pi"}]}}}'
# reseed: the earlier pane.closed check dropped this row
Add-Content "$env:HERDR_PI_STATE_ROOT\pi_sessions.tsv" ("w4:t9:p1`t`t sess-upd`t`t2026-11-18`tC:\smoke\sess-upd.jsonl")
$env:HERDR_PLUGIN_EVENT = "pane.updated"
$env:HERDR_PLUGIN_EVENT_JSON = '{"pane":{"pane_id":"w4:p1","tab_id":"w4:t9","workspace_id":"w4","agent":"pi"}}'
$env:PI_RESTORE_SNAPSHOT_FILE = $snapFile
& node (Join-Path $sharedDir "pane-updated-hook.mjs") *> $null
$upd = (Get-Content "$env:HERDR_PI_STATE_ROOT\pi_sessions.tsv" | Where-Object { $_ -match "^w4:t9:p1\t" } | Select-Object -First 1)
if ($upd -and $upd -match "\therd_configs:renamed-tab\t") { pass "pane.updated refreshes structural pane_name" } else { fail "pane.updated refreshes structural pane_name ($upd)" }
$before = (Get-Content "$env:HERDR_PI_STATE_ROOT\pi_sessions.tsv" -Raw)
& node (Join-Path $sharedDir "pane-updated-hook.mjs") *> $null
$after = (Get-Content "$env:HERDR_PI_STATE_ROOT\pi_sessions.tsv" -Raw)
if ($before -eq $after) { pass "pane.updated no-op when name unchanged" } else { fail "pane.updated no-op when name unchanged" }
# clean the synthetic w4: rows so T4 status counts stay deterministic
$sandboxRows = @(Get-Content "$env:HERDR_PI_STATE_ROOT\pi_sessions.tsv" | Where-Object { $_ -match "\S" -and $_ -notmatch "^w4:" })
[System.IO.File]::WriteAllLines("$env:HERDR_PI_STATE_ROOT\pi_sessions.tsv", $sandboxRows)
Remove-Item Env:HERDR_PLUGIN_EVENT, Env:HERDR_PLUGIN_EVENT_JSON, Env:PI_RESTORE_SNAPSHOT_FILE, Env:HERDR_WORKSPACE_ID, Env:HERDR_TAB_ID, Env:HERDR_PANE_ID -ErrorAction SilentlyContinue

Say "T3s pane-name sync (renames have no Herdr event; startup hook / popup-open)"
$syncRoot = Join-Path $S "sync_state"
New-Item -ItemType Directory -Force -Path $syncRoot | Out-Null
$syncState = Join-Path $syncRoot "pi_sessions.tsv"
Set-Content -LiteralPath $syncState -Value @(
    "pane_id`tpane_name`tsession_id`tsession_name`tupdated_at`tsession_file_path",
    "w4:tC:p29`tws:deep_seek:pane_b`t01a21d77`t`t2026-11-28`tC:\live.jsonl")
$syncSnap = Join-Path $S "sync-snap.json"
Set-Content -LiteralPath $syncSnap -Value '{"result":{"snapshot":{"workspaces":[{"workspace_id":"w4","label":"herdr_pi_sessions_recovery_plugin"}],"tabs":[{"tab_id":"w4:tC","label":"deep_seek"}],"panes":[{"pane_id":"w4:p29","tab_id":"w4:tC","workspace_id":"w4","label":"pane_b_new"}]}}}'
$env:HERDR_PI_STATE_ROOT = $syncRoot
$env:PI_RESTORE_SNAPSHOT_FILE = $syncSnap
$syncOut = (& node (Join-Path $PSScriptRoot "..\shared\pane-name-sync.mjs") 2>&1) | Out-String
$syncedName = ((Get-Content $syncState | Where-Object { $_ -match "^w4:tC:p29" }) -split "`t")[1]
if ($syncedName -eq "herdr_pi_sessions_recovery_plugin:deep_seek:pane_b_new") { pass "pane-name sync rewrites a renamed pane" } else { fail "pane-name sync ($syncedName)" }
$syncOut2 = (& node (Join-Path $PSScriptRoot "..\shared\pane-name-sync.mjs") 2>&1) | Out-String
if ($syncOut2 -notmatch "refreshed") { pass "pane-name sync is idempotent (no write when in sync)" } else { fail "pane-name sync idempotent ($syncOut2)" }
Remove-Item Env:PI_RESTORE_SNAPSHOT_FILE -ErrorAction SilentlyContinue
$env:HERDR_PI_STATE_ROOT = Join-Path $S "state"

Say "T4 management actions (status / prune)"
$st = (& powershell -NoProfile -ExecutionPolicy Bypass -File (Join-Path $PSScriptRoot "status.ps1")) | Out-String
if ($st -match "panes tracked: 1") { pass "status counts" } else { fail "status counts" }
Add-Content "$env:HERDR_PI_STATE_ROOT\pi_sessions.tsv" ("wt:t4:p1`t`t`t`t2026-01-01`tC:\gone.jsonl")
& powershell -NoProfile -ExecutionPolicy Bypass -File (Join-Path $PSScriptRoot "prune.ps1") *> $null
if (-not (Get-Content "$env:HERDR_PI_STATE_ROOT\pi_sessions.tsv" | Where-Object { $_ -match "^wt:t4:p1" })) { pass "prune removes stale" } else { fail "prune removes stale" }

Say "T5 uninstall keeps state"
# point uninstall at a synthetic config that DOES have an install backup (T0b) so
# the revert hint is exercised without touching the real herdr config
$env:PI_RESTORE_HERDR_CONFIG_OVERRIDE = $cfgA
$unOut = (& powershell -NoProfile -ExecutionPolicy Bypass -File (Join-Path $PSScriptRoot "uninstall.ps1") 2>&1) | Out-String
Remove-Item Env:PI_RESTORE_HERDR_CONFIG_OVERRIDE -ErrorAction SilentlyContinue
if ($unOut -match "bak-pi-install" -and $unOut -match "Revert: Copy-Item") { pass "uninstall prints the herdr-config revert hint" } else { fail "uninstall prints the herdr-config revert hint ($unOut)" }
$env:PI_RESTORE_HERDR_CONFIG_OVERRIDE = Join-Path $cfgDir "nope.toml"
$unOut2 = (& powershell -NoProfile -ExecutionPolicy Bypass -File (Join-Path $PSScriptRoot "uninstall.ps1") 2>&1) | Out-String
Remove-Item Env:PI_RESTORE_HERDR_CONFIG_OVERRIDE -ErrorAction SilentlyContinue
if ($unOut2 -match "not modified by install") { pass "uninstall silent when install never wrote the config" } else { fail "uninstall silent when install never wrote the config" }
if (-not (Get-Content $prof -Raw).Contains("# >>> pi Sessions States Recovery")) { pass "wrapper removed" } else { fail "wrapper removed" }
if (-not (Test-Path (Join-Path $env:PI_RESTORE_PI_EXTENSIONS_OVERRIDE "pi-session-pointer.ts"))) { pass "extension removed" } else { fail "extension removed" }
if (Test-Path "$env:HERDR_PI_STATE_ROOT\pi_sessions.tsv") { pass "state kept" } else { fail "state kept" }

Say "T5c tree render (hybrid workspace -> tab[:pane] + table) - Node renderer"
$treeRoot = Join-Path $S "tree_state"
New-Item -ItemType Directory -Force -Path $treeRoot | Out-Null
$treeFile = Join-Path $treeRoot "pi_sessions.tsv"
# a real session file so the Model column can be resolved (last model_change wins)
$modelSession = Join-Path $S "sess_model.jsonl"
[System.IO.File]::WriteAllLines($modelSession, @(
    '{"type":"session_info","name":"sess_a1"}',
    '{"type":"model_change","provider":"p","modelId":"deepseek/old-model"}',
    '{"type":"model_change","provider":"p","modelId":"deepseek/test-model-1"}'
))
$treeRows = @(
    "pane_id`tpane_name`tsession_id`tsession_name`tupdated_at`tsession_file_path",
    "w1:t1:p1`tworkspace_A:tab_a1`t01a1`tsess_a1`t2026-11-21`t$modelSession",
    "w1:t2:p1`tworkspace_A:tab_a2:pane_a2_1`t01a2`tsess_a2`t2026-11-21`tC:\x\b.jsonl",
    "w3:t1:p1`therdr_pi_sessions_recover_plugin:main_session`t01a3`tsess_b1`t2026-11-24`tC:\x\c.jsonl"
)
[System.IO.File]::WriteAllLines($treeFile, $treeRows)
$env:HERDR_PI_STATE_ROOT = $treeRoot
$env:HERDR_BIN_PATH = Join-Path $S "no-such-herdr"   # no snapshot -> rows render verbatim
$treeOut = (& node (Join-Path $PSScriptRoot "..\shared\status-pane.mjs") --once 2>&1) | Out-String
if ($treeOut -match "Workspace/Tab:Pane" -and $treeOut -match "Session Name" -and $treeOut -match "workspace_A") { pass "tree header + workspace roots" } else { fail "tree header + workspace roots" }
if ($treeOut -match "Model" -and $treeOut.Contains("deepseek/test-model-1")) { pass "model column (last model_change)" } else { fail "model column (last model_change)" }
if ($treeOut.Contains("(unknown)")) { pass "model column placeholder for missing session files" } else { fail "model column placeholder for missing session files" }
$plainOut = [regex]::Replace($treeOut, "$([char]27)\[[0-9;]*[A-Za-z]", "")
if ($plainOut -match "Workspace/Tab:Pane.*Session Name.*Model.*Session Id.*Updated") { pass "header column order" } else { fail "header column order" }
if ($treeOut.Contains("herdr_pi_sessions_recover_plugin")) { pass "long workspace label fits column 1 (no overlap)" } else { fail "long workspace label fits column 1 (no overlap)" }
if ($treeOut.Contains("tab_a2 : pane_a2_1")) { pass "tab[:pane] row labels" } else { fail "tab[:pane] row labels" }
# (connector glyphs are asserted by the POSIX suite; a captured 5.1 pipe
#  transcodes non-ASCII, so the Windows test sticks to ASCII-visible layout)
if ($treeOut -notmatch "Stale Rows") { pass "no anomaly box on a healthy store" } else { fail "no anomaly box on a healthy store" }
# flicker guard: the frame must repaint IN PLACE - home the cursor, erase each
# line to end-of-line, and never clear the screen before drawing
$esc = [string][char]27
if ($treeOut.Contains($esc + "[H") -and $treeOut.Contains($esc + "[K") -and -not $treeOut.Contains($esc + "[H" + $esc + "[0J")) {
    pass "repaint homes the cursor and erases per line (no screen clear)"
} else {
    fail "repaint homes the cursor and erases per line (no screen clear)"
}
# Enter is pure navigation: the footer advertises the jump, not a row copy
if ($plainOut -match "go to session" -and $plainOut -match "copy row c") { pass "footer advertises go to session + copy row" } else { fail "footer advertises go to session + copy row" }
# Enter must focus the EXACT pane: `agent focus` is the primary path and must be
# attempted before the tab-focus fallback (tab focus lands on the active pane)
$paneSrc = Get-Content -LiteralPath (Join-Path $PSScriptRoot "..\shared\status-pane.mjs") -Raw
$iAgent = $paneSrc.IndexOf('"agent", "focus"')
$iTab = $paneSrc.IndexOf('"tab", "focus"')
if ($iAgent -ge 0 -and $iTab -ge 0 -and $iAgent -lt $iTab) { pass "Enter focuses the exact pane (agent focus before tab fallback)" } else { fail "Enter focuses the exact pane (agent focus before tab fallback)" }
# anomaly box: a reachable EMPTY snapshot classifies every stored row as gone
$emptySnap = Join-Path $S "empty-snap-t5c.json"
Set-Content -LiteralPath $emptySnap -Value '{"result":{"snapshot":{"workspaces":[],"tabs":[],"panes":[]}}}'
$env:PI_RESTORE_SNAPSHOT_FILE = $emptySnap
$anomOut = (& node (Join-Path $PSScriptRoot "..\shared\status-pane.mjs") --once 2>&1) | Out-String
if ($anomOut -match "Stale Rows - Anomaly \(Total: 3\)") { pass "anomaly box renders when rows are gone" } else { fail "anomaly box renders when rows are gone" }
if ($anomOut -match "no pi session bindings recorded yet") { pass "empty live tree placeholder" } else { fail "empty live tree placeholder" }
Remove-Item Env:PI_RESTORE_SNAPSHOT_FILE -ErrorAction SilentlyContinue
Remove-Item Env:HERDR_BIN_PATH -ErrorAction SilentlyContinue
$env:HERDR_PI_STATE_ROOT = Join-Path $S "state"

Say "T5d Node renderer (fixed viewport, in-process enrichment)"
$nodePane = Join-Path $PSScriptRoot "..\shared\status-pane.mjs"
$env:HERDR_PI_STATE_ROOT = $treeRoot
$env:HERDR_BIN_PATH = Join-Path $S "no-such-herdr"
Remove-Item Env:PI_RESTORE_SNAPSHOT_FILE -ErrorAction SilentlyContinue
$nodeOut = (& node $nodePane --once 2>&1) | Out-String
if ($nodeOut -match "Workspace/Tab:Pane" -and $nodeOut -match "Model" -and $nodeOut.Contains("deepseek/test-model-1") -and $nodeOut.Contains("herdr_pi_sessions_recover_plugin")) { pass "node: tree header + model + long workspace label" } else { fail "node: tree header + model + long workspace label" }
if ($nodeOut -notmatch "Stale Rows") { pass "node: no anomaly box on a healthy store" } else { fail "node: no anomaly box on a healthy store" }
if ($nodeOut.Contains($esc + "[H") -and $nodeOut.Contains($esc + "[K") -and -not $nodeOut.Contains($esc + "[H" + $esc + "[0J")) { pass "node: in-place repaint (no screen clear)" } else { fail "node: in-place repaint (no screen clear)" }
$plainNode = [regex]::Replace($nodeOut, "$([char]27)\[[0-9;?]*[A-Za-z]", "")
$nodeLines = $plainNode -split "`r?`n"
$actLine = @($nodeLines | Where-Object { $_ -match "ACTIONS" } | Select-Object -First 1)
$actIdx = if ($actLine.Count -gt 0) { [array]::IndexOf($nodeLines, $actLine[0]) } else { -1 }
if ($actIdx -ge 2 -and $nodeLines[$actIdx - 1].Trim() -eq "" -and $nodeLines[$actIdx - 2].Trim() -eq "") { pass "node: two blank lines before ACTIONS" } else { fail "node: two blank lines before ACTIONS" }
if ($plainNode.Contains("copy row c") -and $plainNode.IndexOf("copy row c") -lt $plainNode.IndexOf("copy id i")) { pass "node: copy row c listed before copy id i" } else { fail "node: copy row c listed before copy id i" }
$snapFile = Join-Path $S "empty-snap.json"
Set-Content -LiteralPath $snapFile -Value '{"result":{"snapshot":{"workspaces":[],"tabs":[],"panes":[]}}}'
$env:PI_RESTORE_SNAPSHOT_FILE = $snapFile
$nodeAnom = (& node $nodePane --once 2>&1) | Out-String
if ($nodeAnom -match "Stale Rows - Anomaly \(Total: 3\)") { pass "node: anomaly box renders when rows are gone" } else { fail "node: anomaly box renders when rows are gone" }
if ($nodeAnom -match "no pi session bindings recorded yet") { pass "node: empty live tree placeholder" } else { fail "node: empty live tree placeholder" }
$plainAnom = [regex]::Replace($nodeAnom, "$([char]27)\[[0-9;?]*[A-Za-z]", "")
if ($plainAnom.Contains("clear stale x (twice)")) { pass "node: clear-stale on x (twice) when anomalies are shown" } else { fail "node: clear-stale on x (twice) when anomalies are shown" }

Say "T5e pointer resolution (display only: bare name -> real id/name/model)"
$snapMap = Join-Path $PSScriptRoot "..\shared\snapshot-map.mjs"
$resRoot = Join-Path $S "resolve"
New-Item -ItemType Directory -Force -Path (Join-Path $resRoot "--proj--") | Out-Null
$resUuid = "01a21d2f-8f93-70db-9d8f-d591751c5848"
Set-Content -LiteralPath (Join-Path (Join-Path $resRoot "--proj--") "2026-11-27T00-00-00-000Z_$resUuid.jsonl") -Value @(
    '{"type":"session_info","name":"resolved-name"}',
    '{"type":"model_change","modelId":"vendor/model-x"}')
$resStore = Join-Path $resRoot "store.tsv"
Set-Content -LiteralPath $resStore -Value @(
    "pane_id`tpane_name`tsession_id`tsession_name`tupdated_at`tsession_file_path",
    "w1:t1:p1`t`tresolved-name`t`t2026-11-27`tresolved-name")
$resSnap = '{"result":{"snapshot":{"workspaces":[{"workspace_id":"w1","label":".pi"}],"tabs":[{"tab_id":"w1:t1","label":"tab_a"}],"panes":[{"pane_id":"w1:p1","tab_id":"w1:t1","workspace_id":"w1","agent":"pi"}]}}}'
$env:PI_RESTORE_SESSIONS_ROOT = $resRoot
$resRow = (($resSnap | & node $snapMap $resStore 2>&1) | Out-String).Trim()
$resF = $resRow -split "`t"
if ($resF[2] -eq $resUuid -and $resF[3] -eq "resolved-name" -and $resF[7] -eq "vendor/model-x") { pass "pointer resolution: bare name -> real id/name/model" } else { fail "pointer resolution ($resRow)" }
# live session with no model record yet -> pi's configured default model
Set-Content -LiteralPath $resStore -Value @(
    "pane_id`tpane_name`tsession_id`tsession_name`tupdated_at`tsession_file_path",
    "w1:t1:p1`t`t$resUuid`t`t2026-11-27`t$env:TEMP\missing.jsonl")
$setFile = Join-Path $resRoot "settings.json"
Set-Content -LiteralPath $setFile -Value '{"defaultModel":"vendor/default-x"}'
$env:PI_RESTORE_SETTINGS_FILE = $setFile
$resRow2 = (($resSnap | & node $snapMap $resStore 2>&1) | Out-String).Trim()
$resF2 = $resRow2 -split "`t"
if ($resF2[7] -eq "vendor/default-x") { pass "model falls back to pi's configured default (no model_change yet)" } else { fail "configured default model ($resRow2)" }
# the store's session_model column (written by the extension on /model) wins
Set-Content -LiteralPath $resStore -Value @(
    "pane_id`tpane_name`tsession_id`tsession_name`tupdated_at`tsession_file_path`tsession_model`tproject_path",
    "w1:t1:p1`t`t$resUuid`t`t2026-11-27`t$sessA`tvendor/store-model`tC:\proj")
$resRow3 = (($resSnap | & node $snapMap $resStore 2>&1) | Out-String).Trim()
$resF3 = $resRow3 -split "`t"
if ($resF3[7] -eq "vendor/store-model") { pass "session_model column wins (live /model value)" } else { fail "session_model column ($resRow3)" }
Remove-Item Env:PI_RESTORE_SETTINGS_FILE -ErrorAction SilentlyContinue
Remove-Item Env:PI_RESTORE_SESSIONS_ROOT -ErrorAction SilentlyContinue
$popupPane = Join-Path $PSScriptRoot "..\shared\popup-open.mjs"
$hShort = (& node $popupPane "aivarsd.pi-sessions-states-recovery" "status-win" $treeFile "" "" "--height-only" 2>&1) | Out-String
if ($hShort.Trim() -eq "17") { pass "popup height fits short content (17: row + project-path line)" } else { fail "popup height fits short content ($($hShort.Trim()))" }
$tallRoot = Join-Path $S "tall_store"
New-Item -ItemType Directory -Force -Path $tallRoot | Out-Null
$tallRows = @("pane_id`tpane_name`tsession_id`tsession_name`tupdated_at`tsession_file_path")
for ($i = 0; $i -lt 30; $i++) { $g = $i % 3; $tallRows += "w${g}:t$i:p$i`tws_${g}:tab_$i`tid_$i`tsess_$i`t2026-11-21`tC:/none/x$i.jsonl" }
[System.IO.File]::WriteAllLines((Join-Path $tallRoot "pi_sessions.tsv"), $tallRows)
$tallSnap = Join-Path $S "tall-snap.json"
Set-Content -LiteralPath $tallSnap -Value '{"result":{"snapshot":{"focused_tab_id":"w1:t1","layouts":[{"tab_id":"w1:t1","area":{"height":100,"width":200}}]}}}'
$env:PI_RESTORE_SNAPSHOT_FILE = $tallSnap
$hTall = (& node $popupPane "aivarsd.pi-sessions-states-recovery" "status-win" (Join-Path $tallRoot "pi_sessions.tsv") "" "" "--height-only" 2>&1) | Out-String
if ($hTall.Trim() -eq "60") { pass "popup height capped at 60% for tall content (60 of 100)" } else { fail "popup height capped at 60% ($($hTall.Trim()))" }
Remove-Item Env:PI_RESTORE_SNAPSHOT_FILE -ErrorAction SilentlyContinue
Remove-Item Env:HERDR_BIN_PATH -ErrorAction SilentlyContinue
$env:HERDR_PI_STATE_ROOT = Join-Path $S "state"

Say "T6 cross-writer stress: 3x PS wrapper x 3x node extension, simultaneous"
& powershell -NoProfile -ExecutionPolicy Bypass -File (Join-Path $PSScriptRoot "install.ps1") *> $null
$extAbs = (Resolve-Path (Join-Path $repo "scripts\shared\pi-session-pointer.ts")).Path.Replace('\', '/')
$writer = Join-Path $S "nodewriter.mjs"
Set-Content -LiteralPath $writer -Value @"
process.env.HERDR_PI_STATE_ROOT = process.argv[2];
process.env.HERDR_ENV = "1";
process.env.PI_RESTORE_LOCK_RETRIES = "120";
process.env.HERDR_PANE_ID = process.argv[3];
const { pathToFileURL } = await import("node:url");
const nodePath = (await import("node:path")).default;
const m = await import(pathToFileURL(nodePath.resolve(process.argv[5])).href);
let h = null; m.default({ on: (e, f) => { if (e === "session_start") h = f; } });
await h({}, { mode: "tui", sessionManager: { getSessionFile: () => process.argv[4] } });
"@
$jobs = @()
for ($i = 1; $i -le 3; $i++) {
    $jobs += Start-Job -ScriptBlock {
        param($S, $prof, $stub, $i)
        $env:HERDR_PI_STATE_ROOT = Join-Path $S "state"
        $env:PI_RESTORE_PROFILE_OVERRIDE = $prof
        $env:PI_RESTORE_PI_BIN = $stub
        $env:HERDR_PANE_ID = "wt:cc:ps$i"
        $src = Get-Content $prof -Raw
        . ([scriptblock]::Create($src.Substring($src.IndexOf("function Get-PiLauncher"))))
        Invoke-PiManaged --session "C:\cc\ps$i.jsonl"
    } -ArgumentList $S, $prof, $stub, $i
    $jobs += Start-Job -ScriptBlock {
        param($S, $writer, $extAbs, $i)
        & node --experimental-strip-types $writer "$S\state" "wt:cc:nd$i" "C:/cc/nd$i.jsonl" $extAbs
        Write-Output ("node-exit[${i}]: $LASTEXITCODE")
    } -ArgumentList $S, $writer, $extAbs, $i
}
$jobs | Wait-Job | Out-Null
$i = 0
foreach ($j in $jobs) {
    $i++
    $out = (Receive-Job $j) | Out-String
    if ($out.Trim()) { Write-Output ("  job${i}: " + $out.Trim().Replace([char]13 + [char]10, " | ")) }
    Remove-Job $j -Force
}
$stateFile = "$env:HERDR_PI_STATE_ROOT\pi_sessions.tsv"
$malformed = @(Get-Content $stateFile | Where-Object { $_ -match "\S" -and ($_ -split "`t").Count -lt 6 }).Count
if ($malformed -eq 0) { pass "no malformed rows after concurrent writes" } else { fail "malformed rows: $malformed" }
if (-not (Test-Path "$env:HERDR_PI_STATE_ROOT\.pi_sessions.lock")) { pass "lock cleaned up" } else { fail "lock left behind" }
$present = 0
for ($i = 1; $i -le 3; $i++) {
    if (Get-Content $stateFile | Where-Object { $_ -match "^wt:cc:ps$i\t" }) { $present++ }
    if (Get-Content $stateFile | Where-Object { $_ -match "^wt:cc:nd$i\t" }) { $present++ }
}
Write-Output "  (writer rows present: $present/6 - a lost row is tolerated; torn rows are not)"

Say "T-lock: lock probe survives a lock that vanished (Herdr restart race)"
# A peer wrapper can delete .pi_sessions.lock between "does it exist" and "how old is
# it". The probe must therefore be a single Get-Item -ErrorAction SilentlyContinue:
# a bare Get-Item emits a NON-terminating error that try/catch cannot swallow, which
# used to print "Cannot find path ...\.pi_sessions.lock" into every racing pane.
$silentProbe = 'Get-Item -LiteralPath $LockDir -ErrorAction SilentlyContinue'
$racyProbe = '(Get-Item -LiteralPath $LockDir).LastWriteTime'
foreach ($probeFile in @("scripts\win\pi-session-restore-lib.ps1", "scripts\win\profile-wrapper-snippet.ps1")) {
    $probeText = Get-Content (Join-Path $repo $probeFile) -Raw
    if ($probeText -and $probeText.Contains($silentProbe) -and -not $probeText.Contains($racyProbe)) {
        pass "silent lock probe: $probeFile"
    } else { fail "lock probe still racy: $probeFile" }
}
$lockRoot = Join-Path $S "lockprobe"
New-Item -ItemType Directory -Force -Path $lockRoot | Out-Null
$env:HERDR_PI_STATE_ROOT = $lockRoot
. (Join-Path $PSScriptRoot "pi-session-restore-lib.ps1")
$probeOut = (& { Invoke-PiRestoreLocked { "BODY-OK" } } *>&1) | Out-String
if ($probeOut -match "BODY-OK" -and $probeOut -notmatch "Cannot find path") {
    pass "lock acquire is silent when no lock exists"
} else { fail ("lock acquire output: " + ($probeOut.Trim() -replace "`r`n", " | ")) }
$env:HERDR_PI_STATE_ROOT = Join-Path $S "state"

Say ""
# cleanup sandbox
try { Remove-Item -Recurse -Force $S -ErrorAction SilentlyContinue } catch {}
if ($script:FAIL -eq 0) { Write-Output "SMOKE-TEST: ALL PASS"; exit 0 } else { Write-Output "SMOKE-TEST: FAILURES PRESENT"; exit 1 }
