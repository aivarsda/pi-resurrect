# pi-session-restore.ps1 - shared library for the pi Session Restore herdr plugin.
# State contract v3 (identical to the runtime pieces; the last two columns are optional):
#   TSV:  ~/.herdr/state/pi_sessions.tsv
#         header: pane_id <TAB> pane_name <TAB> session_id <TAB> session_name <TAB> updated_at <TAB> session_file_path <TAB> session_model <TAB> project_path
#         (legacy 3-column rows - pane_id, session_name=path, updated - are read and kept verbatim)
#   lock: ~/.herdr/state/.pi_sessions.lock (exclusive dir create; 20x50ms; TTL 10s)
#   override for tests/sandboxes: env HERDR_PI_STATE_ROOT

Set-StrictMode -Version Latest

$script:PI_RESTORE_PROFILE_MARKER = "# >>> pi Sessions States Recovery (aivars.pi-sessions-states-recovery) >>>"
$script:PI_RESTORE_PROFILE_ENDMARKER = "# <<< pi Sessions States Recovery <<<"
# Pre-rename block (v0.1.0): uninstall/doctor must still recognize it.
$script:PI_RESTORE_PROFILE_MARKER_LEGACY = "# >>> herdr pi-session-restore (aivars.pi-session-restore) >>>"
$script:PI_RESTORE_PROFILE_ENDMARKER_LEGACY = "# <<< herdr pi-session-restore <<<"

function Get-PiRestoreStateRoot {
    if ($env:HERDR_PI_STATE_ROOT) { return $env:HERDR_PI_STATE_ROOT }
    return (Join-Path $HOME ".herdr\state")
}

function Get-PiRestoreStateFile {
    return (Join-Path (Get-PiRestoreStateRoot) "pi_sessions.tsv")
}

function Get-PiRestoreLockDir {
    return (Join-Path (Get-PiRestoreStateRoot) ".pi_sessions.lock")
}

function Invoke-PiRestoreLocked {
    # Unified guard shared with pi-session-pointer.ts (identical constants).
    param([Parameter(Mandatory)][scriptblock]$Body)
    $LockDir = Get-PiRestoreLockDir
    $acquired = $false
    try {
        for ($i = 0; $i -lt 20; $i++) {
            # Single probe: a peer process can drop the lock between Test-Path and
            # Get-Item, and Get-Item then prints a non-terminating "Cannot find path"
            # error (try/catch does not catch non-terminating errors).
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
                $acquired = $true
                break
            } catch { Start-Sleep -Milliseconds 50; continue }
        }
        return & $Body
    }
    finally {
        if ($acquired) { Remove-Item -LiteralPath $LockDir -Force -ErrorAction SilentlyContinue }
    }
}

function Update-PiRestoreRow {
    # Upsert one row. $SessionValue must already be a resumable value (path, id, or name:x).
    param(
        [Parameter(Mandatory)][string]$PaneID,
        [Parameter(Mandatory)][string]$SessionValue,
        [string]$StateFile
    )
    if (-not $StateFile) { $StateFile = Get-PiRestoreStateFile }
    $Header = "pane_id`tpane_name`tsession_id`tsession_name`tupdated_at`tsession_file_path`tsession_model`tproject_path"
    $SessionId = "(unresolved)"
    $SessionName = ""
    if ($SessionValue -notmatch '^name:') {
        $stem = Split-Path -Leaf $SessionValue
        $stem = $stem -ireplace '\.(jsonl|json)$', ''
        $id = $stem
        $idx = $stem.LastIndexOf('_')
        if ($idx -ge 0) { $id = $stem.Substring($idx + 1) }
        $SessionId = $id
    } else {
        $SessionName = $SessionValue.Substring(5)
    }
    Invoke-PiRestoreLocked {
        $root = Split-Path -Parent $StateFile
        if (-not (Test-Path -LiteralPath $root -PathType Container)) {
            New-Item -ItemType Directory -Force -Path $root | Out-Null
        }
        $rows = @()
        if (Test-Path -LiteralPath $StateFile) {
            $rows = @(Get-Content -LiteralPath $StateFile -ErrorAction SilentlyContinue | Where-Object { $_ -match "\S" })
        }
        # normalise: drop any previous header line, keep the canonical one
        $rows = @($Header) + @($rows | Where-Object { $_ -notmatch "^pane_id`t" })
        $rows = @($rows | Where-Object { ($_ -split "`t")[0] -ne $PaneID })
        $rows += "$PaneID`t`t$SessionId`t$SessionName`t$(Get-Date -Format 'yyyy-MM-dd')`t$SessionValue`t`t$((Get-Location).Path)"
        $tmp = "$StateFile.tmp"
        [System.IO.File]::WriteAllLines($tmp, $rows)
        Move-Item -Force -LiteralPath $tmp -Destination $StateFile
    }
}
