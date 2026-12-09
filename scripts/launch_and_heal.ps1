# Apollo Multi-Screen Bridge - Self-Healing Process Supervisor & Link-Aware Watchdog
[CmdletBinding()]
param(
    [string]$ProfilesPath = "",
    [switch]$KillOnly = $false,
    [switch]$Heal = $false,
    [switch]$Watchdog = $false,
    [switch]$NoGui = $false
)

$ErrorActionPreference = "Stop"

if (-not $ProfilesPath) {
    $ProfilesPath = Join-Path $PSScriptRoot "..\config\profiles.json"
}
if (-not (Test-Path $ProfilesPath)) {
    $ProfilesPath = Join-Path $PSScriptRoot "..\config\profiles.sample.json"
}
if (-not (Test-Path $ProfilesPath)) {
    Write-Error "Cannot locate profiles.json or profiles.sample.json."
    exit 1
}

$rawJson = Get-Content $ProfilesPath -Raw | ConvertFrom-Json
$sunshineDir = $rawJson.general.sunshine_dir
$sunshineBin = Join-Path $sunshineDir $rawJson.general.sunshine_bin
$staggerDelay = if ($rawJson.general.stagger_delay_ms) { $rawJson.general.stagger_delay_ms } else { 1500 }

# Function: Synchronize Wired Priority, Static Direct-Cable Subnets (No Gateway/DNS), and Firewall Gating across ALL wired profiles
function Sync-WiredPriorityAndGating {
    param(
        [object]$Config,
        [switch]$Silent = $false
    )

    $wiredProfiles = @($Config.profiles | Where-Object { $_.network.enforce_wired_only -eq $true })
    if ($wiredProfiles.Count -eq 0) { return }

    $anyWiredUp = $false

    foreach ($prof in $wiredProfiles) {
        $wiredAlias = $prof.network.interface_alias
        if (-not $wiredAlias) { continue }

        $wiredNic = Get-NetAdapter -InterfaceAlias $wiredAlias -ErrorAction SilentlyContinue
        $targetIp = $prof.network.host_ip
        $prefixLen = 24
        if ($prof.network.subnet -and $prof.network.subnet -match '/(\d+)$') {
            $prefixLen = [int]$matches[1]
        }

        if ($wiredNic -and $wiredNic.Status -eq "Up" -and $targetIp) {
            $anyWiredUp = $true

            # 1. Enforce exact static IPv4 with NO Default Gateway and NO DNS
            $existingIps = @(Get-NetIPAddress -InterfaceAlias $wiredAlias -AddressFamily IPv4 -ErrorAction SilentlyContinue)
            $hasTargetIp = ($existingIps | Where-Object { $_.IPAddress -eq $targetIp -and $_.PrefixLength -eq $prefixLen }).Count -gt 0
            $hasExtraIps = ($existingIps | Where-Object { $_.IPAddress -ne $targetIp }).Count -gt 0

            if (-not $hasTargetIp -or $hasExtraIps) {
                $existingIps | ForEach-Object {
                    Remove-NetIPAddress -InterfaceAlias $wiredAlias -IPAddress $_.IPAddress -Confirm:$false -ErrorAction SilentlyContinue
                }
                Get-NetRoute -InterfaceAlias $wiredAlias -DestinationPrefix "0.0.0.0/0" -ErrorAction SilentlyContinue | Remove-NetRoute -Confirm:$false -ErrorAction SilentlyContinue
                New-NetIPAddress -InterfaceAlias $wiredAlias -IPAddress $targetIp -PrefixLength $prefixLen -ErrorAction SilentlyContinue | Out-Null
                Set-DnsClientServerAddress -InterfaceAlias $wiredAlias -ResetServerAddresses -ErrorAction SilentlyContinue
                if (-not $Silent) { Write-Host "  [+] Static direct-cable IP enforced: '$wiredAlias' -> $targetIp/$prefixLen (No Gateway, No DNS)" -ForegroundColor Green }
            } else {
                Get-NetRoute -InterfaceAlias $wiredAlias -DestinationPrefix "0.0.0.0/0" -ErrorAction SilentlyContinue | Remove-NetRoute -Confirm:$false -ErrorAction SilentlyContinue
                Set-DnsClientServerAddress -InterfaceAlias $wiredAlias -ResetServerAddresses -ErrorAction SilentlyContinue
            }

            # 2. Enforce interface & route metric
            $targetMetric = if ($prof.network.priority_metric) { $prof.network.priority_metric } else { 5 }
            $currentWired = Get-NetIPInterface -InterfaceAlias $wiredAlias -AddressFamily IPv4 -ErrorAction SilentlyContinue
            if ($currentWired -and $currentWired.InterfaceMetric -ne $targetMetric) {
                Set-NetIPInterface -InterfaceAlias $wiredAlias -InterfaceMetric $targetMetric -ErrorAction SilentlyContinue
                if (-not $Silent) { Write-Host "  [+] Direct link detected: Set '$wiredAlias' metric -> $targetMetric" -ForegroundColor Green }
            }

            $prefix = "$($targetIp.Substring(0, $targetIp.LastIndexOf('.'))).0/$prefixLen"
            $routeObj = Get-NetRoute -DestinationPrefix $prefix -InterfaceAlias $wiredAlias -ErrorAction SilentlyContinue
            if ($routeObj -and $routeObj.RouteMetric -ne 1) {
                Set-NetRoute -DestinationPrefix $prefix -InterfaceAlias $wiredAlias -RouteMetric 1 -ErrorAction SilentlyContinue
                if (-not $Silent) { Write-Host "  [+] Route metric for $prefix set to 1 on '$wiredAlias'" -ForegroundColor Green }
            }
        }

        # 3. Enforce Wired-Only Firewall Block on Wi-Fi & Tailscale (Inbound & Outbound)
        $pBase = $prof.port_base
        $tcpPorts = @("$($pBase - 5)", "$pBase", "$($pBase + 1)", "$($pBase + 21)")
        $udpPorts = @("$($pBase + 9)-$($pBase + 13)", "$($pBase + 21)")
        $ruleNameBlock = "Block $($prof.name) WiredOnly"
        $blockIfs = if ($prof.network.block_on_interfaces -and $prof.network.block_on_interfaces.Count -gt 0) { $prof.network.block_on_interfaces } else { @("Wi-Fi", "Tailscale") }

        foreach ($bIf in $blockIfs) {
            foreach ($dir in @("Inbound", "Outbound")) {
                $rTcp = "$ruleNameBlock $dir TCP on $bIf"
                if (-not (Get-NetFirewallRule -DisplayName $rTcp -ErrorAction SilentlyContinue)) {
                    New-NetFirewallRule -DisplayName $rTcp -Direction $dir -Action Block -Protocol TCP -LocalPort $tcpPorts -InterfaceAlias $bIf -Profile Any -ErrorAction SilentlyContinue | Out-Null
                }
                $rUdp = "$ruleNameBlock $dir UDP on $bIf"
                if (-not (Get-NetFirewallRule -DisplayName $rUdp -ErrorAction SilentlyContinue)) {
                    New-NetFirewallRule -DisplayName $rUdp -Direction $dir -Action Block -Protocol UDP -LocalPort $udpPorts -InterfaceAlias $bIf -Profile Any -ErrorAction SilentlyContinue | Out-Null
                }
            }
        }
    }

    $currentWifi = Get-NetIPInterface -InterfaceAlias "Wi-Fi" -AddressFamily IPv4 -ErrorAction SilentlyContinue
    if ($anyWiredUp) {
        if ($currentWifi -and $currentWifi.InterfaceMetric -ne 50) {
            Set-NetIPInterface -InterfaceAlias "Wi-Fi" -InterfaceMetric 50 -ErrorAction SilentlyContinue
            if (-not $Silent) { Write-Host "  [+] Deprioritized 'Wi-Fi' interface metric -> 50 (Routing Precedence Enforced)" -ForegroundColor Green }
        }
    } else {
        if ($currentWifi -and $currentWifi.InterfaceMetric -ne 30) {
            Set-NetIPInterface -InterfaceAlias "Wi-Fi" -InterfaceMetric 30 -ErrorAction SilentlyContinue
            if (-not $Silent) { Write-Host "  [=] Direct links unplugged: Restored 'Wi-Fi' interface metric -> 30" -ForegroundColor Cyan }
        }
    }

    Remove-NetFirewallRule -DisplayName "Apollo Roam Gating*" -ErrorAction SilentlyContinue
    Remove-NetFirewallRule -DisplayName "Apollo-iPad Wired*" -ErrorAction SilentlyContinue
}

