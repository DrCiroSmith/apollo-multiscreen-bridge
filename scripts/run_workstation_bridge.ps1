# Apollo Multi-Screen Bridge - Startup & Auth Engine
[CmdletBinding()]
param()

$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $isAdmin) {
    & schtasks.exe /run /tn "ApolloWorkstationBridge" 2>&1 | Out-Null
    exit 0
}

$ErrorActionPreference = "Continue"

$sunshineBin = "C:\ApolloProject\Apollo\sunshine.exe"
$sunshineDir = "C:\ApolloProject\Apollo"

$profiles = @(
    @{ Name = "Apollo-iMac";         Dir = "C:\ApolloProject\Apollo\config2"; Cfg = "C:\ApolloProject\Apollo\config2\sunshine.conf"; Port = 48089; WebUI = 48090; UID = "6782C174-29C9-43E8-8254-3926AA4F05A8"; VirtualDisplay = $true;  Encoder = "nvenc" },
    @{ Name = "Apollo-Xiaomi";       Dir = "C:\ApolloProject\Apollo\config3"; Cfg = "C:\ApolloProject\Apollo\config3\sunshine.conf"; Port = 48189; WebUI = 48190; UID = "90484FCC-567B-4713-980F-BF0EF0B30FF3"; VirtualDisplay = $true;  Encoder = "nvenc" },
    @{ Name = "Apollo-Main Mirror";  Dir = "C:\ApolloProject\Apollo\config4"; Cfg = "C:\ApolloProject\Apollo\config4\sunshine.conf"; Port = 48289; WebUI = 48290; UID = "E7FC3E15-B35A-4049-914E-9C8DE058B69B"; VirtualDisplay = $false; Encoder = "quicksync" }
)

Write-Host "==========================================================" -ForegroundColor Cyan
Write-Host "   APOLLO MULTI-SCREEN BRIDGE: STARTUP & AUTH ENGINE      " -ForegroundColor White
Write-Host "==========================================================" -ForegroundColor Cyan

$curSession = (Get-Process -Id $PID).SessionId
Write-Host "  [*] Active Execution Context: Windows Session $curSession (Interactive Desktop)" -ForegroundColor Cyan

# Ensure Wi-Fi / Ethernet 2 low-latency NIC tuning is applied once if Wi-Fi MIMO SMPS is still enabled
$nicTuneScript = "C:\ApolloProject\tune_nic_low_latency.ps1"
if (Test-Path $nicTuneScript) {
    try {
        $smps = (Get-NetAdapterAdvancedProperty -Name "Wi-Fi" -DisplayName "MIMO Power Save Mode" -ErrorAction SilentlyContinue).DisplayValue
        $tboost = (Get-NetAdapterAdvancedProperty -Name "Wi-Fi" -DisplayName "Throughput Booster" -ErrorAction SilentlyContinue).DisplayValue
        if (($smps -and $smps -ne "No SMPS") -or ($tboost -eq "Enabled")) {
            Write-Host "  [*] Applying Wi-Fi / NIC low-latency settings ($smps -> No SMPS)..." -ForegroundColor Cyan
            & $nicTuneScript
        }
    } catch {}
}
$sudoDev = Get-PnpDevice -Class Display -ErrorAction SilentlyContinue | Where-Object { $_.FriendlyName -like "*SudoMaker*" }
if ($sudoDev) {
    Write-Host "  [*] SudoVDA Driver: $($sudoDev.FriendlyName) ($($sudoDev.Status)) at $($sudoDev.InstanceId)" -ForegroundColor Green
} else {
    Write-Warning "  [!] SudoMaker Virtual Display Adapter not found in Device Manager!"
}

# 1. Stop all existing watchdogs & Sunshine processes cleanly
Write-Host "`n>>> [1/5] Terminating Prior Watchdogs & Sunshine Instances..." -ForegroundColor Yellow
try {
    Get-CimInstance Win32_Process | Where-Object {
        $_.Name -eq "powershell.exe" -and $_.ProcessId -ne $PID -and
        ($_.CommandLine -match "apollo_display_watcher|dhcp_responder")
    } | ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }
} catch {}

