# firewall_toggle_helper.ps1 - Toggles Apollo Roam Gating rules elevated while keeping Wired Wi-Fi Block PERMANENTLY Enabled
param([string]$State)

$stateFile = "C:\ApolloProject\firewall_desired_state.txt"
if (-not $State -and (Test-Path $stateFile)) {
    try {
        $State = (Get-Content $stateFile -Raw).Trim()
    } catch {}
}

$roamTcp = "Apollo Roam Gating (Wired Active Block TCP)"
$roamUdp = "Apollo Roam Gating (Wired Active Block UDP)"
$wiredTcp = "Apollo-iPad Wired Block on Wi-Fi TCP"
$wiredUdp = "Apollo-iPad Wired Block on Wi-Fi UDP"

# CRITICAL SECURITY GUARDRAIL:
# Apollo-iPad Wired Block on Wi-Fi (TCP & UDP) MUST ALWAYS STAY Enabled = True!
try { Set-NetFirewallRule -DisplayName $wiredTcp -Enabled True -ErrorAction SilentlyContinue } catch {}
try { Set-NetFirewallRule -DisplayName $wiredUdp -Enabled True -ErrorAction SilentlyContinue } catch {}

$logLine = ""
if ($State -eq "WiredActive") {
    try { Set-NetFirewallRule -DisplayName $roamTcp -Enabled True -ErrorAction SilentlyContinue } catch {}
    try { Set-NetFirewallRule -DisplayName $roamUdp -Enabled True -ErrorAction SilentlyContinue } catch {}
    $logLine = "[$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss.fff')] [ELEVATED-FW] Roam Gating ENABLED (WiredActive; Wired Block on Wi-Fi locked True)"
} elseif ($State -eq "WiredInactive") {
    try { Set-NetFirewallRule -DisplayName $roamTcp -Enabled False -ErrorAction SilentlyContinue } catch {}
    try { Set-NetFirewallRule -DisplayName $roamUdp -Enabled False -ErrorAction SilentlyContinue } catch {}
    $logLine = "[$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss.fff')] [ELEVATED-FW] Roam Gating DISABLED (WiredInactive; Wired Block on Wi-Fi locked True)"
}

if ($logLine) {
    try {
        [System.IO.File]::AppendAllText("C:\ApolloProject\firewall_toggle.log", "$logLine`r`n", [System.Text.Encoding]::UTF8)
    } catch {}
}