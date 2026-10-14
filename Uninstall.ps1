<#
  Uninstall.ps1  -  remove the scheduled tasks. If a remote session's settings are still
  saved (e.g. you uninstall while connected), they are restored first.

    .\Uninstall.ps1              # remove tasks, keep the log
    .\Uninstall.ps1 -RemoveData  # also delete %LOCALAPPDATA%\CrdMonitorSwitcher
#>
param([switch]$RemoveData)

$data = Join-Path $env:LOCALAPPDATA 'CrdMonitorSwitcher'

if (Test-Path (Join-Path $data 'remote-active.flag')) {
    Write-Host 'Remote mode is active - restoring monitors, settings and windows first...'
    & (Join-Path $PSScriptRoot 'CrdMonitors.ps1') local | Out-Null
}

foreach ($name in 'CRD - single monitor on connect', 'CRD - restore monitors on disconnect', 'CRD - keep windows on screen') {
    if (Get-ScheduledTask -TaskName $name -ErrorAction SilentlyContinue) {
        Stop-ScheduledTask -TaskName $name -ErrorAction SilentlyContinue
        Unregister-ScheduledTask -TaskName $name -Confirm:$false
        Write-Host "Removed: $name"
    }
}

if ($RemoveData -and (Test-Path $data)) {
    Remove-Item $data -Recurse -Force
    Write-Host "Deleted $data"
}