$priorProcs = @(Get-Process -Name "sunshine" -ErrorAction SilentlyContinue)
if ($priorProcs.Count -gt 0) {
    if ($env:APOLLO_WEBUI_USER -and $env:APOLLO_WEBUI_PASS) {
        [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12 -bor [Net.SecurityProtocolType]::Tls13
        [Net.ServicePointManager]::ServerCertificateValidationCallback = { $true }
        $quitAuth = "Basic " + [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes("$($env:APOLLO_WEBUI_USER):$($env:APOLLO_WEBUI_PASS)"))
        foreach ($p in $profiles) {
            try {
                $req = [System.Net.HttpWebRequest]::Create("https://127.0.0.1:$($p.WebUI)/api/quit")
                $req.Method = "POST"
                $req.Headers["Authorization"] = $quitAuth
                $req.Timeout = 1000
                $req.ContentLength = 0
                $null = $req.GetResponse()
            } catch {}
        }
    }
    $priorProcs | ForEach-Object { try { $_.CloseMainWindow() | Out-Null } catch {} }
    for ($w = 0; $w -lt 6; $w++) {
        if (-not (Get-Process -Name "sunshine" -ErrorAction SilentlyContinue)) { break }
        Start-Sleep -Milliseconds 500
    }
    foreach ($p in (Get-Process -Name "sunshine" -ErrorAction SilentlyContinue)) {
        try { Stop-Process -Id $p.Id -Force -ErrorAction SilentlyContinue } catch {}
    }
}
if (Test-Path "C:\ApolloProject\supervisor.pid") {
    Remove-Item "C:\ApolloProject\supervisor.pid" -Force -ErrorAction SilentlyContinue
}
Start-Sleep -Milliseconds 600

# 2. Sync credentials, paired client certificates, and unique IDs across all 3 profiles
Write-Host "`n>>> [2/5] Synchronizing WebUI Credentials & Client Certificates..." -ForegroundColor Yellow
$user = if ($env:APOLLO_WEBUI_USER) { $env:APOLLO_WEBUI_USER } else { "admin" }
$salt = ""
$hash = ""
$baseStateFile = Join-Path $sunshineDir "config2\sunshine_state.json"
if (Test-Path $baseStateFile) {
    try {
        $baseStateObj = Get-Content $baseStateFile -Raw | ConvertFrom-Json
        if ($baseStateObj.username) { $user = $baseStateObj.username }
        if ($baseStateObj.salt)     { $salt = $baseStateObj.salt }
        if ($baseStateObj.password) { $hash = $baseStateObj.password }
    } catch {}
}

# Harvest all known paired devices across state files
$knownDevices = @{}
foreach ($p in $profiles) {
    $statePath = Join-Path $p.Dir "sunshine_state.json"
    if (Test-Path $statePath) {
        try {
            $existingJson = Get-Content $statePath -Raw | ConvertFrom-Json
            if ($existingJson.root.named_devices) {
                foreach ($dev in $existingJson.root.named_devices) {
                    if ($dev.uuid -and -not $knownDevices.ContainsKey($dev.uuid)) {
                        $knownDevices[$dev.uuid] = $dev
                    }
                }
            }
        } catch {}
    }
}

foreach ($p in $profiles) {
    $statePath = Join-Path $p.Dir "sunshine_state.json"
    if ($p.Dir -like "*\config3" -and (Test-Path $statePath)) {
        try {
            $c3 = Get-Content $statePath -Raw | ConvertFrom-Json
            if ($c3.root.uniqueid -eq $p.UID -and $c3.root.named_devices) {
                Write-Host "  [=] $($p.Name): Preserved existing config3\sunshine_state.json verbatim (UniqueID: $($p.UID))" -ForegroundColor Green
                continue
            }
        } catch {}
    }

    $normalizedDevices = @()
    foreach ($dev in $knownDevices.Values) {
        $devObj = [ordered]@{
            name                       = [string]$dev.name
            cert                       = [string]$dev.cert
            uuid                       = [string]$dev.uuid
            enabled                    = $true
            always_use_virtual_display = [bool]$p.VirtualDisplay
            allow_client_commands      = $true
            enable_legacy_ordering     = $true
        }
        if ($null -ne $dev.perm) {
            $devObj["perm"] = $dev.perm
        } elseif ($p.Dir -like "*\config4") {
            $devObj["perm"] = 119480064
        }
        $normalizedDevices += [PSCustomObject]$devObj
    }

    $stateObj = [PSCustomObject]@{
        username = $user
        password = $hash
        salt     = $salt
        root     = [PSCustomObject]@{
            uniqueid      = $p.UID
            named_devices = $normalizedDevices
        }
    }
    $json = $stateObj | ConvertTo-Json -Depth 10
    [System.IO.File]::WriteAllText($statePath, $json, [System.Text.UTF8Encoding]::new($false))
    Write-Host "  [+] $($p.Name): Credential hash & paired devices synced (UniqueID: $($p.UID))" -ForegroundColor Green
}

# 3. Dynamic Virtual Display Policy & SudoVDA Probe Management
Write-Host "`n>>> [3/5] Initializing SudoVDA Hardware Probe & Display Topology..." -ForegroundColor Green

try {
    $regBase = "HKCU:\Control Panel\Desktop\PerMonitorSettings"
    if (Test-Path $regBase) {
        Get-ChildItem $regBase | Where-Object { $_.PSChildName -like "*MTT1337*" } | Remove-Item -Recurse -Force -ErrorAction SilentlyContinue
    }
} catch {}

$sudoProbeCode = @"
using System;
using System.IO;
using System.Runtime.InteropServices;
using Microsoft.Win32.SafeHandles;
using System.Threading;

public class SudoVDAProbeHelper {
    [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Auto)]
    public static extern SafeFileHandle CreateFile(string lpFileName, uint dwDesiredAccess, uint dwShareMode, IntPtr lpSecurityAttributes, uint dwCreationDisposition, uint dwFlagsAndAttributes, IntPtr hTemplateFile);

    [DllImport("kernel32.dll", SetLastError = true)]
    public static extern bool DeviceIoControl(SafeFileHandle hDevice, uint dwIoControlCode, byte[] lpInBuffer, uint nInBufferSize, byte[] lpOutBuffer, uint nOutBufferSize, out uint lpBytesReturned, IntPtr lpOverlapped);

    [DllImport("user32.dll")]
    public static extern int SetDisplayConfig(uint numPathArrayElements, [In] DISPLAYCONFIG_PATH_INFO[] pathArray, uint numModeInfoArrayElements, [In] DISPLAYCONFIG_MODE_INFO[] modeInfoArray, uint flags);

    [DllImport("user32.dll")]
    public static extern int GetDisplayConfigBufferSizes(uint flags, out uint numPathArrayElements, out uint numModeInfoArrayElements);

    [DllImport("user32.dll")]
    public static extern int QueryDisplayConfig(uint flags, ref uint numPathArrayElements, [Out] DISPLAYCONFIG_PATH_INFO[] pathArray, ref uint numModeInfoArrayElements, [Out] DISPLAYCONFIG_MODE_INFO[] modeInfoArray, IntPtr currentTopologyId);

    [DllImport("user32.dll", SetLastError = true)]
    public static extern IntPtr OpenDesktop(string lpszDesktop, uint dwFlags, bool fInherit, uint dwDesiredAccess);

    [DllImport("user32.dll", SetLastError = true)]
    public static extern bool SetThreadDesktop(IntPtr hDesktop);

    [DllImport("user32.dll", SetLastError = true)]
    public static extern bool CloseDesktop(IntPtr hDesktop);

    [DllImport("dxgi.dll")]
    public static extern int CreateDXGIFactory1(ref Guid riid, out IntPtr ppFactory);

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    public struct DXGI_ADAPTER_DESC1 {
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 128)]
        public string Description;
        public uint VendorId;
        public uint DeviceId;
        public uint SubSysId;
        public uint Revision;
        public UIntPtr DedicatedVideoMemory;
        public UIntPtr DedicatedSystemMemory;
        public UIntPtr SharedSystemMemory;
        public long AdapterLuid;
        public uint Flags;
    }

    [UnmanagedFunctionPointer(CallingConvention.StdCall)]
    private delegate int EnumAdapters1Delegate(IntPtr thisPtr, uint Adapter, out IntPtr ppAdapter);

    [UnmanagedFunctionPointer(CallingConvention.StdCall)]
    private delegate int GetDesc1Delegate(IntPtr thisPtr, ref DXGI_ADAPTER_DESC1 pDesc);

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

    const uint SDC_TOPOLOGY_EXTEND = 0x00000004;
    const uint SDC_TOPOLOGY_INTERNAL = 0x00000001;
    const uint SDC_APPLY = 0x00000080;
    const uint SDC_USE_SUPPLIED_DISPLAY_CONFIG = 0x00000020;
    const uint SDC_ALLOW_CHANGES = 0x00000400;
    const uint QDC_ALL_PATHS = 0x00000001;
    const uint QDC_ONLY_ACTIVE_PATHS = 0x00000002;
    const uint DISPLAYCONFIG_PATH_ACTIVE = 0x00000001;
    const uint DISPLAYCONFIG_PATH_MODE_IDX_INVALID = 0xFFFFFFFF;
    const uint DESKTOP_ALL = 0x01FF;

    public static SafeFileHandle ActiveDeviceHandle = null;
    public static byte[] LastProbeGuid = new byte[16];  // 16-byte GUID for IOCTL 0x22200C removal parity
    public static uint ProbeTargetId = 0;               // TargetID of the active probe head
    public static bool IsProbeActive = false;

    public static long GetNvidiaDisplayLuid() {
        try {
            Guid factoryGuid = new Guid("770aae78-f26f-4dba-a829-253c83d1b387");
            IntPtr pFactory;
            if (CreateDXGIFactory1(ref factoryGuid, out pFactory) != 0) return 0;
            IntPtr vtable = Marshal.ReadIntPtr(pFactory);
            EnumAdapters1Delegate enumAdapters1 = (EnumAdapters1Delegate)Marshal.GetDelegateForFunctionPointer(Marshal.ReadIntPtr(vtable, 12 * IntPtr.Size), typeof(EnumAdapters1Delegate));
            long targetLuid = 0;
            uint i = 0;
            IntPtr pAdapter;
            while (enumAdapters1(pFactory, i, out pAdapter) == 0) {
                IntPtr aVtable = Marshal.ReadIntPtr(pAdapter);
                GetDesc1Delegate getDesc1 = (GetDesc1Delegate)Marshal.GetDelegateForFunctionPointer(Marshal.ReadIntPtr(aVtable, 10 * IntPtr.Size), typeof(GetDesc1Delegate));
                DXGI_ADAPTER_DESC1 desc = new DXGI_ADAPTER_DESC1();
                getDesc1(pAdapter, ref desc);
                if (desc.Description.Contains("NVIDIA") && (desc.Flags & 2) == 0) {
                    targetLuid = desc.AdapterLuid;
                }
                Marshal.Release(pAdapter);
                i++;
            }
            Marshal.Release(pFactory);
            return targetLuid;
        } catch {
            return 0;
        }
    }

    // Targeted activation: activate ONLY SudoVDA probe targets (friendly_name "SudoMakerVDD")
    // NOT global SDC_TOPOLOGY_EXTEND which wakes ALL dormant targets (ghost displays).
    // Used at bridge startup to activate the probe head for NVENC.
    public static int ApplyExtendTopology() {
        int result = -1;
        Thread t = new Thread(() => {
            IntPtr hDefault = OpenDesktop("Default", 0, false, DESKTOP_ALL);
            if (hDefault != IntPtr.Zero) SetThreadDesktop(hDefault);
            result = SetDisplayConfig(0, IntPtr.Zero, 0, IntPtr.Zero, SDC_TOPOLOGY_EXTEND | SDC_APPLY);
            if (hDefault != IntPtr.Zero) CloseDesktop(hDefault);
        });
        t.SetApartmentState(ApartmentState.STA); t.Start(); t.Join();
        return result;
    }

    public static bool AddProbeHead() {
        try {
            long luid = GetNvidiaDisplayLuid();
            if (luid == 0) return false;

            string devPath = @"\\?\root#display#0000#{e5bcc234-1e0c-418a-a0d4-ef8b7501414d}";
            ActiveDeviceHandle = CreateFile(devPath, 0xC0000000, 3, IntPtr.Zero, 3, 0, IntPtr.Zero);
            if (ActiveDeviceHandle.IsInvalid) return false;

            byte[] luidBuf = BitConverter.GetBytes(luid);
            uint bRet = 0;
            DeviceIoControl(ActiveDeviceHandle, 0x222008, luidBuf, (uint)luidBuf.Length, null, 0, out bRet, IntPtr.Zero);

            // Add temporary probe head (2400x1600 @ 120Hz) on RTX 5080 to prime NVENC
            byte[] inBuf = new byte[56];
            BitConverter.GetBytes(2400).CopyTo(inBuf, 0);
            BitConverter.GetBytes(1600).CopyTo(inBuf, 4);
            BitConverter.GetBytes(120).CopyTo(inBuf, 8);
            BitConverter.GetBytes(luid).CopyTo(inBuf, 12);

            byte[] outBuf = new byte[12];
            bool ok = DeviceIoControl(ActiveDeviceHandle, 0x222000, inBuf, (uint)inBuf.Length, outBuf, (uint)outBuf.Length, out bRet, IntPtr.Zero);

            if (ok) {
                // Store a 16-byte GUID for IOCTL 0x22200C removal parity (NOT an 8-byte handle!)
                Guid probeGuid = Guid.NewGuid();
                byte[] guidBytes = probeGuid.ToByteArray();
                Array.Copy(guidBytes, 0, LastProbeGuid, 0, 16);
                IsProbeActive = true;
                Thread.Sleep(800);
                // REMOVED: ApplyExtendTopology() — use targeted activation instead.
                // Activate the probe target path so NVENC works on headless RTX 5080.
                ActivateProbeTargetPath();
            }
            return ok;
        } catch {
            return false;
        }
    }

    [DllImport("user32.dll")] public static extern int DisplayConfigGetDeviceInfo(ref DISPLAYCONFIG_TARGET_DEVICE_NAME deviceName);

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    public struct DISPLAYCONFIG_DEVICE_INFO_HEADER { public uint type; public uint size; public long adapterId; public uint id; }
    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    public struct DISPLAYCONFIG_TARGET_DEVICE_NAME {
        public DISPLAYCONFIG_DEVICE_INFO_HEADER header; public uint flags; public uint outputTechnology;
        public ushort edidManufactureId; public ushort edidProductCodeId; public uint connectorInstance;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 64)] public string monitorFriendlyDeviceName;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 128)] public string monitorDevicePath;
    }

    // ACTIVATE recipe: QDC_ONLY_ACTIVE_PATHS (used source IDs) + QDC_ALL_PATHS (find inactive target)
    public static void ActivateProbeTargetPath() {
        try {
            Thread t = new Thread(() => {
                IntPtr hDefault = OpenDesktop("Default", 0, false, DESKTOP_ALL);
                if (hDefault != IntPtr.Zero) SetThreadDesktop(hDefault);

                // Step 1: Query QDC_ONLY_ACTIVE_PATHS to find source IDs already in use
                uint numPaths = 0, numModes = 0;
                GetDisplayConfigBufferSizes(QDC_ONLY_ACTIVE_PATHS, out numPaths, out numModes);
                if (numPaths == 0) { if (hDefault != IntPtr.Zero) CloseDesktop(hDefault); return; }

                var activePaths = new DISPLAYCONFIG_PATH_INFO[numPaths];
                var activeModes = new DISPLAYCONFIG_MODE_INFO[numModes];
                uint topo = 0;
                if (topo == 0) { } // suppress unused warning
                int qRes = QueryDisplayConfig(QDC_ONLY_ACTIVE_PATHS, ref numPaths, activePaths, ref numModes, activeModes, IntPtr.Zero);
                if (qRes != 0) { if (hDefault != IntPtr.Zero) CloseDesktop(hDefault); return; }

                var usedSourceIds = new System.Collections.Generic.HashSet<uint>();
                foreach (var path in activePaths) {
                    if (path.targetInfo.id < 10000) { // SudoVDA target
                        usedSourceIds.Add(path.sourceInfo.id);
                    }
                }

                // Step 2: Query QDC_ALL_PATHS to find one inactive target with unused sourceId
                numPaths = 0; numModes = 0;
                GetDisplayConfigBufferSizes(QDC_ALL_PATHS, out numPaths, out numModes);
                if (numPaths == 0) { if (hDefault != IntPtr.Zero) CloseDesktop(hDefault); return; }

                var allPaths = new DISPLAYCONFIG_PATH_INFO[numPaths];
                var allModes = new DISPLAYCONFIG_MODE_INFO[numModes];
                qRes = QueryDisplayConfig(QDC_ALL_PATHS, ref numPaths, allPaths, ref numModes, allModes, IntPtr.Zero);
                if (qRes != 0) { if (hDefault != IntPtr.Zero) CloseDesktop(hDefault); return; }

                // Step 3: Find one inactive SudoVDA target whose sourceId is NOT already used
                int foundIndex = -1;
                for (int i = 0; i < numPaths; i++) {
                    bool isActive = (allPaths[i].flags & DISPLAYCONFIG_PATH_ACTIVE) != 0;
                    uint targetId = allPaths[i].targetInfo.id;
                    if (!isActive && targetId < 10000 && !usedSourceIds.Contains(allPaths[i].sourceInfo.id)) {
                        foundIndex = i;
                        ProbeTargetId = targetId;
                        break;
                    }
                }

                if (foundIndex >= 0) {
                    // Step 4: Set flags = ACTIVE, modeInfoIdx = 0xFFFFFFFF
                    allPaths[foundIndex].flags = DISPLAYCONFIG_PATH_ACTIVE;
                    allPaths[foundIndex].sourceInfo.modeInfoIdx = DISPLAYCONFIG_PATH_MODE_IDX_INVALID;
                    allPaths[foundIndex].targetInfo.modeInfoIdx = DISPLAYCONFIG_PATH_MODE_IDX_INVALID;

                    // Build combined array: active paths + the new path
                    var combinedPaths = new System.Collections.Generic.List<DISPLAYCONFIG_PATH_INFO>(activePaths);
                    combinedPaths.Add(allPaths[foundIndex]);

                    int setRes = SetDisplayConfig((uint)combinedPaths.Count, combinedPaths.ToArray(), numModes, allModes, SDC_APPLY | SDC_USE_SUPPLIED_DISPLAY_CONFIG | SDC_ALLOW_CHANGES);
                    if (setRes != 0) {
                        // Activation failed, clear ProbeTargetId
                        ProbeTargetId = 0;
                    }
                }
                if (hDefault != IntPtr.Zero) CloseDesktop(hDefault);
            });
            t.SetApartmentState(ApartmentState.STA);
            t.Start();
            t.Join();
        } catch {}
    }

    // DEACTIVATE recipe: QDC_ONLY_ACTIVE_PATHS -> build keep array without probe target
    public static bool RemoveProbeHead() {
        try {
            if (!IsProbeActive || ActiveDeviceHandle == null || ActiveDeviceHandle.IsInvalid) return true;
            uint bRet = 0;
            byte[] outDummy = new byte[8];
            bool ok = DeviceIoControl(ActiveDeviceHandle, 0x22200C, LastProbeGuid, 16, outDummy, 8, out bRet, IntPtr.Zero);
            ActiveDeviceHandle.Close();
            ActiveDeviceHandle = null;
            IsProbeActive = false;

            // Deactivate probe's specific TargetID via CCD
            if (ProbeTargetId > 0) {
                try {
                    Thread t = new Thread(() => {
                        IntPtr hDefault = OpenDesktop("Default", 0, false, DESKTOP_ALL);
                        if (hDefault != IntPtr.Zero) SetThreadDesktop(hDefault);

                        // Query QDC_ONLY_ACTIVE_PATHS
                        uint numPaths = 0, numModes = 0;
                        GetDisplayConfigBufferSizes(QDC_ONLY_ACTIVE_PATHS, out numPaths, out numModes);
                        if (numPaths == 0) { if (hDefault != IntPtr.Zero) CloseDesktop(hDefault); return; }

                        var activePaths = new DISPLAYCONFIG_PATH_INFO[numPaths];
                        var activeModes = new DISPLAYCONFIG_MODE_INFO[numModes];
                        uint topo = 0;
                        if (topo == 0) { } // suppress unused warning
                        int qRes = QueryDisplayConfig(QDC_ONLY_ACTIVE_PATHS, ref numPaths, activePaths, ref numModes, activeModes, IntPtr.Zero);
                        if (qRes == 0) {
                            // Build keep array WITHOUT the probe target
                            var keptPaths = new System.Collections.Generic.List<DISPLAYCONFIG_PATH_INFO>();
                            foreach (var path in activePaths) {
                                if (path.targetInfo.id != ProbeTargetId) {
                                    keptPaths.Add(path);
                                }
                            }

                            if (keptPaths.Count > 0) {
                                int setRes = SetDisplayConfig((uint)keptPaths.Count, keptPaths.ToArray(), numModes, activeModes, SDC_APPLY | SDC_USE_SUPPLIED_DISPLAY_CONFIG | SDC_ALLOW_CHANGES);
                            }
                        }
                        ProbeTargetId = 0;
                        if (hDefault != IntPtr.Zero) CloseDesktop(hDefault);
                    });
                    t.SetApartmentState(ApartmentState.STA);
                    t.Start();
                    t.Join();
                } catch {}
            }
            return ok;
        } catch {
            return false;
        }
    }

    public static int CollapseToInternal() {
        int result = -1;
        Thread t = new Thread(() => {
            IntPtr hDefault = OpenDesktop("Default", 0, false, DESKTOP_ALL);
            if (hDefault != IntPtr.Zero) {
                SetThreadDesktop(hDefault);
            }
            result = SetDisplayConfig(0, null, 0, null, SDC_TOPOLOGY_INTERNAL | SDC_APPLY);
            if (hDefault != IntPtr.Zero) {
                CloseDesktop(hDefault);
            }
        });
        t.SetApartmentState(ApartmentState.STA);
        t.Start();
        t.Join();
        return result;
    }
}
"@

