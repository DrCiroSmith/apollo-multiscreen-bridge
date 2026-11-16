# Network Topology & Routing Architecture

This document describes the network architecture, routing policies, and firewall rules used by **Apollo Multi-Screen Bridge** to achieve deterministic wired-first streaming with seamless wireless roaming for the **Xiaomi Pad 7 Pro** (and any RNDIS/USB-C Ethernet client).

---

## 1. High-Level Architecture Overview

Modern high-refresh 3:2 streaming (`3200x2136 @ 144Hz` native, `2400x1600 @ 120Hz` scaled) requires gigabit throughput with sub-millisecond network jitter. Traffic is segregated into dedicated instances and network pathways:

```
+--------------------------------------------------------------------------------------------------+
|                                   WINDOWS HOST (ASUS ROG Strix 18)                              |
|                                   RTX 5080 Laptop GPU — NVENC                                   |
|                                                                                                  |
|  [Instance 1: iPad Wired]      [Instance 2: iMac]        [Instance 3: iPad Roam]  [Instance 4]  |
|    Port: 47989 / 47990           Port: 48089 / 48090        Port: 48189 / 48190    Port: 48289  |
|    Display 2 (SudoVDA)           Display 3 (SudoVDA)        Display 2 (SudoVDA)    Display 1    |
|    3200x2136 @ 144Hz             3840x2160 @ 60Hz            2400x1600 @ 120Hz     Internal     |
+--------------------------------------------------------------------------------------------------+
           |                              |                           |                   |
  USB-C Realtek 5GbE              Cat 8 Direct RJ45          Wi-Fi / Tailscale      Wi-Fi (mirror)
  Ethernet 2 (ifIndex 5)          Ethernet (ifIndex 15)       Intel BE200            Intel BE200
  192.168.3.1 / .3.0/24           192.168.13.1 / .13.0/24    192.168.1.102          192.168.1.102
  Metric: 2 (docked)              Metric: 20                  Metric: 30 (roaming)   Metric: 30
  MAC: 8C-AE-4C-B7-1D-C2                                      Metric: 50 (docked)
           |                              |                           |
           v                              v                           v
  [ Xiaomi Pad 7 Pro ]           [ iMac 27" 5K Retina ]     [ Xiaomi Pad 7 Pro ]
  (USB-C docked — primary)       (direct Cat 8 — always)    (wireless — undocked fallback)
```

---

## 2. Xiaomi Pad 7 Pro USB-C Ethernet Topology

The Xiaomi Pad 7 Pro connects over **USB-C Ethernet** via the Android RNDIS / CDC-NCM network adapter. When the USB-C cable is plugged in, Windows sees a new NIC:

| Property | Value |
|---|---|
| **Windows Alias** | `Ethernet 2` |
| **Driver** | Realtek USB 5GbE Family Controller |
| **ifIndex** | 5 |
| **MAC** | `8C-AE-4C-B7-1D-C2` |
| **Host IP (static)** | `192.168.3.1` |
| **Subnet** | `192.168.3.0/24` |
| **Link speed** | Up to 5 Gbps |
| **Status when unplugged** | `NotPresent` (NIC disappears from device list) |

> [!IMPORTANT]
> Unlike a wired Ethernet adapter that shows `Disconnected` when unplugged, Android RNDIS NICs **completely disappear** from Windows (`Get-NetAdapter` returns nothing) when the USB cable is removed. The link watcher must handle `$null` returns from `Get-NetAdapter` gracefully (treat as `NotPresent` = link down).

### Moonlight Connection URIs

| State | URI |
|---|---|
| **Docked (wired primary)** | `moonlight://192.168.3.1:47989/?app=Desktop` |
| **Undocked (Wi-Fi roam)** | `moonlight://192.168.1.102:48189/?app=Desktop` |
| **Remote (Tailscale)** | `moonlight://<tailscale-ip>:48189/?app=Desktop` |

---

## 3. Deterministic Wired Priority via Interface Metrics & Roam Gating

### The Problem

When the Xiaomi Pad 7 Pro has both Wi-Fi enabled and a direct USB-C Ethernet connection:
1. Without intervention, Moonlight can connect to **both** `Apollo-iPad Wired` (47989) and `Apollo-iPad Roam` (48189) simultaneously, spawning two SudoVDA virtual heads and creating a ghost display.
2. Windows metric auto-assignment can cause packets to route via Wi-Fi even when the USB-C link is faster.

