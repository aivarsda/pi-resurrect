# install.ps1 - herdr plugin "aivars.pi-session-restore"
# Installs: (1) Invoke-PiManaged wrapper into $PROFILE (marker-delimited, backup first),
#           (2) pi-session-pointer.ts into ~/.pi/agent/extensions/,
#           (3) initializes ~/.herdr/state/pi_sessions.tsv.
# Idempotent: re-running refreshes the wrapper block and the extension file.
param([switch]$WhatIfOnly)

$ErrorActionPreference = "Stop"
. (Join-Path $PSScriptRoot "pi-session-restore-lib.ps1")

function Info($msg) { Write-Host "[pi-session-restore] $msg" -ForegroundColor Cyan }

# ---------- 1. PowerShell profile wrapper ----------
$wrapperSource = Join-Path $PSScriptRoot "profile-wrapper-snippet.ps1"
$wrapperText = Get-Content $wrapperSource -Raw

function Update-PiRestoreProfile {
    # Write/refresh the wrapper block in one profile. -CreateIfMissing writes a new
    # profile; -OnlyIfBlock touches a profile only when it already carries a block
    # (used for the other PowerShell host's profile, so install never creates one).
    param(
        [Parameter(Mandatory)][string]$Path,
        [switch]$CreateIfMissing,
        [switch]$OnlyIfBlock
    )
    $marker = $script:PI_RESTORE_PROFILE_MARKER
    $legacy = $script:PI_RESTORE_PROFILE_MARKER_LEGACY
    $endMarker = $script:PI_RESTORE_PROFILE_ENDMARKER
    $endLegacy = $script:PI_RESTORE_PROFILE_ENDMARKER_LEGACY
    $newBlock = $marker + "`n" + $wrapperText + "`n" + $endMarker

    if (-not (Test-Path -LiteralPath $Path)) {
        if (-not $CreateIfMissing) { return }
        $dir = Split-Path -Parent $Path
        if ($dir -and -not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
        [System.IO.File]::WriteAllText($Path, "$newBlock`n")
        Info "Created $Path with wrapper block"
        return
    }

    $existing = Get-Content $Path -Raw
    $hasCurrent = $existing.Contains($marker)
    $hasLegacy = $existing.Contains($legacy)

    if (-not ($hasCurrent -or $hasLegacy)) {
        if ($OnlyIfBlock) { return }
        $backup = "$Path.bak-pi-restore"
        Copy-Item -LiteralPath $Path -Destination $backup -Force
        Add-Content -LiteralPath $Path -Value "`n$newBlock"
        Info "Wrapper block appended to $Path (backup: $backup)"
        return
    }

    # MatchEvaluator overload: wrapperText contains $HOME/$env: which a plain
    # -replace substitution would mangle ($1-style group expansion).
    $updated = $existing
    if ($hasCurrent) {
        $pattern = "(?s)" + [regex]::Escape($marker) + ".*?" + [regex]::Escape($endMarker)
        $updated = [regex]::Replace($updated, $pattern, { param($m) $newBlock })
    }
    if ($hasLegacy) {
        $pattern = "(?s)\r?\n?" + [regex]::Escape($legacy) + ".*?" + [regex]::Escape($endLegacy) + "\r?\n?"
        # legacy-only installs are migrated in place to the current marker;
        # when a current block also exists it is simply removed.
        $replacement = if ($hasCurrent) { "" } else { $newBlock }
        $updated = [regex]::Replace($updated, $pattern, { param($m) $replacement })
    }
    $backup = "$Path.bak-pi-restore"
    Copy-Item -LiteralPath $Path -Destination $backup -Force
    [System.IO.File]::WriteAllText($Path, $updated)
    Info "Wrapper block refreshed in $Path (backup: $backup)"
}

if ($WhatIfOnly) {
    Info "WhatIf: would write wrapper block to $PROFILE"
} elseif ($env:PI_RESTORE_PROFILE_OVERRIDE) {
    Update-PiRestoreProfile -Path $env:PI_RESTORE_PROFILE_OVERRIDE -CreateIfMissing
} else {
    # The invoking host's profile is always maintained; the other host's profile is
    # refreshed too when it already carries a block, so pwsh 7 and Windows PowerShell
    # 5.1 cannot drift apart (Herdr panes boot one, the operator types into whichever
    # shell they opened).
    Update-PiRestoreProfile -Path $PROFILE -CreateIfMissing
    foreach ($hostDir in @("PowerShell", "WindowsPowerShell")) {
        $other = Join-Path (Join-Path (Join-Path $HOME "Documents") $hostDir) "Microsoft.PowerShell_profile.ps1"
        if ($other -ine $PROFILE) { Update-PiRestoreProfile -Path $other -OnlyIfBlock }
    }
}

# ---------- 2. pi pointer extension ----------
$extSource = Join-Path $PSScriptRoot "..\shared\pi-session-pointer.ts"
$extDir = if ($env:PI_RESTORE_PI_EXTENSIONS_OVERRIDE) { $env:PI_RESTORE_PI_EXTENSIONS_OVERRIDE } else { Join-Path $HOME ".pi\agent\extensions" }
if (-not (Test-Path -LiteralPath $extDir -PathType Container)) { New-Item -ItemType Directory -Force -Path $extDir | Out-Null }
$extTarget = Join-Path $extDir "pi-session-pointer.ts"
if ($WhatIfOnly) {
    Info "WhatIf: would copy $extSource -> $extTarget"
} else {
    Copy-Item -LiteralPath $extSource -Destination $extTarget -Force
    Info "pi extension installed: $extTarget (active for pi sessions started after this)"
}

# ---------- 3. state store ----------
$stateFile = Get-PiRestoreStateFile
$root = Split-Path -Parent $stateFile
if (-not (Test-Path -LiteralPath $root -PathType Container)) { New-Item -ItemType Directory -Force -Path $root | Out-Null }
if (-not (Test-Path -LiteralPath $stateFile)) {
    Invoke-PiRestoreLocked {
        [System.IO.File]::WriteAllLines((Get-PiRestoreStateFile), @("pane_id", "pane_name", "session_id", "session_name", "updated_at", "session_file_path", "session_model", "project_path") -join "`t")
    }
    Info "State store initialized: $stateFile"
} else {
    Info "State store already present: $stateFile"
}

# ---------- 4. herdr config auto-config (install-and-go) ----------
# The pi wrapper is a pwsh-profile function: Herdr panes must boot pwsh for
# it to load. If the operator has no explicit default_shell configured, set
# it here (backup first, reverted by a manual restore). Skipped in sandbox
# mode (smoke tests / CI must never touch the real herdr config; they point
# PI_RESTORE_HERDR_CONFIG_OVERRIDE at a synthetic file instead). An EXPLICIT
# non-pwsh default_shell is the operator's choice - warned about, never
# overridden.
if ($env:PI_RESTORE_PROFILE_OVERRIDE -and -not $env:PI_RESTORE_HERDR_CONFIG_OVERRIDE) {
    Info "sandbox mode: herdr config auto-config skipped"
} else {
    $herdrCfg = if ($env:PI_RESTORE_HERDR_CONFIG_OVERRIDE) { $env:PI_RESTORE_HERDR_CONFIG_OVERRIDE } else { Join-Path $env:APPDATA "herdr\config.toml" }
    if (Test-Path -LiteralPath $herdrCfg) {
        $cfgRaw = Get-Content -LiteralPath $herdrCfg -Raw
        # value parse: first non-comment default_shell line, '=' value only,
        # inline comment stripped, surrounding quotes removed
        $shellLine = @($cfgRaw -split "\r?\n" | Where-Object { $_ -match '^\s*default_shell\s*=' } | Select-Object -First 1)
        if ($shellLine.Count -gt 0) {
            $shellVal = ($shellLine[0] -split '=', 2)[1].Trim()
            $shellVal = ($shellVal -split '\s+#', 2)[0].Trim()
            $shellVal = $shellVal.Trim('"').Trim("'")
            if ($shellVal -notmatch "pwsh") {
                Write-Host "[pi-session-restore] NOTE: herdr config has default_shell = '$shellVal'." -ForegroundColor Yellow
                Write-Host "[pi-session-restore] The pi wrapper is a pwsh-profile function - Herdr panes must boot pwsh for it to load." -ForegroundColor Yellow
                Write-Host "[pi-session-restore] Fix: set [terminal] default_shell = `"pwsh.exe`" in $herdrCfg" -ForegroundColor Yellow
            }
        } else {
            $cfgLines = @([System.IO.File]::ReadAllLines($herdrCfg))
            $ti = -1
            for ($i = 0; $i -lt $cfgLines.Count; $i++) { if ($cfgLines[$i] -match "^\s*\[terminal\]\s*$") { $ti = $i; break } }
            if ($ti -ge 0) {
                # insert default_shell as the first line after the [terminal] header
                $head = $cfgLines[0..$ti]
                $rest = if ($ti -lt $cfgLines.Count - 1) { $cfgLines[($ti + 1)..($cfgLines.Count - 1)] } else { @() }
                $new = @($head) + @('default_shell = "pwsh.exe"') + @($rest)
            } else {
                $new = @($cfgLines) + @("", "[terminal]", 'default_shell = "pwsh.exe"')
            }
            $cfgBak = "$herdrCfg.bak-pi-install"
            Copy-Item -LiteralPath $herdrCfg -Destination $cfgBak -Force
            [System.IO.File]::WriteAllLines($herdrCfg, $new)
            Write-Host "[pi-session-restore] herdr config updated: [terminal] default_shell = pwsh.exe (backup: $cfgBak)" -ForegroundColor Cyan
            Write-Host "[pi-session-restore] Restart Herdr so panes boot pwsh and the wrapper loads." -ForegroundColor Cyan
        }
    } else {
        Write-Host "[pi-session-restore] herdr config not found at $herdrCfg - if Herdr panes do not boot pwsh, set [terminal] default_shell = `"pwsh.exe`"" -ForegroundColor Yellow
    }
}

Info "Done. New Herdr panes get the wrapper; new pi sessions report in-app switches."
Info "Verify with the 'doctor' action; inspect state with the 'status' action."
