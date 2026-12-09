# Apollo Multi-Screen Bridge - Dynamic Display Topology & Auto-Extend Watchdog
# v2.0 - Per-instance stream state tracking + Link-Aware Sensing (USB-C Ethernet 2 failover)
[CmdletBinding()]
param()

$ErrorActionPreference = "Continue"

$logDir         = "C:\ApolloProject"
$watcherLog     = Join-Path $logDir "display_watcher.log"
$MAX_LOG_BYTES  = 5MB

function Rotate-LogIfNeeded([string]$Path, [long]$MaxBytes = 5242880) {
    try {
        if (Test-Path $Path) {
            $fi = Get-Item $Path -ErrorAction SilentlyContinue
            if ($fi -and $fi.Length -gt $MaxBytes) {
                $oldPath = "$Path.old"
                if (Test-Path $oldPath) { Remove-Item $oldPath -Force -ErrorAction SilentlyContinue }
                Move-Item -LiteralPath $Path -Destination $oldPath -Force -ErrorAction Stop
            }
        }
    } catch {}
}

Rotate-LogIfNeeded -Path $watcherLog -MaxBytes $MAX_LOG_BYTES

# -- Wired-Failover Configuration -----------------------------------------------
$WIRED_NIC_ALIAS        = "Ethernet 2"       # USB-C direct-link NIC
$WIRED_METRIC_ACTIVE    = 2                  # Metric when USB-C docked
$WIRED_METRIC_INACTIVE  = 999               # Effectively disabled when absent
$WIFI_METRIC_DOCKED     = 50               # Wi-Fi deprioritised while wired
$WIFI_METRIC_ROAMING    = 30              # Wi-Fi normal when undocked
$SUNSHINE_DIR           = "C:\ApolloProject\Apollo"
$SUNSHINE_BIN           = "C:\ApolloProject\Apollo\sunshine.exe"
$LINK_POLL_MS           = 2000             # How often to poll NIC link state
$LOG_POLL_MS            = 150              # How often to poll sunshine logs
# -------------------------------------------------------------------------------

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

# -- C# CCD/Display Helper ------------------------------------------------------
$helperCode = @"
using System;
using System.Threading;
using System.Runtime.InteropServices;
using System.Collections.Generic;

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

    [DllImport("user32.dll")]
    public static extern int DisplayConfigGetDeviceInfo(ref DISPLAYCONFIG_TARGET_DEVICE_NAME deviceName);

    [StructLayout(LayoutKind.Sequential)]
    public struct LUID { public uint LowPart; public int HighPart; }

    [StructLayout(LayoutKind.Sequential)]
    public struct DISPLAYCONFIG_PATH_SOURCE_INFO { public LUID adapterId; public uint id; public uint modeInfoIdx; public uint statusFlags; }

    [StructLayout(LayoutKind.Sequential)]
    public struct DISPLAYCONFIG_PATH_TARGET_INFO { public LUID adapterId; public uint id; public uint modeInfoIdx; public uint outputTechnology; public uint rotation; public uint scaling; public uint refreshRateNumerator; public uint refreshRateDenominator; public uint scanLineOrdering; public int targetAvailable; public uint statusFlags; }

    [StructLayout(LayoutKind.Sequential)]
    public struct DISPLAYCONFIG_PATH_INFO { public DISPLAYCONFIG_PATH_SOURCE_INFO sourceInfo; public DISPLAYCONFIG_PATH_TARGET_INFO targetInfo; public uint flags; }

    [StructLayout(LayoutKind.Explicit, Size = 64)]
    public struct DISPLAYCONFIG_MODE_INFO { [FieldOffset(0)] public uint infoType; [FieldOffset(4)] public uint id; [FieldOffset(8)] public LUID adapterId; [FieldOffset(16)] public uint width; [FieldOffset(20)] public uint height; }

    public struct SudoTargetInfo {
        public uint TargetId;
        public uint Width;
        public uint Height;
        public string Friendly;
    }

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    public struct DISPLAYCONFIG_DEVICE_INFO_HEADER { public uint type; public uint size; public long adapterId; public uint id; }

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    public struct DISPLAYCONFIG_TARGET_DEVICE_NAME {
        public DISPLAYCONFIG_DEVICE_INFO_HEADER header; public uint flags; public uint outputTechnology;
        public ushort edidManufactureId; public ushort edidProductCodeId; public uint connectorInstance;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 64)] public string monitorFriendlyDeviceName;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 128)] public string monitorDevicePath;
    }

    const uint SDC_TOPOLOGY_EXTEND  = 0x00000004;
    const uint SDC_TOPOLOGY_INTERNAL = 0x00000001;
    const uint SDC_APPLY            = 0x00000080;
    const uint SDC_USE_SUPPLIED_DISPLAY_CONFIG = 0x00000020;
    const uint SDC_ALLOW_CHANGES    = 0x00000400;
    const uint QDC_ALL_PATHS        = 0x00000001;
    const uint QDC_ONLY_ACTIVE_PATHS = 0x00000002;
    const uint DISPLAYCONFIG_PATH_MODE_IDX_INVALID = 0xFFFFFFFF;
    const uint DESKTOP_ALL          = 0x01FF;

    public static int ApplyExtend() {
        int result = -1;
        Thread t = new Thread(() => {
            IntPtr hDefault = OpenDesktop("Default", 0, false, DESKTOP_ALL);
            if (hDefault != IntPtr.Zero) SetThreadDesktop(hDefault);
            result = SetDisplayConfig(0, null, 0, null, SDC_TOPOLOGY_EXTEND | SDC_APPLY);
            if (hDefault != IntPtr.Zero) CloseDesktop(hDefault);
        });
        t.SetApartmentState(ApartmentState.STA); t.Start(); t.Join();
        return result;
    }

    public static SudoTargetInfo[] GetActiveSudoTargets() {
        var list = new System.Collections.Generic.List<SudoTargetInfo>();
        try {
            uint numPaths = 0, numModes = 0;
            GetDisplayConfigBufferSizes(QDC_ONLY_ACTIVE_PATHS, out numPaths, out numModes);
            if (numPaths == 0) return list.ToArray();
            var activePaths = new DISPLAYCONFIG_PATH_INFO[numPaths];
            var activeModes = new DISPLAYCONFIG_MODE_INFO[numModes];
            if (QueryDisplayConfig(QDC_ONLY_ACTIVE_PATHS, ref numPaths, activePaths, ref numModes, activeModes, IntPtr.Zero) != 0) return list.ToArray();
            foreach (var path in activePaths) {
                if ((path.flags & 0x00000001) == 0 || path.targetInfo.id >= 10000) continue;
                uint w = 0, h = 0;
                uint sIdx = path.sourceInfo.modeInfoIdx;
                if (sIdx != DISPLAYCONFIG_PATH_MODE_IDX_INVALID && sIdx < numModes && activeModes[sIdx].infoType == 1) {
                    w = activeModes[sIdx].width;
                    h = activeModes[sIdx].height;
                }
                var tName = new DISPLAYCONFIG_TARGET_DEVICE_NAME();
                tName.header.type = 2;
                tName.header.size = (uint)Marshal.SizeOf(tName);
                tName.header.adapterId = ((long)path.targetInfo.adapterId.HighPart << 32) | (uint)path.targetInfo.adapterId.LowPart;
                tName.header.id = path.targetInfo.id;
                DisplayConfigGetDeviceInfo(ref tName);
                list.Add(new SudoTargetInfo { TargetId = path.targetInfo.id, Width = w, Height = h, Friendly = tName.monitorFriendlyDeviceName ?? "" });
            }
        } catch {}
        return list.ToArray();
    }

    public static int DeactivateProbeTargets() {
        return DeactivateProbeTargets(new uint[0]);
    }

    public static int DeactivateProbeTargets(uint[] protectedTargetIds) {
        int result = -1;
        Thread t = new Thread(() => {
            IntPtr hDefault = OpenDesktop("Default", 0, false, DESKTOP_ALL);
            if (hDefault != IntPtr.Zero) SetThreadDesktop(hDefault);

            uint numPaths = 0, numModes = 0;
            GetDisplayConfigBufferSizes(QDC_ONLY_ACTIVE_PATHS, out numPaths, out numModes);
            if (numPaths == 0) { if (hDefault != IntPtr.Zero) CloseDesktop(hDefault); result = 0; return; }

            var activePaths = new DISPLAYCONFIG_PATH_INFO[numPaths];
            var activeModes = new DISPLAYCONFIG_MODE_INFO[numModes];
            int res = QueryDisplayConfig(QDC_ONLY_ACTIVE_PATHS, ref numPaths, activePaths, ref numModes, activeModes, IntPtr.Zero);
            if (res != 0) { if (hDefault != IntPtr.Zero) CloseDesktop(hDefault); result = res; return; }

            var protectedSet = new System.Collections.Generic.HashSet<uint>(protectedTargetIds ?? new uint[0]);
            var finalPaths = new System.Collections.Generic.List<DISPLAYCONFIG_PATH_INFO>();
            int deactivated = 0;

            foreach (var path in activePaths) {
                uint targetId = path.targetInfo.id;
                bool isPhysical = targetId >= 10000;
                if (isPhysical || protectedSet.Contains(targetId)) {
                    finalPaths.Add(path);
                    continue;
                }

                uint w = 0, h = 0;
                uint sIdx = path.sourceInfo.modeInfoIdx;
                if (sIdx != DISPLAYCONFIG_PATH_MODE_IDX_INVALID && sIdx < numModes && activeModes[sIdx].infoType == 1) {
                    w = activeModes[sIdx].width;
                    h = activeModes[sIdx].height;
                }
                var tName = new DISPLAYCONFIG_TARGET_DEVICE_NAME();
                tName.header.type = 2;
                tName.header.size = (uint)Marshal.SizeOf(tName);
                tName.header.adapterId = ((long)path.targetInfo.adapterId.HighPart << 32) | (uint)path.targetInfo.adapterId.LowPart;
                tName.header.id = targetId;
                DisplayConfigGetDeviceInfo(ref tName);
                string friendly = tName.monitorFriendlyDeviceName ?? "";

                // Only deactivate genuine 800x600 SudoMakerVDD startup probe / ghost heads (or explicit "Probe" targets), NEVER client displays
                bool is800x600Sudo = (w == 800 && h == 600) && (friendly.Length == 0 || friendly.IndexOf("SudoMakerVDD", StringComparison.OrdinalIgnoreCase) >= 0);
                bool isNamedProbe = friendly.IndexOf("Probe", StringComparison.OrdinalIgnoreCase) >= 0;
                if (is800x600Sudo || isNamedProbe) {
                    var modifiedPath = path;
                    modifiedPath.flags = modifiedPath.flags & ~(uint)0x00000001;
                    finalPaths.Add(modifiedPath);
                    deactivated++;
                } else {
                    finalPaths.Add(path);
                }
            }

            if (deactivated == 0) {
                result = 0;
            } else {
                result = SetDisplayConfig((uint)finalPaths.Count, finalPaths.ToArray(), numModes, activeModes, SDC_APPLY | SDC_USE_SUPPLIED_DISPLAY_CONFIG | SDC_ALLOW_CHANGES);
            }
            if (hDefault != IntPtr.Zero) CloseDesktop(hDefault);
        });
        t.SetApartmentState(ApartmentState.STA); t.Start(); t.Join();
        return result;
    }

    public static int ActivateTargetsForStreaming(uint[] targetIdsToKeepActive) {
        int result = -1;
        Thread t = new Thread(() => {
            IntPtr hDefault = OpenDesktop("Default", 0, false, DESKTOP_ALL);
            if (hDefault != IntPtr.Zero) SetThreadDesktop(hDefault);

            uint numPaths = 0, numModes = 0;
            GetDisplayConfigBufferSizes(QDC_ONLY_ACTIVE_PATHS, out numPaths, out numModes);
            if (numPaths == 0) { if (hDefault != IntPtr.Zero) CloseDesktop(hDefault); result = 0; return; }

            var activePaths = new DISPLAYCONFIG_PATH_INFO[numPaths];
            var activeModes = new DISPLAYCONFIG_MODE_INFO[numModes];
            int res = QueryDisplayConfig(QDC_ONLY_ACTIVE_PATHS, ref numPaths, activePaths, ref numModes, activeModes, IntPtr.Zero);
            if (res != 0) { if (hDefault != IntPtr.Zero) CloseDesktop(hDefault); result = res; return; }

            var keepSet = new System.Collections.Generic.HashSet<uint>(targetIdsToKeepActive);

            var finalPaths = new System.Collections.Generic.List<DISPLAYCONFIG_PATH_INFO>();
            foreach (var path in activePaths) {
                uint targetId = path.targetInfo.id;
                bool isPhysical = targetId >= 10000;
                if (isPhysical || keepSet.Contains(targetId)) {
                    finalPaths.Add(path);
                } else {
                    var modifiedPath = path;
                    modifiedPath.flags = modifiedPath.flags & ~(uint)0x00000001;
                    finalPaths.Add(modifiedPath);
                }
            }

            result = SetDisplayConfig((uint)finalPaths.Count, finalPaths.ToArray(), numModes, activeModes, SDC_APPLY | SDC_USE_SUPPLIED_DISPLAY_CONFIG | SDC_ALLOW_CHANGES);
            if (hDefault != IntPtr.Zero) CloseDesktop(hDefault);
        });
        t.SetApartmentState(ApartmentState.STA); t.Start(); t.Join();
        return result;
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
            int sudoActive = 0;
            for (int i = 0; i < pAct; i++) {
                if ((paths[i].flags & 0x00000001) != 0 && paths[i].targetInfo.id < 10000) sudoActive++;
            }
            return 1 + sudoActive;
        } catch { return 1; }
    }
}
"@

