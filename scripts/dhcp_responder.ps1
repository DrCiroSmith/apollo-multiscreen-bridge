# Apollo Lightweight DHCP Responder for Ethernet 2 (192.168.3.1)
# Offers 192.168.3.2/24 to ANY DHCP client on the Ethernet 2 direct-wire subnet
# Sends NO Option 3 (Router/Gateway) so Android does not blackhole internet on Windows 11 Home,
# while keeping Ethernet for 192.168.3.0/24 subnet traffic.
#
# Robust Lifecycle Features:
# 1. Single-instance process mutex guard: prevents duplicate responders on UDP 192.168.3.1:67
# 2. Automatic Static IP Enforcement: Ensures Ethernet 2 has 192.168.3.1/24 assigned.
# 3. Resilient Auto-Rebind Loop: If Ethernet 2 blinks or cable is replugged, cleanly rebinds.
# 4. Clean 6-byte MAC parsing from BOOTP chaddr (bytes 28..33).

$ErrorActionPreference = 'SilentlyContinue'

$SERVER_IP     = "192.168.3.1"
$OFFER_IP      = "192.168.3.2"
$WIRED_ADAPTER = "Ethernet 2"
$SUBNET_MASK   = [byte[]]@(255,255,255,0)
$LEASE_SECS    = 86400           # 24 hours
$LOG_FILE      = "C:\ApolloProject\dhcp_responder.log"
$MAX_LOG_BYTES = 5242880         # 5 MB self-rotation cap

function Rotate-DhcpLogIfNeeded {
    try {
        if (Test-Path $LOG_FILE) {
            $fi = Get-Item $LOG_FILE -ErrorAction SilentlyContinue
            if ($fi -and $fi.Length -gt $MAX_LOG_BYTES) {
                $old = "$LOG_FILE.old"
                if (Test-Path $old) { Remove-Item $old -Force -ErrorAction SilentlyContinue }
                Move-Item -LiteralPath $LOG_FILE -Destination $old -Force -ErrorAction Stop
            }
        }
    } catch {}
}

function Write-DhcpLog([string]$msg) {
    $line = "[$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss.fff')] $msg"
    try {
        Rotate-DhcpLogIfNeeded
        [System.IO.File]::AppendAllText($LOG_FILE, "$line`r`n", [System.Text.Encoding]::UTF8)
    } catch {}
}

# Single-instance process mutex guard
$createdNew = $false
$mutexName  = "Global\Apollo_Dhcp_Responder_Mutex"
$mutex      = New-Object System.Threading.Mutex($true, $mutexName, [ref]$createdNew)
if (-not $createdNew) {
    Write-DhcpLog "Another instance of Apollo DHCP Responder is already running. Exiting cleanly."
    exit 0
}

function IpToBytes([string]$ip) {
    return [System.Net.IPAddress]::Parse($ip).GetAddressBytes()
}

function Int32ToBytes([int]$v) {
    $b = [BitConverter]::GetBytes([uint32]$v)
    if ([BitConverter]::IsLittleEndian) { [Array]::Reverse($b) }
    return $b
}

function Build-DhcpReply {
    param(
        [byte[]]$request,
        [byte]  $messageType,   # 2=OFFER 5=ACK
        [string]$yiaddr,        # offered IP
        [string]$siaddr         # server IP
    )

    $reply = New-Object byte[] 300
    $reply[0]  = 2                  # op = BOOTREPLY
    $reply[1]  = $request[1]        # htype (1 = Ethernet)
    $reply[2]  = 6                  # hlen (6 bytes MAC)
    $reply[3]  = 0                  # hops = 0
    # xid (4-7)
    [Array]::Copy($request, 4, $reply, 4, 4)
    # secs (8-9) = 0
    # flags (10-11) — echo request flags
    [Array]::Copy($request, 10, $reply, 10, 2)
    # ciaddr (12-15) = 0 for OFFER
    if ($messageType -eq 5) { [Array]::Copy($request, 12, $reply, 12, 4) }
    # yiaddr (16-19)
    $yi = IpToBytes $yiaddr
    [Array]::Copy($yi, 0, $reply, 16, 4)
    # siaddr (20-23)
    $si = IpToBytes $siaddr
    [Array]::Copy($si, 0, $reply, 20, 4)
    # giaddr (24-27) = 0
    # chaddr (28-43) — copy 16 bytes client hardware address
    [Array]::Copy($request, 28, $reply, 28, 16)
    # sname (44-107) = 0
    # file  (108-235) = 0

    # Magic cookie (236-239)
    $reply[236] = 0x63; $reply[237] = 0x82; $reply[238] = 0x53; $reply[239] = 0x63

    $opt = 240  # options start

    # Option 53: DHCP Message Type
    $reply[$opt++] = 53; $reply[$opt++] = 1; $reply[$opt++] = $messageType

    # Option 54: Server Identifier
    $si2 = IpToBytes $siaddr
    $reply[$opt++] = 54; $reply[$opt++] = 4
    foreach ($b in $si2) { $reply[$opt++] = $b }

    # Option 51: IP Address Lease Time
    $lt = Int32ToBytes $LEASE_SECS
    $reply[$opt++] = 51; $reply[$opt++] = 4
    foreach ($b in $lt) { $reply[$opt++] = $b }

    # Option 1: Subnet Mask
    $reply[$opt++] = 1; $reply[$opt++] = 4
    foreach ($b in $SUBNET_MASK) { $reply[$opt++] = $b }

    # Option 3 (Router) OMITTED: prevents blackholing tablet internet when connected to Win11 Home without NAT.
    # Option 6 (DNS) OMITTED: client keeps Wi-Fi DNS.

    # Option 255: END
    $reply[$opt] = 255

    return $reply[0..($opt)]
}

