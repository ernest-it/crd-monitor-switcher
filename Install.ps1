<#
  Install.ps1  -  register the scheduled tasks that run CrdMonitors.ps1 on
  Chrome Remote Desktop connect / disconnect.

    .\Install.ps1                                # keep the current primary display
    .\Install.ps1 -KeepMonitor "LG ULTRAGEAR"    # keep the display whose name contains this

  Run `.\CrdMonitors.ps1 list` first to see your display names.
  Re-run Install.ps1 any time to change the setting or after moving the folder.
#>
param([string]$KeepMonitor = '')

$ErrorActionPreference = 'Stop'
$script = Join-Path $PSScriptRoot 'CrdMonitors.ps1'
$user   = "$env:USERDOMAIN\$env:USERNAME"

if (-not (Get-Service chromoting -ErrorAction SilentlyContinue)) {
    Write-Warning "Chrome Remote Desktop host service ('chromoting') not found. The tasks will be installed but won't fire until it is."
}

function Register-CrdTask($name, $description, $mode, $eventId, $multiple, $timeLimit) {
    $taskArgs = "--headless powershell.exe -NoProfile -ExecutionPolicy Bypass -File `"$script`" $mode"
    if ($mode -eq 'remote' -and $KeepMonitor) { $taskArgs += " -KeepMonitor `"$KeepMonitor`"" }

    $trigger = '<Triggers />'
    if ($eventId) {
        $query = "<QueryList><Query Id=`"0`" Path=`"Application`"><Select Path=`"Application`">*[System[Provider[@Name='chromoting'] and EventID=$eventId]]</Select></Query></QueryList>"
        $trigger = "<Triggers><EventTrigger><Enabled>true</Enabled><Subscription>$([Security.SecurityElement]::Escape($query))</Subscription></EventTrigger></Triggers>"
    }

    $xml = @"
<?xml version="1.0" encoding="UTF-16"?>
<Task version="1.4" xmlns="http://schemas.microsoft.com/windows/2004/02/mit/task">
  <RegistrationInfo><Description>$([Security.SecurityElement]::Escape($description))</Description></RegistrationInfo>
  $trigger
  <Principals><Principal id="Author"><UserId>$([Security.SecurityElement]::Escape($user))</UserId><LogonType>InteractiveToken</LogonType><RunLevel>LeastPrivilege</RunLevel></Principal></Principals>
  <Settings>
    <MultipleInstancesPolicy>$multiple</MultipleInstancesPolicy>
    <DisallowStartIfOnBatteries>false</DisallowStartIfOnBatteries>
    <StopIfGoingOnBatteries>false</StopIfGoingOnBatteries>
    <ExecutionTimeLimit>$timeLimit</ExecutionTimeLimit>
    <Enabled>true</Enabled>
  </Settings>
  <Actions Context="Author">
    <Exec>
      <Command>conhost.exe</Command>
      <Arguments>$([Security.SecurityElement]::Escape($taskArgs))</Arguments>
    </Exec>
  </Actions>
</Task>
"@
    Register-ScheduledTask -TaskName $name -Xml $xml -Force | Out-Null
    Write-Host "Registered: $name"
}

Register-CrdTask 'CRD - single monitor on connect' 'Chrome Remote Desktop connect (event 1) -> CrdMonitors.ps1 remote' 'remote' 1 'Queue' 'PT2M'
Register-CrdTask 'CRD - restore monitors on disconnect' 'Chrome Remote Desktop disconnect (event 2) -> CrdMonitors.ps1 local' 'local' 2 'Queue' 'PT2M'
Register-CrdTask 'CRD - keep windows on screen' 'Started by CrdMonitors.ps1 remote; keeps windows on screen until disconnect' 'watch' $null 'IgnoreNew' 'PT0S'

$which = if ($KeepMonitor) { "the display matching '$KeepMonitor'" } else { 'the primary display' }
Write-Host "`nDone. On Chrome Remote Desktop connect, only $which stays on."
Write-Host "Log: $env:LOCALAPPDATA\CrdMonitorSwitcher\CrdMonitors.log"
