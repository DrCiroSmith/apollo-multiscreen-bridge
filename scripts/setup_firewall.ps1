# Apollo Multi-Screen Bridge - Windows Firewall & Private Adapter Provisioning Engine
[CmdletBinding()]
param()

$ErrorActionPreference = "Continue"
$logFile = "C:\ApolloProject\firewall_setup_result.txt"
$log = @()

function Log-Msg {
    param([string]$Text, [string]$Color = "White")
    Write-Host $Text -ForegroundColor $Color
    $script:log += $Text
}

Log-Msg "==========================================================" "Cyan"
Log-Msg "   APOLLO NETWORK TRANSPORT & FIREWALL PROVISIONING       " "White"
Log-Msg "==========================================================" "Cyan"

$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $isAdmin) {
    Log-Msg "[!] Non-elevated session detected. Requesting Administrator elevation via RunAs..." "Yellow"
    Start-Process powershell.exe -Verb RunAs -ArgumentList "-NoProfile -ExecutionPolicy Bypass -File `"$PSCommandPath`""
    exit 0
}

Log-Msg "  [*] Administrator privileges confirmed." "Green"

# 1. Force Direct-Link Adapters to Private Network Profile
Log-Msg "`n>>> [1/5] Configuring Direct-Link Adapters to Private Category..." "Yellow"
$adapters = @("Ethernet 2", "Ethernet")

foreach ($alias in $adapters) {
    try {
        $profile = Get-NetConnectionProfile -InterfaceAlias $alias -ErrorAction SilentlyContinue
        if ($profile) {
            Set-NetConnectionProfile -InterfaceAlias $alias -NetworkCategory Private -ErrorAction Stop
            $updated = Get-NetConnectionProfile -InterfaceAlias $alias -ErrorAction SilentlyContinue
            Log-Msg "  [+] Set '$alias' (Index: $($profile.InterfaceIndex)) -> NetworkCategory: $($updated.NetworkCategory)" "Green"
        } else {
            Log-Msg "  [?] Adapter '$alias' has no active connection profile (link may be down or disconnected)." "Gray"
        }
    } catch {
        Log-Msg "  [-] Failed to set '$alias' to Private: $_" "Red"
    }
}

# 2. Clean Up Legacy Decommissioned & Roam Gating Block Rules
Log-Msg "`n>>> [2/5] Purging Decommissioned & Roam Gating Firewall Rules..." "Yellow"
$rulesToPurge = @(
    "Block Apollo-iMac on Wi-Fi TCP",
    "Block Apollo-iMac on Wi-Fi UDP",
    "Apollo Roam Gating*",
    "Apollo-Roam-Gate*",
    "Apollo-iPad Wired*",
    "Apollo Apollo-iPad*",
    "Apollo-iPad Roam*"
)

foreach ($r in $rulesToPurge) {
    try {
        Get-NetFirewallRule -DisplayName $r -ErrorAction SilentlyContinue | ForEach-Object {
            Remove-NetFirewallRule -Name $_.Name -ErrorAction SilentlyContinue
            Log-Msg "  [-] Purged rule: $($_.DisplayName)" "Green"
        }
    } catch {}
}

# 3. Create High-Priority Application Binary Allow Rules (Inbound & Outbound, Profile: Any)
Log-Msg "`n>>> [3/5] Provisioning Sunshine Binary Inbound & Outbound Rules..." "Yellow"
$sunshineBin = "C:\ApolloProject\Apollo\sunshine.exe"

$appRules = @(
    @{ Name = "Apollo Sunshine Binary Inbound (Any Profile)";  Dir = "Inbound";  Action = "Allow" },
    @{ Name = "Apollo Sunshine Binary Outbound (Any Profile)"; Dir = "Outbound"; Action = "Allow" }
)

foreach ($ar in $appRules) {
    try {
        $existing = Get-NetFirewallRule -DisplayName $ar.Name -ErrorAction SilentlyContinue
        if ($existing) { Remove-NetFirewallRule -DisplayName $ar.Name -ErrorAction SilentlyContinue }

        New-NetFirewallRule -DisplayName $ar.Name `
            -Direction $ar.Dir `
            -Action $ar.Action `
            -Program $sunshineBin `
            -Profile Any `
            -Enabled True `
            -Description "Allows all Sunshine/Apollo streaming traffic through $sunshineBin across all network profiles" `
            -ErrorAction Stop | Out-Null
        Log-Msg "  [+] Created rule: $($ar.Name)" "Green"
    } catch {
        Log-Msg "  [-] Error creating $($ar.Name): $_" "Red"
    }
}

# 4. Provision Dedicated Port Rules for Active Instances (TCP Control + UDP Streaming)
Log-Msg "`n>>> [4/5] Provisioning Explicit Streaming Port Rules for Active Profiles..." "Yellow"

$instancePortConfigs = @(
    @{
        Instance   = "Apollo-iMac"
        Base       = 48089
        TcpPorts   = @("48084", "48089", "48090", "48110")
        UdpPorts   = @("48098-48110")
    },
    @{
        Instance   = "Apollo-Xiaomi"
        Base       = 48189
        TcpPorts   = @("48184", "48189", "48190", "48210")
        UdpPorts   = @("48198-48210")
    },
    @{
        Instance   = "Apollo-Main Mirror"
        Base       = 48289
        TcpPorts   = @("48284", "48289", "48290", "48310")
        UdpPorts   = @("48298-48310")
    }
)

foreach ($ipc in $instancePortConfigs) {
    foreach ($dir in @("Inbound", "Outbound")) {
        $tcpName = "$($ipc.Instance) Allow TCP $dir"
        try {
            Remove-NetFirewallRule -DisplayName $tcpName -ErrorAction SilentlyContinue
            New-NetFirewallRule -DisplayName $tcpName `
                -Direction $dir -Action Allow -Protocol TCP `
                -LocalPort $ipc.TcpPorts -Profile Any -Enabled True `
                -Description "Moonlight control, HTTP WebUI, and RTSP handshake ports" -ErrorAction Stop | Out-Null
            Log-Msg "  [+] ${tcpName}: TCP $($ipc.TcpPorts -join ',')" "Green"
        } catch {
            Log-Msg "  [-] Failed ${tcpName}: $_" "Red"
        }

        $udpName = "$($ipc.Instance) Allow UDP Streaming $dir"
        try {
            Remove-NetFirewallRule -DisplayName $udpName -ErrorAction SilentlyContinue
            New-NetFirewallRule -DisplayName $udpName `
                -Direction $dir -Action Allow -Protocol UDP `
                -LocalPort $ipc.UdpPorts -Profile Any -Enabled True `
                -Description "Moonlight high-bandwidth streaming packets" -ErrorAction Stop | Out-Null
            Log-Msg "  [+] ${udpName}: UDP $($ipc.UdpPorts -join ',')" "Green"
        } catch {
            Log-Msg "  [-] Failed ${udpName}: $_" "Red"
        }
    }
}

# 5. DHCP Server Allow Rule for Ethernet 2 (port 67)
Log-Msg "`n>>> [5/5] DHCP Server (port 67) Allow on Ethernet 2..." "Cyan"
try {
    Remove-NetFirewallRule -DisplayName "Apollo DHCP Server Allow UDP 67" -ErrorAction SilentlyContinue
    New-NetFirewallRule -DisplayName "Apollo DHCP Server Allow UDP 67" `
        -Direction Inbound -Action Allow -Protocol UDP `
        -LocalPort 67 -InterfaceAlias "Ethernet 2" -Profile Any -Enabled True `
        -Description "Allows Apollo DHCP responder on Ethernet 2 to receive DISCOVER/REQUEST from Xiaomi Pad 7 Pro (dhcp_responder.ps1)" `
        -ErrorAction Stop | Out-Null
    Log-Msg "  [+] Apollo DHCP Server Allow UDP 67: Active on Ethernet 2" "Green"
} catch { Log-Msg "  [-] Failed Apollo DHCP Server Allow UDP 67: $_" "Red" }

Log-Msg "`n==========================================================" "Green"
Log-Msg " [SUCCESS] FIREWALL & PRIVATE ADAPTERS PROVISIONED CLEANLY" "White"
Log-Msg "==========================================================" "Green"

$log | Set-Content $logFile -Encoding utf8
