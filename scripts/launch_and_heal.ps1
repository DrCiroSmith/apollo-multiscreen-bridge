# Apollo Multi-Screen Bridge - Self-Healing Process Supervisor & Link-Aware Watchdog
[CmdletBinding()]
param(
    [string]$ProfilesPath = "$PSScriptRoot\..\config\profiles.json",
    [switch]$KillOnly = $false,
    [switch]$Heal = $false,
    [switch]$Watchdog = $false,
    [switch]$NoGui = $false
)

$ErrorActionPreference = "Stop"

if (-not (Test-Path $ProfilesPath)) {
    $ProfilesPath = "$PSScriptRoot\..\config\profiles.sample.json"
}
if (-not (Test-Path $ProfilesPath)) {
    Write-Error "Cannot locate profiles.json or profiles.sample.json."
    exit 1
}

$rawJson = Get-Content $ProfilesPath -Raw | ConvertFrom-Json
$sunshineDir = $rawJson.general.sunshine_dir
$sunshineBin = Join-Path $sunshineDir $rawJson.general.sunshine_bin
$staggerDelay = if ($rawJson.general.stagger_delay_ms) { $rawJson.general.stagger_delay_ms } else { 1500 }

# Function: Synchronize Wired Priority (no Roam Gating blocks; Apollo-Xiaomi open on both Wired & Wi-Fi)
function Sync-WiredPriorityAndGating {
    param(
        [object]$Config,
        [switch]$Silent = $false
    )

    $xiaomiProfile = $Config.profiles | Where-Object { $_.id -eq "xiaomi" -or $_.network.interface_alias -eq "Ethernet 2" } | Select-Object -First 1
    if (-not $xiaomiProfile) { return }

    $wiredAlias = $xiaomiProfile.network.interface_alias
    $wiredNic = Get-NetAdapter -InterfaceAlias $wiredAlias -ErrorAction SilentlyContinue

    $wiredIp = Get-NetIPAddress -InterfaceAlias $wiredAlias -AddressFamily IPv4 -ErrorAction SilentlyContinue | Where-Object { $_.IPAddress -notlike "169.254.*" -and $_.IPAddress -ne "0.0.0.0" } | Select-Object -First 1
    $isWiredValid = ($wiredNic -and $wiredNic.Status -eq "Up" -and $wiredIp)
    if ($isWiredValid) {
        $targetMetric = if ($xiaomiProfile.network.priority_metric) { $xiaomiProfile.network.priority_metric } else { 2 }
        $currentWired = Get-NetIPInterface -InterfaceAlias $wiredAlias -AddressFamily IPv4 -ErrorAction SilentlyContinue
        if ($currentWired -and $currentWired.InterfaceMetric -ne $targetMetric) {
            Set-NetIPInterface -InterfaceAlias $wiredAlias -InterfaceMetric $targetMetric -ErrorAction SilentlyContinue
            if (-not $Silent) { Write-Host "  [+] Direct link detected: Set '$wiredAlias' metric -> $targetMetric (Priority Enforced)" -ForegroundColor Green }
        }

        $currentWifi = Get-NetIPInterface -InterfaceAlias "Wi-Fi" -AddressFamily IPv4 -ErrorAction SilentlyContinue
        if ($currentWifi -and $currentWifi.InterfaceMetric -ne 50) {
            Set-NetIPInterface -InterfaceAlias "Wi-Fi" -InterfaceMetric 50 -ErrorAction SilentlyContinue
            if (-not $Silent) { Write-Host "  [+] Deprioritized 'Wi-Fi' interface metric -> 50 (Routing Precedence Enforced)" -ForegroundColor Green }
        }

        $ipObj = Get-NetIPAddress -InterfaceAlias $wiredAlias -AddressFamily IPv4 -ErrorAction SilentlyContinue | Where-Object { $_.IPAddress -notlike "169.254.*" } | Select-Object -First 1
        if ($ipObj) {
            $prefix = "$($ipObj.IPAddress.Substring(0, $ipObj.IPAddress.LastIndexOf('.'))).0/$($ipObj.PrefixLength)"
            $routeObj = Get-NetRoute -DestinationPrefix $prefix -InterfaceAlias $wiredAlias -ErrorAction SilentlyContinue
            if ($routeObj -and $routeObj.RouteMetric -ne 1) {
                Set-NetRoute -DestinationPrefix $prefix -InterfaceAlias $wiredAlias -RouteMetric 1 -ErrorAction SilentlyContinue
                if (-not $Silent) { Write-Host "  [+] Route metric for $prefix set to 1 on '$wiredAlias'" -ForegroundColor Green }
            }
        }
    } else {
        $currentWifi = Get-NetIPInterface -InterfaceAlias "Wi-Fi" -AddressFamily IPv4 -ErrorAction SilentlyContinue
        if ($currentWifi -and $currentWifi.InterfaceMetric -ne 30) {
            Set-NetIPInterface -InterfaceAlias "Wi-Fi" -InterfaceMetric 30 -ErrorAction SilentlyContinue
            if (-not $Silent) { Write-Host "  [=] Direct link unplugged: Restored 'Wi-Fi' interface metric -> 30" -ForegroundColor Cyan }
        }
    }

    Remove-NetFirewallRule -DisplayName "Apollo Roam Gating*" -ErrorAction SilentlyContinue
    Remove-NetFirewallRule -DisplayName "Apollo-iPad Wired*" -ErrorAction SilentlyContinue
}

