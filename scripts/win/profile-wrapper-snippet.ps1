function Get-PiLauncher {
    # Resolve the real pi launcher. npm installs pi.cmd (Windows shim), not pi.exe;
    # the 'pi' alias (this wrapper) shadows bare 'pi', so target pi.cmd explicitly.
    # PI_RESTORE_PI_BIN overrides the launcher (smoke tests / CI stubs).
    if ($env:PI_RESTORE_PI_BIN) { return $env:PI_RESTORE_PI_BIN }
    if (-not $script:PiLauncherPath) {
        $cmd = Get-Command -Name "pi.cmd" -ErrorAction SilentlyContinue
        if ($cmd -and $cmd.Source) { $script:PiLauncherPath = $cmd.Source }
        else {
            $guess = Join-Path $env:APPDATA "npm\pi.cmd"
            if (Test-Path -LiteralPath $guess) { $script:PiLauncherPath = $guess }
            else { $script:PiLauncherPath = "pi.cmd" }
        }
    }
    return $script:PiLauncherPath
}

function Get-PiSessionsRoot {
    # Session files live under ~/.pi/agent/sessions/<project-scope>/<ts>_<uuid>.jsonl.
    # PI_RESTORE_SESSIONS_ROOT redirects the lookup (smoke tests, sandboxes).
    if ($env:PI_RESTORE_SESSIONS_ROOT) { return $env:PI_RESTORE_SESSIONS_ROOT }
    return (Join-Path $HOME ".pi\agent\sessions")
}

function Resolve-PiSessionByName {
    param([Parameter(Mandatory)][string]$DisplayName)
    $SessionsRoot = Get-PiSessionsRoot
    if (-not (Test-Path -LiteralPath $SessionsRoot -PathType Container)) { return $null }
    $candidates = Get-ChildItem -LiteralPath $SessionsRoot -Recurse -Filter "*.jsonl" -File -ErrorAction SilentlyContinue |
        Sort-Object LastWriteTime -Descending | Select-Object -First 200
    foreach ($f in $candidates) {
        $head = Get-Content -LiteralPath $f.FullName -TotalCount 8 -ErrorAction SilentlyContinue
        $namePattern = '"name"\s*:\s*"' + [regex]::Escape($DisplayName) + '"'
        foreach ($line in $head) {
            if ($line -match $namePattern) {
                return $f.FullName
            }
        }
    }
    return $null
}

function Resolve-PiSessionFile {
    # Map a stored pointer / launcher argument to a FULL session file path.
    # Handles an absolute path, a bare file name, a full/partial UUID and a
    # "name:<display>" pointer. Returns $null when nothing resolves, so callers
    # can start a fresh session instead of failing the restore (a session file
    # path is cwd-independent, so the restore works from any tab/pane).
    param([string]$Value)
    if (-not $Value) { return $null }
    if ($Value -match '^name:(.+)$') { return (Resolve-PiSessionByName -DisplayName $Matches[1]) }
    if (Test-Path -LiteralPath $Value -PathType Leaf) { return (Resolve-Path -LiteralPath $Value).Path }
    $SessionsRoot = Get-PiSessionsRoot
    if (-not (Test-Path -LiteralPath $SessionsRoot -PathType Container)) { return $null }
    $leaf = Split-Path -Leaf $Value
    if ([string]::IsNullOrWhiteSpace($leaf)) { return $null }
    # UUID (full or partial), bare file name, or a stray display name: match the
    # session file name first, then fall back to the display-name scan.
    $hit = Get-ChildItem -LiteralPath $SessionsRoot -Recurse -File -ErrorAction SilentlyContinue |
        Where-Object { $_.Name -like "*$leaf*" } |
        Sort-Object LastWriteTime -Descending | Select-Object -First 1
    if ($hit) { return $hit.FullName }
    return (Resolve-PiSessionByName -DisplayName $Value)
}

function Get-PiSessionIdFromValue {
    # Session UUID from a session file value; "(unresolved)" for name: rows.
    param([string]$Value)
    if ($Value -match '^name:') { return "(unresolved)" }
    $stem = Split-Path -Leaf $Value
    $stem = $stem -ireplace '\.(jsonl|json)$', ''
    $id = $stem
    $idx = $stem.LastIndexOf('_')
    if ($idx -ge 0) { $id = $stem.Substring($idx + 1) }
    if ($id -match '^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$') { return $id }
    return $stem
}

function Get-PiIdSuffix {
    # Last ':'-separated segment of a Herdr id ("w1:tG" -> "tG").
    param([string]$Id)
    if (-not $Id) { return "" }
    $idx = $Id.LastIndexOf(':')
    if ($idx -lt 0) { return $Id }
    return $Id.Substring($idx + 1)
}