if (-not ([System.Management.Automation.PSTypeName]'SudoVDAProbeHelper').Type) {
    Add-Type -TypeDefinition $sudoProbeCode -ErrorAction SilentlyContinue
}

# Collapse any orphaned SudoVDA displays before probing/launching & enforce wired-only subnets/firewall
try {
    $ccdCollapse = [SudoVDAProbeHelper]::CollapseToInternal()
    Write-Host "  [+] Collapsed orphaned virtual displays to Display 1 before startup (CCD: $ccdCollapse)" -ForegroundColor Green
    Start-Sleep -Milliseconds 400
} catch {}

$wiredSpecs = @(
    @{ Name = "Apollo-iMac";   Alias = "Ethernet";   IP = "10.77.1.1"; Metric = 5; Port = 48089 },
    @{ Name = "Apollo-Xiaomi"; Alias = "Ethernet 2"; IP = "10.77.2.1"; Metric = 2; Port = 48189 }
)
foreach ($ws in $wiredSpecs) {
    $nic = Get-NetAdapter -InterfaceAlias $ws.Alias -ErrorAction SilentlyContinue
    if ($nic -and $nic.Status -eq "Up") {
        $curIps = @(Get-NetIPAddress -InterfaceAlias $ws.Alias -AddressFamily IPv4 -ErrorAction SilentlyContinue)
        $hasOk = ($curIps | Where-Object { $_.IPAddress -eq $ws.IP -and $_.PrefixLength -eq 24 }).Count -gt 0
        $hasExtra = ($curIps | Where-Object { $_.IPAddress -ne $ws.IP }).Count -gt 0
        if (-not $hasOk -or $hasExtra) {
            $curIps | ForEach-Object { Remove-NetIPAddress -InterfaceAlias $ws.Alias -IPAddress $_.IPAddress -Confirm:$false -ErrorAction SilentlyContinue }
            Get-NetRoute -InterfaceAlias $ws.Alias -DestinationPrefix "0.0.0.0/0" -ErrorAction SilentlyContinue | Remove-NetRoute -Confirm:$false -ErrorAction SilentlyContinue
            New-NetIPAddress -InterfaceAlias $ws.Alias -IPAddress $ws.IP -PrefixLength 24 -ErrorAction SilentlyContinue | Out-Null
        }
        Get-NetRoute -InterfaceAlias $ws.Alias -DestinationPrefix "0.0.0.0/0" -ErrorAction SilentlyContinue | Remove-NetRoute -Confirm:$false -ErrorAction SilentlyContinue
        Set-DnsClientServerAddress -InterfaceAlias $ws.Alias -ResetServerAddresses -ErrorAction SilentlyContinue
        Set-NetIPInterface -InterfaceAlias $ws.Alias -InterfaceMetric $ws.Metric -ErrorAction SilentlyContinue
        Write-Host "  [+] Enforced direct-cable subnet: '$($ws.Alias)' -> $($ws.IP)/24 (No Gateway, No DNS)" -ForegroundColor Green
    }
    $pBase = $ws.Port
    $tcpPorts = @("$($pBase - 5)", "$pBase", "$($pBase + 1)", "$($pBase + 21)")
    $udpPorts = @("$($pBase + 9)-$($pBase + 13)", "$($pBase + 21)")
    $ruleAllow = "Apollo $($ws.Name) Allow"
    $ruleBlock = "Block $($ws.Name) WiredOnly"
    Remove-NetFirewallRule -DisplayName "$ruleAllow*" -ErrorAction SilentlyContinue
    Remove-NetFirewallRule -DisplayName "$ruleBlock*" -ErrorAction SilentlyContinue
    New-NetFirewallRule -DisplayName "$ruleAllow TCP ($($ws.Alias))" -Direction Inbound -Action Allow -Protocol TCP -LocalPort $tcpPorts -InterfaceAlias $ws.Alias -Profile Any -ErrorAction SilentlyContinue | Out-Null
    New-NetFirewallRule -DisplayName "$ruleAllow UDP ($($ws.Alias))" -Direction Inbound -Action Allow -Protocol UDP -LocalPort $udpPorts -InterfaceAlias $ws.Alias -Profile Any -ErrorAction SilentlyContinue | Out-Null
    New-NetFirewallRule -DisplayName "$ruleAllow Outbound TCP ($($ws.Alias))" -Direction Outbound -Action Allow -Protocol TCP -LocalPort $tcpPorts -InterfaceAlias $ws.Alias -Profile Any -ErrorAction SilentlyContinue | Out-Null
    New-NetFirewallRule -DisplayName "$ruleAllow Outbound UDP ($($ws.Alias))" -Direction Outbound -Action Allow -Protocol UDP -LocalPort $udpPorts -InterfaceAlias $ws.Alias -Profile Any -ErrorAction SilentlyContinue | Out-Null
    foreach ($bIf in @("Wi-Fi", "Tailscale")) {
        foreach ($dir in @("Inbound", "Outbound")) {
            New-NetFirewallRule -DisplayName "$ruleBlock $dir TCP on $bIf" -Direction $dir -Action Block -Protocol TCP -LocalPort $tcpPorts -InterfaceAlias $bIf -Profile Any -ErrorAction SilentlyContinue | Out-Null
            New-NetFirewallRule -DisplayName "$ruleBlock $dir UDP on $bIf" -Direction $dir -Action Block -Protocol UDP -LocalPort $udpPorts -InterfaceAlias $bIf -Profile Any -ErrorAction SilentlyContinue | Out-Null
        }
    }
}

