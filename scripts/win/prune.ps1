# prune.ps1 - remove stale pointer rows from pi_sessions.tsv (contract v3)
# A row is removed when:
#   - its session file no longer exists on disk (name:x rows are always kept -
#     they self-heal at restore), or
#   - the live Herdr snapshot is reachable and the row's pane no longer exists
#     ANYWHERE in the layout (closed without a successful close hook - an
#     anomaly cleanup). Pane existence is judged by the "<ws>:<pane_suffix>"
#     probe, so rows for panes that MOVED (stale position, hook missed) are
#     KEPT: their pane is alive and the anomaly stays visible until fixed.
#   Gated on a non-empty reachable snapshot so a Herdr restart/outage can
#   never cause mass deletion.
# Legacy rows (3-column v0.3.x, v2 6-column keyed by the raw pane handle) for
# live panes are upgraded in place to v3 composite keys + structural names.
$ErrorActionPreference = "Stop"
. (Join-Path $PSScriptRoot "pi-session-restore-lib.ps1")

$stateFile = Get-PiRestoreStateFile
if (-not (Test-Path -LiteralPath $stateFile)) {
    Write-Host "[pi-session-restore] no state store at $stateFile" -ForegroundColor Yellow
    exit 0
}

$snapMap = Join-Path $PSScriptRoot "..\shared\snapshot-map.mjs"
$bin = $env:HERDR_BIN_PATH
if (-not $bin) { $bin = "herdr" }

function Get-PiIdSuffix([string]$Id) {
    if (-not $Id) { return "" }
    $idx = $Id.LastIndexOf(':')
    if ($idx -lt 0) { return $Id }
    return $Id.Substring($idx + 1)
}

# live pane handles from the reachable snapshot
$livePanes = $null
# raw handle -> composite key + structural name (for legacy upgrades)
$liveMap = @{}
if ((Get-Command node -ErrorAction SilentlyContinue) -and (Test-Path -LiteralPath $snapMap)) {
    try {
        $s = & $bin api snapshot 2>$null
        if ($null -ne $s) {
            $snapText = [string]::Join("`n", @($s))
            $out = @($snapText | & node $snapMap --pane-ids 2>$null)
            if ($out -and $out.Count -gt 0 -and $out[0] -eq "LIVE-PANES" -and $out.Count -gt 1) {
                $livePanes = @($out | Select-Object -Skip 1)
            }
            $up = @($snapText | & node $snapMap --upgrade 2>$null)
            foreach ($line in $up) {
                $f = $line -split "`t"
                if ($f.Count -ge 3 -and $f[0]) { $liveMap[$f[0]] = @($f[1], $f[2]) }
            }
        }
    } catch { $livePanes = $null; $liveMap = @{} }
}

# probe set: "<ws>:<pane_suffix>" for every live Herdr pane
$liveProbes = $null
if ($null -ne $livePanes) {
    $liveProbes = @{}
    foreach ($h in $livePanes) {
        $parts = $h -split ":"
        if ($parts.Count -ge 2) { $liveProbes["$($parts[0]):$($parts[$parts.Count - 1])"] = $true }
    }
}

function Test-PiHerdrKey([string]$Key) {
    # v3 composite "<ws>:<tab>:<pane>" or v2 raw handle "<ws>:<pane>" -
    # NEVER the outside-Herdr fallback keys (wt: / pane_) - those are real
    # bindings outside Herdr and must not be pane-judged
    return ($Key -match "^[A-Za-z0-9_.-]+:[^:]+(:[^:]+)?$" -and
            $Key -match "^[a-zA-Z]" -and
            $Key -notmatch "^(wt:|pane_)")
}