function Get-PiPaneKey {
    # Contract v3 composite pane key: "<workspace_id>:<tab_suffix>:<pane_suffix>"
    # (e.g. "w1:tG:p1G"), built from the env Herdr injects at pane spawn.
    # Deterministic across relaunches; the pane.moved hook re-keys rows on moves.
    # Falls back to the raw pane handle when the newer env vars are absent
    # (older Herdr, Windows Terminal / PID fallback panes).
    $PaneID = $env:HERDR_PANE_ID
    $WsID = $env:HERDR_WORKSPACE_ID
    $TabID = $env:HERDR_TAB_ID
    # Composite only for a real Herdr handle whose workspace matches the env -
    # a partial env override (test harness, stale env) must not produce a
    # mixed key; it falls back to the raw handle.
    if ($PaneID -and $WsID -and $TabID -and ($PaneID -like "${WsID}:*")) {
        return "${WsID}:$(Get-PiIdSuffix $TabID):$(Get-PiIdSuffix $PaneID)"
    }
    return $PaneID
}

function Invoke-PiManaged {
    [CmdletBinding()]
    param(
        [Parameter(ValueFromRemainingArguments = $true)]
        [string[]]$Arguments
    )

    # --- 1. Pane identity: composite v3 key, raw handle kept for legacy matching
    $PaneID = $env:HERDR_PANE_ID
    if (-not $PaneID) {
        if ($env:WT_SESSION) { $PaneID = "wt_$($env:WT_SESSION)" }
        else { $PaneID = "pane_$PID" }
    }
    $PaneKey = Get-PiPaneKey   # v3 composite (or raw handle when env is partial)
    $WsID = if ($env:HERDR_WORKSPACE_ID) { $env:HERDR_WORKSPACE_ID } else { "" }
    # Same pane in the same workspace, any tab (post-move leftovers to clean up)
    $SamePaneRegex = if ($WsID -and $PaneID) {
        "^" + [regex]::Escape($WsID) + ":[^:]*:" + [regex]::Escape((Get-PiIdSuffix $PaneID)) + "$"
    } else { $null }

    $StateRoot = if ($env:HERDR_PI_STATE_ROOT) { $env:HERDR_PI_STATE_ROOT } else { Join-Path $HOME ".herdr\state" }
    $StateDir  = $StateRoot
    $StateFile = Join-Path $StateDir "pi_sessions.tsv"

    # --- 2. Intercept explicit session selection
    $PointerValue = $null
    for ($i = 0; $i -lt $Arguments.Count; $i++) {
        if (($Arguments[$i] -eq "--session" -or $Arguments[$i] -eq "--session-id") -and ($i + 1) -lt $Arguments.Count) {
            $PointerValue = $Arguments[$i + 1]
            break
        }
        if (($Arguments[$i] -eq "--name" -or $Arguments[$i] -eq "-n") -and ($i + 1) -lt $Arguments.Count) {
            $resolved = Resolve-PiSessionByName -DisplayName $Arguments[$i + 1]
            if ($resolved) { $PointerValue = $resolved }
            else { $PointerValue = "name:$($Arguments[$i + 1])" }
            break
        }
    }

    if ($PointerValue) {
        # Normalise to a FULL session file path (partial UUID, bare name,
        # relative path). A value that resolves to nothing is not stored: a
        # bogus pointer would otherwise block bare 'pi' in this pane forever
        # (the restore step runs on every launch).
        if ($PointerValue -notmatch '^name:') {
            $resolvedPointer = Resolve-PiSessionFile $PointerValue
            $PointerValue = if ($resolvedPointer) { $resolvedPointer } else { $null }
        }
    }

    if ($PointerValue) {
        if (-not (Test-Path -LiteralPath $StateDir -PathType Container)) {
            New-Item -ItemType Directory -Force -Path $StateDir | Out-Null
        }
        # state contract v3: pane_id, pane_name, session_id, session_name,
        # updated_at, session_file_path. The wrapper writes what it knows cheaply
        # (no snapshot call on the launch hot path): pane_id is the env-built
        # composite key; pane_name stays empty - STRUCTURAL names are resolved by
        # the pi extension at session_start and by event hooks; the popup
        # upgrades live panes from the live snapshot either way. Legacy
        # 3-column rows and v2 raw-handle rows are upgraded on touch.
        $Header = "pane_id`tpane_name`tsession_id`tsession_name`tupdated_at`tsession_file_path`tsession_model`tproject_path"
        $SessionId = Get-PiSessionIdFromValue $PointerValue
        $SessionName = ""
        if ($PointerValue -match '^name:(.+)$') { $SessionName = $Matches[1] }
        $LockDir = Join-Path $StateDir ".pi_sessions.lock"   # shared with pi-session-pointer.ts
        $LockAcquired = $false
        try {
            # Unified cross-runtime guard: exclusive directory create (atomic on NTFS).
            # Constants kept in sync with pi-session-pointer.ts: 20 retries x 50ms, TTL 30s.
            # PI_RESTORE_LOCK_RETRIES overrides the budget (CI smoke tests use a larger one).
            $LockRetries = if ($env:PI_RESTORE_LOCK_RETRIES) { [int]$env:PI_RESTORE_LOCK_RETRIES } else { 20 }
            for ($i = 0; $i -lt $LockRetries; $i++) {
                # One probe, no Test-Path window: another pane's wrapper can release the
                # lock between "does it exist" and "how old is it", and Get-Item then emits
                # a non-terminating "Cannot find path" that try/catch cannot swallow.
                $lockItem = Get-Item -LiteralPath $LockDir -ErrorAction SilentlyContinue
                if ($lockItem) {
                    if (((Get-Date) - $lockItem.LastWriteTime).TotalMilliseconds -gt 30000) {
                        Remove-Item -LiteralPath $LockDir -Recurse -Force -ErrorAction SilentlyContinue
                        continue
                    }
                    Start-Sleep -Milliseconds 50
                    continue
                }
                try {
                    New-Item -ItemType Directory -Path $LockDir -ErrorAction Stop | Out-Null
                    $LockAcquired = $true
                    break
                } catch { Start-Sleep -Milliseconds 50; continue }
            }
            $rows = @()
            if (Test-Path -LiteralPath $StateFile) {
                $rows = @(Get-Content -LiteralPath $StateFile -ErrorAction SilentlyContinue | Where-Object { $_ -match "\S" })
            }
            # normalise: drop any previous header line, keep the canonical one
            $rows = @($Header) + @($rows | Where-Object { $_ -notmatch "^pane_id`t" })
            # Self-heal: replace EVERY variant of this pane's row
            # (v3 composite key, v2 raw-handle key, post-move leftovers in the
            # same workspace with the same pane suffix).
            $rows = @($rows | Where-Object {
                $key = ($_ -split "`t")[0]
                ($key -ne $PaneKey) -and ($key -ne $PaneID) -and
                (-not $SamePaneRegex -or $key -notmatch $SamePaneRegex)
            })
            # session_model is filled by the pi extension (session_start/model_select);
            # project_path is the pane's working directory at launch
            $rows += "$PaneKey`t`t$SessionId`t$SessionName`t$(Get-Date -Format 'yyyy-MM-dd')`t$PointerValue`t`t$((Get-Location).Path)"
            $tmp = "$StateFile.tmp"
            [System.IO.File]::WriteAllLines($tmp, $rows)
            Move-Item -Force -LiteralPath $tmp -Destination $StateFile
        }
        finally {
            if ($LockAcquired) { Remove-Item -LiteralPath $LockDir -Force -ErrorAction SilentlyContinue }
        }
    }

    # --- 3. Restore path: bare 'pi' after a Herdr relaunch.
    # Match order: (1) v3 exact composite key built from env; (2) v3 regex
    # ^ws:[^:]*:paneSuffix$ - same pane, stale tab id (live pane moved after
    # this shell spawned, before any hook/write); (3) v2 legacy raw-handle row
    # (pre-upgrade files). Everything else falls through to plain pi.
    if ((-not $Arguments -or $Arguments.Count -eq 0) -and (Test-Path -LiteralPath $StateFile)) {
        $allRows = @(Get-Content -LiteralPath $StateFile -ErrorAction SilentlyContinue | Where-Object { $_ -match "\S" })
        $row = $null
        if ($allRows.Count -gt 0) {
            $exact = @($allRows | Where-Object { ($_ -split "`t")[0] -eq $PaneKey })
            if ($exact.Count -gt 0) { $row = $exact[0] }
            elseif ($SamePaneRegex) {
                $fuzzy = @($allRows | Where-Object { ($_ -split "`t")[0] -match $SamePaneRegex })
                if ($fuzzy.Count -gt 0) { $row = $fuzzy[0] }
            }
            if (-not $row) {
                $legacy = @($allRows | Where-Object { ($_ -split "`t")[0] -eq $PaneID })
                if ($legacy.Count -gt 0) { $row = $legacy[0] }
            }
        }
        if ($row) {
            # contract v2: session_file_path is column 6; legacy rows keep it in column 2
            $fields = $row -split "`t"
            $LastSession = if ($fields.Count -ge 6) { $fields[5] } else { $fields[1] }
            if ($LastSession) {
                # Restore by the FULL session file path: paths are cwd-independent,
                # so a new tab/pane in any project resolves the same session. A
                # pointer that no longer resolves must NOT block a new session.
                $resolved = Resolve-PiSessionFile $LastSession
                if ($resolved) {
                    Write-Host "[herdr-state] Restoring session for pane $PaneID -> $resolved" -ForegroundColor Cyan
                    & (Get-PiLauncher) --session $resolved
                    return
                }
                Write-Host "[herdr-state] Pane $PaneID pointer stale (no session file): $LastSession - starting a fresh session" -ForegroundColor Yellow
            }
        }
    }

    # --- 4. Pass-through
    & (Get-PiLauncher) @Arguments
}



Set-Alias -Name pi -Value Invoke-PiManaged -Scope Global -Option AllScope -Force