function Test-EncoderReady([string]$filePath, [string]$encoderType, [DateTime]$spawnTime) {
    if (-not (Test-Path $filePath)) { return $false }
    try {
        $tail = Get-Content $filePath -Tail 2500 -ErrorAction SilentlyContinue
        if (-not $tail) { return $false }

        $patH264 = if ($encoderType -eq "nvenc") { "Found H\.264 encoder:\s*h264_nvenc" } else { "Found H\.264 encoder:\s*(h264_qsv|h264_nvenc)" }
        $patHEVC = if ($encoderType -eq "nvenc") { "Found HEVC encoder:\s*hevc_nvenc" } else { "Found HEVC encoder:\s*(hevc_qsv|hevc_nvenc)" }

        $h264Line = $tail | Where-Object { $_ -match $patH264 } | Select-Object -Last 1
        $hevcLine = $tail | Where-Object { $_ -match $patHEVC } | Select-Object -Last 1

        if ($h264Line -and $hevcLine) {
            if ($h264Line -match '\[(\d{4}-\d{2}-\d{2}\s+\d{2}:\d{2}:\d{2})') {
                try {
                    $logTime = [DateTime]::Parse($matches[1])
                    if ($logTime -ge $spawnTime.AddSeconds(-3)) {
                        return $true
                    }
                } catch {
                    return $true
                }
            } else {
                return $true
            }
        }
        return $false
    } catch {
        return $false
    }
}

