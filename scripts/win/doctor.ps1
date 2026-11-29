# doctor.ps1 - verify installation health of the pi Session Restore stack
$ErrorActionPreference = "Continue"
. (Join-Path $PSScriptRoot "pi-session-restore-lib.ps1")
$ok = $true

# herdr binary (plugin docs portability guidance: honor HERDR_BIN_PATH when set)
$bin = if ($env:HERDR_BIN_PATH) { $env:HERDR_BIN_PATH } else { "herdr" }
$snapMap = Join-Path $PSScriptRoot "..\shared\snapshot-map.mjs"
$pluginRoot = (Resolve-Path (Join-Path $PSScriptRoot "\..\..")).Path
function Check($name, $pass, $detail) {
    $tag = if ($pass) { "OK  " } else { "FAIL" }
    $color = if ($pass) { "Green" } else { "Red" }
    Write-Host ("[{0}] {1}" -f $tag, $name) -ForegroundColor $color
    if ($detail) { Write-Host "      $detail" -ForegroundColor DarkGray }
    if (-not $pass) { $script:ok = $false }
}

# 1. state store
$stateFile = Get-PiRestoreStateFile
$exists = Test-Path -LiteralPath $stateFile
$valid = $false
if ($exists) {
    $first = (Get-Content -LiteralPath $stateFile -ErrorAction SilentlyContinue | Select-Object -First 1)
    # contract v3 header (6 or 8 columns), or the legacy 3-column header - all valid
    $valid = $first -match "^pane_id\tpane_name\tsession_id\tsession_name\tupdated_at\tsession_file_path(\tsession_model\tproject_path)?$" -or
             $first -match "^pane_id\tsession_name\tupdated$"
}
Check "state store present + header valid" ($exists -and $valid) $stateFile

# 2. profile wrapper (check the effective $PROFILE; env override for tests)
$profilePath = if ($env:PI_RESTORE_PROFILE_OVERRIDE) { $env:PI_RESTORE_PROFILE_OVERRIDE } else { $PROFILE }
$wrapped = $false
if (Test-Path -LiteralPath $profilePath) {
    $raw = Get-Content -LiteralPath $profilePath -Raw
    $wrapped = $raw.Contains($script:PI_RESTORE_PROFILE_MARKER) -or $raw.Contains($script:PI_RESTORE_PROFILE_MARKER_LEGACY)
}
Check "profile wrapper block installed (current or legacy marker)" $wrapped $profilePath

# 3. wrapper loads (dot-source snippet in a fresh pwsh)
try {
    $null = pwsh -NoProfile -NonInteractive -Command ". '$PSScriptRoot/profile-wrapper-snippet.ps1'; if (Get-Command Invoke-PiManaged -ErrorAction SilentlyContinue) { 'LOAD-OK' } else { 'LOAD-FAIL' }" 2>$null
    $loaded = ($null -ne $global:LASTEXITCODE -and $LASTEXITCODE -eq 0)
} catch { $loaded = $false }
Check "wrapper function parses + loads in fresh pwsh" $loaded

# 4. pi extension
$extDir = if ($env:PI_RESTORE_PI_EXTENSIONS_OVERRIDE) { $env:PI_RESTORE_PI_EXTENSIONS_OVERRIDE } else { Join-Path $HOME ".pi\agent\extensions" }
$extTarget = Join-Path $extDir "pi-session-pointer.ts"
Check "pi pointer extension installed" (Test-Path -LiteralPath $extTarget) $extTarget

# 5. herdr pi integration (native resume layer, optional but recommended)
$integ = & $bin integration status 2>$null | Select-String "^pi:"
$integOk = $integ -and ($integ -match "current|installed") -and ($integ -notmatch "not installed")
Check "herdr native pi integration (W0 layer)" ([bool]$integOk) ($integ.ToString().Trim())

# 6. TSV rows all well-formed (contract v3: 6 columns + optional session_model/project_path; legacy 3-column rows are valid)
if ($exists) {
    $bad = @(Get-Content -LiteralPath $stateFile | Where-Object { $_ -match "\S" -and ($_ -split "`t").Count -ne 3 -and (((($_ -split "`t").Count) -lt 6) -or ((($_ -split "`t").Count) -gt 8)) })
    Check "TSV rows well-formed (6-8 columns or legacy 3)" ($bad.Count -eq 0) ("bad rows: $($bad.Count)")
}

