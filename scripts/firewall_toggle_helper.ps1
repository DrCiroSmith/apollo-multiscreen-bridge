# firewall_toggle_helper.ps1 - Removes legacy Roam Gating / Apollo-iPad Wired blocks and ensures Apollo-Xiaomi allow rules
param([string]$State = "ConsolidateXiaomi")

$legacyPatterns = @(
    "Apollo Roam Gating*",
    "Apollo-iPad Wired*",
    "Apollo Apollo-iPad*",
    "Apollo-iPad Roam*"
)

$removed = @()
foreach ($pat in $legacyPatterns) {
    Get-NetFirewallRule -DisplayName $pat -ErrorAction SilentlyContinue | ForEach-Object {
        $dn = $_.DisplayName
        Remove-NetFirewallRule -Name $_.Name -ErrorAction SilentlyContinue
        $removed += $dn
    }
}

# Ensure universal Any-profile allow rules for Apollo-Xiaomi (48189) across Wired, Wi-Fi & Tailscale
$xiaomiRules = @(
    @{ Name = "Apollo-Xiaomi Allow TCP Inbound";  Dir = "Inbound";  Proto = "TCP"; Ports = @("48184", "48189", "48190", "48210") },
    @{ Name = "Apollo-Xiaomi Allow TCP Outbound"; Dir = "Outbound"; Proto = "TCP"; Ports = @("48184", "48189", "48190", "48210") },
    @{ Name = "Apollo-Xiaomi Allow UDP Streaming Inbound";  Dir = "Inbound";  Proto = "UDP"; Ports = @("48198-48210") },
    @{ Name = "Apollo-Xiaomi Allow UDP Streaming Outbound"; Dir = "Outbound"; Proto = "UDP"; Ports = @("48198-48210") }
)

foreach ($xr in $xiaomiRules) {
    Remove-NetFirewallRule -DisplayName $xr.Name -ErrorAction SilentlyContinue
    New-NetFirewallRule -DisplayName $xr.Name -Direction $xr.Dir -Action Allow -Protocol $xr.Proto `
        -LocalPort $xr.Ports -Profile Any -Enabled True `
        -Description "Apollo-Xiaomi streaming & WebUI access over USB-C Wired, Wi-Fi, and Tailscale" -ErrorAction SilentlyContinue | Out-Null
}

$logLine = "[$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss.fff')] [ELEVATED-FW] Consolidated firewall (State=$State; Removed=$($removed.Count): $($removed -join ', '))"
try {
    [System.IO.File]::AppendAllText("C:\ApolloProject\firewall_toggle.log", "$logLine`r`n", [System.Text.Encoding]::UTF8)
} catch {}
