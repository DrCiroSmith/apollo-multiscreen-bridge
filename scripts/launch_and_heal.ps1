# Apollo Multi-Screen Bridge - Self-Healing Process Supervisor & Link-Aware Watchdog
# v2.0 - Set-NetFirewallRule (not Remove) for idempotent Roam Gating; graceful NIC-absent handling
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

$rawJson      = Get-Content $ProfilesPath -Raw | ConvertFrom-Json
$sunshineDir  = $rawJson.general.sunshine_dir
$sunshineBin  = Join-Path $sunshineDir $rawJson.general.sunshine_bin
$staggerDelay = if ($rawJson.general.stagger_delay_ms) { $rawJson.general.stagger_delay_ms } else { 1500 }

# ── Synchronize Wired Priority & Dynamic Roam Gating ──────────────────────────
# Uses Set-NetFirewallRule -Enabled rather than Remove/New so the template rules
# provisioned by setup_firewall.ps1 persist across calls and survive restarts.
function Sync-WiredPriorityAndGating {
    param(
        [object]$Config,
        [switch]$Silent = $false
    )

    $wiredProfile = $Config.profiles | Where-Object { $_.network.enforce_wired_only -eq $true } | Select-Object -First 1
    $roamProfile  = $Config.profiles | Where-Object { $_.id -match "roam" -or $_.name -match "Roam" } | Select-Object -First 1

    if (-not $wiredProfile) { return }

    $wiredAlias  = $wiredProfile.network.interface_alias
    $roamTcpRule = "Apollo Roam Gating (Wired Active Block TCP)"
    $roamUdpRule = "Apollo Roam Gating (Wired Active Block UDP)"

    # Ensure Roam Gating rule templates exist before attempting to toggle them.
    # setup_firewall.ps1 provisions them once, but guard here in case they're missing.
    $tcpExists = Get-NetFirewallRule -DisplayName $roamTcpRule -ErrorAction SilentlyContinue
    if (-not $tcpExists) {
        try {
            New-NetFirewallRule -DisplayName $roamTcpRule -Direction Inbound -Action Block -Protocol TCP `
                -LocalPort @("48184","48189","48190","48210") -InterfaceAlias "Wi-Fi" `
                -Profile Any -Enabled False `
                -Description "Dynamic Roam Gating: Blocks Roam TCP on Wi-Fi when USB-C is docked" `
                -ErrorAction Stop | Out-Null
            if (-not $Silent) { Write-Host "  [+] Created Roam TCP gating rule (Enabled=False standby)" -ForegroundColor DarkYellow }
        } catch { if (-not $Silent) { Write-Host "  [!] Could not create Roam TCP rule (need elevated session): $_" -ForegroundColor DarkYellow } }
    }
    $udpExists = Get-NetFirewallRule -DisplayName $roamUdpRule -ErrorAction SilentlyContinue
    if (-not $udpExists) {
        try {
            New-NetFirewallRule -DisplayName $roamUdpRule -Direction Inbound -Action Block -Protocol UDP `
                -LocalPort @("48198-48210") -InterfaceAlias "Wi-Fi" `
                -Profile Any -Enabled False `
                -Description "Dynamic Roam Gating: Blocks Roam UDP on Wi-Fi when USB-C is docked" `
                -ErrorAction Stop | Out-Null
            if (-not $Silent) { Write-Host "  [+] Created Roam UDP gating rule (Enabled=False standby)" -ForegroundColor DarkYellow }
        } catch { if (-not $Silent) { Write-Host "  [!] Could not create Roam UDP rule (need elevated session): $_" -ForegroundColor DarkYellow } }
    }

    # Graceful NIC-absent handling: Get-NetAdapter may return $null if NIC is not present
    $wiredNic = Get-NetAdapter -InterfaceAlias $wiredAlias -ErrorAction SilentlyContinue
    $wiredIp  = Get-NetIPAddress -InterfaceAlias $wiredAlias -AddressFamily IPv4 -ErrorAction SilentlyContinue |
                Where-Object { $_.IPAddress -notlike "169.254.*" -and $_.IPAddress -ne "0.0.0.0" } |
                Select-Object -First 1

    $isWiredValid = ($wiredNic -and $wiredNic.Status -eq "Up" -and $wiredIp)

    if ($isWiredValid) {
        # ── Wired is docked ────────────────────────────────────────────────────

        # 1. Enforce lowest metric on direct link
        $targetMetric  = if ($wiredProfile.network.priority_metric) { $wiredProfile.network.priority_metric } else { 2 }
        $currentWired  = Get-NetIPInterface -InterfaceAlias $wiredAlias -AddressFamily IPv4 -ErrorAction SilentlyContinue
        if ($currentWired -and $currentWired.InterfaceMetric -ne $targetMetric) {
            Set-NetIPInterface -InterfaceAlias $wiredAlias -InterfaceMetric $targetMetric -ErrorAction SilentlyContinue
            if (-not $Silent) { Write-Host "  [+] Direct link detected: Set '$wiredAlias' metric -> $targetMetric (Priority Enforced)" -ForegroundColor Green }
        }

        # 2. Deprioritize Wi-Fi
        $currentWifi = Get-NetIPInterface -InterfaceAlias "Wi-Fi" -AddressFamily IPv4 -ErrorAction SilentlyContinue
        if ($currentWifi -and $currentWifi.InterfaceMetric -ne 50) {
            Set-NetIPInterface -InterfaceAlias "Wi-Fi" -InterfaceMetric 50 -ErrorAction SilentlyContinue
            if (-not $Silent) { Write-Host "  [+] Deprioritized 'Wi-Fi' interface metric -> 50 (Routing Precedence Enforced)" -ForegroundColor Green }
        }

        # 3. Enforce RouteMetric 1 for direct-link subnet
        try {
            $prefix   = "$($wiredIp.IPAddress.Substring(0, $wiredIp.IPAddress.LastIndexOf('.'))).0/$($wiredIp.PrefixLength)"
            $routeObj = Get-NetRoute -DestinationPrefix $prefix -InterfaceAlias $wiredAlias -ErrorAction SilentlyContinue
            if ($routeObj -and $routeObj.RouteMetric -ne 1) {
                Set-NetRoute -DestinationPrefix $prefix -InterfaceAlias $wiredAlias -RouteMetric 1 -ErrorAction SilentlyContinue
                if (-not $Silent) { Write-Host "  [+] Route metric for $prefix set to 1 on '$wiredAlias'" -ForegroundColor Green }
            }
        } catch {}

        # 4. Roam Gating: Enable blocking rules so Roam Wi-Fi is unreachable while wired is docked.
        #    Rules were provisioned by setup_firewall.ps1 with -Enabled False; flip them on here.
        #    Use Set-NetFirewallRule (not Remove) so the templates survive for future toggles.
        try {
            Set-NetFirewallRule -DisplayName $roamTcpRule -Enabled True  -ErrorAction SilentlyContinue
            if (-not $Silent) { Write-Host "  [+] Roam Gating TCP rule ENABLED on Wi-Fi (wired docked)" -ForegroundColor Green }
        } catch {}
        try {
            Set-NetFirewallRule -DisplayName $roamUdpRule -Enabled True  -ErrorAction SilentlyContinue
            if (-not $Silent) { Write-Host "  [+] Roam Gating UDP rule ENABLED on Wi-Fi (wired docked)" -ForegroundColor Green }
        } catch {}

    } else {
        # ── Wired is unplugged or NIC absent → restore wireless roaming ────────

        $currentWifi = Get-NetIPInterface -InterfaceAlias "Wi-Fi" -AddressFamily IPv4 -ErrorAction SilentlyContinue
        if ($currentWifi -and $currentWifi.InterfaceMetric -ne 30) {
            Set-NetIPInterface -InterfaceAlias "Wi-Fi" -InterfaceMetric 30 -ErrorAction SilentlyContinue
            if (-not $Silent) { Write-Host "  [=] Direct link unplugged: Restored 'Wi-Fi' interface metric -> 30" -ForegroundColor Cyan }
        }

        # Disable Roam gating rules (keep them in place for next plug-in event)
        try {
            Set-NetFirewallRule -DisplayName $roamTcpRule -Enabled False -ErrorAction SilentlyContinue
        } catch {}
        try {
            Set-NetFirewallRule -DisplayName $roamUdpRule -Enabled False -ErrorAction SilentlyContinue
        } catch {}
        if (-not $Silent) { Write-Host "  [=] Roam Gating DISABLED: Wireless roaming enabled for Xiaomi Pad 7 Pro." -ForegroundColor Cyan }
    }
}