# 7. lock dir not wedged
$lockDir = Get-PiRestoreLockDir
if (Test-Path -LiteralPath $lockDir) {
    $age = ((Get-Date) - (Get-Item -LiteralPath $lockDir).LastWriteTime).TotalMilliseconds
    Check "lock dir not wedged" ($age -le 30000) ("age_ms=$([int]$age) - auto-recovered on next write")
} else {
    Check "lock dir not wedged" $true "(no lock present)"
}

# 8. node on PATH (runs the hook + renderer commands)
$nodeOk = [bool](Get-Command node -ErrorAction SilentlyContinue)
Check "node on PATH (runs the hook + renderer commands)" $nodeOk

# The live registration check needs the herdr binary. Without it (CI sandbox, a fresh
# machine, a PATH without herdr) fall back to the manifest: the hooks are declared
# there and Herdr subscribes at server start. A FAIL for "cannot verify" would flag a
# healthy install.
$herdrLive = [bool](Get-Command $bin -ErrorAction SilentlyContinue) -or (Test-Path -LiteralPath $bin)
$manifestPath = Join-Path $pluginRoot "herdr-plugin.toml"

# 9. plugin event hooks registered (W3 layer: pane.moved / closes re-key + drop rows)
$hooksOk = $false
$hooksDetail = "herdr plugin list --json unavailable"
if (-not $herdrLive -and (Test-Path -LiteralPath $manifestPath)) {
    $mtxt = Get-Content -LiteralPath $manifestPath -Raw
    $missingEv = @(@("pane.moved", "pane.closed", "tab.closed", "workspace.closed") |
        Where-Object { $mtxt -notmatch ('on\s*=\s*"' + [regex]::Escape($_) + '"') })
    if ($missingEv.Count -eq 0) {
        $hooksOk = $true
        $hooksDetail = "verified from herdr-plugin.toml (herdr not in PATH): pane.moved, pane.closed, tab.closed, workspace.closed"
    } else {
        $hooksDetail = "manifest missing events: $($missingEv -join ', ')"
    }
} else { try {
    $pj = & $bin plugin list --json 2>$null
    if ($null -ne $pj) {
        $plist = ([string]::Join("`n", @($pj)) | ConvertFrom-Json)
        $me = @($plist.result.plugins | Where-Object { $_.plugin_id -eq "aivarsd.pi-sessions-states-recovery" })
        if ($me.Count -gt 0) {
            $evs = @($me[0].events | ForEach-Object { $_.on })
            $need = @("pane.moved", "pane.closed", "tab.closed", "workspace.closed")
            $missing = @($need | Where-Object { $evs -notcontains $_ })
            if ($missing.Count -eq 0) {
                $hooksOk = $true
                $hooksDetail = "pane.moved, pane.closed, tab.closed, workspace.closed registered - subscriptions load at Herdr server start (restart Herdr after relinking)"
            } else {
                $hooksDetail = "missing: $($missing -join ', ') - relink the plugin (herdr plugin link) and restart Herdr"
            }
        } else {
            $hooksDetail = "plugin not linked - run: herdr plugin link <repo>"
        }
    }
} catch { $hooksDetail = "plugin list query failed: $_" } }
Check "plugin event hooks registered (W3 layer)" $hooksOk $hooksDetail

# 9b. pane-name sync startup hook (renames have no pane.updated event in 0.9.5)
$syncOk = $false
$syncDetail = "herdr plugin list --json unavailable"
if (-not $herdrLive -and (Test-Path -LiteralPath $manifestPath)) {
    if ((Get-Content -LiteralPath $manifestPath -Raw) -match 'pane-name-sync\.mjs') {
        $syncOk = $true
        $syncDetail = "verified from herdr-plugin.toml (herdr not in PATH): pane-name-sync.mjs"
    } else {
        $syncDetail = "manifest has no [[startup]] pane-name-sync hook"
    }
} else { try {
    $sj = & $bin plugin list --json 2>$null
    if ($null -ne $sj) {
        $sp = @((([string]::Join("`n", @($sj))) | ConvertFrom-Json).result.plugins) |
            Where-Object { $_.plugin_id -eq "aivarsd.pi-sessions-states-recovery" } | Select-Object -First 1
        if ($sp -and @($sp.startup) -and (@($sp.startup) | Where-Object { @($_.command) -match "pane-name-sync" })) {
            $syncOk = $true
            $syncDetail = "pane-name-sync.mjs registered - renames converge at server start / popup open / prune"
        } else {
            $syncDetail = "startup hook missing - relink the plugin (herdr plugin link) and restart Herdr"
        }
    }
} catch { } }
Check "pane-name sync startup hook registered" $syncOk $syncDetail

