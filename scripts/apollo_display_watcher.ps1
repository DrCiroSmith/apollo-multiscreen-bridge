# Apollo Multi-Screen Bridge - Dynamic Display Topology & Auto-Extend Watchdog
# v2.0 - Per-instance stream state tracking + Link-Aware Sensing (USB-C Ethernet 2 failover)
[CmdletBinding()]
param()

$ErrorActionPreference = "Continue"

$logDir      = "C:\ApolloProject"
$watcherLog  = Join-Path $logDir "display_watcher.log"

# â”€â”€ Wired-Failover Configuration â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€
$WIRED_NIC_ALIAS        = "Ethernet 2"       # USB-C direct-link NIC
$WIRED_METRIC_ACTIVE    = 2                  # Metric when USB-C docked
$WIRED_METRIC_INACTIVE  = 999               # Effectively disabled when absent
$WIFI_METRIC_DOCKED     = 50               # Wi-Fi deprioritised while wired
$WIFI_METRIC_ROAMING    = 30              # Wi-Fi normal when undocked
$ROAM_TCP_RULE          = "Apollo Roam Gating (Wired Active Block TCP)"
$ROAM_UDP_RULE          = "Apollo Roam Gating (Wired Active Block UDP)"
$WIRED_BLOCK_TCP_RULE   = "Apollo-iPad Wired Block on Wi-Fi TCP"
$WIRED_BLOCK_UDP_RULE   = "Apollo-iPad Wired Block on Wi-Fi UDP"
$CONFIG_WIRED_CFG       = "config\sunshine.conf"   # Relative to Apollo dir
$CONFIG_ROAM_CFG        = "config3\sunshine.conf"
$SUNSHINE_DIR           = "C:\ApolloProject\Apollo"
$SUNSHINE_BIN           = "C:\ApolloProject\Apollo\sunshine.exe"
$LINK_POLL_MS           = 2000             # How often to poll NIC link state
$LOG_POLL_MS            = 150              # How often to poll sunshine logs
# â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€

function Log-Watcher([string]$msg) {
    $line = "[$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss.fff')] $msg"
    Write-Host $line -ForegroundColor Cyan
    try {
        [System.IO.File]::AppendAllText($watcherLog, "$line`r`n", [System.Text.Encoding]::UTF8)
    } catch {}
}

Log-Watcher "=========================================================="
Log-Watcher "   APOLLO DYNAMIC DISPLAY TOPOLOGY WATCHDOG v2.0 STARTED  "
Log-Watcher "   Per-instance stream tracking + USB-C Link-Aware Sensing "
Log-Watcher "=========================================================="

# â”€â”€ C# CCD/Display Helper â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€
$helperCode = @"
using System;
using System.Threading;
using System.Runtime.InteropServices;

public class DisplayWatcherHelper {
    [DllImport("user32.dll")]
    public static extern int SetDisplayConfig(uint numPathArrayElements, [In] DISPLAYCONFIG_PATH_INFO[] pathArray, uint numModeInfoArrayElements, [In] DISPLAYCONFIG_MODE_INFO[] modeInfoArray, uint flags);

    [DllImport("user32.dll", SetLastError = true)]
    public static extern IntPtr OpenDesktop(string lpszDesktop, uint dwFlags, bool fInherit, uint dwDesiredAccess);

    [DllImport("user32.dll", SetLastError = true)]
    public static extern bool SetThreadDesktop(IntPtr hDesktop);

    [DllImport("user32.dll", SetLastError = true)]
    public static extern bool CloseDesktop(IntPtr hDesktop);

    [DllImport("user32.dll")]
    public static extern int GetDisplayConfigBufferSizes(uint flags, out uint numPathArrayElements, out uint numModeInfoArrayElements);

    [DllImport("user32.dll")]
    public static extern int QueryDisplayConfig(uint flags, ref uint numPathArrayElements, [Out] DISPLAYCONFIG_PATH_INFO[] pathArray, ref uint numModeInfoArrayElements, [Out] DISPLAYCONFIG_MODE_INFO[] modeInfoArray, IntPtr currentTopologyId);

    [StructLayout(LayoutKind.Sequential)]
    public struct LUID { public uint LowPart; public int HighPart; }

    [StructLayout(LayoutKind.Sequential)]
    public struct DISPLAYCONFIG_PATH_SOURCE_INFO { public LUID adapterId; public uint id; public uint modeInfoIdx; public uint statusFlags; }

    [StructLayout(LayoutKind.Sequential)]
    public struct DISPLAYCONFIG_PATH_TARGET_INFO { public LUID adapterId; public uint id; public uint modeInfoIdx; public uint outputTechnology; public uint rotation; public uint scaling; public uint refreshRateNumerator; public uint refreshRateDenominator; public uint scanLineOrdering; public int targetAvailable; public uint statusFlags; }

    [StructLayout(LayoutKind.Sequential)]
    public struct DISPLAYCONFIG_PATH_INFO { public DISPLAYCONFIG_PATH_SOURCE_INFO sourceInfo; public DISPLAYCONFIG_PATH_TARGET_INFO targetInfo; public uint flags; }

    [StructLayout(LayoutKind.Explicit, Size = 64)]
    public struct DISPLAYCONFIG_MODE_INFO { [FieldOffset(0)] public uint infoType; [FieldOffset(4)] public uint id; [FieldOffset(8)] public LUID adapterId; }

    const uint SDC_TOPOLOGY_EXTEND  = 0x00000004;
    const uint SDC_TOPOLOGY_INTERNAL = 0x00000001;
    const uint SDC_APPLY            = 0x00000080;
    const uint SDC_USE_SUPPLIED_DISPLAY_CONFIG = 0x00000020;
    const uint SDC_ALLOW_CHANGES    = 0x00000400;
    const uint QDC_ALL_PATHS        = 0x00000001;
    const uint QDC_ONLY_ACTIVE_PATHS = 0x00000002;
    const uint DISPLAYCONFIG_PATH_MODE_IDX_INVALID = 0xFFFFFFFF;
    const uint DESKTOP_ALL          = 0x01FF;