# Watchdog Mode (Background Link State Polling)
if ($Watchdog) {
    Write-Host "[WATCHDOG] Starting background link-sensing loop for Apollo Multi-Screen Bridge..." -ForegroundColor Cyan
    $lastStateMap = @{}
    $wiredProfiles = @($rawJson.profiles | Where-Object { $_.network.enforce_wired_only -eq $true })

    while ($true) {
        $changed = $false
        foreach ($wp in $wiredProfiles) {
            $alias = $wp.network.interface_alias
            $nic = Get-NetAdapter -InterfaceAlias $alias -ErrorAction SilentlyContinue
            $currentState = if ($nic) { $nic.Status } else { "Down" }
            if ($lastStateMap[$alias] -ne $currentState) {
                Write-Host "[WATCHDOG] Adapter '$alias' link state changed: $currentState" -ForegroundColor Yellow
                $lastStateMap[$alias] = $currentState
                $changed = $true
            }
        }
        if ($changed) {
            Sync-WiredPriorityAndGating -Config $rawJson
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

# Step 2: Gracefully Terminate Existing Instances, Collapse Orphaned Virtual Displays & Flush Sockets
if (-not $NoGui) { Write-Host "`n>>> [2/4] Terminating Running Sunshine/Apollo Instances..." -ForegroundColor Yellow }
$killedCount = 0
$existingProcs = @(Get-Process -Name "sunshine" -ErrorAction SilentlyContinue)
if ($existingProcs.Count -gt 0) {
    # Attempt graceful shutdown via WebUI /api/quit (when APOLLO_WEBUI_USER/PASS are set) and CloseMainWindow so Apollo unplugs SudoVDA heads cleanly
    if ($env:APOLLO_WEBUI_USER -and $env:APOLLO_WEBUI_PASS) {
        [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12 -bor [Net.SecurityProtocolType]::Tls13
        [Net.ServicePointManager]::ServerCertificateValidationCallback = { $true }
        $authHeader = "Basic " + [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes("$($env:APOLLO_WEBUI_USER):$($env:APOLLO_WEBUI_PASS)"))
        foreach ($prof in $rawJson.profiles) {
            try {
                $req = [System.Net.HttpWebRequest]::Create("https://127.0.0.1:$($prof.webui_port)/api/quit")
                $req.Method = "POST"
                $req.Headers["Authorization"] = $authHeader
                $req.Timeout = 1000
                $req.ContentLength = 0
                $null = $req.GetResponse()
            } catch {}
        }
    }
    $existingProcs | ForEach-Object { try { $_.CloseMainWindow() | Out-Null } catch {} }

    for ($w = 0; $w -lt 6; $w++) {
        if (-not (Get-Process -Name "sunshine" -ErrorAction SilentlyContinue)) { break }
        Start-Sleep -Milliseconds 500
    }

    Get-Process -Name "sunshine" -ErrorAction SilentlyContinue | ForEach-Object {
        try {
            Stop-Process -Id $_.Id -Force -ErrorAction SilentlyContinue
        } catch {}
    }
    $killedCount = $existingProcs.Count
}
if ($killedCount -gt 0 -and (-not $NoGui)) {
    Write-Host "  [+] Terminated $killedCount existing sunshine process(es)." -ForegroundColor Green
    Start-Sleep -Milliseconds 750
} elseif (-not $NoGui) {
    Write-Host "  [=] No active sunshine processes found." -ForegroundColor Gray
}

# Collapse any orphaned SudoVDA virtual displays so restart begins strictly on internal Display 1
try {
    $ccdCode = @"
using System;
using System.Threading;
using System.Runtime.InteropServices;
public class LaunchTopologyReset {
    [DllImport("user32.dll", SetLastError = true)] public static extern IntPtr OpenDesktop(string lpszDesktop, uint dwFlags, bool fInherit, uint dwDesiredAccess);
    [DllImport("user32.dll", SetLastError = true)] public static extern bool SetThreadDesktop(IntPtr hDesktop);
    [DllImport("user32.dll", SetLastError = true)] public static extern bool CloseDesktop(IntPtr hDesktop);
    [DllImport("user32.dll", SetLastError = true)] public static extern int SetDisplayConfig(uint numPathArrayElements, IntPtr pathArray, uint numModeInfoArrayElements, IntPtr modeInfoArray, uint flags);
    public static int SwitchToInternal() {
        int result = -1;
        Thread t = new Thread(() => {
            IntPtr hDefault = OpenDesktop("Default", 0, false, 0x01FF);
            if (hDefault != IntPtr.Zero) SetThreadDesktop(hDefault);
            result = SetDisplayConfig(0, IntPtr.Zero, 0, IntPtr.Zero, 0x00000001 | 0x00000080);
            if (hDefault != IntPtr.Zero) CloseDesktop(hDefault);
        });
        t.SetApartmentState(ApartmentState.STA);
        t.Start();
        t.Join();
        return result;
    }
}
"@
    if (-not ([System.Management.Automation.PSTypeName]'LaunchTopologyReset').Type) {
        Add-Type -TypeDefinition $ccdCode -ErrorAction SilentlyContinue
    }
    $ccdRes = [LaunchTopologyReset]::SwitchToInternal()
    if (-not $NoGui -and $ccdRes -eq 0) {
        Write-Host "  [+] Collapsed orphaned virtual displays to internal Display 1 (CCD Code: 0)" -ForegroundColor Green
        Start-Sleep -Milliseconds 500
    }
} catch {}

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