if (-not ([System.Management.Automation.PSTypeName]'DisplayWatcherHelper').Type) {
    Add-Type -TypeDefinition $helperCode -ErrorAction SilentlyContinue
}

$wupHelperCode = @"
using System;
using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading;
using System.Threading.Tasks;
using Microsoft.Win32.SafeHandles;

public class WupSyncHelper {
    [StructLayout(LayoutKind.Sequential)]
    public struct DEVPROPKEY {
        public Guid fmtid;
        public uint pid;
    }

    public delegate bool EnumWindowsProc(IntPtr hWnd, IntPtr lParam);

    [DllImport("cfgmgr32.dll", CharSet = CharSet.Unicode)]
    public static extern int CM_Locate_DevNodeW(out uint pdnDevInst, string pDeviceID, uint ulFlags);

    [DllImport("cfgmgr32.dll", CharSet = CharSet.Unicode)]
    public static extern int CM_Get_DevNode_PropertyW(uint dnDevInst, ref DEVPROPKEY PropertyKey, out uint PropertyType, byte[] PropertyBuffer, ref uint PropertyBufferSize, uint ulFlags);

    [DllImport("cfgmgr32.dll", CharSet = CharSet.Unicode)]
    public static extern int CM_Get_Device_ID_List_SizeW(out uint pulLen, string pszFilter, uint ulFlags);

    [DllImport("cfgmgr32.dll", CharSet = CharSet.Unicode)]
    public static extern int CM_Get_Device_ID_ListW(string pszFilter, char[] Buffer, uint BufferLen, uint ulFlags);

    [StructLayout(LayoutKind.Sequential)]
    public struct SYSTEMTIME { public ushort wYear, wMonth, wDayOfWeek, wDay, wHour, wMinute, wSecond, wMilliseconds; }

    [StructLayout(LayoutKind.Sequential)]
    public struct BLUETOOTH_FIND_RADIO_PARAMS { public int dwSize; }