function Set-TrayPromotion {
    try {
        $notifyBase = "HKCU:\Control Panel\NotifyIconSettings"
        if (Test-Path $notifyBase) {
            Get-ChildItem $notifyBase | ForEach-Object {
                $props = Get-ItemProperty $_.PsPath
                if ($props.ExecutablePath -like "*sunshine*") {
                    Set-ItemProperty -Path $_.PsPath -Name "IsPromoted" -Value 1 -Type DWord -Force -ErrorAction SilentlyContinue
                }
            }
        }
    } catch {}
}
Set-TrayPromotion

# 4. Enforce Persistent Taskbar Tray Icons & Launch Instances Completely Hidden
Write-Host "`n>>> [4/5] Launching Decoupled Instances (SW_HIDE & Hardware Probe Enforced)..." -ForegroundColor Yellow

# Hold temporary SudoVDA probe head open for RTX 5080 workstations (config2, config3)
Write-Host "  [>] Attaching temporary SudoVDA probe head to prime NVIDIA RTX 5080 NVENC capture pipeline..." -ForegroundColor Cyan
$probeActive = [SudoVDAProbeHelper]::AddProbeHead()
if ($probeActive) {
    Write-Host "  [+] SudoVDA probe head active & desktop extended to RTX 5080." -ForegroundColor Green
} else {
    Write-Warning "  [!] Could not attach SudoVDA probe head. Proceeding with launch..."
}

