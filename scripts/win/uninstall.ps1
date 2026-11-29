# uninstall.ps1 - remove the wrapper block and pi extension; the state store is KEPT
# (it is user data: pane->session bindings survive plugin removal).
$ErrorActionPreference = "Stop"
. (Join-Path $PSScriptRoot "pi-session-restore-lib.ps1")

$profilePath = if ($env:PI_RESTORE_PROFILE_OVERRIDE) { $env:PI_RESTORE_PROFILE_OVERRIDE } else { $PROFILE }
if (Test-Path -LiteralPath $profilePath) {
    $existing = Get-Content -LiteralPath $profilePath -Raw
    $removedAny = $false
    $newText = $existing
    foreach ($pair in @(
        @($script:PI_RESTORE_PROFILE_MARKER, $script:PI_RESTORE_PROFILE_ENDMARKER),
        @($script:PI_RESTORE_PROFILE_MARKER_LEGACY, $script:PI_RESTORE_PROFILE_ENDMARKER_LEGACY)
    )) {
        if ($newText.Contains($pair[0])) {
            $pattern = "(?s)\r?\n?" + [regex]::Escape($pair[0]) + ".*?" + [regex]::Escape($pair[1]) + "\r?\n?"
            $newText = [regex]::Replace($newText, $pattern, "`n")
            $removedAny = $true
        }
    }
    if ($removedAny) {
        $backup = "$profilePath.bak-pi-restore-uninstall"
        Copy-Item -LiteralPath $profilePath -Destination $backup -Force
        [System.IO.File]::WriteAllText($profilePath, $newText)
        Write-Host "[pi-sessions-states-recovery] wrapper block(s) removed from $profilePath (backup: $backup)" -ForegroundColor Cyan
    } else {
        Write-Host "[pi-sessions-states-recovery] no wrapper block found in $profilePath" -ForegroundColor Yellow
    }
}

$extDir = if ($env:PI_RESTORE_PI_EXTENSIONS_OVERRIDE) { $env:PI_RESTORE_PI_EXTENSIONS_OVERRIDE } else { Join-Path $HOME ".pi\agent\extensions" }
$extTarget = Join-Path $extDir "pi-session-pointer.ts"
if (Test-Path -LiteralPath $extTarget) {
    Remove-Item -LiteralPath $extTarget -Force
    Write-Host "[pi-session-restore] pi extension removed: $extTarget" -ForegroundColor Cyan
}

# herdr config: install may have added [terminal] default_shell - not reverted
# automatically (the operator may have edited the file since); point at the backup.
$herdrCfg = if ($env:PI_RESTORE_HERDR_CONFIG_OVERRIDE) { $env:PI_RESTORE_HERDR_CONFIG_OVERRIDE } else { Join-Path $env:APPDATA "herdr\config.toml" }
if (Test-Path -LiteralPath "$herdrCfg.bak-pi-install") {
    Write-Host "[pi-session-restore] herdr config left as-is (default_shell may still point at pwsh)." -ForegroundColor Yellow
    Write-Host "[pi-session-restore] Revert: Copy-Item `"$herdrCfg.bak-pi-install`" `"$herdrCfg`" -Force; then restart Herdr." -ForegroundColor Yellow
} else {
    Write-Host "[pi-session-restore] herdr config not modified by install (no $herdrCfg.bak-pi-install backup found)." -ForegroundColor DarkGray
}

Write-Host "[pi-session-restore] state store KEPT: $(Get-PiRestoreStateFile)" -ForegroundColor Cyan
