# Apollo Multi-Screen Bridge - One-Time Elevation & Administrative Provisioner
[CmdletBinding()]
param()

$ErrorActionPreference = "Continue"

# 1. Enforce Administrator Elevation
$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $isAdmin) {
    Write-Host "[!] Elevating to Administrator..." -ForegroundColor Yellow
    Start-Process powershell.exe -Verb RunAs -ArgumentList "-NoProfile -ExecutionPolicy Bypass -File `"$PSCommandPath`""
    exit 0
}

Write-Host "==========================================================" -ForegroundColor Cyan
Write-Host "   APOLLO WORKSTATION BRIDGE: ADMINISTRATIVE PROVISIONER " -ForegroundColor White
Write-Host "==========================================================" -ForegroundColor Cyan

# 2. Execute setup_firewall.ps1 to register static and dynamic rules
Write-Host "`n>>> [1/4] Provisioning Windows Firewall Rules & Profiles..." -ForegroundColor Yellow
$firewallScript = "C:\ApolloProject\setup_firewall.ps1"
if (Test-Path $firewallScript) {
    & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $firewallScript
} else {
    Write-Warning "Cannot find $firewallScript"
}

# 3. Register Elevated Windows Scheduled Task: ApolloWorkstationBridge
Write-Host "`n>>> [2/4] Registering Elevated Scheduled Task (ApolloWorkstationBridge)..." -ForegroundColor Yellow
$taskName = "ApolloWorkstationBridge"
$taskUser = [System.Security.Principal.WindowsIdentity]::GetCurrent().Name

# Use wscript.exe calling start_apollo_hidden.vbs for true ShowWindow = 0 headless launch
$vbsPath = "C:\ApolloProject\start_apollo_hidden.vbs"
$action = New-ScheduledTaskAction -Execute "wscript.exe" -Argument "`"$vbsPath`"" -WorkingDirectory "C:\ApolloProject"

$trigger = New-ScheduledTaskTrigger -AtLogOn -User $taskUser
$principal = New-ScheduledTaskPrincipal -UserId $taskUser -RunLevel Highest -LogonType Interactive
$settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -ExecutionTimeLimit (New-TimeSpan -Hours 0) -Priority 4

try {
    Unregister-ScheduledTask -TaskName $taskName -Confirm:$false -ErrorAction SilentlyContinue
    Register-ScheduledTask -TaskName $taskName -Action $action -Trigger $trigger -Principal $principal -Settings $settings -Description "Launches Apollo Multi-Screen Bridge headless in Session 1 with Highest Admin Privileges" -Force | Out-Null
    Write-Host "  [+] Scheduled Task '$taskName' registered successfully (RunLevel Highest, Interactive Session 1)." -ForegroundColor Green
} catch {
    Write-Warning "  [-] Failed to register Scheduled Task: $_"
}

# 4. Migrate old non-elevated Startup Shortcut to backups
Write-Host "`n>>> [3/4] Migrating Non-Elevated Startup Shortcut..." -ForegroundColor Yellow
$startupLnk = "$env:APPDATA\Microsoft\Windows\Start Menu\Programs\Startup\Start Apollo Instances.lnk"
$backupDir = "C:\ApolloProject\backups"
if (-not (Test-Path $backupDir)) { New-Item -ItemType Directory -Path $backupDir -Force | Out-Null }

if (Test-Path $startupLnk) {
    Move-Item -Path $startupLnk -Destination "$backupDir\Start Apollo Instances.lnk.bak" -Force -ErrorAction SilentlyContinue
    Write-Host "  [+] Moved Startup shortcut to backups to prevent double-launching at logon." -ForegroundColor Green
} else {
    Write-Host "  [=] Old Startup shortcut already removed or relocated." -ForegroundColor Gray
}

# 5. Restart apollo_display_watcher.ps1 Elevated Immediately
Write-Host "`n>>> [4/4] Restarting Apollo Dynamic Display Topology Watchdog (Elevated)..." -ForegroundColor Yellow

# Kill existing watcher
Get-CimInstance Win32_Process | Where-Object { $_.CommandLine -like "*apollo_display_watcher.ps1*" } | ForEach-Object {
    try { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue } catch {}
}
Start-Sleep -Milliseconds 600

# Spawn watcher under this elevated administrative context
$watcherCmd = "powershell.exe -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File C:\ApolloProject\apollo_display_watcher.ps1"
$startup = New-CimInstance -ClassName Win32_ProcessStartup -Property @{ ShowWindow = [uint16]0 } -ClientOnly
$watcherRes = Invoke-CimMethod -ClassName Win32_Process -MethodName Create -Arguments @{
    CommandLine               = $watcherCmd
    CurrentDirectory          = "C:\ApolloProject"
    ProcessStartupInformation = $startup
}

if ($watcherRes.ReturnValue -eq 0) {
    Write-Host "  [+] Apollo Dynamic Display Topology Watchdog spawned with Admin Privileges (PID: $($watcherRes.ProcessId))." -ForegroundColor Green
} else {
    Write-Warning "  [-] Failed to spawn watcher: Return code $($watcherRes.ReturnValue)"
}

# 6. Execute NIC and IP Routing Low-Latency Tuning
Write-Host "
>>> [5/5] Applying Low-Latency NIC & Kernel IP Forwarding Configuration..." -ForegroundColor Yellow
$nicTuneScript = "C:\ApolloProject\tune_nic_low_latency.ps1"
if (Test-Path $nicTuneScript) {
    & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $nicTuneScript
} else {
    Write-Warning "Cannot find $nicTuneScript"
}

Write-Host "
==========================================================" -ForegroundColor Green
Write-Host " [SUCCESS] ADMINISTRATIVE BRIDGE PROVISIONING COMPLETE!   " -ForegroundColor White
Write-Host "==========================================================" -ForegroundColor Green
Start-Sleep -Seconds 3