### The Solution: Three-Layer Enforcement

#### Layer 1 — Interface Metric Precedence

| Adapter | Docked (USB-C active) | Undocked (USB-C absent) |
|---|---|---|
| `Ethernet 2` (USB-C) | Metric **2** (highest priority) | NIC absent |
| `Ethernet` (Cat 8 iMac) | Metric **20** (always) | Metric **20** |
| `Wi-Fi` | Metric **50** (deprioritized) | Metric **30** (normal) |

```powershell
# When USB-C docks:
Set-NetIPInterface -InterfaceAlias "Ethernet 2" -InterfaceMetric 2
Set-NetIPInterface -InterfaceAlias "Wi-Fi"      -InterfaceMetric 50

# When USB-C unplugs:
Set-NetIPInterface -InterfaceAlias "Wi-Fi"      -InterfaceMetric 30
```

#### Layer 2 — Subnet Route Metric

Enforces `RouteMetric 1` for the `192.168.3.0/24` direct-link subnet, guaranteeing packets strictly exit the USB-C NIC:

```powershell
Set-NetRoute -DestinationPrefix "192.168.3.0/24" -InterfaceAlias "Ethernet 2" -RouteMetric 1
```

#### Layer 3 — Dynamic Roam Gating (Firewall Toggle)

While the USB-C cable is connected, inbound Windows Firewall rules **disable** `Apollo-iPad Roam` on the `Wi-Fi` interface. The rules are **toggled** (not removed) so they persist across sessions:

```powershell
# Wired docked → block Roam on Wi-Fi
Set-NetFirewallRule -DisplayName "Apollo Roam Gating (Wired Active Block TCP)" -Enabled True
Set-NetFirewallRule -DisplayName "Apollo Roam Gating (Wired Active Block UDP)" -Enabled True

# Wired removed → open Roam on Wi-Fi
Set-NetFirewallRule -DisplayName "Apollo Roam Gating (Wired Active Block TCP)" -Enabled False
Set-NetFirewallRule -DisplayName "Apollo Roam Gating (Wired Active Block UDP)" -Enabled False
```

Ports gated: TCP `48184, 48189, 48190, 48210` / UDP `48198-48210` on `Wi-Fi`.

---

## 4. Automatic Failover Sequence

### USB-C Cable Plugged In (Dock Event)

1. `apollo_display_watcher.ps1` link-sensing loop detects `Ethernet 2` → `Up`
2. Set `Ethernet 2` metric = **2**, `Wi-Fi` metric = **50**
3. Set route metric = **1** on `192.168.3.0/24`
4. Enable Roam Gating firewall rules (block `config3` on Wi-Fi)
5. If `Apollo-iPad Roam` was streaming → force-restart `config3` to immediately drop the wireless virtual head (avoids 15–30 s TCP keepalive timeout)
6. Moonlight on the Xiaomi Pad auto-connects to `Apollo-iPad Wired` (47989)

### USB-C Cable Unplugged (Undock Event)

1. `apollo_display_watcher.ps1` detects `Ethernet 2` → `NotPresent`
2. Restore `Wi-Fi` metric = **30**
3. Disable Roam Gating firewall rules (open `config3` on Wi-Fi)
4. Force-restart `config` (wired instance) to immediately release the SudoVDA Display 2 head
5. After `~800ms` restart delay, Display 2 is free for `config3` to claim when the wireless session starts
6. Moonlight on the Xiaomi Pad auto-connects to `Apollo-iPad Roam` (48189)

---

## 5. Moonlight Host Collision Prevention

Moonlight identifies streaming hosts using the **`uniqueid`** attribute from `/serverinfo`.

### Isolated Machine Identities

| Instance | UniqueID | Port | Subnet |
|---|---|---|---|
| `Apollo-iPad Wired` | `ED614EF5-04D5-4888-BC01-91DF75519DE6` | 47989 | 192.168.3.0/24 |
| `Apollo-iMac` | `6782C174-29C9-43E8-8254-3926AA4F05A8` | 48089 | 192.168.13.0/24 |
| `Apollo-iPad Roam` | `90484FCC-567B-4713-980F-BF0EF0B30FF3` | 48189 | 192.168.1.0/24 |
| `Apollo-Main Mirror` | `E7FC3E15-B35A-4049-914E-9C8DE058B69B` | 48289 | 192.168.1.0/24 |