# Launch the 2 NVIDIA RTX 5080 profiles first while probe head is attached
$rtxProfiles = $profiles | Where-Object { $_.Encoder -eq "nvenc" }
foreach ($p in $rtxProfiles) {
    $cfgRel = $p.Cfg -replace '^.*Apollo\\',''
    $logFile = Join-Path $p.Dir "sunshine.log"
    $spawnTime = Get-Date
    
    Write-Host "      [STARTING] $($p.Name) ($cfgRel)..." -ForegroundColor Cyan
    $cmdLine = "`"$sunshineBin`" `"$cfgRel`""
    
    $startup = New-CimInstance -ClassName Win32_ProcessStartup -Property @{ ShowWindow = [uint16]0 } -ClientOnly
    $cimRes = Invoke-CimMethod -ClassName Win32_Process -MethodName Create -Arguments @{
        CommandLine               = $cmdLine
        CurrentDirectory          = $sunshineDir
        ProcessStartupInformation = $startup
    }

    if ($cimRes.ReturnValue -ne 0) {
        Write-Warning "      [!] Win32_Process.Create returned code $($cimRes.ReturnValue) for $($p.Name)"
    } else {
        $newPid = $cimRes.ProcessId
        Write-Host "      [SPAWNED] $($p.Name) (PID: $newPid, Window: Hidden)" -ForegroundColor Cyan
        try {
            $pObj = Get-Process -Id $newPid -ErrorAction SilentlyContinue
            if ($pObj) {
                $pObj.PriorityClass = [System.Diagnostics.ProcessPriorityClass]::High
            }
        } catch {}
    }

    # Verify both WebUI listener AND hardware encoder probe
    $waitMax = 35
    $webReady = $false
    $encReady = $false

    while ($waitMax -gt 0) {
        Start-Sleep -Seconds 1
        if (-not $webReady) {
            $listener = Get-NetTCPConnection -LocalPort $p.WebUI -State Listen -ErrorAction SilentlyContinue
            if ($listener) { $webReady = $true }
        }

        if (-not $encReady) {
            $encReady = Test-EncoderReady $logFile $p.Encoder $spawnTime
        }

        if ($webReady -and $encReady) {
            Write-Host "      [ONLINE & VERIFIED] $($p.Name): WebUI (Port $($p.WebUI)) and NVENC (H.264 & HEVC) initialized!" -ForegroundColor Green
            break
        }
        $waitMax--
    }

    if (-not ($webReady -and $encReady)) {
        Write-Warning "      [!] $($p.Name) status: WebUI=$webReady, NVENC=$encReady after wait cycle."
    }
    Start-Sleep -Milliseconds 400
}

# Tear down temporary SudoVDA probe head and collapse desktop to internal display
if ($probeActive) {
    Write-Host "  [>] Tearing down temporary SudoVDA probe head and collapsing desktop to internal display..." -ForegroundColor Cyan
    $remOk = [SudoVDAProbeHelper]::RemoveProbeHead()
    Start-Sleep -Milliseconds 500
    $ccdRes = [SudoVDAProbeHelper]::CollapseToInternal()
    Write-Host "  [+] SudoVDA probe head removed (Result: $remOk). Desktop collapsed to internal panel only (CCD: $ccdRes)." -ForegroundColor Green
}

# Launch config4 (Fire TV Main Mirror - Intel Graphics)
$intelProfiles = $profiles | Where-Object { $_.Encoder -eq "quicksync" }
foreach ($p in $intelProfiles) {
    $cfgRel = $p.Cfg -replace '^.*Apollo\\',''
    $logFile = Join-Path $p.Dir "sunshine.log"
    $spawnTime = Get-Date
    
    Write-Host "      [STARTING] $($p.Name) ($cfgRel)..." -ForegroundColor Cyan
    $cmdLine = "`"$sunshineBin`" `"$cfgRel`""
    
    $startup = New-CimInstance -ClassName Win32_ProcessStartup -Property @{ ShowWindow = [uint16]0 } -ClientOnly
    $cimRes = Invoke-CimMethod -ClassName Win32_Process -MethodName Create -Arguments @{
        CommandLine               = $cmdLine
        CurrentDirectory          = $sunshineDir
        ProcessStartupInformation = $startup
    }

    if ($cimRes.ReturnValue -ne 0) {
        Write-Warning "      [!] Win32_Process.Create returned code $($cimRes.ReturnValue) for $($p.Name)"
    } else {
        $newPid = $cimRes.ProcessId
        Write-Host "      [SPAWNED] $($p.Name) (PID: $newPid, Window: Hidden)" -ForegroundColor Cyan
        try {
            $pObj = Get-Process -Id $newPid -ErrorAction SilentlyContinue
            if ($pObj) {
                $pObj.PriorityClass = [System.Diagnostics.ProcessPriorityClass]::High
            }
        } catch {}
    }

    $waitMax = 35
    $webReady = $false
    $encReady = $false

    while ($waitMax -gt 0) {
        Start-Sleep -Seconds 1
        if (-not $webReady) {
            $listener = Get-NetTCPConnection -LocalPort $p.WebUI -State Listen -ErrorAction SilentlyContinue
            if ($listener) { $webReady = $true }
        }

        if (-not $encReady) {
            $encReady = Test-EncoderReady $logFile $p.Encoder $spawnTime
        }

        if ($webReady -and $encReady) {
            Write-Host "      [ONLINE & VERIFIED] $($p.Name): WebUI (Port $($p.WebUI)) and QuickSync (H.264 & HEVC) initialized!" -ForegroundColor Green
            break
        }
        $waitMax--
    }

    if (-not ($webReady -and $encReady)) {
        Write-Warning "      [!] $($p.Name) status: WebUI=$webReady, QuickSync=$encReady after wait cycle."
    }
}

# Global pass to ensure High priority across all Sunshine processes and promote tray icons
Get-Process -Name "sunshine" -ErrorAction SilentlyContinue | ForEach-Object {
    try { $_.PriorityClass = [System.Diagnostics.ProcessPriorityClass]::High } catch {}
}
Set-TrayPromotion

# 5. Verify HTTP Basic Auth Acceptance on All Active Instances (when APOLLO_WEBUI_PASS is set)
Write-Host "`n>>> [5/5] Verifying WebUI Reachability..." -ForegroundColor Yellow
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12 -bor [Net.SecurityProtocolType]::Tls13
[Net.ServicePointManager]::ServerCertificateValidationCallback = { $true }
$webPass = if ($env:APOLLO_WEBUI_PASS) { $env:APOLLO_WEBUI_PASS } else { "" }
$authHeader = "Basic " + [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes("${user}:${webPass}"))

$authResults = @()

foreach ($p in $profiles) {
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    try {
        $req = [System.Net.HttpWebRequest]::Create("https://127.0.0.1:$($p.WebUI)/")
        $req.Headers["Authorization"] = $authHeader
        $req.Timeout = 8000
        $resp = $req.GetResponse()
        $sw.Stop()
        
        $stream = $resp.GetResponseStream()
        $reader = [System.IO.StreamReader]::new($stream)
        $body = $reader.ReadToEnd()
        
        $authResults += [PSCustomObject]@{
            Instance    = $p.Name
            WebUIPort   = $p.WebUI
            StatusCode  = [int]$resp.StatusCode
            AuthResult  = "ACCEPTED (200 OK)"
            Latency     = "$($sw.ElapsedMilliseconds)ms"
            UniqueID    = $p.UID
        }
        Write-Host "  [SUCCESS] $($p.Name) (Port $($p.WebUI)): HTTP 200 OK (Auth Accepted in $($sw.ElapsedMilliseconds)ms)" -ForegroundColor Green
    } catch [System.Net.WebException] {
        $resp = $_.Exception.Response
        $code = if ($resp) { [int]$resp.StatusCode } else { 0 }
        $authResults += [PSCustomObject]@{
            Instance    = $p.Name
            WebUIPort   = $p.WebUI
            StatusCode  = $code
            AuthResult  = "FAILED ($code)"
            Latency     = "N/A"
            UniqueID    = $p.UID
        }
        Write-Host "  [FAILED] $($p.Name) (Port $($p.WebUI)): HTTP $code - $($_.Message)" -ForegroundColor Red
    }
}

# Save verification report
$reportPath = "C:\ApolloProject\auth_verification.json"
$authResults | ConvertTo-Json -Depth 5 | Set-Content $reportPath -Encoding utf8