    // Targeted activation: activate ONLY SudoVDA probe targets (friendly_name "SudoMakerVDD")
    // NOT global SDC_TOPOLOGY_EXTEND which wakes ALL dormant targets (ghost displays).
    // Used at bridge startup and watcher restart to activate the probe head for NVENC.
    public static int ApplyExtend() {
        int result = -1;
        Thread t = new Thread(() => {
            IntPtr hDefault = OpenDesktop("Default", 0, false, DESKTOP_ALL);
            if (hDefault != IntPtr.Zero) SetThreadDesktop(hDefault);

            // Step 1: Query QDC_ONLY_ACTIVE_PATHS for currently active paths
            uint numPaths = 0, numModes = 0;
            GetDisplayConfigBufferSizes(QDC_ONLY_ACTIVE_PATHS, out numPaths, out numModes);
            if (numPaths == 0) { if (hDefault != IntPtr.Zero) CloseDesktop(hDefault); result = 0; return; }

            var activePaths = new DISPLAYCONFIG_PATH_INFO[numPaths];
            var activeModes = new DISPLAYCONFIG_MODE_INFO[numModes];
            int res = QueryDisplayConfig(QDC_ONLY_ACTIVE_PATHS, ref numPaths, activePaths, ref numModes, activeModes, IntPtr.Zero);
            if (res != 0) { if (hDefault != IntPtr.Zero) CloseDesktop(hDefault); result = res; return; }

            // Step 2: Query QDC_ALL_PATHS to find inactive SudoVDA probe targets
            numPaths = 0; numModes = 0;
            GetDisplayConfigBufferSizes(QDC_ALL_PATHS, out numPaths, out numModes);
            if (numPaths == 0) { if (hDefault != IntPtr.Zero) CloseDesktop(hDefault); result = 0; return; }

            var allPaths = new DISPLAYCONFIG_PATH_INFO[numPaths];
            var allModes = new DISPLAYCONFIG_MODE_INFO[numModes];
            res = QueryDisplayConfig(QDC_ALL_PATHS, ref numPaths, allPaths, ref numModes, allModes, IntPtr.Zero);
            if (res != 0) { if (hDefault != IntPtr.Zero) CloseDesktop(hDefault); result = res; return; }

            // Step 3: Build combined array: active paths + inactive probe targets to activate
            var combinedPaths = new System.Collections.Generic.List<DISPLAYCONFIG_PATH_INFO>(activePaths);
            bool anyActivated = false;

            for (int i = 0; i < numPaths; i++) {
                bool isActive = (allPaths[i].flags & 0x00000001) != 0;
                uint targetId = allPaths[i].targetInfo.id;
                bool isSudoVda = targetId < 10000;

                if (!isActive && isSudoVda) {
                    // Check friendly name for "SudoMakerVDD" probe identification
                    var tName = new DISPLAYCONFIG_TARGET_DEVICE_NAME();
                    tName.header.type = 2;
                    tName.header.size = (uint)Marshal.SizeOf(tName);
                    tName.header.adapterId = ((long)allPaths[i].targetInfo.adapterId.HighPart << 32) | (uint)allPaths[i].targetInfo.adapterId.LowPart;
                    tName.header.id = targetId;
                    int derr = DisplayConfigGetDeviceInfo(ref tName);
                    string friendly = tName.monitorFriendlyDeviceName ?? "";

                    if (friendly.IndexOf("SudoMakerVDD", StringComparison.OrdinalIgnoreCase) >= 0 ||
                        friendly.IndexOf("Probe", StringComparison.OrdinalIgnoreCase) >= 0) {
                        allPaths[i].flags = 0x00000001; // ACTIVE
                        allPaths[i].sourceInfo.modeInfoIdx = DISPLAYCONFIG_PATH_MODE_IDX_INVALID;
                        allPaths[i].targetInfo.modeInfoIdx = DISPLAYCONFIG_PATH_MODE_IDX_INVALID;
                        combinedPaths.Add(allPaths[i]);
                        anyActivated = true;
                    }
                }
            }

            if (anyActivated) {
                result = SetDisplayConfig((uint)combinedPaths.Count, combinedPaths.ToArray(), numModes, activeModes, SDC_APPLY | SDC_USE_SUPPLIED_DISPLAY_CONFIG | SDC_ALLOW_CHANGES);
            }
            if (hDefault != IntPtr.Zero) CloseDesktop(hDefault);
        });
        t.SetApartmentState(ApartmentState.STA); t.Start(); t.Join();
        return result;
    }

    [DllImport("user32.dll")]
    public static extern int DisplayConfigGetDeviceInfo(ref DISPLAYCONFIG_TARGET_DEVICE_NAME deviceName);

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    public struct DISPLAYCONFIG_DEVICE_INFO_HEADER { public uint type; public uint size; public long adapterId; public uint id; }

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    public struct DISPLAYCONFIG_TARGET_DEVICE_NAME {
        public DISPLAYCONFIG_DEVICE_INFO_HEADER header; public uint flags; public uint outputTechnology;
        public ushort edidManufactureId; public ushort edidProductCodeId; public uint connectorInstance;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 64)] public string monitorFriendlyDeviceName;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 128)] public string monitorDevicePath;
    }

    // DEACTIVATE recipe: Query QDC_ONLY_ACTIVE_PATHS -> build filtered keep array -> drop ghosts
    public static int ActivateTargetsForStreaming(uint[] targetIdsToKeepActive) {
        int result = -1;
        Thread t = new Thread(() => {
            IntPtr hDefault = OpenDesktop("Default", 0, false, DESKTOP_ALL);
            if (hDefault != IntPtr.Zero) SetThreadDesktop(hDefault);

            // Step 1: Query QDC_ONLY_ACTIVE_PATHS (NOT QDC_ALL_PATHS)
            uint numPaths = 0, numModes = 0;
            GetDisplayConfigBufferSizes(QDC_ONLY_ACTIVE_PATHS, out numPaths, out numModes);
            if (numPaths == 0) { if (hDefault != IntPtr.Zero) CloseDesktop(hDefault); return; }

            var activePaths = new DISPLAYCONFIG_PATH_INFO[numPaths];
            var activeModes = new DISPLAYCONFIG_MODE_INFO[numModes];
            int res = QueryDisplayConfig(QDC_ONLY_ACTIVE_PATHS, ref numPaths, activePaths, ref numModes, activeModes, IntPtr.Zero);
            if (res != 0) { if (hDefault != IntPtr.Zero) CloseDesktop(hDefault); return; }

            // Step 2: Build filtered keep array - DROP ghost paths completely
            var keepSet = new System.Collections.Generic.HashSet<uint>(targetIdsToKeepActive);
            var keptPaths = new System.Collections.Generic.List<DISPLAYCONFIG_PATH_INFO>();

            foreach (var path in activePaths) {
                uint targetId = path.targetInfo.id;
                bool isPhysical = targetId >= 10000;
                bool isSudoVda = targetId < 10000;

                if (isPhysical) {
                    // Always keep physical displays (DISPLAY1)
                    keptPaths.Add(path);
                } else if (isSudoVda) {
                    // Keep streaming instances' targets AND probe targets (SudoMakerVDD for NVENC)
                    if (keepSet.Contains(targetId)) {
                        keptPaths.Add(path);
                    } else {
                        // Check if this is a probe target - keep it active for NVENC
                        var tName = new DISPLAYCONFIG_TARGET_DEVICE_NAME();
                        tName.header.type = 2;
                        tName.header.size = (uint)Marshal.SizeOf(tName);
                        tName.header.adapterId = ((long)path.targetInfo.adapterId.HighPart << 32) | (uint)path.targetInfo.adapterId.LowPart;
                        tName.header.id = targetId;
                        int derr = DisplayConfigGetDeviceInfo(ref tName);
                        string friendly = tName.monitorFriendlyDeviceName ?? "";

                        bool isProbe = friendly.IndexOf("SudoMakerVDD", StringComparison.OrdinalIgnoreCase) >= 0 ||
                                       friendly.IndexOf("Probe", StringComparison.OrdinalIgnoreCase) >= 0;

                        if (isProbe) {
                            keptPaths.Add(path); // Keep probe target active for NVENC
                        }
                        // Ghost client targets are DROPPED completely from the array
                    }
                }
            }

            // Step 3: Pass filtered array with SDC_USE_SUPPLIED_DISPLAY_CONFIG
            result = SetDisplayConfig((uint)keptPaths.Count, keptPaths.ToArray(), numModes, activeModes, SDC_APPLY | SDC_USE_SUPPLIED_DISPLAY_CONFIG | SDC_ALLOW_CHANGES);
            if (hDefault != IntPtr.Zero) CloseDesktop(hDefault);
        });
        t.SetApartmentState(ApartmentState.STA); t.Start(); t.Join();
        return result;
    }

    // ACTIVATE recipe: QDC_ONLY_ACTIVE_PATHS (find used source IDs) + QDC_ALL_PATHS (find inactive target)
    public static uint ActivateOneSudoVdaTarget() {
        int result = -1;
        uint foundTargetId = 0;
        Thread t = new Thread(() => {
            IntPtr hDefault = OpenDesktop("Default", 0, false, DESKTOP_ALL);
            if (hDefault != IntPtr.Zero) SetThreadDesktop(hDefault);

            // Step 1: Query QDC_ONLY_ACTIVE_PATHS to find source IDs already in use
            uint numPaths = 0, numModes = 0;
            GetDisplayConfigBufferSizes(QDC_ONLY_ACTIVE_PATHS, out numPaths, out numModes);
            if (numPaths == 0) { if (hDefault != IntPtr.Zero) CloseDesktop(hDefault); return; }

            var activePaths = new DISPLAYCONFIG_PATH_INFO[numPaths];
            var activeModes = new DISPLAYCONFIG_MODE_INFO[numModes];
            int res = QueryDisplayConfig(QDC_ONLY_ACTIVE_PATHS, ref numPaths, activePaths, ref numModes, activeModes, IntPtr.Zero);
            if (res != 0) { if (hDefault != IntPtr.Zero) CloseDesktop(hDefault); return; }

            var usedSourceIds = new System.Collections.Generic.HashSet<uint>();
            LUID sudoVdaAdapterId = default(LUID);
            foreach (var path in activePaths) {
                if (path.targetInfo.id < 10000) { // SudoVDA target
                    usedSourceIds.Add(path.sourceInfo.id);
                    sudoVdaAdapterId = path.sourceInfo.adapterId;
                }
            }

            // Step 2: Query QDC_ALL_PATHS to find one inactive target with unused sourceId
            numPaths = 0; numModes = 0;
            GetDisplayConfigBufferSizes(QDC_ALL_PATHS, out numPaths, out numModes);
            if (numPaths == 0) { if (hDefault != IntPtr.Zero) CloseDesktop(hDefault); return; }

            var allPaths = new DISPLAYCONFIG_PATH_INFO[numPaths];
            var allModes = new DISPLAYCONFIG_MODE_INFO[numModes];
            res = QueryDisplayConfig(QDC_ALL_PATHS, ref numPaths, allPaths, ref numModes, allModes, IntPtr.Zero);
            if (res != 0) { if (hDefault != IntPtr.Zero) CloseDesktop(hDefault); return; }

            // Step 3: Find one inactive SudoVDA target whose sourceId is NOT already used
            int foundIndex = -1;
            for (int i = 0; i < numPaths; i++) {
                bool isActive = (allPaths[i].flags & 0x00000001) != 0;
                uint targetId = allPaths[i].targetInfo.id;
                if (!isActive && targetId < 10000 && !usedSourceIds.Contains(allPaths[i].sourceInfo.id)) {
                    // Skip probe targets (friendly_name "SudoMakerVDD") - those are managed by ApplyExtend()
                    var tName = new DISPLAYCONFIG_TARGET_DEVICE_NAME();
                    tName.header.type = 2;
                    tName.header.size = (uint)Marshal.SizeOf(tName);
                    tName.header.adapterId = ((long)allPaths[i].targetInfo.adapterId.HighPart << 32) | (uint)allPaths[i].targetInfo.adapterId.LowPart;
                    tName.header.id = targetId;
                    int derr = DisplayConfigGetDeviceInfo(ref tName);
                    string friendly = tName.monitorFriendlyDeviceName ?? "";

                    bool isProbe = friendly.IndexOf("SudoMakerVDD", StringComparison.OrdinalIgnoreCase) >= 0 ||
                                   friendly.IndexOf("Probe", StringComparison.OrdinalIgnoreCase) >= 0;

                    if (!isProbe) {
                        foundIndex = i;
                        foundTargetId = targetId;
                        break;
                    }
                }
            }

            if (foundIndex >= 0) {
                // Step 4: Set flags = ACTIVE, modeInfoIdx = 0xFFFFFFFF for both source and target
                allPaths[foundIndex].flags = 0x00000001; // DISPLAYCONFIG_PATH_ACTIVE
                allPaths[foundIndex].sourceInfo.modeInfoIdx = DISPLAYCONFIG_PATH_MODE_IDX_INVALID;
                allPaths[foundIndex].targetInfo.modeInfoIdx = DISPLAYCONFIG_PATH_MODE_IDX_INVALID;

                // Build combined array: active paths + the new path
                var combinedPaths = new System.Collections.Generic.List<DISPLAYCONFIG_PATH_INFO>(activePaths);
                combinedPaths.Add(allPaths[foundIndex]);

                result = SetDisplayConfig((uint)combinedPaths.Count, combinedPaths.ToArray(), numModes, allModes, SDC_APPLY | SDC_USE_SUPPLIED_DISPLAY_CONFIG | SDC_ALLOW_CHANGES);
            }
            if (hDefault != IntPtr.Zero) CloseDesktop(hDefault);
        });
        t.SetApartmentState(ApartmentState.STA); t.Start(); t.Join();
        return foundTargetId;
    }

    public static int ApplyInternal() {
        int result = -1;
        Thread t = new Thread(() => {
            IntPtr hDefault = OpenDesktop("Default", 0, false, DESKTOP_ALL);
            if (hDefault != IntPtr.Zero) SetThreadDesktop(hDefault);
            result = SetDisplayConfig(0, null, 0, null, SDC_TOPOLOGY_INTERNAL | SDC_APPLY);
            if (hDefault != IntPtr.Zero) CloseDesktop(hDefault);
        });
        t.SetApartmentState(ApartmentState.STA); t.Start(); t.Join();
        return result;
    }

    public static int CountActiveDisplays() {
        try {
            uint pAct = 0, mAct = 0;
            GetDisplayConfigBufferSizes(QDC_ONLY_ACTIVE_PATHS, out pAct, out mAct);
            if (pAct == 0) return 1;
            var paths = new DISPLAYCONFIG_PATH_INFO[pAct];
            var modes = new DISPLAYCONFIG_MODE_INFO[mAct];
            int qErr = QueryDisplayConfig(QDC_ONLY_ACTIVE_PATHS, ref pAct, paths, ref mAct, modes, IntPtr.Zero);
            if (qErr != 0) return 1;
            int count = 0;
            for (int i = 0; i < pAct; i++) {
                if ((paths[i].flags & 0x00000001) != 0) count++;
            }
            return count > 0 ? count : 1;
        } catch { return 1; }
    }
}
"@