The Xiaomi Pad 7 Pro sees `Apollo-iPad Wired` and `Apollo-iPad Roam` as **two separate tiles**. Zero PIN re-pairing is required between dock/undock cycles because both instances share the same `sunshine_state.json` paired device list (synced by `run_workstation_bridge.ps1`).

---

## 6. Port Offset Formula

For any base port $P$:

| Service | Protocol | Formula | iPad Wired | iMac | iPad Roam | Fire TV |
|---|---|---|---|---|---|---|
| **HTTPS WebUI** | TCP | $P - 5$ | 47984 | 48084 | 48184 | 48284 |
| **HTTP Discovery** | TCP | $P$ | 47989 | 48089 | 48189 | 48289 |
| **WebUI Alt** | TCP | $P + 1$ | 47990 | 48090 | 48190 | 48290 |
| **RTSP Handshake** | TCP | $P + 21$ | 48010 | 48110 | 48210 | 48310 |
| **Video Stream** | UDP | $P + 9$ | 47998 | 48098 | 48198 | 48298 |
| **Audio Stream** | UDP | $P + 11$ | 48000 | 48100 | 48200 | 48300 |
| **Control Packets** | UDP | $P + 10$ | 47999 | 48099 | 48199 | 48299 |

---

## 7. Automated Windows Firewall Isolation

Provisioned by `setup_firewall.ps1` (run once as Administrator):

| Rule | Ports | Interface | Direction | Action |
|---|---|---|---|---|
| `Apollo-iPad Wired Block on Wi-Fi TCP` | 47984,47989,47990,48010 | Wi-Fi | Inbound | **Block** |
| `Apollo-iPad Wired Block on Wi-Fi UDP` | 47998-48010 | Wi-Fi | Inbound | **Block** |
| `Apollo-iMac Block on Wi-Fi TCP` | 48084,48089,48090,48110 | Wi-Fi | Inbound | **Block** |
| `Apollo-iMac Block on Wi-Fi UDP` | 48098-48110 | Wi-Fi | Inbound | **Block** |
| `Apollo Roam Gating (Wired Active Block TCP)` | 48184,48189,48190,48210 | Wi-Fi | Inbound | **Block (dynamic)** |
| `Apollo Roam Gating (Wired Active Block UDP)` | 48198-48210 | Wi-Fi | Inbound | **Block (dynamic)** |
| `Apollo Sunshine Binary Inbound (Any Profile)` | — (binary) | Any | Inbound | **Allow** |
| `Apollo Sunshine Binary Outbound (Any Profile)` | — (binary) | Any | Outbound | **Allow** |

> [!NOTE]
> Roam Gating rules are **toggled** (`-Enabled True/False`) by `apollo_display_watcher.ps1` on USB-C link events — they are never removed so the template survives reboots.

---

## 8. Android Client Automation (MacroDroid / Tasker)

Configure the Xiaomi Pad 7 Pro to auto-launch the correct Moonlight host:

### MacroDroid Triggers

| Event | Trigger | Action |
|---|---|---|
| USB-C plugged → dock | `USB connected (OTG/Data)` | Launch Intent: `moonlight://192.168.3.1:47989/?app=Desktop` |
| USB-C unplugged → undock | `USB disconnected` | Launch Intent: `moonlight://192.168.1.102:48189/?app=Desktop` |

### Tasker Profile (alternative)

```
Profile: USB-C Docked
  Event: USB connected (type: Ethernet/OTG)
  Task: Moonlight Wired
    Action: Send Intent
      Action: android.intent.action.VIEW
      Data: moonlight://192.168.3.1:47989/?app=Desktop
      Package: com.limelight

Profile: USB-C Undocked
  Event: USB disconnected
  Task: Moonlight Roam
    Action: Send Intent
      Action: android.intent.action.VIEW
      Data: moonlight://192.168.1.102:48189/?app=Desktop
      Package: com.limelight
```