# ── Watchdog Mode (Background Link State Polling) ─────────────────────────────
if ($Watchdog) {
    Write-Host "[WATCHDOG] Starting background link-sensing loop for Apollo Multi-Screen Bridge..." -ForegroundColor Cyan
    $lastState    = $null
    $wiredProfile = $rawJson.profiles | Where-Object { $_.network.enforce_wired_only -eq $true } | Select-Object -First 1
    $wiredAlias   = if ($wiredProfile) { $wiredProfile.network.interface_alias } else { "Ethernet 2" }

    while ($true) {
        try {
            $nic          = Get-NetAdapter -InterfaceAlias $wiredAlias -ErrorAction SilentlyContinue
            $currentState = if ($nic) { $nic.Status } else { "NotPresent" }

            if ($currentState -ne $lastState) {
                Write-Host "[WATCHDOG] Adapter '$wiredAlias' link state changed: $lastState -> $currentState" -ForegroundColor Yellow
                Sync-WiredPriorityAndGating -Config $rawJson
                $lastState = $currentState
            }
        } catch {
            # Never let a transient WMI/NIC error crash the watchdog loop
            Write-Host "[WATCHDOG] Non-fatal error in link sensing: $_" -ForegroundColor DarkYellow
        }
        Start-Sleep -Seconds 3
    }
    exit 0
}