if (-not ([System.Management.Automation.PSTypeName]'DisplayWatcherHelper').Type) {
    Add-Type -TypeDefinition $helperCode -ErrorAction SilentlyContinue
}

# â”€â”€ Watched log files & per-instance state â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€
$watchedConfigs = @(
    @{ Name = "Apollo-iPad Wired"; Log = "C:\ApolloProject\Apollo\config\sunshine.log";  LastPos = 0L },
    @{ Name = "Apollo-iMac";       Log = "C:\ApolloProject\Apollo\config2\sunshine.log"; LastPos = 0L },
    @{ Name = "Apollo-iPad Roam";  Log = "C:\ApolloProject\Apollo\config3\sunshine.log"; LastPos = 0L }
)

# Per-instance streaming state: $true = client actively streaming
$streaming = @{
    "Apollo-iPad Wired" = $false
    "Apollo-iMac"       = $false
    "Apollo-iPad Roam"  = $false
}

# Track which SudoVDA TargetID belongs to which streaming instance
$instanceTargetIds = @{}

# Throttle state for Reconcile-Displays
$lastReconcileTick = 0
$script:RECONCILE_INTERVAL_SEC = 10
$script:GRACE_PERIOD_SEC = 5
$script:firstRun = $true

# â”€â”€ Seed $streaming from last session state in each log â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€
# CRITICAL: If a stream is already active when the watcher starts (e.g. Apollo-iMac),
# seed $streaming=$true so Reconcile-Displays does NOT kill it within 150ms.
foreach ($wc in $watchedConfigs) {
    if (Test-Path $wc.Log) {
        $tailLines = Get-Content $wc.Log -Tail 80
        $lastSessionActive = $false
        foreach ($tline in $tailLines) {
            if ($tline -match "Display mode for client|New streaming session started") { $lastSessionActive = $true }
            if ($tline -match "CLIENT DISCONNECTED|Virtual Display removed successfully|Stopping stream|Quitting from system tray") { $lastSessionActive = $false }
        }
        if ($lastSessionActive) {
            $streaming[$wc.Name] = $true
            Log-Watcher "[$($wc.Name)] Seeded streaming state from log: ACTIVE (preserving live stream)"
        } else {
            Log-Watcher "[$($wc.Name)] Seeded streaming state from log: IDLE"
        }
    }
}