    [StructLayout(LayoutKind.Sequential)]
    public struct BLUETOOTH_DEVICE_SEARCH_PARAMS {
        public int dwSize;
        [MarshalAs(UnmanagedType.Bool)] public bool fReturnAuthenticated, fReturnRemembered, fReturnUnknown, fReturnConnected, fIssueInquiry;
        public byte cTimeoutMultiplier;
        public IntPtr hRadio;
    }

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    public struct BLUETOOTH_DEVICE_INFO {
        public int dwSize;
        public ulong Address;
        public uint ulClassofDevice;
        [MarshalAs(UnmanagedType.Bool)] public bool fConnected, fRemembered, fAuthenticated;
        public SYSTEMTIME stLastSeen, stLastUsed;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 248)] public string szName;
    }

    [DllImport("bthprops.cpl", SetLastError = true)]
    public static extern IntPtr BluetoothFindFirstRadio(ref BLUETOOTH_FIND_RADIO_PARAMS p, out IntPtr hRadio);

    [DllImport("bthprops.cpl", SetLastError = true)]
    public static extern bool BluetoothFindRadioClose(IntPtr hFind);

    [DllImport("bthprops.cpl", SetLastError = true)]
    public static extern IntPtr BluetoothFindFirstDevice(ref BLUETOOTH_DEVICE_SEARCH_PARAMS p, ref BLUETOOTH_DEVICE_INFO d);

    [DllImport("bthprops.cpl", SetLastError = true)]
    public static extern bool BluetoothFindNextDevice(IntPtr hFind, ref BLUETOOTH_DEVICE_INFO d);

    [DllImport("bthprops.cpl", SetLastError = true)]
    public static extern bool BluetoothFindDeviceClose(IntPtr hFind);

    [DllImport("kernel32.dll", SetLastError = true)]
    public static extern bool CloseHandle(IntPtr h);

    [DllImport("user32.dll", SetLastError = true)]
    public static extern IntPtr OpenDesktop(string lpszDesktop, uint dwFlags, bool fInherit, uint dwDesiredAccess);

    [DllImport("user32.dll", SetLastError = true)]
    public static extern bool SetThreadDesktop(IntPtr hDesktop);

    [DllImport("user32.dll", SetLastError = true)]
    public static extern bool CloseDesktop(IntPtr hDesktop);

    [DllImport("user32.dll")]
    public static extern bool EnumWindows(EnumWindowsProc enumProc, IntPtr lParam);

    [DllImport("user32.dll")]
    public static extern uint GetWindowThreadProcessId(IntPtr hWnd, out uint lpdwProcessId);

    [DllImport("user32.dll", CharSet = CharSet.Auto)]
    public static extern int GetClassName(IntPtr hWnd, StringBuilder lpClassName, int nMaxCount);

    [DllImport("user32.dll", CharSet = CharSet.Auto)]
    public static extern int GetWindowText(IntPtr hWnd, StringBuilder lpString, int nMaxCount);

    [DllImport("user32.dll")]
    public static extern bool IsWindowVisible(IntPtr hWnd);

    [DllImport("user32.dll")]
    public static extern IntPtr GetForegroundWindow();

    [DllImport("user32.dll")]
    public static extern bool SetForegroundWindow(IntPtr hWnd);

    [DllImport("user32.dll")]
    public static extern bool BringWindowToTop(IntPtr hWnd);

    [DllImport("user32.dll")]
    public static extern bool ShowWindow(IntPtr hWnd, int nCmdShow);

    [DllImport("user32.dll")]
    public static extern bool IsIconic(IntPtr hWnd);

    [DllImport("user32.dll")]
    public static extern bool AttachThreadInput(uint idAttach, uint idAttachTo, bool fAttach);

    [DllImport("user32.dll")]
    public static extern bool AllowSetForegroundWindow(int dwProcessId);

    [DllImport("user32.dll")]
    public static extern bool SetWindowPos(IntPtr hWnd, IntPtr hWndInsertAfter, int X, int Y, int cx, int cy, uint uFlags);

    [DllImport("kernel32.dll")]
    public static extern uint GetCurrentThreadId();

    [StructLayout(LayoutKind.Sequential)]
    public struct XINPUT_GAMEPAD { public ushort wButtons; public byte bLeftTrigger, bRightTrigger; public short sThumbLX, sThumbLY, sThumbRX, sThumbRY; }

    [StructLayout(LayoutKind.Sequential)]
    public struct XINPUT_STATE { public uint dwPacketNumber; public XINPUT_GAMEPAD Gamepad; }

    [DllImport("xinput1_4.dll")]
    public static extern uint XInputGetState(uint dwUserIndex, ref XINPUT_STATE pState);

    // Undocumented ordinal 100: same as XInputGetState but includes the Guide/Home bit (0x0400).
    [DllImport("xinput1_4.dll", EntryPoint = "#100")]
    public static extern uint XInputGetStateEx(uint dwUserIndex, ref XINPUT_STATE pState);

    private static volatile bool _guideMonitorStarted = false;
    private static volatile bool _guideLatched = false;
    private static volatile bool _activityLatched = false;

    // Real user input (button, trigger, or stick beyond deadzone) on any XInput slot.
    public static bool IsActiveInput() {
        try {
            for (uint i = 0; i < 4; i++) {
                var st = new XINPUT_STATE();
                if (XInputGetState(i, ref st) != 0) continue;
                var g = st.Gamepad;
                if (g.wButtons != 0) return true;
                if (g.bLeftTrigger > 60 || g.bRightTrigger > 60) return true;
                if (Math.Abs((int)g.sThumbLX) > 12000 || Math.Abs((int)g.sThumbLY) > 12000) return true;
                if (Math.Abs((int)g.sThumbRX) > 12000 || Math.Abs((int)g.sThumbRY) > 12000) return true;
            }
        } catch {}
        return false;
    }

    public static bool ConsumeActivityLatch() {
        if (_activityLatched) { _activityLatched = false; return true; }
        return false;
    }

    public static bool IsGuidePressed() {
        try {
            for (uint i = 0; i < 4; i++) {
                var st = new XINPUT_STATE();
                if (XInputGetStateEx(i, ref st) == 0 && (st.Gamepad.wButtons & 0x0400) != 0) {
                    return true;
                }
            }
        } catch {}
        return false;
    }

    public static void StartGuideMonitor() {
        if (_guideMonitorStarted) return;
        _guideMonitorStarted = true;
        Thread t = new Thread(() => {
            bool prev = false;
            bool prevAct = false;
            while (true) {
                bool cur = IsGuidePressed();
                if (cur && !prev) {
                    _guideLatched = true;
                }
                prev = cur;
                bool act = IsActiveInput();
                if (act && !prevAct) {
                    _activityLatched = true;
                }
                prevAct = act;
                Thread.Sleep(40);
            }
        });
        t.IsBackground = true;
        t.Start();
    }

    public static bool ConsumeGuideLatch() {
        if (_guideLatched) {
            _guideLatched = false;
            return true;
        }
        return false;
    }

    public static bool IsSteamBigPictureOpen() {
        return FocusOrCheckBigPicture(false) != 0;
    }

    // Returns: 0 = not open, 1 = open in background (and brought to front if focusIfBehind), 2 = already foreground
    public static int FocusOrCheckBigPicture(bool focusIfBehind) {
        int status = 0;
        try {
            Thread t = new Thread(() => {
                IntPtr hDesk = OpenDesktop("Default", 0, false, 0x01FF);
                if (hDesk != IntPtr.Zero) SetThreadDesktop(hDesk);
                IntPtr fg = GetForegroundWindow();
                bool fgIsSteam = false;
                if (fg != IntPtr.Zero) {
                    var fgSb = new StringBuilder(256);
                    GetWindowText(fg, fgSb, 256);
                    if (fgSb.ToString().IndexOf("Big Picture", StringComparison.OrdinalIgnoreCase) >= 0) fgIsSteam = true;
                    // Any Steam-owned window (Big Picture, its Home/Guide menu, Quick Access, keyboard, overlay)
                    // counts as "Steam has focus": never yank focus away from it.
                    try {
                        uint fgPid = 0;
                        GetWindowThreadProcessId(fg, out fgPid);
                        if (fgPid != 0) {
                            string pn = Process.GetProcessById((int)fgPid).ProcessName;
                            if (pn.Equals("steamwebhelper", StringComparison.OrdinalIgnoreCase) || pn.Equals("steam", StringComparison.OrdinalIgnoreCase) || pn.Equals("gameoverlayui", StringComparison.OrdinalIgnoreCase)) fgIsSteam = true;
                        }
                    } catch {}
                }
                IntPtr bpHwnd = IntPtr.Zero;
                EnumWindows((hWnd, lParam) => {
                    if (!IsWindowVisible(hWnd)) return true;
                    var sb = new StringBuilder(256);
                    GetWindowText(hWnd, sb, 256);
                    if (sb.ToString().IndexOf("Big Picture", StringComparison.OrdinalIgnoreCase) >= 0) {
                        bpHwnd = hWnd;
                        return false;
                    }
                    return true;
                }, IntPtr.Zero);
                if (bpHwnd != IntPtr.Zero && fgIsSteam) {
                    status = 2;
                } else if (bpHwnd != IntPtr.Zero) {
                    status = 1;
                    if (focusIfBehind) {
                        AllowSetForegroundWindow(-1);
                        if (IsIconic(bpHwnd)) ShowWindow(bpHwnd, 9);
                        else ShowWindow(bpHwnd, 5);
                        uint dummy = 0;
                        uint fgTid = fg != IntPtr.Zero ? GetWindowThreadProcessId(fg, out dummy) : 0;
                        uint curTid = GetCurrentThreadId();
                        if (fgTid != 0 && fgTid != curTid) AttachThreadInput(curTid, fgTid, true);
                        SetWindowPos(bpHwnd, new IntPtr(-1), 0, 0, 0, 0, 0x0001 | 0x0002 | 0x0040);
                        SetWindowPos(bpHwnd, new IntPtr(-2), 0, 0, 0, 0, 0x0001 | 0x0002 | 0x0040);
                        BringWindowToTop(bpHwnd);
                        SetForegroundWindow(bpHwnd);
                        if (fgTid != 0 && fgTid != curTid) AttachThreadInput(curTid, fgTid, false);
                    }
                }
                if (hDesk != IntPtr.Zero) CloseDesktop(hDesk);
            });
            t.Start();
            t.Join();
        } catch {}
        return status;
    }

    [DllImport("user32.dll")]
    public static extern bool PostMessage(IntPtr hWnd, uint Msg, IntPtr wParam, IntPtr lParam);

    public static string GetPresentWupHidId() {
        try {
            // 1. Fast kernel Bluetooth state check (<5ms, zero RF inquiry)
            bool btConn = false;
            var rp = new BLUETOOTH_FIND_RADIO_PARAMS { dwSize = Marshal.SizeOf(typeof(BLUETOOTH_FIND_RADIO_PARAMS)) };
            IntPtr hRadio;
            IntPtr hFindR = BluetoothFindFirstRadio(ref rp, out hRadio);
            if (hFindR != IntPtr.Zero) {
                BluetoothFindRadioClose(hFindR);
                var sp = new BLUETOOTH_DEVICE_SEARCH_PARAMS {
                    dwSize = Marshal.SizeOf(typeof(BLUETOOTH_DEVICE_SEARCH_PARAMS)),
                    fReturnAuthenticated = true, fReturnRemembered = true, fReturnUnknown = false, fReturnConnected = true,
                    fIssueInquiry = false, cTimeoutMultiplier = 0, hRadio = hRadio
                };
                var di = new BLUETOOTH_DEVICE_INFO { dwSize = Marshal.SizeOf(typeof(BLUETOOTH_DEVICE_INFO)) };
                IntPtr hDev = BluetoothFindFirstDevice(ref sp, ref di);
                if (hDev != IntPtr.Zero) {
                    do {
                        if (di.szName != null && di.szName.IndexOf("Nintendo RVL", StringComparison.OrdinalIgnoreCase) >= 0 && di.fConnected) {
                            btConn = true;
                            break;
                        }
                        di = new BLUETOOTH_DEVICE_INFO { dwSize = Marshal.SizeOf(typeof(BLUETOOTH_DEVICE_INFO)) };
                    } while (BluetoothFindNextDevice(hDev, ref di));
                    BluetoothFindDeviceClose(hDev);
                }
                CloseHandle(hRadio);
            }
            if (!btConn) return "";

            // 2. Confirm HID child devnode (VID_057E PID_0330) is PRESENT via CM_GETIDLIST_FILTER_PRESENT (0x100)
            //    This ensures Windows PnP finished creating the HID interface BEFORE WiinUPro launches.
            uint len = 0;
            if (CM_Get_Device_ID_List_SizeW(out len, null, 0x00000100) != 0 || len == 0) return "";
            var buf = new char[len];
            if (CM_Get_Device_ID_ListW(null, buf, len, 0x00000100) != 0) return "";
            foreach (string id in new string(buf).Split(new char[] { '\0' }, StringSplitOptions.RemoveEmptyEntries)) {
                if (id.StartsWith("HID\\", StringComparison.OrdinalIgnoreCase) &&
                    id.IndexOf("057E", StringComparison.OrdinalIgnoreCase) >= 0 &&
                    id.IndexOf("0330", StringComparison.OrdinalIgnoreCase) >= 0) {
                    return id;
                }
            }
        } catch {}
        return "";
    }

    public static bool IsWupConnected() {
        return !string.IsNullOrEmpty(GetPresentWupHidId());
    }

    public static void CloseProcessGraceful(uint targetPid) {
        Thread t = new Thread(() => {
            IntPtr hDesk = OpenDesktop("Default", 0, false, 0x01FF);
            if (hDesk != IntPtr.Zero) SetThreadDesktop(hDesk);
            EnumWindows((hWnd, lParam) => {
                uint pid; GetWindowThreadProcessId(hWnd, out pid);
                if (pid == targetPid) {
                    var cls = new StringBuilder(256);
                    GetClassName(hWnd, cls, 256);
                    if (cls.ToString().StartsWith("HwndWrapper")) {
                        PostMessage(hWnd, 0x0010, IntPtr.Zero, IntPtr.Zero);
                    }
                }
                return true;
            }, IntPtr.Zero);
            if (hDesk != IntPtr.Zero) CloseDesktop(hDesk);
        });
        t.Start();
        t.Join();
    }

    // --- HID 0x3D Enforcer + ScpVBus Zombie Cleaner + Unelevated Launcher ---
    [StructLayout(LayoutKind.Sequential)]
    public struct SP_DEVICE_INTERFACE_DATA { public uint cbSize; public Guid InterfaceClassGuid; public uint Flags; public IntPtr Reserved; }

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    public struct STARTUPINFO_WUP {
        public int cb; public string lpReserved, lpDesktop, lpTitle;
        public int dwX, dwY, dwXSize, dwYSize, dwXCountChars, dwYCountChars, dwFillAttribute, dwFlags;
        public short wShowWindow, cbReserved2;
        public IntPtr lpReserved2, hStdInput, hStdOutput, hStdError;
    }

    [StructLayout(LayoutKind.Sequential)]
    public struct PROCESS_INFORMATION_WUP { public IntPtr hProcess, hThread; public int dwProcessId, dwThreadId; }

    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    public static extern SafeFileHandle CreateFile(string fn, uint acc, uint share, IntPtr sec, uint disp, uint flags, IntPtr tmpl);

    [DllImport("kernel32.dll", SetLastError = true)]
    public static extern bool ReadFile(SafeFileHandle h, byte[] buf, uint n, out uint read, IntPtr ov);

    [DllImport("kernel32.dll", SetLastError = true)]
    public static extern bool CancelIoEx(SafeFileHandle h, IntPtr ov);

    [DllImport("kernel32.dll", SetLastError = true)]
    public static extern bool DeviceIoControl(SafeFileHandle h, uint code, byte[] inB, uint inSz, byte[] outB, uint outSz, out uint ret, IntPtr ov);

    [DllImport("hid.dll", SetLastError = true)]
    public static extern bool HidD_SetOutputReport(SafeFileHandle h, byte[] buf, uint n);

    [DllImport("setupapi.dll", SetLastError = true)]
    public static extern IntPtr SetupDiGetClassDevs(ref Guid g, IntPtr e, IntPtr h, uint f);

    [DllImport("setupapi.dll", SetLastError = true)]
    public static extern bool SetupDiEnumDeviceInterfaces(IntPtr d, IntPtr i, ref Guid g, uint idx, ref SP_DEVICE_INTERFACE_DATA did);

    [DllImport("setupapi.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    public static extern bool SetupDiGetDeviceInterfaceDetail(IntPtr d, ref SP_DEVICE_INTERFACE_DATA did, byte[] buf, uint sz, out uint req, IntPtr devInfo);

    [DllImport("setupapi.dll", SetLastError = true)]
    public static extern bool SetupDiDestroyDeviceInfoList(IntPtr d);

    [DllImport("user32.dll")]
    public static extern IntPtr GetShellWindow();

    [DllImport("kernel32.dll", SetLastError = true)]
    public static extern IntPtr OpenProcess(uint access, bool inherit, uint pid);

    [DllImport("advapi32.dll", SetLastError = true)]
    public static extern bool OpenProcessToken(IntPtr proc, uint access, out IntPtr token);

    [DllImport("advapi32.dll", SetLastError = true)]
    public static extern bool DuplicateTokenEx(IntPtr existingToken, uint access, IntPtr attrs, int impLevel, int tokenType, out IntPtr newToken);

    [DllImport("advapi32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    public static extern bool CreateProcessWithTokenW(IntPtr token, uint logonFlags, string appName, string cmdLine, uint flags, IntPtr env, string curDir, ref STARTUPINFO_WUP si, out PROCESS_INFORMATION_WUP pi);

    // Returns: 0 = already 0x3D/0x34/0x35, 1 = switched from 0x30 -> 0x3D, 2 = idle/timeout, -1 = open/write error
    public static int CheckAndFixWupHidMode(string hidInstanceId, bool forceSend) {
        if (string.IsNullOrEmpty(hidInstanceId)) return -1;
        string devPath = "\\\\?\\" + hidInstanceId.ToLower().Replace("\\", "#") + "#{4d1e55b2-f16f-11cf-88cb-001111000030}";
        SafeFileHandle h = null;
        try {
            h = CreateFile(devPath, 0xC0000000u, 3u, IntPtr.Zero, 3u, 0u, IntPtr.Zero);
            if (h.IsInvalid) return -1;
            if (!forceSend) {
                byte[] buf = new byte[22];
                uint rd = 0;
                var task = Task.Run(() => ReadFile(h, buf, 22, out rd, IntPtr.Zero));
                if (!task.Wait(45)) {
                    try { CancelIoEx(h, IntPtr.Zero); } catch {}
                    return 2;
                }
                if (rd > 0 && (buf[0] == 0x3D || buf[0] == 0x34 || buf[0] == 0x35)) {
                    return 0;
                }
                // Only a genuine buttons-only stream (0x30) means nobody set a data mode. Status (0x20),
                // memory-read (0x21) and ack (0x22) replies belong to WiinUPro's own connect handshake:
                // overwriting the report mode then leaves WiinUPro with a frozen virtual pad.
                if (rd == 0 || buf[0] != 0x30) return 2;
            }
            byte[] rpt = new byte[22];
            rpt[0] = 0x12; rpt[1] = 0x04; rpt[2] = 0x3D;
            bool ok = HidD_SetOutputReport(h, rpt, 22);
            return ok ? 1 : -1;
        } catch {
            return -1;
        } finally {
            if (h != null && !h.IsInvalid) { try { h.Close(); } catch {} }
        }
    }

    public static int UnplugStaleScpSlots() {
        int unplugged = 0;
        SafeFileHandle h = null;
        try {
            Guid g = new Guid("F679F562-3164-42CE-A4DB-E7DDBE723909");
            IntPtr devs = SetupDiGetClassDevs(ref g, IntPtr.Zero, IntPtr.Zero, 0x12);
            if (devs == IntPtr.Zero || devs == new IntPtr(-1)) return 0;
            string busPath = null;
            try {
                var did = new SP_DEVICE_INTERFACE_DATA { cbSize = (uint)Marshal.SizeOf(typeof(SP_DEVICE_INTERFACE_DATA)) };
                if (SetupDiEnumDeviceInterfaces(devs, IntPtr.Zero, ref g, 0, ref did)) {
                    uint req = 0;
                    SetupDiGetDeviceInterfaceDetail(devs, ref did, null, 0, out req, IntPtr.Zero);
                    if (req > 0) {
                        byte[] dbuf = new byte[req];
                        BitConverter.GetBytes(IntPtr.Size == 8 ? 8 : 6).CopyTo(dbuf, 0);
                        if (SetupDiGetDeviceInterfaceDetail(devs, ref did, dbuf, req, out req, IntPtr.Zero)) {
                            busPath = Encoding.Unicode.GetString(dbuf, 4, (int)req - 4).TrimEnd('\0');
                        }
                    }
                }
            } finally {
                SetupDiDestroyDeviceInfoList(devs);
            }
            if (string.IsNullOrEmpty(busPath)) return 0;
            h = CreateFile(busPath, 0xC0000000u, 3u, IntPtr.Zero, 3u, 0x40000000u, IntPtr.Zero);
            if (h.IsInvalid) return 0;
            for (int serial = 1; serial <= 4; serial++) {
                byte[] buf = new byte[16];
                BitConverter.GetBytes(16).CopyTo(buf, 0);
                BitConverter.GetBytes(serial).CopyTo(buf, 4);
                uint ret = 0;
                if (DeviceIoControl(h, 0x002A4004u, buf, 16, buf, 16, out ret, IntPtr.Zero)) unplugged++;
            }
        } catch {} finally {
            if (h != null && !h.IsInvalid) { try { h.Close(); } catch {} }
        }
        return unplugged;
    }

    // Reads one raw Pro Controller report. Returns [ok, buttonsPressedMask, lx, ly, rx, ry]; ok=0 on failure.
    public static int[] ReadRawProSample(string hidInstanceId) {
        int[] res = new int[6];
        if (string.IsNullOrEmpty(hidInstanceId)) return res;
        string devPath = "\\\\?\\" + hidInstanceId.ToLower().Replace("\\", "#") + "#{4d1e55b2-f16f-11cf-88cb-001111000030}";
        SafeFileHandle h = null;
        try {
            h = CreateFile(devPath, 0x80000000u, 3u, IntPtr.Zero, 3u, 0u, IntPtr.Zero);
            if (h.IsInvalid) return res;
            byte[] buf = new byte[22];
            uint rd = 0;
            var task = Task.Run(() => ReadFile(h, buf, 22, out rd, IntPtr.Zero));
            if (!task.Wait(150)) { try { CancelIoEx(h, IntPtr.Zero); } catch {} return res; }
            int off = buf[0] == 0x3D ? 1 : ((buf[0] == 0x34 || buf[0] == 0x32) ? 3 : (buf[0] == 0x35 ? 6 : -1));
            if (rd < 12 || off < 0) return res;
            res[0] = 1;
            res[2] = buf[off] | (buf[off + 1] << 8);
            res[3] = buf[off + 4] | (buf[off + 5] << 8);
            res[4] = buf[off + 2] | (buf[off + 3] << 8);
            res[5] = buf[off + 6] | (buf[off + 7] << 8);
            res[1] = ((buf[off + 8] | (buf[off + 9] << 8)) ^ 0xFFFF) & 0xFFFF;
        } catch {} finally {
            if (h != null && !h.IsInvalid) { try { h.Close(); } catch {} }
        }
        return res;
    }

    // Returns [connectedMask, slot0Pkt, otherPktSum]
    public static long[] GetXInputSlotHealth() {
        long mask = 0, s0 = 0, rest = 0;
        try {
            for (uint i = 0; i < 4; i++) {
                var st = new XINPUT_STATE();
                if (XInputGetState(i, ref st) == 0) {
                    mask |= (1L << (int)i);
                    if (i == 0) s0 = st.dwPacketNumber;
                    else rest += st.dwPacketNumber;
                }
            }
        } catch {}
        return new long[] { mask, s0, rest };
    }

    public static int LaunchProcessUnelevated(string exePath, string workDir, short showCmd) {
        IntPtr hShell = IntPtr.Zero, hTok = IntPtr.Zero, hPrim = IntPtr.Zero;
        PROCESS_INFORMATION_WUP pi = new PROCESS_INFORMATION_WUP();
        try {
            IntPtr shellWnd = GetShellWindow();
            uint shellPid = 0;
            if (shellWnd != IntPtr.Zero) GetWindowThreadProcessId(shellWnd, out shellPid);
            if (shellPid == 0) {
                var exps = Process.GetProcessesByName("explorer");
                if (exps.Length > 0) shellPid = (uint)exps[0].Id;
            }
            if (shellPid == 0) return 0;
            hShell = OpenProcess(0x0400u, false, shellPid);
            if (hShell == IntPtr.Zero) return 0;
            if (!OpenProcessToken(hShell, 0x0002u, out hTok)) return 0;
            if (!DuplicateTokenEx(hTok, 0x02000000u, IntPtr.Zero, 2, 1, out hPrim)) return 0;
            var si = new STARTUPINFO_WUP();
            si.cb = Marshal.SizeOf(typeof(STARTUPINFO_WUP));
            si.dwFlags = 1;
            si.wShowWindow = showCmd;
            string cmd = "\"" + exePath + "\"";
            if (!CreateProcessWithTokenW(hPrim, 0, exePath, cmd, 0x00000010u, IntPtr.Zero, workDir, ref si, out pi)) return 0;
            return pi.dwProcessId;
        } catch {
            return 0;
        } finally {
            if (pi.hThread != IntPtr.Zero) CloseHandle(pi.hThread);
            if (pi.hProcess != IntPtr.Zero) CloseHandle(pi.hProcess);
            if (hPrim != IntPtr.Zero) CloseHandle(hPrim);
            if (hTok != IntPtr.Zero) CloseHandle(hTok);
            if (hShell != IntPtr.Zero) CloseHandle(hShell);
        }
    }
}
"@

if (-not ([System.Management.Automation.PSTypeName]'WupSyncHelper').Type) {
    Add-Type -TypeDefinition $wupHelperCode -ErrorAction SilentlyContinue
}

function Ensure-WupPrefsSeeded {
    try {
        $wiinDir = Join-Path $env:APPDATA "WiinUPro"
        $wupProfile = Join-Path $PSScriptRoot "..\config\ProController_profile.wup"
        if (-not (Test-Path $wupProfile)) { $wupProfile = Join-Path $env:USERPROFILE "Documents\ProController_profile.wup" }
        if (-not ((Test-Path $wiinDir) -and (Test-Path $wupProfile))) { return }

        $prefsPath = Join-Path $wiinDir "prefs.config"
        $prefsChanged = $false
        $prefsObj = $null
        if (Test-Path $prefsPath) {
            try { $prefsObj = Get-Content $prefsPath -Raw | ConvertFrom-Json } catch {}
        }
        $knownList = [System.Collections.Generic.List[string]]::new()
        if ($prefsObj -and $prefsObj.KnownDevices) {
            foreach ($kd in $prefsObj.KnownDevices) { $knownList.Add($kd) }
        }

        foreach ($hd in (Get-PnpDevice -PresentOnly -ErrorAction SilentlyContinue | Where-Object { $_.InstanceId -match '057E.*0330' -and $_.InstanceId -match '^HID\\' })) {
            $devId = "\\?\" + $hd.InstanceId.ToLower().Replace('\', '#') + "#{4d1e55b2-f16f-11cf-88cb-001111000030}"
            if (-not $knownList.Contains($devId)) {
                $knownList.Add($devId)
                $prefsChanged = $true
            }
            if ($devId -match '(vid&[^#]+#[^#]+)#\{') {
                $prefFile = Join-Path $wiinDir ($Matches[1] + ".pref")
                $needWrite = -not (Test-Path $prefFile)
                if (-not $needWrite) {
                    $raw = [System.IO.File]::ReadAllText($prefFile)
                    if ($raw -match '"autoConnect"\s*:\s*false' -or $raw -match '"defaultProfile"\s*:\s*null') { $needWrite = $true }
                }
                if ($needWrite) {
                    $prefObj = [ordered]@{
                        deviceId          = $devId
                        defaultProfile    = $wupProfile
                        nickname          = "WiiuPro"
                        icon              = "ProController_black_24.png"
                        autoConnect       = $true
                        calibrationFiles  = @{}
                        extensionProfiles = @("", $null, $null, $null, $null, $null)
                    }
                    [System.IO.File]::WriteAllText($prefFile, ($prefObj | ConvertTo-Json -Depth 5), [System.Text.UTF8Encoding]::new($false))
                    Log-Watcher "[WIINUPRO] Seeded/healed WUP-005 pref: $($Matches[1]).pref"
                }
            }
        }

        if ($prefsObj -and $prefsChanged) {
            $prefsObj.KnownDevices = $knownList.ToArray()
            [System.IO.File]::WriteAllText($prefsPath, ($prefsObj | ConvertTo-Json -Depth 5), [System.Text.UTF8Encoding]::new($false))
        }
    } catch {
        Log-Watcher "[WIINUPRO-ERR] Ensure-WupPrefsSeeded: $_"
    }
}

function Resync-WiinUPro {
    param([string]$Reason = "reconnect")
    $wiinExe = "C:\Program Files\WiinUPro\WiinUPro.exe"
    if (-not (Test-Path $wiinExe)) { return }

    Log-Watcher "[WUP-005] Triggering WiinUPro auto-sync ($Reason)..."
    $running = @(Get-Process -Name "WiinUPro" -ErrorAction SilentlyContinue)
    foreach ($wp in $running) {
        try {
            [WupSyncHelper]::CloseProcessGraceful([uint32]$wp.Id)
            $deadline = (Get-Date).AddMilliseconds(2500)
            while ((Get-Date) -lt $deadline) {
                if (-not (Get-Process -Id $wp.Id -ErrorAction SilentlyContinue)) { break }
                Start-Sleep -Milliseconds 100
            }
            if (Get-Process -Id $wp.Id -ErrorAction SilentlyContinue) {
                Stop-Process -Id $wp.Id -Force -ErrorAction SilentlyContinue
                Log-Watcher "  [WUP-005] Forced stop fallback for PID $($wp.Id)"
            } else {
                Log-Watcher "  [WUP-005] Gracefully closed WiinUPro PID $($wp.Id) (ScpVBus slot released)"
            }
        } catch {}
    }

    # HidHide: keep every Wii U Pro HID instance hidden from all apps except WiinUPro, so Steam Big Picture
    # (steamwebhelper/SDL) cannot take the controller over when it gains focus. Idempotent; instance IDs can
    # change on reconnect (&2 -> &4), so re-apply on every resync.
    try {
        $hhCli = 'C:\Program Files\Nefarius Software Solutions\HidHide\x64\HidHideCLI.exe'
        if (Test-Path $hhCli) {
            $hhDevs = @(Get-PnpDevice -PresentOnly -ErrorAction SilentlyContinue | Where-Object { $_.InstanceId -match '^HID\\.*057E.*0330' })
            $hhList = (& $hhCli --dev-list 2>$null) -join "`n"
            foreach ($hd in $hhDevs) {
                if ($hhList -notmatch [regex]::Escape($hd.InstanceId)) {
                    & $hhCli --dev-hide $hd.InstanceId 2>$null | Out-Null
                    Log-Watcher "  [WUP-005] HidHide: hid new controller instance $($hd.InstanceId)"
                }
            }
            & $hhCli --app-reg "C:\Program Files\WiinUPro\WiinUPro.exe" 2>$null | Out-Null
            & $hhCli --cloak-on 2>$null | Out-Null
        }
    } catch { Log-Watcher "  [WUP-005-ERR] HidHide apply failed: $_" }

    $unplugged = [WupSyncHelper]::UnplugStaleScpSlots()
    if ($unplugged -gt 0) { Log-Watcher "  [WUP-005] Cleared ScpVBus virtual slots ($unplugged)" }

    Ensure-WupPrefsSeeded
    Start-Sleep -Milliseconds 300

    try {
        $unelPid = [WupSyncHelper]::LaunchProcessUnelevated($wiinExe, "C:\Program Files\WiinUPro", 7)
        if ($unelPid -gt 0) {
            $script:wupLastLaunch = Get-Date
            $script:wupForce3dAt = $script:wupLastLaunch.AddMilliseconds(4500)
            Log-Watcher "  [WUP-005] Relaunched WiinUPro UNELEVATED PID=$unelPid"
        } else {
            $si = New-CimInstance -ClassName Win32_ProcessStartup -Property @{ ShowWindow = [uint16]7 } -ClientOnly
            $r = Invoke-CimMethod -ClassName Win32_Process -MethodName Create -Arguments @{
                CommandLine               = "`"$wiinExe`""
                CurrentDirectory          = "C:\Program Files\WiinUPro"
                ProcessStartupInformation = $si
            }
            $script:wupLastLaunch = Get-Date
            $script:wupForce3dAt = $script:wupLastLaunch.AddMilliseconds(4500)
            Log-Watcher "  [WUP-005] Relaunched WiinUPro fallback PID=$($r.ProcessId) ReturnValue=$($r.ReturnValue)"
        }
    } catch {
        Log-Watcher "  [WUP-005-ERR] Relaunch failed: $_"
    }
}

$script:lastWupHidId = [WupSyncHelper]::GetPresentWupHidId()
$script:lastWupConnected = -not [string]::IsNullOrEmpty($script:lastWupHidId)
$script:wupMissingSince = [DateTime]::MinValue
$script:wupLastLaunch = Get-Date
$script:wupForce3dAt = if ($script:lastWupConnected) { (Get-Date).AddMilliseconds(1500) } else { [DateTime]::MinValue }
$script:wupHidCheckTick = 0
$script:wupTickCount = 0
$script:lastGuidePressed = $false
$script:lastBigPicLaunch = [DateTime]::MinValue
$script:lastActivityFocus = [DateTime]::MinValue
$script:wupPendingResyncAt = [DateTime]::MinValue
$script:wupPendingReason = ""
$script:wupRawPrev = $null
$script:wupPktPrev = -1
$script:wupFreezeStrikes = 0
[WupSyncHelper]::StartGuideMonitor()
Log-Watcher "[WUP-005] Initial Bluetooth+HID state: Connected=$($script:lastWupConnected) HidId=$($script:lastWupHidId)"

# Config4 (Apollo-Main Mirror) Optimus auto-heal state
$config4LogInfo = @{ Name = "Apollo-Main Mirror"; Log = "C:\ApolloProject\Apollo\config4\sunshine.log"; LastPos = 0L }
if (Test-Path $config4LogInfo.Log) { $config4LogInfo.LastPos = (Get-Item $config4LogInfo.Log).Length }
$script:lastConfig4Heal = [DateTime]::MinValue
$script:config4FocusAt = [DateTime]::MinValue
$script:config4FocusUntil = [DateTime]::MinValue

# -- Watched log files & per-instance state -------------------------------------
$watchedConfigs = @(
    @{ Name = "Apollo-iMac";   Log = "C:\ApolloProject\Apollo\config2\sunshine.log"; LastPos = 0L },
    @{ Name = "Apollo-Xiaomi"; Log = "C:\ApolloProject\Apollo\config3\sunshine.log"; LastPos = 0L }
)

# Per-instance streaming state: $true = client actively streaming
$streaming = @{
    "Apollo-iMac"   = $false
    "Apollo-Xiaomi" = $false
}

# Track which SudoVDA TargetID belongs to which streaming instance
$instanceTargetIds = @{}
$postConnectCleanups = @{}

# Throttle & grace state for Reconcile-Displays
$lastReconcileTick = 0
$script:RECONCILE_INTERVAL_SEC = 10
$script:connectGraceUntil = [DateTime]::MinValue
$script:firstRun = $true

# Probe state tracking for SudoVDA head (startup NVENC probe only)
$script:probeActive = $false
$script:probeUntil = [DateTime]::MinValue

# -- Seed $streaming from last session state in each log -----------------------------------------------------------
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

# Seed $instanceTargetIds from currently active SudoVDA targets for streaming instances
# Prevents Reconcile-Displays from deactivating targets that belong to live streams
foreach ($wc in $watchedConfigs) {
    if ($streaming[$wc.Name]) {
        try {
            $numPaths = 0; $numModes = 0
            [DisplayWatcherHelper]::GetDisplayConfigBufferSizes(2, [ref]$numPaths, [ref]$numModes)
            if ($numPaths -gt 0) {
                $paths = New-Object byte[] ($numPaths * 72)
                $modes = New-Object byte[] ($numModes * 64)
                $res = [DisplayWatcherHelper]::QueryDisplayConfig(2, [ref]$numPaths, $paths, [ref]$numModes, $modes, [IntPtr]::Zero)
                if ($res -eq 0) {
                    for ($i = 0; $i -lt $numPaths; $i++) {
                        $offset = $i * 72
                        $targetId = [BitConverter]::ToUInt32($paths, $offset + 28)
                        $flags = [BitConverter]::ToUInt32($paths, $offset + 68)
                        $isActive = ($flags -band 1) -ne 0
                        if ($isActive -and $targetId -lt 10000) {
                            if (-not $instanceTargetIds.Contains($wc.Name)) {
                                $instanceTargetIds[$wc.Name] = $targetId
                                Log-Watcher "[$($wc.Name)] Seeded TargetID $targetId from active CCD path"
                            }
                        }
                    }
                }
            }
        } catch {
            Log-Watcher "[$($wc.Name)] Failed to seed TargetID: $_"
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

# -- Log-reader helper (rotation/truncation safe) -------------------------------
function Read-NewLogLines([hashtable]$wc) {
    $file = $wc.Log
    if (-not (Test-Path $file)) {
        $wc.LastPos = 0L
        return @()
    }
    $fi = Get-Item $file -ErrorAction SilentlyContinue
    if (-not $fi) { return @() }
    if ($fi.Length -lt $wc.LastPos) {
        $wc.LastPos = 0L  # log rotated or truncated; reset immediately and read new content
        Log-Watcher "[$($wc.Name)] Log truncated/rotated (size=$($fi.Length)) -> reset offset to 0"
    }
    if ($fi.Length -le $wc.LastPos) { return @() }
    $lines = @()
    try {
        $fs = [System.IO.FileStream]::new($file, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
        try {
            $fs.Seek($wc.LastPos, [System.IO.SeekOrigin]::Begin) | Out-Null
            $reader = [System.IO.StreamReader]::new($fs, [System.Text.Encoding]::UTF8)
            while (-not $reader.EndOfStream) { $lines += $reader.ReadLine() }
            $wc.LastPos = $fs.Position
        } finally { $fs.Close() }
    } catch {
        Log-Watcher "[$($wc.Name)] Read-NewLogLines error: $_"
    }
    return $lines
}

# -- SudoVDA probe helper (inline C#  -  reuses type if already loaded) -----------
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
            if (CreateDXGIFactory1(ref g, out pF) != 0) return 0;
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
        } catch { return 0; }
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
            }
            return ok;
        } catch { return false; }
    }
    [DllImport("user32.dll")] public static extern int GetDisplayConfigBufferSizes(uint flags, out uint numPathArrayElements, out uint numModeInfoArrayElements);
    [DllImport("user32.dll")] public static extern int QueryDisplayConfig(uint flags, ref uint numPathArrayElements, [Out] byte[] pathArray, ref uint numModeInfoArrayElements, [Out] byte[] modeInfoArray, IntPtr currentTopologyId);
    [DllImport("user32.dll")] public static extern int SetDisplayConfig(uint numPathArrayElements, [In] byte[] pathArray, uint numModeInfoArrayElements, [In] byte[] modeInfoArray, uint flags);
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
                DeactivateMatchingTargets("Probe");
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

# -- Restart a Sunshine instance safely with SudoVDA probe (NVENC-safe on Optimus) -
# SAFETY PROTOCOL for headless RTX 5080 (Optimus machine):
#   1. Try graceful stream termination via /api/stop (Apollo REST, no-op if no stream)
#   2. Kill the process
#   3. Attach WatcherProbeHelper SudoVDA probe head BEFORE respawning sunshine.exe
#      so NVENC encoder probe runs with an active virtual head on the RTX 5080
#   4. Wait for 'Found H.264 encoder: h264_nvenc' in the log (up to 30s)
#   5. Release probe head  -  sunshine keeps its encoder reference
function Restart-SunshineInstance([string]$confRel, [int]$webUiPort = 0) {
    Log-Watcher "  [RESTART] Beginning NVENC-safe restart of $confRel (WebUI: $webUiPort)"

    # Step 1  -  Try graceful stream close via REST (best-effort, ignore failures)
    # Apollo uses session-cookie auth for /api/* so this is opportunistic only
    if ($webUiPort -gt 0 -and $env:APOLLO_WEBUI_USER -and $env:APOLLO_WEBUI_PASS) {
        try {
            [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
            [Net.ServicePointManager]::ServerCertificateValidationCallback = { $true }
            $authHdr = "Basic " + [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes("$($env:APOLLO_WEBUI_USER):$($env:APOLLO_WEBUI_PASS)"))
            $req = [System.Net.HttpWebRequest]::Create("https://127.0.0.1:$webUiPort/api/terminate-session")
            $req.Method = "POST"; $req.Headers["Authorization"] = $authHdr; $req.Timeout = 2000
            $req.ContentLength = 0
            $resp = $req.GetResponse()
            Log-Watcher "  [REST] Graceful session termination: $([int]$resp.StatusCode)"
            Start-Sleep -Milliseconds 500
        } catch { <# Expected  -  session-cookie auth required; proceed to kill #> }
    }

    # Step 2  -  Kill the matching sunshine.exe process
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

    # Step 3 to 5  -  Attach SudoVDA probe head if needed, spawn, poll, and GUARANTEE removal via try/finally
    $otherRtxHeadActive = $false
    try {
        $displays = Get-WmiObject -Namespace root\wmi -Class WmiMonitorBasicDisplayParams -ErrorAction SilentlyContinue
        if ($displays -and $displays.Count -gt 1) { $otherRtxHeadActive = $true }
    } catch {}

    $probeAttached = $false
    try {
        if (-not $otherRtxHeadActive) {
            Log-Watcher "  [PROBE] No active RTX head detected  -  attaching SudoVDA probe head (2400x1600@120Hz) to prime NVENC..."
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
            Log-Watcher "  [PROBE] Other RTX virtual head active  -  skipping probe (NVENC context already available)."
        }

        # Step 4  -  Spawn the new instance (SW_HIDE, High priority)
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

        # Step 5  -  Wait for NVENC encoder probe to complete (strict 10-second timeout)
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

# -- Handle USB-C link transition: Up -> enforce wired priority (Wi-Fi stays open) --
function Handle-WiredPlugIn {
    Log-Watcher "[LINK] USB-C Ethernet 2 DOCKED  ->  Enforcing wired priority (Wi-Fi open for failover)"

    # 1. Metric enforcement (Ethernet 2 metric 2 < Wi-Fi metric 50 -> wired wins automatically)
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
}

# -- Handle USB-C link transition: Down/NotPresent -> restore normal Wi-Fi metric --
function Handle-WiredUnplug {
    Log-Watcher "[LINK] USB-C Ethernet 2 REMOVED  ->  Restoring Wi-Fi metric $WIFI_METRIC_ROAMING (Apollo-Xiaomi open on Wi-Fi/Tailscale)"
    try { Set-NetIPInterface -InterfaceAlias "Wi-Fi" -InterfaceMetric $WIFI_METRIC_ROAMING -ErrorAction SilentlyContinue } catch {}
}

# -- Link state & Peer Reachability check ---------------------------------------
$script:wiredFailCount = 0

function Test-WiredPeerReachable {
    try {
        # 1. Fast check: active TCP connection to Apollo-Xiaomi over direct-link IP (48189/48184)
        $tcpActive = Get-NetTCPConnection -ErrorAction SilentlyContinue | Where-Object {
            $_.LocalPort -in @(48189, 48184) -and $_.State -eq 'Established' -and $_.RemoteAddress -like "10.77.2.*"
        }
        if ($tcpActive) {
            $script:wiredFailCount = 0
            return $true
        }

        # 2. Active ICMP ping probe: 2 attempts x 250ms timeout to 10.77.2.2
        $ping = New-Object System.Net.NetworkInformation.Ping
        $pingSuccess = $false
        for ($i = 0; $i -lt 2; $i++) {
            try {
                $reply = $ping.Send("10.77.2.2", 250)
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

        $script:wiredFailCount++
        if ($script:wiredFailCount -lt 2) {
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

    $peerLive = Test-WiredPeerReachable
    if ($peerLive) {
        return "Up"
    } else {
        return "CarrierUpNoPeer"
    }
}

$lastLinkState  = Get-WiredLinkState
$linkTickCount  = 0
$LOG_TICKS_PER_LINK_POLL = [int]($LINK_POLL_MS / $LOG_POLL_MS)

Log-Watcher "Entering event monitor loop (log poll: ${LOG_POLL_MS}ms, link poll: ${LINK_POLL_MS}ms)..."

Log-Watcher "[STARTUP] Initial wired link state: $lastLinkState (Apollo-Xiaomi open on Wired + Wi-Fi + Tailscale)"
if ($lastLinkState -eq "Up") {
    Handle-WiredPlugIn
} else {
    try { Set-NetIPInterface -InterfaceAlias "Wi-Fi" -InterfaceMetric $WIFI_METRIC_ROAMING -ErrorAction SilentlyContinue } catch {}
}

function Get-ProtectedTargetIds {
    $ids = @()
    foreach ($tid in $instanceTargetIds.Values) {
        if ($tid -gt 0) { $ids += [uint32]$tid }
    }
    return [uint32[]]$ids
}

function Sync-ClientTargetId([string]$InstanceName, [uint32[]]$OtherIds) {
    try {
        $otherSet = [System.Collections.Generic.HashSet[uint32]]::new()
        foreach ($oid in $OtherIds) { if ($oid -gt 0) { [void]$otherSet.Add($oid) } }
        $activeSudo = [DisplayWatcherHelper]::GetActiveSudoTargets()
        foreach ($st in $activeSudo) {
            if (-not $otherSet.Contains($st.TargetId)) {
                $isSmallProbe = ($st.Width -eq 800 -and $st.Height -eq 600)
                if (-not $isSmallProbe) {
                    $instanceTargetIds[$InstanceName] = [uint32]$st.TargetId
                    Log-Watcher "[$InstanceName] Mapped live SudoVDA TargetID=$($st.TargetId) ($($st.Width)x$($st.Height), '$($st.Friendly)')"
                    return $true
                }
            }
        }
    } catch {}
    return $false
}

# -- Main Loop ------------------------------------------------------------------
# Strict Display-to-Stream Reconciler
# Hard invariant: Active Displays == 1 (Internal) + Exact Number of Active Virtual-Display Streams
function Reconcile-Displays {
    param([switch]$Force)
    try {
        $now = Get-Date
        if (-not $Force) {
            $nowSec = [int]($now.ToUniversalTime().Subtract((Get-Date "1970-01-01").ToUniversalTime()).TotalSeconds)
            if ($nowSec -lt ($script:lastReconcileTick + $script:RECONCILE_INTERVAL_SEC)) { return }
            $script:lastReconcileTick = $nowSec
        }

        # Never interfere during the 8s startup NVENC probe window or 6s client-connect grace window
        if ($now -lt $script:probeUntil -or $now -lt $script:connectGraceUntil) { return }

        $keepTargetIds = Get-ProtectedTargetIds
        $streamingCount = 0
        $allMapped = $true
        foreach ($kv in $streaming.GetEnumerator()) {
            if ($kv.Value) {
                $streamingCount++
                if (-not ($instanceTargetIds.ContainsKey($kv.Key) -and $instanceTargetIds[$kv.Key] -gt 0)) {
                    $allMapped = $false
                }
            }
        }
        $expected = 1 + $streamingCount

        # Always sweep orphaned 800x600 SudoMakerVDD probe heads outside probe window
        $curActive = [DisplayWatcherHelper]::CountActiveDisplays()
        if ($curActive -gt $expected) {
            $probeRes = [DisplayWatcherHelper]::DeactivateProbeTargets($keepTargetIds)
            $afterProbe = [DisplayWatcherHelper]::CountActiveDisplays()
            if ($afterProbe -lt $curActive) {
                Log-Watcher "[RECONCILER] Swept orphaned 800x600 SudoMakerVDD probe(s): Active $curActive -> $afterProbe (Expected=$expected, res=$probeRes)"
            }
            $curActive = $afterProbe
        }

        if ($curActive -le $expected) { return }

        # Only cull extra non-probe SudoVDA targets once every live stream's TargetID is confirmed
        if ($streamingCount -gt 0 -and (-not $allMapped)) {
            Log-Watcher "[RECONCILER] Skipping cull (Active=$curActive Expected=$expected): waiting for active stream TargetID mapping"
            return
        }

        $excess = $curActive - $expected
        Log-Watcher "[RECONCILER] Active=$curActive Expected=$expected  -  deactivating $excess excess non-streaming SudoVDA target(s) (keep=$($keepTargetIds -join ','))"
        $res = [DisplayWatcherHelper]::ActivateTargetsForStreaming($keepTargetIds)
        Log-Watcher "[RECONCILER] ActivateTargetsForStreaming returned: $res"
    } catch {
        Log-Watcher "[RECONCILER-ERR] $_"
    }
}

$script:logRotateTick = 0
$dhcpLog = Join-Path $logDir "dhcp_responder.log"

while ($true) {
    Start-Sleep -Milliseconds $LOG_POLL_MS

    # Periodic log self-rotation (~every 5 minutes = 2000 ticks @ 150ms)
    $script:logRotateTick++
    if ($script:logRotateTick -ge 2000) {
        $script:logRotateTick = 0
        Rotate-LogIfNeeded -Path $watcherLog -MaxBytes $MAX_LOG_BYTES
        Rotate-LogIfNeeded -Path $dhcpLog    -MaxBytes $MAX_LOG_BYTES
    }

    # Guard: ensure at least one Sunshine is running
    try {
        $sunshineProcs = Get-Process -Name "sunshine" -ErrorAction SilentlyContinue
        if (-not $sunshineProcs) {
            Log-Watcher "No Sunshine processes detected. Exiting watcher."
            break
        }
    } catch {
        Log-Watcher "[LOOP-ERR] Sunshine process check failed: $_"
    }

    # -- Log scanning: per-instance stream state ------------------------------
    try {
        foreach ($wc in $watchedConfigs) {
            $lines = Read-NewLogLines $wc
            foreach ($line in $lines) {
                try {
                    # CLIENT CONNECTED  ->  activate via SDC_TOPOLOGY_EXTEND immediately, map its TargetID, NEVER drop live streams
                    if ($line -match "Display mode for client") {
                        $otherIds = @()
                        foreach ($kv in $instanceTargetIds.GetEnumerator()) {
                            if ($kv.Key -ne $wc.Name -and $kv.Value -gt 0) { $otherIds += [uint32]$kv.Value }
                        }

                        $streaming[$wc.Name] = $true
                        $script:connectGraceUntil = (Get-Date).AddSeconds(6)
                        $instanceTargetIds.Remove($wc.Name)

                        Log-Watcher "[$($wc.Name)] Client connected  ->  Applying SDC_TOPOLOGY_EXTEND immediately..."
                        $extRes = [DisplayWatcherHelper]::ApplyExtend()
                        Log-Watcher "[$($wc.Name)] ApplyExtend returned: $extRes"

                        $mapped = $false
                        for ($tryIdx = 0; $tryIdx -lt 6; $tryIdx++) {
                            Start-Sleep -Milliseconds 150
                            if ($tryIdx -eq 2) {
                                # Re-apply extend once ~300ms in, matching Sunshine SudoVDA virtual display enumeration timing
                                $extRetry = [DisplayWatcherHelper]::ApplyExtend()
                                Log-Watcher "[$($wc.Name)] ApplyExtend retry returned: $extRetry"
                            }
                            if (Sync-ClientTargetId -InstanceName $wc.Name -OtherIds ([uint32[]]$otherIds)) {
                                $mapped = $true
                                break
                            }
                        }
                        if (-not $mapped) {
                            Log-Watcher "[$($wc.Name)] TargetID not yet enumerated after 900ms; will map on 'Virtual Display created at'."
                        }
                        $postConnectCleanups[$wc.Name] = (Get-Date).AddSeconds(1)
                    }

                    # VIRTUAL DISPLAY CREATED  ->  guarantee it is extended to Windows desktop & capture its TargetID
                    if ($line -match "Virtual Display created at") {
                        if ($streaming[$wc.Name] -and (-not $instanceTargetIds.ContainsKey($wc.Name))) {
                            $otherIds = @()
                            foreach ($kv in $instanceTargetIds.GetEnumerator()) {
                                if ($kv.Key -ne $wc.Name -and $kv.Value -gt 0) { $otherIds += [uint32]$kv.Value }
                            }
                            $extVdd = [DisplayWatcherHelper]::ApplyExtend()
                            Log-Watcher "[$($wc.Name)] Virtual Display created  ->  ApplyExtend returned: $extVdd"
                            Start-Sleep -Milliseconds 150
                            [void](Sync-ClientTargetId -InstanceName $wc.Name -OtherIds ([uint32[]]$otherIds))
                        }
                    }

                    # STARTUP PROBE: when Sunshine creates a probe head for NVENC initialization
                    if ($line -match "Creating a temporary virtual display to probe") {
                        Log-Watcher "[$($wc.Name)] Startup probe detected  ->  Applying SDC_TOPOLOGY_EXTEND..."
                        $extRes = [DisplayWatcherHelper]::ApplyExtend()
                        Log-Watcher "[$($wc.Name)] ApplyExtend returned: $extRes"
                        $script:probeActive = $true
                        $script:probeUntil = (Get-Date).AddSeconds(8)
                    }

                    # NVENC probe complete: deactivate ONLY 800x600 probe targets (never touch live client displays)
                    if ($line -match "Found H\.264 encoder") {
                        if ($script:probeActive) {
                            Log-Watcher "[$($wc.Name)] NVENC confirmed  ->  Deactivating probe targets..."
                            $protected = Get-ProtectedTargetIds
                            $probeRes = [DisplayWatcherHelper]::DeactivateProbeTargets($protected)
                            Log-Watcher "[$($wc.Name)] DeactivateProbeTargets returned: $probeRes"
                            $script:probeActive = $false
                            $script:probeUntil = [DateTime]::MinValue
                        }
                    }

                    # CLIENT DISCONNECTED  ->  update per-instance state & keep remaining live streams intact
                    if ($line -match "Virtual [Dd]isplay removed successfully|Stopping stream|CLIENT DISCONNECTED") {
                        Log-Watcher "[$($wc.Name)] Stream session ended."
                        $streaming[$wc.Name] = $false
                        $postConnectCleanups.Remove($wc.Name)

                        $tid = $instanceTargetIds[$wc.Name]
                        $instanceTargetIds.Remove($wc.Name)

                        $remaining = Get-ProtectedTargetIds
                        if (($streaming.Values -contains $true) -and $remaining.Count -gt 0) {
                            if ($tid -gt 0) {
                                $res2 = [DisplayWatcherHelper]::ActivateTargetsForStreaming($remaining)
                                Log-Watcher "  [TOPOLOGY] Deactivated TargetID $tid; kept remaining active targets: $($remaining -join ', ') (res=$res2)"
                            }
                        } else {
                            # Wait briefly in case of immediate reconnect, then collapse to internal if idle
                            Start-Sleep -Milliseconds 1200
                            $anyStillStreaming = $streaming.Values -contains $true
                            if (-not $anyStillStreaming) {
                                $curActive = [DisplayWatcherHelper]::CountActiveDisplays()
                                Log-Watcher "No active streaming clients remaining (active displays: $curActive)  ->  Collapsing to internal."
                                $intRes = [DisplayWatcherHelper]::ApplyInternal()
                                Log-Watcher "ApplyInternal returned: $intRes"
                            } else {
                                $activeNames = ($streaming.GetEnumerator() | Where-Object { $_.Value -eq $true } | ForEach-Object { $_.Key }) -join ", "
                                Log-Watcher "[$($wc.Name)] Disconnected but other instance(s) still streaming ($activeNames)."
                            }
                        }
                    }
                } catch {
                    Log-Watcher "[LOG-EVENT-ERR] ($($wc.Name)): $_"
                }
            }
        }
    } catch {
        Log-Watcher "[LOG-SCAN-ERR] $_"
    }

    # Deferred 1s post-connect cleanup & probe timeout
    try {
        if ($postConnectCleanups.Count -gt 0) {
            $nowCleanup = Get-Date
            foreach ($cname in @($postConnectCleanups.Keys)) {
                if ($nowCleanup -ge $postConnectCleanups[$cname]) {
                    $postConnectCleanups.Remove($cname)
                    if ($nowCleanup -gt $script:probeUntil) {
                        $protected = Get-ProtectedTargetIds
                        $pRes = [DisplayWatcherHelper]::DeactivateProbeTargets($protected)
                        Log-Watcher "[$cname] Post-connect 1s sweep DeactivateProbeTargets returned: $pRes (protected=$($protected -join ','))"
                    }
                }
            }
        }

        if ($script:probeActive -and (Get-Date) -gt $script:probeUntil) {
            Log-Watcher "[PROBE] Timeout expired  ->  Deactivating probe targets..."
            $protected = Get-ProtectedTargetIds
            $probeRes = [DisplayWatcherHelper]::DeactivateProbeTargets($protected)
            Log-Watcher "[PROBE] DeactivateProbeTargets returned: $probeRes"
            $script:probeActive = $false
            $script:probeUntil = [DateTime]::MinValue
        }
    } catch {
        Log-Watcher "[PROBE-CLEANUP-ERR] $_"
    }

    # Strict Display-to-Stream Reconciler: enforce Active Displays == 1 + streaming count (throttled 10s)
    try {
        if (-not $script:firstRun) {
            Reconcile-Displays
        }
        $script:firstRun = $false
    } catch {
        Log-Watcher "[RECONCILE-LOOP-ERR] $_"
    }

    # -- WUP-005 Bluetooth + HID Auto-Resync + 40ms Latched Guide Focus --------
    try {
        # Guide/Home button -> focus Steam Big Picture if unfocused (and no game running), or launch it if closed
        if ([WupSyncHelper]::ConsumeGuideLatch()) {
            $nowGuide = Get-Date
            if (($nowGuide - $script:lastBigPicLaunch).TotalSeconds -ge 2) {
                $runningAppId = 0
                try {
                    $steamReg = Get-ItemProperty "HKCU:\Software\Valve\Steam" -Name "RunningAppID" -ErrorAction SilentlyContinue
                    if ($steamReg -and $steamReg.RunningAppID) { $runningAppId = [int]$steamReg.RunningAppID }
                } catch {}
                if ($runningAppId -le 0) {
                    $bpState = [WupSyncHelper]::FocusOrCheckBigPicture($true)
                    if ($bpState -eq 0) {
                        $script:lastBigPicLaunch = $nowGuide
                        try {
                            Start-Process "explorer.exe" -ArgumentList "steam://open/bigpicture" -WindowStyle Hidden -ErrorAction SilentlyContinue
                            $script:config4FocusAt = $nowGuide.AddMilliseconds(1500)
                            $script:config4FocusUntil = $nowGuide.AddSeconds(8)
                            Log-Watcher "[WUP-005] Guide/Home pressed -> launched Steam Big Picture (steam://open/bigpicture)"
                        } catch {
                            Log-Watcher "[WUP-005-ERR] Failed launching Big Picture: $_"
                        }
                    } elseif ($bpState -eq 1) {
                        $script:lastBigPicLaunch = $nowGuide
                        Log-Watcher "[WUP-005] Guide/Home pressed -> restored foreground focus to Steam Big Picture Mode"
                    }
                }
            }
        }
        # Any controller input -> pull an open-but-background Big Picture to the front (no game running).
        # Steam only routes controller input to Big Picture while it is the foreground window;
        # otherwise it applies the Desktop layout (controller_base/empty.vdf) and every input is dropped.
        if ([WupSyncHelper]::ConsumeActivityLatch()) {
            $nowAct = Get-Date
            if (($nowAct - $script:lastActivityFocus).TotalMilliseconds -ge 1500) {
                $runningAppIdA = 0
                try {
                    $steamRegA = Get-ItemProperty "HKCU:\Software\Valve\Steam" -Name "RunningAppID" -ErrorAction SilentlyContinue
                    if ($steamRegA -and $steamRegA.RunningAppID) { $runningAppIdA = [int]$steamRegA.RunningAppID }
                } catch {}
                if ($runningAppIdA -le 0) {
                    $actState = [WupSyncHelper]::FocusOrCheckBigPicture($true)
                    if ($actState -eq 1) {
                        $script:lastActivityFocus = $nowAct
                        Log-Watcher "[WUP-005] Controller input while Big Picture was in background -> focused Steam Big Picture Mode"
                    }
                }
            }
        }
    } catch {
        Log-Watcher "[GUIDE-LOOP-ERR] $_"
    }

    # Config4 (Apollo-Main Mirror) Optimus GPU-mux failover auto-heal + Big Picture auto-focus on connect
    try {
        $c4Lines = Read-NewLogLines $config4LogInfo
        foreach ($c4l in $c4Lines) {
            if ($c4l -match "Fatal: Unable to find display or encoder") {
                if (((Get-Date) - $script:lastConfig4Heal).TotalSeconds -ge 15) {
                    $script:lastConfig4Heal = Get-Date
                    Log-Watcher "[Apollo-Main Mirror] Detected display/encoder mismatch (Optimus GPU switch) -> Restarting config4 cleanly..."
                    Restart-SunshineInstance "config4\sunshine.conf" -webUiPort 48290
                    if (Test-Path $config4LogInfo.Log) { $config4LogInfo.LastPos = (Get-Item $config4LogInfo.Log).Length }
                    break
                }
            } elseif ($c4l -match "Session resuming for app \[Steam Big Picture\]|steam\.exe.*-bigpicture|CLIENT CONNECTED") {
                $nowFocusReq = Get-Date
                $script:config4FocusAt = $nowFocusReq.AddMilliseconds(500)
                $script:config4FocusUntil = $nowFocusReq.AddSeconds(18)
            }
        }
        $nowC4 = Get-Date
        if ($script:config4FocusAt -and $script:config4FocusAt -ne [DateTime]::MinValue -and $nowC4 -ge $script:config4FocusAt) {
            $runningAppId = 0
            try {
                $steamReg = Get-ItemProperty "HKCU:\Software\Valve\Steam" -Name "RunningAppID" -ErrorAction SilentlyContinue
                if ($steamReg -and $steamReg.RunningAppID) { $runningAppId = [int]$steamReg.RunningAppID }
            } catch {}
            if ($runningAppId -le 0) {
                $bpSt = [WupSyncHelper]::FocusOrCheckBigPicture($true)
                if ($bpSt -eq 1) {
                    Log-Watcher "[Apollo-Main Mirror] Auto-focused Steam Big Picture Mode on connect"
                    $script:config4FocusAt = [DateTime]::MinValue
                    $script:config4FocusUntil = [DateTime]::MinValue
                } elseif ($bpSt -eq 2) {
                    $script:config4FocusAt = [DateTime]::MinValue
                    $script:config4FocusUntil = [DateTime]::MinValue
                } elseif ($script:config4FocusUntil -ne [DateTime]::MinValue -and $nowC4 -lt $script:config4FocusUntil) {
                    $script:config4FocusAt = $nowC4.AddMilliseconds(750)
                } else {
                    $script:config4FocusAt = [DateTime]::MinValue
                    $script:config4FocusUntil = [DateTime]::MinValue
                }
            } else {
                $script:config4FocusAt = [DateTime]::MinValue
                $script:config4FocusUntil = [DateTime]::MinValue
            }
        }
    } catch {
        Log-Watcher "[CONFIG4-HEAL-ERR] $_"
    }

    try {
        $script:wupTickCount++
        if ($script:wupTickCount -ge 2) {
            $script:wupTickCount = 0
            $wupHidNow = [WupSyncHelper]::GetPresentWupHidId()
            $wupNow = -not [string]::IsNullOrEmpty($wupHidNow)
            $wupProcs = @(Get-Process -Name "WiinUPro" -ErrorAction SilentlyContinue)

            # Enforce single clean WiinUPro instance if user & watcher collided
            if ($wupProcs.Count -gt 1) {
                $keep = $wupProcs | Sort-Object StartTime | Select-Object -First 1
                foreach ($extra in ($wupProcs | Where-Object { $_.Id -ne $keep.Id })) {
                    try { Stop-Process -Id $extra.Id -Force -ErrorAction SilentlyContinue } catch {}
                }
                Log-Watcher "[WUP-005] Killed duplicate WiinUPro instance(s), kept PID=$($keep.Id)"
                $wupProcs = @($keep)
            }

            if ($wupNow -and (-not $script:lastWupConnected)) {
                $script:lastWupConnected = $true
                $script:lastWupHidId = $wupHidNow
                $script:wupMissingSince = [DateTime]::MinValue
                # Debounce: relaunching WiinUPro while the Bluetooth HID link is still handshaking/flapping
                # leaves it with a frozen virtual pad. Wait until the link has been stable for 3s.
                $script:wupPendingResyncAt = (Get-Date).AddSeconds(3)
                $script:wupPendingReason = "Bluetooth+HID False -> True, stable 3s ($wupHidNow)"
                Log-Watcher "[WUP-005] Controller connected -> waiting 3s for a stable link before resync"
            } elseif ($wupNow -and ($wupHidNow -ne $script:lastWupHidId)) {
                $oldHid = $script:lastWupHidId
                $script:lastWupHidId = $wupHidNow
                $script:wupMissingSince = [DateTime]::MinValue
                Resync-WiinUPro -Reason "HID instance changed ($oldHid -> $wupHidNow)"
            } elseif (-not $wupNow -and $script:lastWupConnected) {
                $script:lastWupConnected = $false
                $script:lastWupHidId = ""
                $script:wupForce3dAt = [DateTime]::MinValue
                if ($script:wupPendingResyncAt -ne [DateTime]::MinValue) { Log-Watcher "[WUP-005] Link dropped during stabilization -> pending resync cancelled" }
                $script:wupPendingResyncAt = [DateTime]::MinValue
                $script:wupRawPrev = $null; $script:wupPktPrev = -1; $script:wupFreezeStrikes = 0
                Log-Watcher "[WUP-005] Bluetooth controller turned OFF / disconnected (True -> False)"
            } elseif ($wupNow -and $script:wupPendingResyncAt -ne [DateTime]::MinValue) {
                if ((Get-Date) -ge $script:wupPendingResyncAt) {
                    $script:wupPendingResyncAt = [DateTime]::MinValue
                    $script:wupRawPrev = $null; $script:wupPktPrev = -1; $script:wupFreezeStrikes = 0
                    Resync-WiinUPro -Reason $script:wupPendingReason
                }
            } elseif ($wupNow -and $wupProcs.Count -eq 0) {
                # User may have quit WiinUPro to manually restart it: clear any zombie ScpVBus slots immediately,
                # and wait 2.0s before auto-relaunching so manual restart works cleanly too.
                if ($script:wupMissingSince -eq [DateTime]::MinValue) {
                    $script:wupMissingSince = Get-Date
                    [void][WupSyncHelper]::UnplugStaleScpSlots()
                } elseif (((Get-Date) - $script:wupMissingSince).TotalSeconds -ge 2.0) {
                    $script:wupMissingSince = [DateTime]::MinValue
                    Resync-WiinUPro -Reason "Connected but WiinUPro not running"
                }
            } elseif ($wupProcs.Count -gt 0) {
                $script:wupMissingSince = [DateTime]::MinValue
                if ($wupNow) {
                    $nowWup = Get-Date
                    if ($script:wupForce3dAt -ne [DateTime]::MinValue -and $nowWup -ge $script:wupForce3dAt) {
                        $script:wupForce3dAt = [DateTime]::MinValue
                        $fm = [WupSyncHelper]::CheckAndFixWupHidMode($wupHidNow, $false)
                        if ($fm -eq 1) {
                            Log-Watcher "[WUP-005] Post-connect 0x30 -> 0x3D switched via HidD_SetOutputReport"
                        }
                    }
                    $script:wupHidCheckTick++
                    if ($script:wupHidCheckTick -ge 5) {
                        $script:wupHidCheckTick = 0
                        # Check 1: Catch controller resetting to 0x30 (after wake, Win11 WriteFile drop, or manual WiinUPro restart)
                        $hm = [WupSyncHelper]::CheckAndFixWupHidMode($wupHidNow, $false)
                        if ($hm -eq 1) {
                            Log-Watcher "[WUP-005] Detected HID non-0x3D report (0x30) -> switched RVL-CNT-01-UC to 0x3D via HidD_SetOutputReport"
                        }
                        # Check 2: Catch zombie ScpVBus slot OR wedged WiinUPro failing to plug in XInput after >8s
                        if ($nowWup -ge $script:wupLastLaunch.AddSeconds(6)) {
                            $xh = [WupSyncHelper]::GetXInputSlotHealth()
                            $mask = $xh[0]
                            if ($mask -gt 1 -and (($mask -band 1) -eq 0 -or ($mask -band 14) -ne 0)) {
                                Log-Watcher "[WUP-005] Detected stale/duplicate ScpVBus slot (mask=$mask, slot0Pkt=$($xh[1]), otherPkt=$($xh[2])) -> healing to Slot 0..."
                                Resync-WiinUPro -Reason "Stale/duplicate ScpVBus slot cleanup"
                            } elseif ($mask -eq 0 -and $hm -eq 0 -and ($nowWup -ge $script:wupLastLaunch.AddSeconds(9))) {
                                Log-Watcher "[WUP-005] Controller sending 0x3D but WiinUPro failed to bind XInput[0] after 9s -> auto-resyncing..."
                                Resync-WiinUPro -Reason "WiinUPro missed XInput attach"
                            } elseif (($mask -band 1) -ne 0) {
                                # Check 3: frozen virtual pad. Real raw input changed but XInput slot 0 did not.
                                $raw = [WupSyncHelper]::ReadRawProSample($wupHidNow)
                                $pktNow = [long]$xh[1]
                                if ($raw[0] -eq 1 -and $script:wupRawPrev -ne $null -and $script:wupPktPrev -ge 0) {
                                    $rp = $script:wupRawPrev
                                    $bigMove = $false
                                    for ($ai = 2; $ai -le 5; $ai++) { if ([math]::Abs($raw[$ai] - $rp[$ai]) -gt 0x300) { $bigMove = $true } }
                                    $realInputChanged = ($raw[1] -ne $rp[1]) -or $bigMove
                                    if ($realInputChanged -and $pktNow -eq $script:wupPktPrev) {
                                        $script:wupFreezeStrikes++
                                        Log-Watcher ("[WUP-005] Raw input changed (btn 0x{0:X4}->0x{1:X4}) but XInput packet stuck at {2} (strike {3}/2)" -f $rp[1], $raw[1], $pktNow, $script:wupFreezeStrikes)
                                        if ($script:wupFreezeStrikes -ge 2) {
                                            $script:wupFreezeStrikes = 0; $script:wupRawPrev = $null; $script:wupPktPrev = -1
                                            Resync-WiinUPro -Reason "Frozen virtual pad (raw input not reaching XInput)"
                                        }
                                    } elseif ($pktNow -ne $script:wupPktPrev) {
                                        $script:wupFreezeStrikes = 0
                                    }
                                }
                                if ($raw[0] -eq 1) { $script:wupRawPrev = $raw; $script:wupPktPrev = $pktNow }
                            }
                        }
                    }
                }
            }
        }
    } catch {
        Log-Watcher "[WUP-LOOP-ERR] $_"
    }

    # -- Link-Aware Sensing: poll USB-C NIC state every $LINK_POLL_MS ms ------
    try {
        $linkTickCount++
        if ($linkTickCount -ge $LOG_TICKS_PER_LINK_POLL) {
            $linkTickCount = 0
            Ensure-WupPrefsSeeded

            $currentLinkState = Get-WiredLinkState

            if ($currentLinkState -ne $lastLinkState) {
                Log-Watcher "[LINK] Ethernet 2 state changed: '$lastLinkState'  ->  '$currentLinkState'"

                if ($currentLinkState -eq "Up") {
                    Handle-WiredPlugIn
                } elseif ($lastLinkState -eq "Up") {
                    # Transition away from Up = cable pulled or NIC disappeared
                    Handle-WiredUnplug
                }

                $lastLinkState = $currentLinkState
            }
        }
    } catch {
        Log-Watcher "[LINK-LOOP-ERR] $_"
    }
}