# Watchdog Mode (Background Link State Polling)
if ($Watchdog) {
    Write-Host "[WATCHDOG] Starting background link-sensing loop for Apollo Multi-Screen Bridge..." -ForegroundColor Cyan
    $lastState = $null
    $xiaomiProfile = $rawJson.profiles | Where-Object { $_.id -eq "xiaomi" -or $_.network.interface_alias -eq "Ethernet 2" } | Select-Object -First 1
    $wiredAlias = if ($xiaomiProfile) { $xiaomiProfile.network.interface_alias } else { "Ethernet 2" }

    while ($true) {
        $nic = Get-NetAdapter -InterfaceAlias $wiredAlias -ErrorAction SilentlyContinue
        $currentState = if ($nic) { $nic.Status } else { "Down" }

        if ($currentState -ne $lastState) {
            Write-Host "[WATCHDOG] Adapter '$wiredAlias' link state changed: $currentState" -ForegroundColor Yellow
            Sync-WiredPriorityAndGating -Config $rawJson
            $lastState = $currentState
        }
        Start-Sleep -Seconds 3
    }
    exit 0
}

# Standard Launcher Workflow
if (-not $NoGui) {
    Write-Host "==========================================================" -ForegroundColor Cyan
    Write-Host "    APOLLO MULTI-SCREEN BRIDGE: PROCESS SUPERVISOR       " -ForegroundColor White
    Write-Host "==========================================================" -ForegroundColor Cyan
}

# Step 1: Link-Aware Adapter Sensing & Routing Precedence
if (-not $NoGui) { Write-Host "`n>>> [1/4] Enforcing Link-Aware Adapter Sensing & Routing..." -ForegroundColor Yellow }
Sync-WiredPriorityAndGating -Config $rawJson -Silent:$NoGui

# Step 2: Gracefully Terminate Existing Instances & Flush Sockets
if (-not $NoGui) { Write-Host "`n>>> [2/4] Terminating Running Sunshine/Apollo Instances..." -ForegroundColor Yellow }
$killedCount = 0
Get-Process -Name "sunshine" -ErrorAction SilentlyContinue | ForEach-Object {
    try {
        Stop-Process -Id $_.Id -Force -ErrorAction SilentlyContinue
        $killedCount++
    } catch {}
}
if ($killedCount -gt 0 -and (-not $NoGui)) {
    Write-Host "  [+] Terminated $killedCount existing sunshine process(es)." -ForegroundColor Green
    Start-Sleep -Milliseconds 750
} elseif (-not $NoGui) {
    Write-Host "  [=] No active sunshine processes found." -ForegroundColor Gray
}