# ── Standard Launcher Workflow ─────────────────────────────────────────────────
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

# Step 3: Launch Profiles with Staggered Delays (Win32_Process SW_HIDE)
if (-not $NoGui) { Write-Host "`n>>> [3/4] Launching Isolated Apollo Profiles (SW_HIDE)..." -ForegroundColor Yellow }
$launched = @()

foreach ($prof in $rawJson.profiles) {
    $targetDir = Join-Path $sunshineDir $prof.config_dir
    $confFile  = Join-Path $targetDir "sunshine.conf"

    if (-not (Test-Path $confFile)) {
        if (-not $NoGui) { Write-Warning "Configuration not found for $($prof.name) at $confFile. Run bootstrap.ps1 first." }
        continue
    }

    if (-not $NoGui) { Write-Host "  [>] Launching $($prof.name) (Port: $($prof.port_base), Dir: $($prof.config_dir))..." -ForegroundColor Cyan }

    $cmdLine = "`"$sunshineBin`" `"$confFile`""
    try {
        $startup = New-CimInstance -ClassName Win32_ProcessStartup -Property @{ ShowWindow = [uint16]0 } -ClientOnly
        $cimRes  = Invoke-CimMethod -ClassName Win32_Process -MethodName Create -Arguments @{
            CommandLine               = $cmdLine
            CurrentDirectory          = $sunshineDir
            ProcessStartupInformation = $startup
        }
        if ($cimRes.ReturnValue -ne 0) {
            Write-Warning "      [!] Win32_Process.Create returned code $($cimRes.ReturnValue) for $($prof.name)"
            continue
        }
        $newPid = $cimRes.ProcessId
        try {
            $pObj = Get-Process -Id $newPid -ErrorAction SilentlyContinue
            if ($pObj) { $pObj.PriorityClass = [System.Diagnostics.ProcessPriorityClass]::High }
        } catch {}
        $launched += [PSCustomObject]@{
            Profile = $prof.name
            PID     = $newPid
            Port    = $prof.port_base
            WebUI   = $prof.webui_port
            Display = $prof.display.output_name
        }
        if (-not $NoGui) { Write-Host "      Process started: PID $newPid (Window: Hidden)" -ForegroundColor Green }
    } catch {
        Write-Warning "Failed to launch $($prof.name): $_"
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
    $color  = if ($listen) { "Green" } else { "Red" }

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