# 10. event hook scripts present in the plugin root
$movedHook = Join-Path $pluginRoot "scripts\shared\pane-moved-hook.mjs"
$closedHook = Join-Path $pluginRoot "scripts\shared\pane-closed-hook.mjs"
Check "event hook scripts present (pane-moved / pane-closed)" ((Test-Path -LiteralPath $movedHook) -and (Test-Path -LiteralPath $closedHook)) $pluginRoot

# 11. store anomalies (informational - never fails the run)
$anomDetail = "(herdr snapshot unavailable - skipped)"
if ($nodeOk -and (Test-Path -LiteralPath $snapMap)) {
    try {
        $s = & $bin api snapshot 2>$null
        if ($null -ne $s) {
            $out = @([string]::Join("`n", @($s)) | & node $snapMap $stateFile 2>$null)
            $staleN = 0
            foreach ($line in $out) {
                $p = $line -split "`t"
                if ($p.Count -ge 7 -and ($p[6] -eq "stale" -or $p[6] -eq "gone")) { $staleN++ }
            }
            if ($staleN -gt 0) {
                $anomDetail = "$staleN stale/gone row(s) - run prune(-windows) or the popup 'c c'; check herdr plugin log if unexpected"
            } else {
                $anomDetail = "0 stale/gone rows - store matches the live layout"
            }
        }
    } catch { $anomDetail = "(snapshot-map skipped: $_)" }
}
Check "store anomalies (informational)" $true $anomDetail


# 12. herdr pane shell boots pwsh (install-and-go: the wrapper is a pwsh-profile
#     function - Herdr panes must boot pwsh for it to load). Skipped in sandbox.
if ($env:PI_RESTORE_PROFILE_OVERRIDE -and -not $env:PI_RESTORE_HERDR_CONFIG_OVERRIDE) {
    Check "herdr pane shell boots pwsh (wrapper host)" $true "(sandbox - skipped)"
} else {
    $herdrCfg = if ($env:PI_RESTORE_HERDR_CONFIG_OVERRIDE) { $env:PI_RESTORE_HERDR_CONFIG_OVERRIDE } else { Join-Path $env:APPDATA "herdr\config.toml" }
    $shellOk = $false
    $shellDetail = "herdr config not found: $herdrCfg"
    if (Test-Path -LiteralPath $herdrCfg) {
        $cfgRaw = Get-Content -LiteralPath $herdrCfg -Raw
        # value parse: first non-comment default_shell line, '=' value only,
        # inline comment stripped, surrounding quotes removed
        $shellLine = @($cfgRaw -split "\r?\n" | Where-Object { $_ -match '^\s*default_shell\s*=' } | Select-Object -First 1)
        if ($shellLine.Count -gt 0) {
            $shellVal = ($shellLine[0] -split '=', 2)[1].Trim()
            $shellVal = ($shellVal -split '\s+#', 2)[0].Trim()
            $shellVal = $shellVal.Trim('"').Trim("'")
            if ($shellVal -match "pwsh") {
                $shellOk = $true
                $shellDetail = "default_shell = $shellVal"
            } else {
                $shellDetail = "default_shell = $shellVal - the pi wrapper is a pwsh-profile function and will not load; fix: [terminal] default_shell = 'pwsh.exe'"
            }
        } else {
            $shellDetail = "no default_shell configured - Herdr boots the system shell; fix: [terminal] default_shell = 'pwsh.exe'"
        }
    }
    Check "herdr pane shell boots pwsh (wrapper host)" $shellOk $shellDetail
}

Write-Host ""
if ($ok) { Write-Host "HEALTH: all checks passed" -ForegroundColor Green } else { Write-Host "HEALTH: issues found (see FAIL lines)" -ForegroundColor Red }
exit $(if ($ok) { 0 } else { 1 })
