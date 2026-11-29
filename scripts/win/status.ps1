# status.ps1 - print the pi session-pointer table
# Clean aligned columns (bindr style: no grid lines), fed from the
# display-shaped store (contract v3, optional session_model/project_path
# columns); ..\shared\snapshot-map.mjs classifies live vs stale against the
# live Herdr layout, exactly like status.sh on macOS/Linux.
# session_file_path is never printed (restore/prune key).
$ErrorActionPreference = "Stop"
. (Join-Path $PSScriptRoot "pi-session-restore-lib.ps1")
$stateFile = Get-PiRestoreStateFile
Write-Host "pi Sessions States Recovery - state store" -ForegroundColor Cyan
Write-Host "file: $stateFile"
if (-not (Test-Path -LiteralPath $stateFile)) {
    Write-Host "(not initialized yet - run the 'install' action)" -ForegroundColor Yellow
    exit 0
}
Write-Host ""

$snapMap = Join-Path $PSScriptRoot "..\shared\snapshot-map.mjs"
$bin = $env:HERDR_BIN_PATH
if (-not $bin) { $bin = "herdr" }
$enriched = $null
if ((Get-Command node -ErrorAction SilentlyContinue) -and (Test-Path -LiteralPath $snapMap)) {
    # stdin must always be a pipe: an empty snapshot becomes an empty string so
    # node's fd 0 closes immediately (a console stdin would hang the helper)
    $snapText = ""
    try {
        $s = & $bin api snapshot 2>$null
        if ($null -ne $s) { $snapText = [string]::Join("`n", @($s)) }
    } catch { $snapText = "" }
    if (-not $snapText) { $snapText = "" }
    try { $enriched = @($snapText | & node $snapMap $stateFile 2>$null) } catch { $enriched = $null }
}

function Trunc([string]$s, [int]$w) {
    if ($s.Length -gt $w) { return $s.Substring(0, $w - 3) + "..." }
    return $s
}
function Row-Line([string]$Line) {
    $p = $Line -split "`t"
    if ($p.Count -lt 5) { Write-Host $Line; return }
    "  {0,-10}  {1,-24}  {2,-36}  {3,-28}  {4}" -f (Trunc $p[0] 10), (Trunc $p[1] 24), (Trunc $p[2] 36), (Trunc $p[3] 28), $p[4]
}
function Header-Line {
    "  {0,-10}  {1,-24}  {2,-36}  {3,-28}  {4}" -f "pane id", "pane", "session id", "session name", "updated"
}

$rows = @(Get-Content -LiteralPath $stateFile | Where-Object { $_ -match "\S" })
if ($enriched -and $enriched.Count -gt 0) {
    $live = @(); $gone = @()
    foreach ($line in $enriched) {
        if (-not ($line -match "\S")) { continue }
        $p = $line -split "`t"
        if ($p.Count -lt 7) { continue }
        # the leading comma keeps each row as one element (unrolling gotcha)
        if ($p[6] -eq "live") { $live += ,$p }
        elseif ($p[6] -eq "stale" -or $p[6] -eq "gone") { $gone += ,$p }
    }
    if ($live.Count -gt 0) {
        Write-Host "sessions:"
        Header-Line | Write-Host
        foreach ($r in $live) { Row-Line (($r[0..4]) -join "`t") }
    } else {
        Write-Host "sessions: (no tracked pointer matches the live Herdr layout)"
    }
    if ($gone.Count -gt 0) {
        Write-Host ""
        Write-Host ("stale pointers (" + $gone.Count + ") - anomaly: moved/closed without a successful hook:")
        Header-Line | Write-Host -ForegroundColor DarkGray
        foreach ($r in $gone) { Row-Line (($r[0..4]) -join "`t") | Write-Host -ForegroundColor DarkGray }
    }
} else {
    # helper unavailable (no node/herdr) - show the store verbatim
    Write-Host "stored rows (unresolved names require node + herdr):"
    $rows | ForEach-Object {
        $p = $_ -split "`t"
        if ($p.Count -ge 2 -and $p[0] -ne "pane_id") {
            "  {0,-10}  {1,-58}  {2}" -f $p[0], (Trunc $p[1] 58), $p[2]
        } elseif ($p.Count -lt 2) { $_ }
    }
}
Write-Host ""
$data = @($rows | Select-Object -Skip 1)
Write-Host "panes tracked: $($data.Count)" -ForegroundColor Green