Invoke-PiRestoreLocked {
    $rows = @(Get-Content -LiteralPath $stateFile | Where-Object { $_ -match "\S" })
    # canonical header (adds the optional session_model / project_path columns)
    $header = "pane_id`tpane_name`tsession_id`tsession_name`tupdated_at`tsession_file_path`tsession_model`tproject_path"
    $kept = @(); $removedFile = @(); $removedPane = @(); $upgradedCount = 0
    foreach ($row in ($rows | Select-Object -Skip 1)) {
        $p = $row -split "`t"
        # optional columns 7/8 are carried over on every rewrite
        $model = if ($p.Count -ge 7) { $p[6] } else { "" }
        $project = if ($p.Count -ge 8) { $p[7] } else { "" }
        $tail = "`t$model`t$project"
        # contract v2/v3: session_file_path is column 6; legacy rows keep it in column 2
        $pane = $p[0]
        $val = if ($p.Count -ge 6) { $p[5] } else { $p[1] }
        if ($val -match "^name:") {
            $kept += $row  # unresolved names self-heal at restore time
            continue
        }
        if ($val -notmatch "^name:" -and -not (Test-Path -LiteralPath $val)) {
            # A live pane may simply not have written its session file yet (new
            # session, first turn pending) - keep the binding then; a confirmed
            # gone pane (or no snapshot at all) makes it irrecoverable.
            $paneLive = $false
            if ($null -ne $liveProbes -and (Test-PiHerdrKey $pane)) {
                $parts = $pane -split ":"
                $paneLive = $liveProbes.ContainsKey("$($parts[0]):$($parts[$parts.Count - 1])")
            }
            if (-not $paneLive) {
                $removedFile += $row
                continue
            }
        }
        if ($null -ne $liveProbes) {
            if (-not (Test-PiHerdrKey $pane)) {
                $kept += $row  # outside-Herdr binding (wt_/pane_): never pane-judged
                continue
            }
            $parts = $pane -split ":"
            $probe = "$($parts[0]):$($parts[$parts.Count - 1])"
            if (-not $liveProbes.ContainsKey($probe)) {
                $removedPane += $row  # snapshot reachable, pane gone everywhere
                continue
            }
        }
        # pane alive: upgrade legacy rows in place to v3 (composite + structural name)
        if ($p.Count -lt 6) {
            # legacy 3-column: pane_id, pointer, updated
            $sid = if ($val -match "^name:") { "(unresolved)" } else {
                $stem = Split-Path -Leaf $val; $stem = $stem -ireplace '\.(jsonl|json)$', ''
                $id = $stem; $idx = $stem.LastIndexOf('_')
                if ($idx -ge 0) { $id = $stem.Substring($idx + 1) }
                $id
            }
            $sname = if ($val -match '^name:(.+)$') { $Matches[1] } else { "" }
            if ($liveMap.ContainsKey($pane)) {
                $row = "$($liveMap[$pane][0])`t$($liveMap[$pane][1])`t$sid`t$sname`t$($p[2])`t$val$tail"
            } else {
                $row = "$pane`t`t$sid`t$sname`t$($p[2])`t$val$tail"
            }
            $upgradedCount++
        }
        elseif ($liveMap.ContainsKey($pane)) {
            # v2 raw-handle 6-column row for a live pane: upgrade key + name
            $row = "$($liveMap[$pane][0])`t$($liveMap[$pane][1])`t$($p[2])`t$($p[3])`t$($p[4])`t$($p[5])$tail"
            $upgradedCount++
        }
        $kept += $row
    }
    $removed = $removedFile.Count + $removedPane.Count
    $tmp = "$stateFile.tmp"
    [System.IO.File]::WriteAllLines($tmp, @($header) + $kept)
    Move-Item -Force -LiteralPath $tmp -Destination $stateFile
    Write-Host "[pi-session-restore] pruned $removed stale row(s) (file gone: $($removedFile.Count), pane/workspace gone: $($removedPane.Count)), upgraded $upgradedCount legacy row(s), kept $($kept.Count)" -ForegroundColor Cyan
    foreach ($r in $removedFile) { Write-Host "  removed (session file gone): $r" -ForegroundColor DarkGray }
    foreach ($r in $removedPane) { Write-Host "  removed (pane no longer in Herdr): $r" -ForegroundColor DarkGray }
}

# Converge the stored structural pane_name of live rows (pane renames have no
# Herdr event in 0.9.5). No-op when the file is already in sync.
if ((Get-Command node -ErrorAction SilentlyContinue) -and (Test-Path -LiteralPath $snapMap)) {
    try {
        $snapText = & $bin api snapshot 2>$null
        if ($snapText) { $snapText | & node $snapMap --sync $stateFile *> $null }
    } catch { /* best effort */ }
}