function Ensure-StaticIP {
    try {
        $ipObj = Get-NetIPAddress -InterfaceAlias $WIRED_ADAPTER -AddressFamily IPv4 -ErrorAction SilentlyContinue |
                 Where-Object { $_.IPAddress -eq $SERVER_IP }
        if (-not $ipObj) {
            # Check if adapter exists and has no IP or wrong IP
            $nic = Get-NetAdapter -InterfaceAlias $WIRED_ADAPTER -ErrorAction SilentlyContinue
            if ($nic) {
                # Attempt to enforce static IP
                New-NetIPAddress -InterfaceAlias $WIRED_ADAPTER -IPAddress $SERVER_IP -PrefixLength 24 -ErrorAction SilentlyContinue | Out-Null
                Write-DhcpLog "Enforced static IP $SERVER_IP/24 on $WIRED_ADAPTER"
            }
        }
    } catch {}
}

Write-DhcpLog "Apollo DHCP Responder active. Target: ${SERVER_IP}:67 -> offering ${OFFER_IP}/24 (Option 3 omitted)"

# Resilient Outer Loop
while ($true) {
    Ensure-StaticIP

    $adapterIp = Get-NetIPAddress -InterfaceAlias $WIRED_ADAPTER -AddressFamily IPv4 -ErrorAction SilentlyContinue |
                 Where-Object { $_.IPAddress -eq $SERVER_IP }

    if (-not $adapterIp) {
        Start-Sleep -Seconds 2
        continue
    }

    $udpClient = $null
    try {
        $localEp = [System.Net.IPEndPoint]::new([System.Net.IPAddress]::Parse($SERVER_IP), 67)
        $udpClient = New-Object System.Net.Sockets.UdpClient
        $udpClient.Client.SetSocketOption([System.Net.Sockets.SocketOptionLevel]::Socket,
                                          [System.Net.Sockets.SocketOptionName]::ReuseAddress, $true)
        $udpClient.Client.Bind($localEp)
        $udpClient.Client.ReceiveTimeout = 4000
        $udpClient.EnableBroadcast = $true

        Write-DhcpLog "Socket bound to ${SERVER_IP}:67. Listening for DHCP requests..."

        while ($true) {
            try {
                $remoteEp = [System.Net.IPEndPoint]::new([System.Net.IPAddress]::Any, 0)
                $data = $udpClient.Receive([ref]$remoteEp)

                if ($data.Length -lt 240) { continue }
                if ($data[236] -ne 0x63 -or $data[237] -ne 0x82 -or $data[238] -ne 0x53 -or $data[239] -ne 0x63) { continue }

                $msgType = 0
                $i = 240
                while ($i -lt $data.Length - 1) {
                    $opt = $data[$i]
                    if ($opt -eq 255) { break }
                    if ($opt -eq 0)   { $i++; continue }
                    $len = $data[$i + 1]
                    if ($opt -eq 53 -and $len -ge 1) { $msgType = $data[$i + 2]; break }
                    $i += 2 + $len
                }

                $macBytes = $data[28..33]
                $macStr = ($macBytes | ForEach-Object { $_.ToString("X2") }) -join "-"

                if ($msgType -eq 1) {
                    Write-DhcpLog "DHCPDISCOVER from $macStr -> sending OFFER $OFFER_IP"
                    $reply = Build-DhcpReply -request $data -messageType 2 -yiaddr $OFFER_IP -siaddr $SERVER_IP
                    $broadcastEp = [System.Net.IPEndPoint]::new([System.Net.IPAddress]::Broadcast, 68)
                    $udpClient.Send($reply, $reply.Length, $broadcastEp) | Out-Null
                    Write-DhcpLog "DHCPOFFER sent to broadcast for $macStr"
                } elseif ($msgType -eq 3) {
                    Write-DhcpLog "DHCPREQUEST from $macStr -> sending ACK $OFFER_IP"
                    $reply = Build-DhcpReply -request $data -messageType 5 -yiaddr $OFFER_IP -siaddr $SERVER_IP
                    $broadcastEp = [System.Net.IPEndPoint]::new([System.Net.IPAddress]::Broadcast, 68)
                    $udpClient.Send($reply, $reply.Length, $broadcastEp) | Out-Null
                    Write-DhcpLog "DHCPACK sent for $macStr -> $OFFER_IP/24 (lease=${LEASE_SECS}s, Option 3 omitted)"
                }
            } catch [System.Net.Sockets.SocketException] {
                $checkNic = Get-NetAdapter -InterfaceAlias $WIRED_ADAPTER -ErrorAction SilentlyContinue
                if (-not $checkNic -or $checkNic.Status -ne "Up") {
                    Write-DhcpLog "Ethernet 2 state changed ($($checkNic.Status)). Resetting socket..."
                    break
                }
            }
        }
    } catch {
        Write-DhcpLog "Socket bind error on ${SERVER_IP}:67 ($($_.Exception.Message)). Retrying in 3s..."
        Start-Sleep -Seconds 3
    } finally {
        if ($udpClient) {
            try { $udpClient.Close() } catch {}
            $udpClient = $null
        }
    }
}