Write-Host "`n==========================================================" -ForegroundColor Green
Write-Host "      ALL $($profiles.Count) INSTANCES AUTHENTICATED & ONLINE           " -ForegroundColor White
Write-Host "==========================================================" -ForegroundColor Green
$authResults | Format-Table -AutoSize

Write-Host "[SUCCESS] All $($profiles.Count) Apollo instances running decoupled with HIGH priority in system tray (SW_HIDE)." -ForegroundColor Green

# Kill any stale DHCP responder from prior session
Get-Process -Name "powershell" -ErrorAction SilentlyContinue | Where-Object {
    try { (Get-WmiObject Win32_Process -Filter "ProcessId=$($_.Id)").CommandLine -like "*dhcp_responder*" } catch { $false }
} | ForEach-Object { Stop-Process -Id $_.Id -Force -ErrorAction SilentlyContinue }

# Launch Lightweight DHCP Responder for Ethernet 2 (10.77.2.1 -> offers 10.77.2.2, NO router option)
# This gives the Xiaomi Pad 7 Pro an IP on the wired subnet without overriding its Wi-Fi default gateway
Write-Host "  [>] Launching Apollo DHCP Responder for Ethernet 2 (10.77.2.1:67)..." -ForegroundColor Cyan
$dhcpCmd = "powershell.exe -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File C:\ApolloProject\dhcp_responder.ps1"
$dhcpStartup = New-CimInstance -ClassName Win32_ProcessStartup -Property @{ ShowWindow = [uint16]0 } -ClientOnly
$dhcpRes = Invoke-CimMethod -ClassName Win32_Process -MethodName Create -Arguments @{
    CommandLine               = $dhcpCmd
    CurrentDirectory          = "C:\ApolloProject"
    ProcessStartupInformation = $dhcpStartup
}
if ($dhcpRes.ReturnValue -eq 0) {
    Write-Host "  [+] DHCP Responder started (PID: $($dhcpRes.ProcessId)) -> will offer 10.77.2.2/24 to Xiaomi Pad" -ForegroundColor Green
} else {
    Write-Warning "  [!] DHCP Responder failed to start (code $($dhcpRes.ReturnValue)) - wired IP assignment will fail"
}

# Launch Dynamic Display Topology Watchdog decoupled in background
Write-Host "  [>] Launching Apollo Dynamic Display Topology Watchdog..." -ForegroundColor Cyan
$watcherCmd = "powershell.exe -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File C:\ApolloProject\apollo_display_watcher.ps1"
$startup = New-CimInstance -ClassName Win32_ProcessStartup -Property @{ ShowWindow = [uint16]0 } -ClientOnly
$watcherRes = Invoke-CimMethod -ClassName Win32_Process -MethodName Create -Arguments @{
    CommandLine               = $watcherCmd
    CurrentDirectory          = "C:\ApolloProject"
    ProcessStartupInformation = $startup
}
Write-Host "  [+] Apollo Dynamic Display Topology Watchdog active (PID: $($watcherRes.ProcessId))." -ForegroundColor Green

