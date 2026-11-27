$log = "C:\ApolloProject\nic_tune_log.txt"
"$(Get-Date) - Starting Low-Latency NIC & NAT Tuning..." | Out-File $log -Encoding UTF8

# 1. Enable IPv4 Forwarding in Registry & Interfaces
try {
    Set-ItemProperty -Path "HKLM:\SYSTEM\CurrentControlSet\Services\Tcpip\Parameters" -Name "IPEnableRouter" -Value 1 -Type DWord -Force
    Set-NetIPInterface -InterfaceAlias "Ethernet 2" -Forwarding Enabled -ErrorAction SilentlyContinue
    Set-NetIPInterface -InterfaceAlias "Wi-Fi" -Forwarding Enabled -ErrorAction SilentlyContinue
    Set-NetConnectionProfile -InterfaceAlias "Ethernet 2" -NetworkCategory Private -ErrorAction SilentlyContinue
    "IPEnableRouter=1, Forwarding=Enabled, NetworkCategory=Private applied." | Out-File $log -Append -Encoding UTF8
} catch {
    "Error in IP Forwarding: $_" | Out-File $log -Append -Encoding UTF8
}

# 2. Tune Realtek USB 5GbE (Ethernet 2) Buffers & URBs to MAX
$props = @(
    @{ Name="Receive Buffers"; Val="256" },
    @{ Name="Transmit Buffers"; Val="256" },
    @{ Name="Receive URBs"; Val="64" },
    @{ Name="Transmit URBs"; Val="64" },
    @{ Name="Recv Segment Coalescing (IPv4)"; Val="Disabled" },
    @{ Name="Recv Segment Coalescing (IPv6)"; Val="Disabled" }
)

foreach ($p in $props) {
    try {
        Set-NetAdapterAdvancedProperty -Name "Ethernet 2" -DisplayName $p.Name -DisplayValue $p.Val -ErrorAction Stop
        "Ethernet 2: Set '$($p.Name)' to '$($p.Val)' -> OK" | Out-File $log -Append -Encoding UTF8
    } catch {
        "Ethernet 2: Failed '$($p.Name)': $_" | Out-File $log -Append -Encoding UTF8
    }
}

# 3. Disable Energy Efficient Ethernet & Green Ethernet if present in driver registry
try {
    $guid = (Get-NetAdapter -Name "Ethernet 2").InterfaceGuid
    Get-ChildItem "HKLM:\SYSTEM\CurrentControlSet\Control\Class\{4d36e972-e325-11ce-bfc1-08002be10318}" -ErrorAction SilentlyContinue | ForEach-Object {
        $sub = $_.PSPath
        $p = Get-ItemProperty $sub -ErrorAction SilentlyContinue
        if ($p.NetCfgInstanceId -eq $guid) {
            # Disable EEE, GreenEthernet, GigaLite, PowerSavingMode
            Set-ItemProperty -Path $sub -Name "EEE" -Value "0" -ErrorAction SilentlyContinue
            Set-ItemProperty -Path $sub -Name "GreenEthernet" -Value "0" -ErrorAction SilentlyContinue
            Set-ItemProperty -Path $sub -Name "GigaLite" -Value "0" -ErrorAction SilentlyContinue
            Set-ItemProperty -Path $sub -Name "PowerSavingMode" -Value "0" -ErrorAction SilentlyContinue
            Set-ItemProperty -Path $sub -Name "EnablePME" -Value "0" -ErrorAction SilentlyContinue
            "Registry Power Saving / EEE disabled on Ethernet 2 driver." | Out-File $log -Append -Encoding UTF8
        }
    }
} catch {
    "Registry power saving error: $_" | Out-File $log -Append -Encoding UTF8
}

# 4. Tune Wi-Fi adapter for lowest latency / minimal packet batching & scan jitter
$wifiProps = @(
    @{ Name="Packet Coalescing"; Val="Disabled" },
    @{ Name="RSCv4"; Val="Disabled" },
    @{ Name="RSCv6"; Val="Disabled" },
    @{ Name="MIMO Power Save Mode"; Val="No SMPS" },
    @{ Name="Roaming Aggressiveness"; Val="1. Lowest" },
    @{ Name="Throughput Booster"; Val="Disabled" }  # Enabled starves Bluetooth on Intel Wi-Fi/BT combo cards (Wii U Pro controller input stalls)
)
foreach ($wp in $wifiProps) {
    try {
        Set-NetAdapterAdvancedProperty -Name "Wi-Fi" -DisplayName $wp.Name -DisplayValue $wp.Val -ErrorAction Stop
        "Wi-Fi: Set '$($wp.Name)' to '$($wp.Val)' -> OK" | Out-File $log -Append -Encoding UTF8
    } catch {
        "Wi-Fi: Failed '$($wp.Name)': $_" | Out-File $log -Append -Encoding UTF8
    }
}

try {
    netsh wlan set autoconfig enabled=yes interface="Wi-Fi" | Out-Null
    "Wi-Fi autoconfig enabled." | Out-File $log -Append -Encoding UTF8
} catch {}

"$(Get-Date) - Low-Latency Tuning Complete." | Out-File $log -Append -Encoding UTF8