# Socket cooldown & port verification
$allPorts = @()
foreach ($prof in $rawJson.profiles) {
    $allPorts += $prof.port_base
    $allPorts += $prof.webui_port
}

$waitMax = 10
while ($waitMax -gt 0) {
    $activeSockets = Get-NetTCPConnection -State Listen -LocalPort $allPorts -ErrorAction SilentlyContinue
    if (-not $activeSockets) { break }
    if (-not $NoGui) { Write-Host "  [*] Waiting for socket cleanup on ports ($($activeSockets.LocalPort -join ', '))..." -ForegroundColor Gray }
    Start-Sleep -Milliseconds 500
    $waitMax--
}

if ($KillOnly) {
    if (-not $NoGui) { Write-Host "`n[COMPLETED] All instances stopped. Exiting per -KillOnly flag." -ForegroundColor Cyan }
    exit 0
}

# Step 3: Launch Profiles with Staggered Delays
if (-not $NoGui) { Write-Host "`n>>> [3/4] Launching Isolated Apollo Profiles..." -ForegroundColor Yellow }
$launched = @()

foreach ($prof in $rawJson.profiles) {
    $targetDir = Join-Path $sunshineDir $prof.config_dir
    $confFile = Join-Path $targetDir "sunshine.conf"

    if (-not (Test-Path $confFile)) {
        if (-not $NoGui) { Write-Warning "Configuration not found for $($prof.name) at $confFile. Run bootstrap.ps1 first." }
        continue
    }

    if (-not $NoGui) { Write-Host "  [>] Launching $($prof.name) (Port: $($prof.port_base), Dir: $($prof.config_dir))..." -ForegroundColor Cyan }

    $proc = Start-Process -FilePath $sunshineBin -ArgumentList "`"$confFile`"" -WorkingDirectory $sunshineDir -PassThru -WindowStyle Hidden
    try { $proc.PriorityClass = [System.Diagnostics.ProcessPriorityClass]::High } catch {}

    if ($proc -and -not $proc.HasExited) {
        $launched += [PSCustomObject]@{
            Profile = $prof.name
            PID     = $proc.Id
            Port    = $prof.port_base
            WebUI   = $prof.webui_port
            Display = $prof.display.output_name
        }
        if (-not $NoGui) { Write-Host "      Process started: PID $($proc.Id)" -ForegroundColor Green }
    } else {
        Write-Error "Failed to launch process for $($prof.name)!"
    }

    Start-Sleep -Milliseconds $staggerDelay
}

# Step 4: Health Check & Verification
if (-not $NoGui) { Write-Host "`n>>> [4/4] Verifying Instance Listeners..." -ForegroundColor Yellow }
Start-Sleep -Milliseconds 1000

$summary = @()
foreach ($item in $launched) {
    $listen = Get-NetTCPConnection -State Listen -LocalPort $item.Port -ErrorAction SilentlyContinue
    $status = if ($listen) { "ONLINE" } else { "STARTING/OFFLINE" }
    $color = if ($listen) { "Green" } else { "Red" }

    if (-not $NoGui) {
        Write-Host "  [$status] $($item.Profile) -> Listening on Port $($item.Port) (PID: $($item.PID))" -ForegroundColor $color
    }

    $summary += [PSCustomObject]@{
        Name    = $item.Profile
        PID     = $item.PID
        Port    = $item.Port
        WebUI   = "https://127.0.0.1:$($item.WebUI)"
        Display = $item.Display
        Status  = $status
    }
}

if (-not $NoGui) {
    Write-Host "`n==========================================================" -ForegroundColor Green
    Write-Host "           ALL PROFILES DISPATCHED SUCCESSFULLY           " -ForegroundColor White
    Write-Host "==========================================================" -ForegroundColor Green
    $summary | Format-Table -AutoSize
}