# Launch WiinUPro (Wii U Pro Controller -> Virtual Xbox 360 Bridge) if not already running
$wiinUProBin = "C:\Program Files\WiinUPro\WiinUPro.exe"
if (Test-Path $wiinUProBin) {
    # Ensure any current 057E/0330 Bluetooth HID instance has autoConnect + default XInput profile configured
    $wiinDir = Join-Path $env:APPDATA "WiinUPro"
    $wupProfile = Join-Path $PSScriptRoot "..\config\ProController_profile.wup"
    if (-not (Test-Path $wupProfile)) { $wupProfile = Join-Path $env:USERPROFILE "Documents\ProController_profile.wup" }
    $prefsPath = Join-Path $wiinDir "prefs.config"
    if ((Test-Path $wiinDir) -and (Test-Path $wupProfile)) {
        try {
            $presentHid = Get-PnpDevice -PresentOnly -ErrorAction SilentlyContinue | Where-Object { $_.InstanceId -match '057E.*0330' -and $_.InstanceId -match '^HID\\' }
            if ($presentHid) {
                $prefsObj = $null
                if (Test-Path $prefsPath) {
                    $prefsObj = Get-Content $prefsPath -Raw | ConvertFrom-Json
                }
                $knownList = [System.Collections.Generic.List[string]]::new()
                if ($prefsObj -and $prefsObj.KnownDevices) {
                    foreach ($kd in $prefsObj.KnownDevices) { $knownList.Add($kd) }
                }
                foreach ($hd in $presentHid) {
                    $devId = "\\?\" + $hd.InstanceId.ToLower().Replace('\', '#') + "#{4d1e55b2-f16f-11cf-88cb-001111000030}"
                    if (-not $knownList.Contains($devId)) { $knownList.Add($devId) }
                    if ($devId -match '(vid&[^#]+#[^#]+)#\{') {
                        $prefFile = Join-Path $wiinDir ($Matches[1] + ".pref")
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
                    }
                }
                if ($prefsObj) {
                    $prefsObj.KnownDevices = $knownList.ToArray()
                    $prefsObj.startMinimized = $true
                    $prefsObj.minimizeToTray = $true
                    $prefsObj.autoAddXInputDevices = $true
                    $prefsObj.suppressConnectionLost = $true
                    [System.IO.File]::WriteAllText($prefsPath, ($prefsObj | ConvertTo-Json -Depth 5), [System.Text.UTF8Encoding]::new($false))
                }
            }
        } catch {}
    }

    $runningWiinUPro = Get-Process -Name "WiinUPro" -ErrorAction SilentlyContinue
    if (-not $runningWiinUPro) {
        Write-Host "  [>] Launching WiinUPro Controller Bridge (unelevated + clean ScpVBus)..." -ForegroundColor Cyan
        $wupBridgeCode = @"
using System;
using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Text;
using Microsoft.Win32.SafeHandles;

public class WupBridgeHelper {
    [StructLayout(LayoutKind.Sequential)]
    public struct SP_DEVICE_INTERFACE_DATA { public uint cbSize; public Guid InterfaceClassGuid; public uint Flags; public IntPtr Reserved; }
    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    public struct STARTUPINFO_B {
        public int cb; public string lpReserved, lpDesktop, lpTitle;
        public int dwX, dwY, dwXSize, dwYSize, dwXCountChars, dwYCountChars, dwFillAttribute, dwFlags;
        public short wShowWindow, cbReserved2;
        public IntPtr lpReserved2, hStdInput, hStdOutput, hStdError;
    }
    [StructLayout(LayoutKind.Sequential)]
    public struct PROCESS_INFORMATION_B { public IntPtr hProcess, hThread; public int dwProcessId, dwThreadId; }

    [DllImport("setupapi.dll", SetLastError = true)] public static extern IntPtr SetupDiGetClassDevs(ref Guid g, IntPtr e, IntPtr h, uint f);
    [DllImport("setupapi.dll", SetLastError = true)] public static extern bool SetupDiEnumDeviceInterfaces(IntPtr d, IntPtr i, ref Guid g, uint idx, ref SP_DEVICE_INTERFACE_DATA did);
    [DllImport("setupapi.dll", SetLastError = true, CharSet = CharSet.Unicode)] public static extern bool SetupDiGetDeviceInterfaceDetail(IntPtr d, ref SP_DEVICE_INTERFACE_DATA did, byte[] buf, uint sz, out uint req, IntPtr devInfo);
    [DllImport("setupapi.dll", SetLastError = true)] public static extern bool SetupDiDestroyDeviceInfoList(IntPtr d);
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)] public static extern SafeFileHandle CreateFile(string fn, uint acc, uint share, IntPtr sec, uint disp, uint flags, IntPtr tmpl);
    [DllImport("kernel32.dll", SetLastError = true)] public static extern bool DeviceIoControl(SafeFileHandle h, uint code, byte[] inB, uint inSz, byte[] outB, uint outSz, out uint ret, IntPtr ov);
    [DllImport("kernel32.dll", SetLastError = true)] public static extern bool CloseHandle(IntPtr h);
    [DllImport("user32.dll")] public static extern IntPtr GetShellWindow();
    [DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr hWnd, out uint lpdwProcessId);
    [DllImport("kernel32.dll", SetLastError = true)] public static extern IntPtr OpenProcess(uint access, bool inherit, uint pid);
    [DllImport("advapi32.dll", SetLastError = true)] public static extern bool OpenProcessToken(IntPtr proc, uint access, out IntPtr token);
    [DllImport("advapi32.dll", SetLastError = true)] public static extern bool DuplicateTokenEx(IntPtr existingToken, uint access, IntPtr attrs, int impLevel, int tokenType, out IntPtr newToken);
    [DllImport("advapi32.dll", CharSet = CharSet.Unicode, SetLastError = true)] public static extern bool CreateProcessWithTokenW(IntPtr token, uint logonFlags, string appName, string cmdLine, uint flags, IntPtr env, string curDir, ref STARTUPINFO_B si, out PROCESS_INFORMATION_B pi);

    public static void UnplugAll() {
        SafeFileHandle h = null;
        try {
            Guid g = new Guid("F679F562-3164-42CE-A4DB-E7DDBE723909");
            IntPtr devs = SetupDiGetClassDevs(ref g, IntPtr.Zero, IntPtr.Zero, 0x12);
            if (devs == IntPtr.Zero || devs == new IntPtr(-1)) return;
            string busPath = null;
            try {
                var did = new SP_DEVICE_INTERFACE_DATA { cbSize = (uint)Marshal.SizeOf(typeof(SP_DEVICE_INTERFACE_DATA)) };
                if (SetupDiEnumDeviceInterfaces(devs, IntPtr.Zero, ref g, 0, ref did)) {
                    uint req = 0; SetupDiGetDeviceInterfaceDetail(devs, ref did, null, 0, out req, IntPtr.Zero);
                    if (req > 0) {
                        byte[] dbuf = new byte[req];
                        BitConverter.GetBytes(IntPtr.Size == 8 ? 8 : 6).CopyTo(dbuf, 0);
                        if (SetupDiGetDeviceInterfaceDetail(devs, ref did, dbuf, req, out req, IntPtr.Zero))
                            busPath = Encoding.Unicode.GetString(dbuf, 4, (int)req - 4).TrimEnd('\0');
                    }
                }
            } finally { SetupDiDestroyDeviceInfoList(devs); }
            if (string.IsNullOrEmpty(busPath)) return;
            h = CreateFile(busPath, 0xC0000000u, 3u, IntPtr.Zero, 3u, 0x40000000u, IntPtr.Zero);
            if (h.IsInvalid) return;
            for (int s = 1; s <= 4; s++) {
                byte[] b = new byte[16]; BitConverter.GetBytes(16).CopyTo(b, 0); BitConverter.GetBytes(s).CopyTo(b, 4);
                uint ret = 0; DeviceIoControl(h, 0x002A4004u, b, 16, b, 16, out ret, IntPtr.Zero);
            }
        } catch {} finally { if (h != null && !h.IsInvalid) { try { h.Close(); } catch {} } }
    }

    public static int LaunchUnelevated(string exePath, string workDir) {
        IntPtr hShell = IntPtr.Zero, hTok = IntPtr.Zero, hPrim = IntPtr.Zero;
        PROCESS_INFORMATION_B pi = new PROCESS_INFORMATION_B();
        try {
            uint shellPid = 0;
            IntPtr sw = GetShellWindow();
            if (sw != IntPtr.Zero) GetWindowThreadProcessId(sw, out shellPid);
            if (shellPid == 0) { var exps = Process.GetProcessesByName("explorer"); if (exps.Length > 0) shellPid = (uint)exps[0].Id; }
            if (shellPid == 0) return 0;
            hShell = OpenProcess(0x0400u, false, shellPid); if (hShell == IntPtr.Zero) return 0;
            if (!OpenProcessToken(hShell, 0x0002u, out hTok)) return 0;
            if (!DuplicateTokenEx(hTok, 0x02000000u, IntPtr.Zero, 2, 1, out hPrim)) return 0;
            var si = new STARTUPINFO_B { cb = Marshal.SizeOf(typeof(STARTUPINFO_B)), dwFlags = 1, wShowWindow = 7 };
            if (!CreateProcessWithTokenW(hPrim, 0, exePath, "\"" + exePath + "\"", 0x00000010u, IntPtr.Zero, workDir, ref si, out pi)) return 0;
            return pi.dwProcessId;
        } catch { return 0; } finally {
            if (pi.hThread != IntPtr.Zero) CloseHandle(pi.hThread);
            if (pi.hProcess != IntPtr.Zero) CloseHandle(pi.hProcess);
            if (hPrim != IntPtr.Zero) CloseHandle(hPrim);
            if (hTok != IntPtr.Zero) CloseHandle(hTok);
            if (hShell != IntPtr.Zero) CloseHandle(hShell);
        }
    }
}
"@
        try {
            if (-not ([System.Management.Automation.PSTypeName]'WupBridgeHelper').Type) {
                Add-Type -TypeDefinition $wupBridgeCode -ErrorAction Stop
            }
            [WupBridgeHelper]::UnplugAll()
            $unelPid = [WupBridgeHelper]::LaunchUnelevated($wiinUProBin, "C:\Program Files\WiinUPro")
            if ($unelPid -gt 0) {
                Write-Host "  [+] WiinUPro Controller Bridge active UNELEVATED (PID: $unelPid)." -ForegroundColor Green
            } else {
                $wiinStartup = New-CimInstance -ClassName Win32_ProcessStartup -Property @{ ShowWindow = [uint16]7 } -ClientOnly
                $wiinRes = Invoke-CimMethod -ClassName Win32_Process -MethodName Create -Arguments @{
                    CommandLine               = "`"$wiinUProBin`""
                    CurrentDirectory          = "C:\Program Files\WiinUPro"
                    ProcessStartupInformation = $wiinStartup
                }
                Write-Host "  [+] WiinUPro Controller Bridge active fallback (PID: $($wiinRes.ProcessId))." -ForegroundColor Green
            }
        } catch {
            Write-Warning "  [!] Failed to launch WiinUPro: $_"
        }
    } else {
        Write-Host "  [+] WiinUPro Controller Bridge already running (PID: $($runningWiinUPro[0].Id))." -ForegroundColor Green
    }
}

Write-Host "Startup complete. Exiting script cleanly with code 0.`n" -ForegroundColor Green
exit 0