# Seed \$instanceTargetIds from currently active SudoVDA targets for streaming instances
# Prevents Reconcile-Displays from deactivating targets that belong to live streams
foreach (\$wc in \$watchedConfigs) {
    if (\$streaming[\$wc.Name]) {
        try {
            \$numPaths = 0; \$numModes = 0
            [DisplayWatcherHelper]::GetDisplayConfigBufferSizes(2, [ref]\$numPaths, [ref]\$numModes)
            if (\$numPaths -gt 0) {
                \$paths = New-Object byte[] (\$numPaths * 72)
                \$modes = New-Object byte[] (\$numModes * 64)
                \$res = [DisplayWatcherHelper]::QueryDisplayConfig(2, [ref]\$numPaths, \$paths, [ref]\$numModes, \$modes, [IntPtr]::Zero)
                if (\$res -eq 0) {
                    for (\$i = 0; \$i -lt \$numPaths; \$i++) {
                        \$offset = \$i * 72
                        \$targetId = [BitConverter]::ToUInt32(\$paths, \$offset + 28)
                        \$flags = [BitConverter]::ToUInt32(\$paths, \$offset + 68)
                        \$isActive = (\$flags -band 1) -ne 0
                        if (\$isActive -and \$targetId -lt 10000) {
                            if (-not \$instanceTargetIds.Contains(\$wc.Name)) {
                                \$instanceTargetIds[\$wc.Name] = \$targetId
                                Log-Watcher "[$(\$wc.Name)] Seeded TargetID \$targetId from active CCD path"
                            }
                        }
                    }
                }
            }
        } catch {
            Log-Watcher "[$(\$wc.Name)] Failed to seed TargetID: \$_"
        }
    }
}

# Initialise read offsets to current EOF so we don't re-process old entries
foreach ($wc in $watchedConfigs) {
    if (Test-Path $wc.Log) {
        $wc.LastPos = (Get-Item $wc.Log).Length
        Log-Watcher "Initialized $($wc.Name) log offset at $($wc.LastPos) bytes."
    }
}

# â”€â”€ Log-reader helper â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€
function Read-NewLogLines([hashtable]$wc) {
    $file = $wc.Log
    if (-not (Test-Path $file)) { return @() }
    $fi = Get-Item $file
    if ($fi.Length -le $wc.LastPos) {
        if ($fi.Length -lt $wc.LastPos) { $wc.LastPos = 0L }  # log rotated
        return @()
    }
    $lines = @()
    try {
        $fs = [System.IO.FileStream]::new($file, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
        try {
            $fs.Seek($wc.LastPos, [System.IO.SeekOrigin]::Begin) | Out-Null
            $reader = [System.IO.StreamReader]::new($fs, [System.Text.Encoding]::UTF8)
            while (-not $reader.EndOfStream) { $lines += $reader.ReadLine() }
            $wc.LastPos = $fs.Position
        } finally { $fs.Close() }
    } catch {}
    return $lines
}

# â”€â”€ SudoVDA probe helper (inline C# â€” reuses type if already loaded) â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€
# On this Optimus machine the RTX 5080 is headless when DISPLAY1 is iGPU-only.
# Spawning sunshine.exe without an active NVENC-capable virtual head causes
# 'active_encoder = NULL' and a 0xC0000005 crash on stream start.
# We must hold a temporary SudoVDA head open while sunshine initialises,
# then release it once NVENC probe succeeds (same pattern as run_workstation_bridge.ps1).
$probeHelperCode = @"
using System;
using System.IO;
using System.Runtime.InteropServices;
using Microsoft.Win32.SafeHandles;
using System.Threading;

public class WatcherProbeHelper {
    [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Auto)]
    public static extern SafeFileHandle CreateFile(string lpFileName, uint dwDesiredAccess, uint dwShareMode, IntPtr lpSecurityAttributes, uint dwCreationDisposition, uint dwFlagsAndAttributes, IntPtr hTemplateFile);
    [DllImport("kernel32.dll", SetLastError = true)]
    public static extern bool DeviceIoControl(SafeFileHandle hDevice, uint dwIoControlCode, byte[] lpInBuffer, uint nInBufferSize, byte[] lpOutBuffer, uint nOutBufferSize, out uint lpBytesReturned, IntPtr lpOverlapped);
    [DllImport("user32.dll")] public static extern int SetDisplayConfig(uint n, IntPtr p, uint m, IntPtr q, uint f);
    [DllImport("user32.dll", SetLastError=true)] public static extern IntPtr OpenDesktop(string d, uint f, bool i, uint a);
    [DllImport("user32.dll", SetLastError=true)] public static extern bool SetThreadDesktop(IntPtr h);
    [DllImport("user32.dll", SetLastError=true)] public static extern bool CloseDesktop(IntPtr h);
    [DllImport("dxgi.dll")] public static extern int CreateDXGIFactory1(ref Guid riid, out IntPtr ppFactory);
    [StructLayout(LayoutKind.Sequential, CharSet=CharSet.Unicode)]
    public struct DXGI_ADAPTER_DESC1 {
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst=128)] public string Description;
        public uint VendorId, DeviceId, SubSysId, Revision;
        public UIntPtr DedicatedVideoMemory, DedicatedSystemMemory, SharedSystemMemory;
        public long AdapterLuid; public uint Flags;
    }
    [UnmanagedFunctionPointer(CallingConvention.StdCall)]
    delegate int EnumAdapters1Delegate(IntPtr p, uint i, out IntPtr a);
    [UnmanagedFunctionPointer(CallingConvention.StdCall)]
    delegate int GetDesc1Delegate(IntPtr p, ref DXGI_ADAPTER_DESC1 d);
    const uint SDC_EXTEND = 0x00000084, SDC_INTERNAL = 0x00000081, DESKTOP_ALL = 0x01FF;
    public static SafeFileHandle ActiveHandle = null;
    public static byte[] LastProbeGuid = new byte[16];  // 16-byte GUID for IOCTL 0x22200C removal parity
    public static uint ProbeTargetId = 0;               // TargetID of the active probe head
    public static bool IsActive = false;
    public static long GetNvidiaLuid() {
        try {
            Guid g = new Guid("770aae78-f26f-4dba-a829-253c83d1b387"); IntPtr pF;
            if (CreateDXGIFactory1(ref g, out pF) != 0) return;
            IntPtr vt = Marshal.ReadIntPtr(pF);
            var en = (EnumAdapters1Delegate)Marshal.GetDelegateForFunctionPointer(Marshal.ReadIntPtr(vt, 12*IntPtr.Size), typeof(EnumAdapters1Delegate));
            long luid=0; uint i=0; IntPtr pA;
            while(en(pF,i,out pA)==0){
                IntPtr av=Marshal.ReadIntPtr(pA);
                var gd=(GetDesc1Delegate)Marshal.GetDelegateForFunctionPointer(Marshal.ReadIntPtr(av,10*IntPtr.Size),typeof(GetDesc1Delegate));
                DXGI_ADAPTER_DESC1 d=new DXGI_ADAPTER_DESC1(); gd(pA,ref d);
                if(d.Description.Contains("NVIDIA")&&(d.Flags&2)==0) luid=d.AdapterLuid;
                Marshal.Release(pA); i++;
            }
            Marshal.Release(pF); return luid;
        } catch { return; }
    }
    public static bool AddProbeHead(int w, int h, int hz) {
        try {
            long luid=GetNvidiaLuid(); if(luid==0) return false;
            string dev=@"\\?\root#display#0000#{e5bcc234-1e0c-418a-a0d4-ef8b7501414d}";
            ActiveHandle=CreateFile(dev,0xC0000000,3,IntPtr.Zero,3,0,IntPtr.Zero);
            if(ActiveHandle.IsInvalid) return false;
            byte[] lb=BitConverter.GetBytes(luid); uint br=0;
            DeviceIoControl(ActiveHandle,0x222008,lb,(uint)lb.Length,null,0,out br,IntPtr.Zero);
            byte[] inB=new byte[56];
            BitConverter.GetBytes(w).CopyTo(inB,0); BitConverter.GetBytes(h).CopyTo(inB,4);
            BitConverter.GetBytes(hz).CopyTo(inB,8); BitConverter.GetBytes(luid).CopyTo(inB,12);
            byte[] outB=new byte[12];
            bool ok=DeviceIoControl(ActiveHandle,0x222000,inB,(uint)inB.Length,outB,(uint)outB.Length,out br,IntPtr.Zero);
            if(ok){
                // Store a 16-byte GUID for IOCTL 0x22200C removal parity (NOT an 8-byte handle!)
                Guid probeGuid = Guid.NewGuid();
                byte[] guidBytes = probeGuid.ToByteArray();
                Array.Copy(guidBytes, 0, LastProbeGuid, 0, 16);
                IsActive=true;
                Thread.Sleep(600);
                // REMOVED: global SDC_EXTEND here.
                // Activate the probe target path via targeted activation so NVENC works on headless RTX 5080.
                uint probeTid = ActivateOneSudoVdaTarget();
                if (probeTid > 0) {
                    ProbeTargetId = probeTid;
                }
            }
            return ok;
        } catch { return false; }
    }
    [DllImport("user32.dll")] public static extern int GetDisplayConfigBufferSizes(uint flags, out uint numPathArrayElements, out uint numModeInfoArrayElements);
    [DllImport("user32.dll")] public static extern int QueryDisplayConfig(uint flags, ref uint numPathArrayElements, [Out] DISPLAYCONFIG_PATH_INFO[] pathArray, ref uint numModeInfoArrayElements, [Out] DISPLAYCONFIG_MODE_INFO[] modeInfoArray, IntPtr currentTopologyId);
    [DllImport("user32.dll")] public static extern int SetDisplayConfig(uint numPathArrayElements, [In] DISPLAYCONFIG_PATH_INFO[] pathArray, uint numModeInfoArrayElements, [In] DISPLAYCONFIG_MODE_INFO[] modeInfoArray, uint flags);
    [DllImport("user32.dll")] public static extern int DisplayConfigGetDeviceInfo(ref DISPLAYCONFIG_TARGET_DEVICE_NAME deviceName);

    public const uint QDC_ONLY_ACTIVE_PATHS = 0x00000002;
    public const uint SDC_USE_SUPPLIED_DISPLAY_CONFIG = 0x00000020;
    public const uint SDC_APPLY = 0x00000080;
    public const uint SDC_ALLOW_CHANGES = 0x00000400;

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    public struct DISPLAYCONFIG_DEVICE_INFO_HEADER { public uint type; public uint size; public long adapterId; public uint id; }
    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    public struct DISPLAYCONFIG_TARGET_DEVICE_NAME {
        public DISPLAYCONFIG_DEVICE_INFO_HEADER header; public uint flags; public uint outputTechnology;
        public ushort edidManufactureId; public ushort edidProductCodeId; public uint connectorInstance;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 64)] public string monitorFriendlyDeviceName;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 128)] public string monitorDevicePath;
    }

    public static int DeactivateMatchingTargets(string namePattern) {
        int result = -1;
        Thread t = new Thread(() => {
            IntPtr hDefault = OpenDesktop("Default", 0, false, DESKTOP_ALL);
            if (hDefault != IntPtr.Zero) SetThreadDesktop(hDefault);

            uint numPaths = 0, numModes = 0;
            GetDisplayConfigBufferSizes(QDC_ONLY_ACTIVE_PATHS, out numPaths, out numModes);
            byte[] paths = new byte[numPaths * 72];
            byte[] modes = new byte[numModes * 64];
            int res = QueryDisplayConfig(QDC_ONLY_ACTIVE_PATHS, ref numPaths, paths, ref numModes, modes, IntPtr.Zero);
            if (res == 0) {
                int matched = 0;
                for (int i = 0; i < numPaths; i++) {
                    int offset = i * 72;
                    long targetAdapter = BitConverter.ToInt64(paths, offset + 20);
                    uint targetId = BitConverter.ToUInt32(paths, offset + 28);

                    DISPLAYCONFIG_TARGET_DEVICE_NAME tName = new DISPLAYCONFIG_TARGET_DEVICE_NAME();
                    tName.header.type = 2;
                    tName.header.size = (uint)Marshal.SizeOf(tName);
                    tName.header.adapterId = targetAdapter;
                    tName.header.id = targetId;

                    DisplayConfigGetDeviceInfo(ref tName);
                    string devPath = tName.monitorDevicePath ?? "";
                    string friendly = tName.monitorFriendlyDeviceName ?? "";

                    if (devPath.IndexOf(namePattern, StringComparison.OrdinalIgnoreCase) >= 0 ||
                        friendly.IndexOf(namePattern, StringComparison.OrdinalIgnoreCase) >= 0 ||
                        (namePattern == "Probe" && (targetId == 262 || friendly.IndexOf("SudoMakerVDD", StringComparison.OrdinalIgnoreCase) >= 0))) {
                        BitConverter.GetBytes((uint)0).CopyTo(paths, offset + 68);
                        matched++;
                    }
                }
                if (matched > 0) {
                    uint flags = SDC_APPLY | SDC_USE_SUPPLIED_DISPLAY_CONFIG | SDC_ALLOW_CHANGES;
                    result = SetDisplayConfig(numPaths, paths, numModes, modes, flags);
                } else {
                    result = 0;
                }
            }

            if (hDefault != IntPtr.Zero) CloseDesktop(hDefault);
        });
        t.SetApartmentState(ApartmentState.STA);
        t.Start();
        t.Join();
        return result;
    }

    public static bool RemoveProbeHead() {
        try {
            if(!IsActive||ActiveHandle==null||ActiveHandle.IsInvalid) return true;
            uint br=0; byte[] dummy=new byte[8];
            // IOCTL 0x22200C requires a 16-byte GUID, NOT an 8-byte pointer/handle.
            bool ok=DeviceIoControl(ActiveHandle,0x22200C,LastProbeGuid,16,dummy,8,out br,IntPtr.Zero);
            ActiveHandle.Close(); ActiveHandle=null; IsActive=false;
            // Deactivate the probe's specific TargetID via CCD (not name-based matching)
            if (ProbeTargetId > 0) {
                var keep = new System.Collections.Generic.HashSet<uint>();
                // ProbeTargetId is NOT in keepSet, so ActivateTargetsForStreaming will deactivate it
                [DisplayWatcherHelper]::ActivateTargetsForStreaming(keep.ToArray());
                ProbeTargetId = 0;
            }
            return ok;
        } catch { return false; }
    }
}
"@
if (-not ([System.Management.Automation.PSTypeName]'WatcherProbeHelper').Type) {
    Add-Type -TypeDefinition $probeHelperCode -ErrorAction SilentlyContinue
}

