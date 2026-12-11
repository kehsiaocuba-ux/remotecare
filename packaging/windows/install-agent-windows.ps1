<#
  Installs the RemoteCare agent for the current Windows user and starts it at every logon.

  The agent must run INSIDE the user's desktop session to capture the screen and inject
  input, so we use a Scheduled Task "at logon" (a Windows *service* runs in session 0 and
  cannot see the desktop).  RunLevel Highest gives it admin rights when the user is an
  administrator, so it can also manage elevated processes and system files.

  Usage (from the folder containing remotecare-agentw.exe):
     powershell -ExecutionPolicy Bypass -File install-agent-windows.ps1 -Enroll "RC1-...."
     powershell -ExecutionPolicy Bypass -File install-agent-windows.ps1 -Uninstall
#>
param(
  [string]$Enroll = "",
  [switch]$Uninstall,
  [switch]$AllUsers     # start for whichever user logs on (requires admin)
)
$ErrorActionPreference = "Stop"
$TaskName = "RemoteCare Agent"
$InstallDir = Join-Path $env:LOCALAPPDATA "RemoteCare"
$StateDir = Join-Path $InstallDir "agent"

if ($Uninstall) {
  Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false -ErrorAction SilentlyContinue
  Get-Process remotecare-agentw -ErrorAction SilentlyContinue | Stop-Process -Force
  Remove-Item -Recurse -Force $InstallDir -ErrorAction SilentlyContinue
  Write-Host "RemoteCare agent removed."
  exit 0
}

New-Item -ItemType Directory -Force -Path $InstallDir, $StateDir | Out-Null
Copy-Item -Force (Join-Path $PSScriptRoot "remotecare-agentw.exe") $InstallDir
Copy-Item -Force (Join-Path $PSScriptRoot "remotecare-agent.exe") $InstallDir -ErrorAction SilentlyContinue
$Exe = Join-Path $InstallDir "remotecare-agentw.exe"
$Cfg = Join-Path $StateDir "agent.json"

if ($Enroll -ne "") {
  $cli = Join-Path $InstallDir "remotecare-agent.exe"
  if (-not (Test-Path $cli)) { $cli = $Exe }
  # write the configuration only (--no-run), the scheduled task starts the real agent
  $p = Start-Process -FilePath $cli -ArgumentList @("--enroll", $Enroll, "--save", "`"$Cfg`"", "--no-run") -PassThru -WindowStyle Hidden -Wait
}
if (-not (Test-Path $Cfg)) { throw "No configuration at $Cfg - run again with -Enroll <code from the console>" }

$action = New-ScheduledTaskAction -Execute $Exe -Argument "--config `"$Cfg`" --log `"$StateDir\agent.log`""
if ($AllUsers) {
  $trigger = New-ScheduledTaskTrigger -AtLogOn
  $principal = New-ScheduledTaskPrincipal -GroupId "BUILTIN\Users" -RunLevel Highest
} else {
  $trigger = New-ScheduledTaskTrigger -AtLogOn -User "$env:USERDOMAIN\$env:USERNAME"
  $principal = New-ScheduledTaskPrincipal -UserId "$env:USERDOMAIN\$env:USERNAME" -LogonType Interactive -RunLevel Highest
}
$settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
  -ExecutionTimeLimit ([TimeSpan]::Zero) -RestartCount 999 -RestartInterval (New-TimeSpan -Minutes 1)
Register-ScheduledTask -TaskName $TaskName -Action $action -Trigger $trigger -Principal $principal `
  -Settings $settings -Force | Out-Null
Start-ScheduledTask -TaskName $TaskName
Write-Host "RemoteCare agent installed and started. Log: $StateDir\agent.log"
