# firewall_toggle_helper.ps1 - Toggles Apollo Roam Gating rules elevated while keeping Wired Wi-Fi Block PERMANENTLY Enabled
param([string]$State)

$stateFile = "C:\ApolloProject\firewall_desired_state.txt"
if (-not $State -and (Test-Path $stateFile)) {
    $State = (Get-Content $stateFile -Raw).Trim()
}

$roamTcp = "Apollo Roam Gating (Wired Active Block TCP)"
$roamUdp = "Apollo Roam Gating (Wired Active Block UDP)"
$wiredTcp = "Apollo-iPad Wired Block on Wi-Fi TCP"
$wiredUdp = "Apollo-iPad Wired Block on Wi-Fi UDP"

# CRITICAL SECURITY GUARDRAIL:
# Apollo-iPad Wired Block on Wi-Fi (TCP & UDP) MUST ALWAYS STAY Enabled = True!
# Even when the USB-C cable is unplugged, Apollo-iPad Wired (47989/47984) must NEVER be exposed
# or discoverable over Wi-Fi (192.168.1.102). Artemis must ONLY see it via direct wire (192.168.3.1).
# Wireless streaming belongs exclusively to Apollo-iPad Roam (config3, 48189/48184).
Set-NetFirewallRule -DisplayName $wiredTcp -Enabled True -ErrorAction SilentlyContinue
Set-NetFirewallRule -DisplayName $wiredUdp -Enabled True -ErrorAction SilentlyContinue

if ($State -eq "WiredActive") {
    # When USB-C wired connection is active: gate Roam instance off Wi-Fi
    Set-NetFirewallRule -DisplayName $roamTcp -Enabled True -ErrorAction SilentlyContinue
    Set-NetFirewallRule -DisplayName $roamUdp -Enabled True -ErrorAction SilentlyContinue
    "[$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss.fff')] [ELEVATED-FW] Roam Gating ENABLED (WiredActive; Wired Block on Wi-Fi locked True)" | Out-File "C:\ApolloProject\firewall_toggle.log" -Append -Encoding UTF8
} elseif ($State -eq "WiredInactive") {
    # When USB-C wired connection is unplugged: release Roam Gating so tablet roams seamlessly on Wi-Fi
    Set-NetFirewallRule -DisplayName $roamTcp -Enabled False -ErrorAction SilentlyContinue
    Set-NetFirewallRule -DisplayName $roamUdp -Enabled False -ErrorAction SilentlyContinue
    "[$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss.fff')] [ELEVATED-FW] Roam Gating DISABLED (WiredInactive; Wired Block on Wi-Fi locked True)" | Out-File "C:\ApolloProject\firewall_toggle.log" -Append -Encoding UTF8
}