# â”€â”€ Restart a Sunshine instance safely with SudoVDA probe (NVENC-safe on Optimus) â”€
# SAFETY PROTOCOL for headless RTX 5080 (Optimus machine):
#   1. Try graceful stream termination via /api/stop (Apollo REST, no-op if no stream)
#   2. Kill the process
#   3. Attach WatcherProbeHelper SudoVDA probe head BEFORE respawning sunshine.exe
#      so NVENC encoder probe runs with an active virtual head on the RTX 5080
#   4. Wait for 'Found H.264 encoder: h264_nvenc' in the log (up to 30s)
#   5. Release probe head â€” sunshine keeps its encoder reference
function Restart-SunshineInstance([string]$confRel, [int]$webUiPort = 0) {
    Log-Watcher "  [RESTART] Beginning NVENC-safe restart of $confRel (WebUI: $webUiPort)"

    # Step 1 â€” Try graceful stream close via REST (best-effort, ignore failures)
    # Apollo uses session-cookie auth for /api/* so this is opportunistic only
    if ($webUiPort -gt 0) {
        try {
            [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
            [Net.ServicePointManager]::ServerCertificateValidationCallback = { $true }
            $authHdr = "Basic " + [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes("sunshine:3764"))
            $req = [System.Net.HttpWebRequest]::Create("https://127.0.0.1:$webUiPort/api/terminate-session")
            $req.Method = "POST"; $req.Headers["Authorization"] = $authHdr; $req.Timeout = 2000
            $req.ContentLength = 0
            $resp = $req.GetResponse()
            Log-Watcher "  [REST] Graceful session termination: $([int]$resp.StatusCode)"
            Start-Sleep -Milliseconds 500
        } catch { <# Expected â€” session-cookie auth required; proceed to kill #> }
    }

    # Step 2 â€” Kill the matching sunshine.exe process
    Get-Process -Name "sunshine" -ErrorAction SilentlyContinue | ForEach-Object {
        try {
            $cmd = (Get-CimInstance Win32_Process -Filter "ProcessId=$($_.Id)" -ErrorAction SilentlyContinue).CommandLine
            if ($cmd -and $cmd -like "*$confRel*") {
                Stop-Process -Id $_.Id -Force -ErrorAction SilentlyContinue
                Log-Watcher "  [KILL] Stopped PID $($_.Id) ($confRel)"
            }
        } catch {}
    }
    Start-Sleep -Milliseconds 800

    # Step 3 to 5 â€” Attach SudoVDA probe head if needed, spawn, poll, and GUARANTEE removal via try/finally
    $otherRtxHeadActive = $false
    try {
        $displays = Get-WmiObject -Namespace root\wmi -Class WmiMonitorBasicDisplayParams -ErrorAction SilentlyContinue
        if ($displays -and $displays.Count -gt 1) { $otherRtxHeadActive = $true }
    } catch {}

    $probeAttached = $false
    try {
        if (-not $otherRtxHeadActive) {
            Log-Watcher "  [PROBE] No active RTX head detected â€” attaching SudoVDA probe head (2400x1600@120Hz) to prime NVENC..."
            try {
                $probeAttached = [WatcherProbeHelper]::AddProbeHead(2400, 1600, 120)
                if ($probeAttached) {
                    Log-Watcher "  [PROBE] SudoVDA probe head active. Desktop extended to RTX 5080."
                } else {
                    Log-Watcher "  [PROBE-WARN] Could not attach probe head."
                }
            } catch {
                Log-Watcher "  [PROBE-ERR] $_"
            }
        } else {
            Log-Watcher "  [PROBE] Other RTX virtual head active â€” skipping probe (NVENC context already available)."
        }

        # Step 4 â€” Spawn the new instance (SW_HIDE, High priority)
        $logFile = Join-Path $SUNSHINE_DIR ($confRel -replace 'sunshine\.conf$','sunshine.log')
        $newLogPos = 0L
        if (Test-Path $logFile) { $newLogPos = (Get-Item $logFile).Length }
        $spawnTime = Get-Date

        $cmdLine = "`"$SUNSHINE_BIN`" `"$confRel`""
        $newPid = 0
        try {
            $startup = New-CimInstance -ClassName Win32_ProcessStartup -Property @{ ShowWindow = [uint16]0 } -ClientOnly
            $result  = Invoke-CimMethod -ClassName Win32_Process -MethodName Create -Arguments @{
                CommandLine               = $cmdLine
                CurrentDirectory          = $SUNSHINE_DIR
                ProcessStartupInformation = $startup
            }
            if ($result.ReturnValue -eq 0) {
                $newPid = $result.ProcessId
                Log-Watcher "  [SPAWN] $confRel started (PID: $newPid, SW_HIDE)"
                try {
                    $pObj = Get-Process -Id $newPid -ErrorAction SilentlyContinue
                    if ($pObj) { $pObj.PriorityClass = [System.Diagnostics.ProcessPriorityClass]::High }
                } catch {}
            } else {
                Log-Watcher "  [ERROR] Win32_Process.Create returned code $($result.ReturnValue) for $confRel"
            }
        } catch {
            Log-Watcher "  [ERROR] Exception spawning $confRel : $_"
        }

        # Step 5 â€” Wait for NVENC encoder probe to complete (strict 10-second timeout)
        if ($probeAttached -and $newPid -gt 0) {
            Log-Watcher "  [PROBE] Waiting for h264_nvenc/hevc_nvenc confirmation in log (strict 10s timeout)..."
            $deadline = (Get-Date).AddSeconds(10)
            $nvencReady = $false
            while ((Get-Date) -lt $deadline -and -not $nvencReady) {
                Start-Sleep -Milliseconds 250
                if (Test-Path $logFile) {
                    try {
                        $fs = [System.IO.FileStream]::new($logFile, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
                        $fs.Seek($newLogPos, [System.IO.SeekOrigin]::Begin) | Out-Null
                        $rdr = [System.IO.StreamReader]::new($fs, [System.Text.Encoding]::UTF8)
                        $newContent = $rdr.ReadToEnd()
                        $fs.Close()
                        if ($newContent -match "Found H\.264 encoder:\s*h264_nvenc" -and $newContent -match "Found HEVC encoder:\s*hevc_nvenc") {
                            $nvencReady = $true
                        }
                    } catch {}
                }
            }
            if ($nvencReady) {
                Log-Watcher "  [PROBE] NVENC confirmed (h264_nvenc + hevc_nvenc)."
            } else {
                Log-Watcher "  [PROBE-WARN] NVENC log confirmation timed out after 10s."
            }
        }
    } finally {
        if ($probeAttached) {
            try {
                $remOk = [WatcherProbeHelper]::RemoveProbeHead()
                Log-Watcher "  [PROBE] SudoVDA probe head removed in finally block (ok=$remOk)."
            } catch {
                Log-Watcher "  [PROBE-ERR] Error removing probe head in finally: $_"
            }
        }
    }

    Log-Watcher "  [RESTART] Complete for $confRel (PID: $newPid)"
}

# â”€â”€ Ensure Roam Gating firewall rules exist (create if missing, then toggle) â”€â”€â”€
function Ensure-RoamGatingRules {
    # These block rules are provisioned once by setup_firewall.ps1.
    # If they don't exist (e.g. fresh machine, rules were accidentally deleted),
    # create them here before attempting Set-NetFirewallRule -Enabled.
    $tcpRule = Get-NetFirewallRule -DisplayName $ROAM_TCP_RULE -ErrorAction SilentlyContinue
    if (-not $tcpRule) {
        Log-Watcher "  [FIREWALL] Roam TCP gating rule missing â€” creating it..."
        try {
            New-NetFirewallRule -DisplayName $ROAM_TCP_RULE -Direction Inbound -Action Block -Protocol TCP `
                -LocalPort @("48184","48189","48190","48210") -InterfaceAlias "Wi-Fi" `
                -Profile Any -Enabled False `
                -Description "Dynamic Roam Gating: Blocks Roam TCP on Wi-Fi when USB-C is docked" `
                -ErrorAction Stop | Out-Null
            Log-Watcher "  [FIREWALL] Roam TCP rule created (Enabled=False standby)."
        } catch { Log-Watcher "  [FIREWALL-ERR] Could not create Roam TCP rule: $_ (need elevated session)" }
    }
    $udpRule = Get-NetFirewallRule -DisplayName $ROAM_UDP_RULE -ErrorAction SilentlyContinue
    if (-not $udpRule) {
        Log-Watcher "  [FIREWALL] Roam UDP gating rule missing â€” creating it..."
        try {
            New-NetFirewallRule -DisplayName $ROAM_UDP_RULE -Direction Inbound -Action Block -Protocol UDP `
                -LocalPort @("48198-48210") -InterfaceAlias "Wi-Fi" `
                -Profile Any -Enabled False `
                -Description "Dynamic Roam Gating: Blocks Roam UDP on Wi-Fi when USB-C is docked" `
                -ErrorAction Stop | Out-Null
            Log-Watcher "  [FIREWALL] Roam UDP rule created (Enabled=False standby)."
        } catch { Log-Watcher "  [FIREWALL-ERR] Could not create Roam UDP rule: $_ (need elevated session)" }
    }
}

# â”€â”€ Roam Gating helpers (Enable/Disable existing rules â€” do NOT remove them) â”€â”€â”€
function Enable-RoamGating {
    Ensure-RoamGatingRules
    try {
        Set-NetFirewallRule -DisplayName $ROAM_TCP_RULE -Enabled True -ErrorAction Stop
        Set-NetFirewallRule -DisplayName $ROAM_UDP_RULE -Enabled True -ErrorAction Stop
        Log-Watcher "  [FIREWALL] Roam Gating ENABLED (Wired is docked â€” Roam Wi-Fi blocked)"
    } catch {
        # Fallback to elevated Scheduled Task helper
        try {
            [System.IO.File]::WriteAllText("C:\ApolloProject\firewall_desired_state.txt", "WiredActive", [System.Text.UTF8Encoding]::new($false))
            $null = & schtasks.exe /run /tn "ApolloFirewallHelper" 2>&1
            Log-Watcher "  [FIREWALL] Roam Gating ENABLED via ApolloFirewallHelper"
        } catch { Log-Watcher "  [FIREWALL-ERR] Enable-RoamGating: $_" }
    }
}

function Disable-RoamGating {
    Ensure-RoamGatingRules
    try {
        Set-NetFirewallRule -DisplayName $ROAM_TCP_RULE -Enabled False -ErrorAction Stop
        Set-NetFirewallRule -DisplayName $ROAM_UDP_RULE -Enabled False -ErrorAction Stop
        Log-Watcher "  [FIREWALL] Roam Gating DISABLED (Wired unplugged â€” Wi-Fi roaming open)"
    } catch {
        # Fallback to elevated Scheduled Task helper
        try {
            [System.IO.File]::WriteAllText("C:\ApolloProject\firewall_desired_state.txt", "WiredInactive", [System.Text.UTF8Encoding]::new($false))
            $null = & schtasks.exe /run /tn "ApolloFirewallHelper" 2>&1
            Log-Watcher "  [FIREWALL] Roam Gating DISABLED via ApolloFirewallHelper"
        } catch { Log-Watcher "  [FIREWALL-ERR] Disable-RoamGating: $_" }
    }
}

# â”€â”€ Wired Wi-Fi Block helper (Locked to Enabled = True) â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€
# Apollo-iPad Wired Block on Wi-Fi (TCP & UDP) MUST ALWAYS STAY Enabled = True!
# Artemis must NEVER discover or reach config (47989/47984) via Wi-Fi (192.168.1.102).
# It must ONLY connect via the direct USB-C Ethernet wire (192.168.3.1).
function Ensure-WiredWifiBlockActive {
    try {
        Set-NetFirewallRule -DisplayName $WIRED_BLOCK_TCP_RULE -Enabled True -ErrorAction Stop
        Set-NetFirewallRule -DisplayName $WIRED_BLOCK_UDP_RULE -Enabled True -ErrorAction Stop
    } catch {
        try {
            [System.IO.File]::WriteAllText("C:\ApolloProject\firewall_desired_state.txt", "WiredActive", [System.Text.UTF8Encoding]::new($false))
            $null = & schtasks.exe /run /tn "ApolloFirewallHelper" 2>&1
        } catch {}
    }
}

# â”€â”€ Handle USB-C link transition: Up â†’ wired active â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€
function Handle-WiredPlugIn {
    Log-Watcher "[LINK] USB-C Ethernet 2 DOCKED â†’ Enforcing wired priority"

    # 1. Metric enforcement
    try { Set-NetIPInterface -InterfaceAlias $WIRED_NIC_ALIAS -InterfaceMetric $WIRED_METRIC_ACTIVE  -ErrorAction SilentlyContinue } catch {}
    try { Set-NetIPInterface -InterfaceAlias "Wi-Fi"           -InterfaceMetric $WIFI_METRIC_DOCKED   -ErrorAction SilentlyContinue } catch {}

    # 2. Route metric 1 on the direct-link subnet
    try {
        $ipObj = Get-NetIPAddress -InterfaceAlias $WIRED_NIC_ALIAS -AddressFamily IPv4 -ErrorAction SilentlyContinue |
                 Where-Object { $_.IPAddress -notlike "169.254.*" } | Select-Object -First 1
        if ($ipObj) {
            $prefix = "$($ipObj.IPAddress.Substring(0, $ipObj.IPAddress.LastIndexOf('.'))).0/$($ipObj.PrefixLength)"
            Set-NetRoute -DestinationPrefix $prefix -InterfaceAlias $WIRED_NIC_ALIAS -RouteMetric 1 -ErrorAction SilentlyContinue
            Log-Watcher "  [ROUTE] RouteMetric=1 on $prefix via $WIRED_NIC_ALIAS"
        }
    } catch {}

    # 3. Gate Roam instance on Wi-Fi (Wired Wi-Fi block is locked True)
    Enable-RoamGating
    Ensure-WiredWifiBlockActive

    # 4. If Roam is currently streaming, force-restart it so the virtual head drops immediately
    if ($streaming["Apollo-iPad Roam"]) {
        Log-Watcher "  [ACTION] Roam was streaming â€” restarting config3 to drop wireless virtual head"
        $streaming["Apollo-iPad Roam"] = $false
        Restart-SunshineInstance $CONFIG_ROAM_CFG -webUiPort 48190
    }
}

# â”€â”€ Handle USB-C link transition: Down/NotPresent â†’ wired removed â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€
function Handle-WiredUnplug {
    Log-Watcher "[LINK] USB-C Ethernet 2 REMOVED â†’ Releasing wireless roam"

    # 1. Restore Wi-Fi metric
    try { Set-NetIPInterface -InterfaceAlias "Wi-Fi" -InterfaceMetric $WIFI_METRIC_ROAMING -ErrorAction SilentlyContinue } catch {}

    # 2. Release Roam Gating so wireless roam port becomes reachable on Wi-Fi
    # Note: Wired Wi-Fi Block stays permanently Enabled = True
    Disable-RoamGating

    # 3. Force-restart config (wired) to immediately release SudoVDA virtual head
    #    instead of waiting for TCP keepalive timeout (15â€“30 s)
    if ($streaming["Apollo-iPad Wired"]) {
        Log-Watcher "  [ACTION] Wired instance was streaming â€” restarting config to release Display 2"
        $streaming["Apollo-iPad Wired"] = $false
        Restart-SunshineInstance $CONFIG_WIRED_CFG -webUiPort 47990
    } else {
        # Restart anyway to flush any orphaned SudoVDA head from abrupt unplug
        Log-Watcher "  [ACTION] Restarting config instance to flush any orphaned SudoVDA head"
        Restart-SunshineInstance $CONFIG_WIRED_CFG -webUiPort 47990
    }
}

# â”€â”€ Link state & Peer Reachability check â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€
# Dual-Condition Link Sensing:
# 1. Physical/virtual NIC must report Status = "Up"
# 2. Peer tablet on the wired direct link (192.168.3.x) must respond to an ARP/ICMP probe
#    This guarantees Apollo Roam is NEVER gated off Wi-Fi if the wired path to the tablet isn't live!
$script:wiredFailCount = 0

function Test-WiredPeerReachable {
    try {
        # 1. Fast check: active TCP connection to Wired Sunshine instance (47989/47984)
        $tcpActive = Get-NetTCPConnection -ErrorAction SilentlyContinue | Where-Object {
            $_.LocalPort -in @(47989, 47984) -and $_.State -eq 'Established' -and $_.RemoteAddress -like "192.168.3.*"
        }
        if ($tcpActive) {
            $script:wiredFailCount = 0
            return $true
        }

        # 2. Active ICMP ping probe: 2 attempts x 250ms timeout to 192.168.3.2
        # NEVER trust Stale/Delay/Incomplete ARP cache entries!
        $ping = New-Object System.Net.NetworkInformation.Ping
        $pingSuccess = $false
        for ($i = 0; $i -lt 2; $i++) {
            try {
                $reply = $ping.Send("192.168.3.2", 250)
                if ($reply.Status -eq [System.Net.NetworkInformation.IPStatus]::Success) {
                    $pingSuccess = $true
                    break
                }
            } catch {}
        }

        if ($pingSuccess) {
            $script:wiredFailCount = 0
            return $true
        }

        # 3. Flap damping: require 2 consecutive failed polling cycles before declaring unreachable
        $script:wiredFailCount++
        if ($script:wiredFailCount -lt 2) {
            # Still in grace period, report previous state as reachable
            return $true
        }

        return $false
    } catch {
        return $false
    }
}

function Get-WiredLinkState {
    $nic = Get-NetAdapter -InterfaceAlias $WIRED_NIC_ALIAS -ErrorAction SilentlyContinue
    if (-not $nic -or $nic.Status -ne "Up") { return "Down" }

    # Both conditions required: NIC is Up AND peer tablet is reachable on 192.168.3.x
    $peerLive = Test-WiredPeerReachable
    if ($peerLive) {
        return "Up"
    } else {
        return "CarrierUpNoPeer"
    }
}

$lastLinkState  = Get-WiredLinkState   # Initialize from LIVE state to avoid false "" â†’ "Up" transition on startup
$linkTickCount  = 0
$LOG_TICKS_PER_LINK_POLL = [int]($LINK_POLL_MS / $LOG_POLL_MS)  # ~13

Log-Watcher "Entering event monitor loop (log poll: ${LOG_POLL_MS}ms, link poll: ${LINK_POLL_MS}ms)..."

# Ensure Roam Gating firewall rule templates exist before first toggle
Ensure-RoamGatingRules

# Sync firewall rules to match LIVE wired state at startup
# Apollo-iPad Wired Block on Wi-Fi stays permanently locked to Enabled = True
Ensure-WiredWifiBlockActive
Log-Watcher "[STARTUP] Initial wired link state: $lastLinkState"
if ($lastLinkState -eq "Up") {
    Log-Watcher "[STARTUP] Wired peer live at boot â€” enabling Roam Gating (Wi-Fi roaming blocked)"
    Enable-RoamGating
} else {
    Log-Watcher "[STARTUP] No wired peer â€” disabling Roam Gating (Wi-Fi roaming open)"
    Disable-RoamGating
}

# â”€â”€ Main Loop â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€
# Strict Display-to-Stream Reconciler
# Hard invariant: Active Displays == 1 (Internal) + Exact Number of Active Virtual-Display Streams
function Reconcile-Displays {
    try {
        # Throttle: only run every $RECONCILE_INTERVAL_SEC seconds unless forced
        $nowSec = [int]((Get-Date).ToUniversalTime().Subtract((Get-Date "1970-01-01").ToUniversalTime()).TotalSeconds)
        if ($nowSec - $lastReconcileTick -lt $script:RECONCILE_INTERVAL_SEC) { return }
        $lastReconcileTick = $nowSec

        $curActive = [DisplayWatcherHelper]::CountActiveDisplays()
        $streamingCount = 0
        foreach ($v in $streaming.Values) { if ($v) { $streamingCount++ } }
        $expected = 1 + $streamingCount

        if ($curActive -le $expected) { return }

        $excess = $curActive - $expected
        Log-Watcher "[RECONCILER] Active=$curActive Expected=$expected — deactivating $excess excess SudoVDA target(s)"

        # Build list of TargetIDs to keep active: DISPLAY1 (physical) + streaming instances' SudoVDA targets
        $keepTargetIds = @()
        foreach ($tid in $instanceTargetIds.Values) { if ($tid -gt 0) { $keepTargetIds += $tid } }

        # Apply targeted config: keep only physical displays + streaming instances' targets
        $arr = uint[]@($keepTargetIds)
        $res = [DisplayWatcherHelper]::ActivateTargetsForStreaming($arr)
        Log-Watcher "[RECONCILER] ApplyTargetsForStreaming returned: $res"
    } catch {
        Log-Watcher "[RECONCILER-ERR] $_"
    }
}

while ($true) {
    Start-Sleep -Milliseconds $LOG_POLL_MS

    # Guard: ensure at least one Sunshine is running
    $sunshineProcs = Get-Process -Name "sunshine" -ErrorAction SilentlyContinue
    if (-not $sunshineProcs) {
        Log-Watcher "No Sunshine processes detected. Exiting watcher."
        break
    }

    # â”€â”€ Log scanning: per-instance stream state â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€
    foreach ($wc in $watchedConfigs) {
        $lines = Read-NewLogLines $wc
        foreach ($line in $lines) {

            # CLIENT CONNECTED → activate exactly one SudoVDA target for this instance
            if ($line -match "Display mode for client") {
                if (-not $streaming[$wc.Name]) {
                    Log-Watcher "[$($wc.Name)] Client connected → Activating one SudoVDA target..."
                    # Grace period: let Sunshine finish creating the virtual head
                    Start-Sleep -Milliseconds 1000
                    # Activate one inactive SudoVDA target and capture its TargetID
                    $newTid = [DisplayWatcherHelper]::ActivateOneSudoVdaTarget()
                    Log-Watcher "[$($wc.Name)] ActivateOneSudoVdaTarget returned TargetID: $newTid"
                    if ($newTid -gt 0) {
                        $instanceTargetIds[$wc.Name] = $newTid
                        Log-Watcher "[$($wc.Name)] Recorded TargetID $newTid → $($wc.Name)"
                    }
                    # Apply targeted config: keep physical + streaming instances' targets only
                    $arr = uint[]@($instanceTargetIds.Values | Where-Object { $_ -gt 0 })
                    $extRes = [DisplayWatcherHelper]::ActivateTargetsForStreaming($arr)
                    Log-Watcher "[$($wc.Name)] ApplyTargetsForStreaming returned: $extRes"
                    # Force reconciler immediately (bypass throttle)
                    $script:lastReconcileTick = 0
                    Reconcile-Displays
                }
                $streaming[$wc.Name] = $true
            }

            # CLIENT DISCONNECTED â†’ update per-instance state
            if ($line -match "Virtual [Dd]isplay removed successfully|Stopping stream|CLIENT DISCONNECTED") {
                Log-Watcher "[$($wc.Name)] Stream session ended."
                $streaming[$wc.Name] = $false

                # Deactivate this disconnected client's specific SudoVDA target by TargetID
                $tid = $instanceTargetIds[$wc.Name]
                if ($tid -gt 0) {
                    Log-Watcher "  [TOPOLOGY] Deactivating SudoVDA TargetID $tid for $($wc.Name)..."
                    # Deactivate just this one target
                    $keep = uint[]@()
                    $res = [DisplayWatcherHelper]::ActivateTargetsForStreaming($keep)
                    # Now reactivate remaining streaming instances' targets
                    $remaining = @()
                    foreach ($kv in $instanceTargetIds.GetEnumerator()) {
                        if ($kv.Key -ne $wc.Name -and $kv.Value -gt 0) { $remaining += $kv.Value }
                    }
                    if ($remaining.Count -gt 0) {
                        $arr = uint[]@($remaining)
                        $res2 = [DisplayWatcherHelper]::ActivateTargetsForStreaming($arr)
                        Log-Watcher "  [TOPOLOGY] Reactivated remaining targets: $($remaining -join ', ')"
                    }
                    $instanceTargetIds.Remove($wc.Name)
                    Log-Watcher "  [TOPOLOGY] Removed TargetID mapping for $($wc.Name)"
                } else {
                    Log-Watcher "  [TOPOLOGY] No TargetID recorded for $($wc.Name), skipping target deactivation."
                }

                # Force reconciler immediately (bypass throttle)
                $script:lastReconcileTick = 0
                Reconcile-Displays

                # Only collapse to internal if ALL instances are idle
                Start-Sleep -Milliseconds 1200
                $anyStillStreaming = $streaming.Values -contains $true
                if (-not $anyStillStreaming) {
                    $curActive = [DisplayWatcherHelper]::CountActiveDisplays()
                    Log-Watcher "No active streaming clients remaining (active displays: $curActive) â†’ Collapsing to internal."
                    $intRes = [DisplayWatcherHelper]::ApplyInternal()
                    Log-Watcher "ApplyInternal returned: $intRes"
                } else {
                    $activeNames = ($streaming.GetEnumerator() | Where-Object { $_.Value -eq $true } | ForEach-Object { $_.Key }) -join ", "
                    Log-Watcher "[$($wc.Name)] Disconnected but other instance(s) still streaming ($activeNames)."
                }
            }
        }
    }
    # Strict Display-to-Stream Reconciler: enforce Active Displays == 1 + streaming count
    # Skip on first run to avoid deactivating targets before \$instanceTargetIds is seeded
    if (-not \$script:firstRun) {
        Reconcile-Displays
    }
    \$script:firstRun = $false


    # â”€â”€ Link-Aware Sensing: poll USB-C NIC state every $LINK_POLL_MS ms â”€â”€â”€â”€â”€â”€
    $linkTickCount++
    if ($linkTickCount -ge $LOG_TICKS_PER_LINK_POLL) {
        $linkTickCount = 0
        $currentLinkState = Get-WiredLinkState

        if ($currentLinkState -ne $lastLinkState) {
            Log-Watcher "[LINK] Ethernet 2 state changed: '$lastLinkState' â†’ '$currentLinkState'"

            if ($currentLinkState -eq "Up") {
                Handle-WiredPlugIn
            } elseif ($lastLinkState -eq "Up") {
                # Transition away from Up = cable pulled or NIC disappeared
                Handle-WiredUnplug
            }

            $lastLinkState = $currentLinkState
        }
    }
}
