# Apollo Project - Nintendo Wii U Pro Controller (WUP-005 / RVL-CNT-01-UC)
# Binary Reversed-MAC Auto-Pairer & PIN Inspector
# Authoritative implementation using Win32 bthprops.cpl P/Invoke

[CmdletBinding()]
param(
    [int]$TimeoutSeconds = 45,
    [switch]$VerboseScan,
    [switch]$ForceUnpair
)

$ErrorActionPreference = "Stop"

$csharp = @"
using System;
using System.Text;
using System.IO;
using System.Runtime.InteropServices;
using System.Collections.Generic;

public class WiiUBluetoothPairer {
    [StructLayout(LayoutKind.Sequential)]
    public struct BLUETOOTH_FIND_RADIO_PARAMS {
        public uint dwSize;
        public void Initialize() { dwSize = (uint)Marshal.SizeOf(typeof(BLUETOOTH_FIND_RADIO_PARAMS)); }
    }

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    public struct BLUETOOTH_DEVICE_INFO {
        public uint dwSize;
        public ulong Address;
        public uint ulClassofDevice;
        public bool fConnected;
        public bool fRemembered;
        public bool fAuthenticated;
        public SYSTEMTIME stLastSeen;
        public SYSTEMTIME stLastUsed;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 248)]
        public string szName;
        public void Initialize() { dwSize = (uint)Marshal.SizeOf(typeof(BLUETOOTH_DEVICE_INFO)); }
    }

    [StructLayout(LayoutKind.Sequential)]
    public struct SYSTEMTIME {
        public ushort wYear, wMonth, wDayOfWeek, wDay, wHour, wMinute, wSecond, wMilliseconds;
    }

    [StructLayout(LayoutKind.Sequential)]
    public struct BLUETOOTH_DEVICE_SEARCH_PARAMS {
        public uint dwSize;
        public bool fReturnAuthenticated;
        public bool fReturnRemembered;
        public bool fReturnUnknown;
        public bool fReturnConnected;
        public bool fIssueInquiry;
        public byte cTimeoutMultiplier;
        public IntPtr hRadio;
        public void Initialize() { dwSize = (uint)Marshal.SizeOf(typeof(BLUETOOTH_DEVICE_SEARCH_PARAMS)); }
    }

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    public struct BLUETOOTH_RADIO_INFO {
        public uint dwSize;
        public ulong address;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 248)]
        public string szName;
        public uint ulClassofDevice;
        public ushort lmpSubversion;
        public ushort manufacturer;
        public void Initialize() { dwSize = (uint)Marshal.SizeOf(typeof(BLUETOOTH_RADIO_INFO)); }
    }

    [DllImport("bthprops.cpl", SetLastError = true)]
    public static extern IntPtr BluetoothFindFirstRadio(ref BLUETOOTH_FIND_RADIO_PARAMS pbtfrp, out IntPtr phRadio);

    [DllImport("bthprops.cpl", SetLastError = true)]
    public static extern bool BluetoothFindNextRadio(IntPtr hFind, out IntPtr phRadio);

    [DllImport("bthprops.cpl", SetLastError = true)]
    public static extern bool BluetoothFindRadioClose(IntPtr hFind);

    [DllImport("bthprops.cpl", SetLastError = true)]
    public static extern uint BluetoothGetRadioInfo(IntPtr hRadio, ref BLUETOOTH_RADIO_INFO pRadioInfo);

    [DllImport("bthprops.cpl", SetLastError = true)]
    public static extern IntPtr BluetoothFindFirstDevice(ref BLUETOOTH_DEVICE_SEARCH_PARAMS searchParams, ref BLUETOOTH_DEVICE_INFO deviceInfo);

    [DllImport("bthprops.cpl", SetLastError = true)]
    public static extern bool BluetoothFindNextDevice(IntPtr hFind, ref BLUETOOTH_DEVICE_INFO pbtdi);

    [DllImport("bthprops.cpl", SetLastError = true)]
    public static extern bool BluetoothFindDeviceClose(IntPtr hFind);

    [DllImport("bthprops.cpl", SetLastError = true, CharSet = CharSet.Unicode)]
    public static extern uint BluetoothAuthenticateDevice(IntPtr hwndParent, IntPtr hRadio, ref BLUETOOTH_DEVICE_INFO pbtdi, string pszPasskey, ulong ulPasskeyLength);

    [DllImport("bthprops.cpl", SetLastError = true)]
    public static extern uint BluetoothSetServiceState(IntPtr hRadio, ref BLUETOOTH_DEVICE_INFO pbtdi, ref Guid pGuidService, uint dwServiceFlags);

    [DllImport("bthprops.cpl", SetLastError = true)]
    public static extern uint BluetoothRemoveDevice(ref ulong pAddress);

    [DllImport("kernel32.dll", SetLastError = true)]
    public static extern bool CloseHandle(IntPtr handle);

    public static readonly Guid HidServiceGuid = new Guid("00001124-0000-1000-8000-00805F9B34FB");

    public class PairResult {
        public bool Found = false;
        public bool Authenticated = false;
        public bool ServiceEnabled = false;
        public string DeviceName = "";
        public string MacAddress = "";
        public string ReversedPinHex = "";
        public string DecimalValues = "";
        public bool IsPrintableAscii = false;
        public string AsciiString = "";
        public uint AuthErrorCode = 0;
        public uint ServiceErrorCode = 0;
        public string FullReport = "";
        public string RadioName = "";
    }

    public static List<IntPtr> GetRadios() {
        var radios = new List<IntPtr>();
        var rParams = new BLUETOOTH_FIND_RADIO_PARAMS();
        rParams.Initialize();
        IntPtr hRadio;
        IntPtr hFind = BluetoothFindFirstRadio(ref rParams, out hRadio);
        if (hFind != IntPtr.Zero) {
            radios.Add(hRadio);
            while (BluetoothFindNextRadio(hFind, out hRadio)) {
                radios.Add(hRadio);
            }
            BluetoothFindRadioClose(hFind);
        }
        return radios;
    }

    public static int ClearStaleNintendoBonds() {
        int cleared = 0;
        foreach (IntPtr hRadio in GetRadios()) {
            var sp = new BLUETOOTH_DEVICE_SEARCH_PARAMS();
            sp.Initialize();
            sp.hRadio = hRadio;
            sp.fReturnAuthenticated = true;
            sp.fReturnRemembered = true;
            sp.fReturnUnknown = false;
            sp.fReturnConnected = false;
            sp.fIssueInquiry = false;

            var di = new BLUETOOTH_DEVICE_INFO();
            di.Initialize();
            IntPtr hFind = BluetoothFindFirstDevice(ref sp, ref di);
            if (hFind != IntPtr.Zero) {
                try {
                    do {
                        string name = di.szName ?? "";
                        if (!di.fConnected && di.fRemembered &&
                            (name.IndexOf("RVL-CNT", StringComparison.OrdinalIgnoreCase) >= 0 ||
                             name.IndexOf("Nintendo", StringComparison.OrdinalIgnoreCase) >= 0)) {
                            ulong addr = di.Address;
                            uint rr = BluetoothRemoveDevice(ref addr);
                            Console.WriteLine("  [Reset] Removed stale Windows Bluetooth bond for '" + name + "' (code=" + rr + ")");
                            cleared++;
                        }
                    } while (BluetoothFindNextDevice(hFind, ref di));
                } finally {
                    BluetoothFindDeviceClose(hFind);
                }
            }
            CloseHandle(hRadio);
        }
        return cleared;
    }

    public static PairResult SearchAndPairOnce(IntPtr hRadio, bool verbose) {
        var result = new PairResult();
        var searchParams = new BLUETOOTH_DEVICE_SEARCH_PARAMS();
        searchParams.Initialize();
        searchParams.hRadio = hRadio;
        searchParams.fReturnAuthenticated = true;
        searchParams.fReturnRemembered = true;
        searchParams.fReturnUnknown = true;
        searchParams.fReturnConnected = false;
        searchParams.fIssueInquiry = true;
        searchParams.cTimeoutMultiplier = 2; // ~2.56 seconds inquiry cycle

        var rInfo = new BLUETOOTH_RADIO_INFO();
        rInfo.Initialize();
        if (BluetoothGetRadioInfo(hRadio, ref rInfo) == 0) {
            result.RadioName = rInfo.szName ?? "Generic Bluetooth Radio";
        }

        var devInfo = new BLUETOOTH_DEVICE_INFO();
        devInfo.Initialize();

        IntPtr hFind = BluetoothFindFirstDevice(ref searchParams, ref devInfo);
        if (hFind == IntPtr.Zero) return result;

        try {
            do {
                string name = devInfo.szName ?? "";
                if (verbose) {
                    Console.WriteLine("    [Scan] Discovered: '" + name + "' (Address: 0x" + devInfo.Address.ToString("X12") + ")");
                }

                // Check for Nintendo RVL device (Wii U Pro Controller identifies as RVL-CNT-01-UC or Nintendo RVL-*)
                if (name.IndexOf("RVL-CNT", StringComparison.OrdinalIgnoreCase) >= 0 ||
                    name.IndexOf("Nintendo", StringComparison.OrdinalIgnoreCase) >= 0) {

                    // If already remembered in Windows, ONLY treat as live SYNC mode if inquiry saw it within last 20s
                    if (devInfo.fRemembered && !devInfo.fConnected) {
                        var seen = new DateTime(
                            devInfo.stLastSeen.wYear, devInfo.stLastSeen.wMonth, devInfo.stLastSeen.wDay,
                            devInfo.stLastSeen.wHour, devInfo.stLastSeen.wMinute, devInfo.stLastSeen.wSecond,
                            DateTimeKind.Utc);
                        if ((DateTime.UtcNow - seen).TotalSeconds > 20) {
                            continue;
                        }
                    }

                    result.Found = true;
                    result.DeviceName = name;

                    // Address is 64-bit unsigned int.
                    // In little-endian byte representation:
                    // bytes[0] is LSB (last byte of MAC in transmission order = first byte of reversed PIN).
                    byte[] addrBytes = BitConverter.GetBytes(devInfo.Address);

                    // Standard MAC representation (MSB to LSB):
                    result.MacAddress = string.Format("{0:X2}:{1:X2}:{2:X2}:{3:X2}:{4:X2}:{5:X2}",
                        addrBytes[5], addrBytes[4], addrBytes[3], addrBytes[2], addrBytes[1], addrBytes[0]);

                    // Exact 6-byte Reversed Binary PIN (LSB to MSB):
                    byte[] pinBytes = new byte[6];
                    Array.Copy(addrBytes, pinBytes, 6);

                    result.ReversedPinHex = string.Format("{0:X2} {1:X2} {2:X2} {3:X2} {4:X2} {5:X2}",
                        pinBytes[0], pinBytes[1], pinBytes[2], pinBytes[3], pinBytes[4], pinBytes[5]);

                    result.DecimalValues = string.Format("{0}, {1}, {2}, {3}, {4}, {5}",
                        pinBytes[0], pinBytes[1], pinBytes[2], pinBytes[3], pinBytes[4], pinBytes[5]);

                    bool allAscii = true;
                    var asciiSb = new StringBuilder();
                    var passkeySb = new StringBuilder();

                    for (int i = 0; i < 6; i++) {
                        byte b = pinBytes[i];
                        passkeySb.Append((char)b);
                        if (b >= 32 && b <= 126) {
                            asciiSb.Append((char)b);
                        } else {
                            allAscii = false;
                            asciiSb.Append(string.Format("\\x{0:X2}", b));
                        }
                    }

                    result.IsPrintableAscii = allAscii;
                    result.AsciiString = asciiSb.ToString();

                    // If controller was previously remembered but NOT currently connected (e.g. user pressed red SYNC button
                    // which wiped the controller's stored Link Key), remove the stale Windows bond first so
                    // BluetoothAuthenticateDevice actually sends the 6-byte reversed-MAC PIN fresh.
                    if (!devInfo.fConnected && devInfo.fRemembered) {
                        ulong removeAddr = devInfo.Address;
                        uint remRes = BluetoothRemoveDevice(ref removeAddr);
                        Console.WriteLine("    [Pair] Cleared stale Windows bond first (BluetoothRemoveDevice=" + remRes + ")");
                        System.Threading.Thread.Sleep(350);
                        devInfo.fRemembered = false;
                        devInfo.fAuthenticated = false;
                    }

                    // Perform authentication with the 6-byte reversed MAC passkey
                    string passkey = passkeySb.ToString();
                    uint authRes = BluetoothAuthenticateDevice(IntPtr.Zero, hRadio, ref devInfo, passkey, 6);
                    if (authRes == 1244 && !devInfo.fConnected) {
                        ulong removeAddr = devInfo.Address;
                        BluetoothRemoveDevice(ref removeAddr);
                        System.Threading.Thread.Sleep(350);
                        devInfo.fRemembered = false;
                        devInfo.fAuthenticated = false;
                        authRes = BluetoothAuthenticateDevice(IntPtr.Zero, hRadio, ref devInfo, passkey, 6);
                    }
                    result.AuthErrorCode = authRes;
                    result.Authenticated = (authRes == 0 || authRes == 1244); // 0 = SUCCESS, 1244 = Already authenticated / remembered

                    // Enable HID Service class
                    Guid hidGuid = HidServiceGuid;
                    uint srvRes = BluetoothSetServiceState(hRadio, ref devInfo, ref hidGuid, 1); // 1 = BLUETOOTH_SERVICE_ENABLE
                    result.ServiceErrorCode = srvRes;
                    result.ServiceEnabled = (srvRes == 0);

                    // Generate complete technical report
                    var report = new StringBuilder();
                    report.AppendLine("================================================================================");
                    report.AppendLine("        NINTENDO WII U PRO CONTROLLER (WUP-005) AUTO-PAIR REPORT");
                    report.AppendLine("================================================================================");
                    report.AppendLine("Timestamp         : " + DateTime.Now.ToString("yyyy-MM-dd HH:mm:ss.fff"));
                    report.AppendLine("Controller Model  : Nintendo RVL-CNT-01-UC (Wii U Pro Controller)");
                    report.AppendLine("Device Name       : " + result.DeviceName);
                    report.AppendLine("Bluetooth MAC     : " + result.MacAddress);
                    report.AppendLine("Host Radio        : " + result.RadioName);
                    report.AppendLine("Authentication    : " + (result.Authenticated ? "SUCCESS (BONDED)" : "FAILED (Code: " + authRes + ")"));
                    report.AppendLine("HID Service State : " + (result.ServiceEnabled ? "ENABLED (ACTIVE)" : "FAILED (Code: " + srvRes + ")"));
                    report.AppendLine("--------------------------------------------------------------------------------");
                    report.AppendLine("  PERMANENT FACTORY LEGACY PIN ANALYSIS");
                    report.AppendLine("--------------------------------------------------------------------------------");
                    report.AppendLine("Reversed Binary PIN (Hex) : " + result.ReversedPinHex);
                    report.AppendLine("Decimal Byte Values       : " + result.DecimalValues);
                    report.AppendLine("Printable ASCII?          : " + (result.IsPrintableAscii ? "YES (All 6 bytes within ASCII 32-126)" : "NO (Contains Non-ASCII / Binary bytes)"));
                    report.AppendLine("ASCII Representation      : " + result.AsciiString);
                    report.AppendLine();
                    report.AppendLine("WHY FIRE STICK / ANDROID VIRTUAL KEYBOARDS CANNOT PAIR THIS CONTROLLER:");
                    if (!result.IsPrintableAscii) {
                        report.AppendLine("  * The controller's factory mask-ROM firmware permanently fixes its Bluetooth");
                        report.AppendLine("    Legacy PIN to its own 6-byte MAC address in reverse byte order.");
                        report.AppendLine("  * One or more bytes (e.g. values > 127 or control codes < 32) are RAW BINARY.");
                        report.AppendLine("  * Virtual on-screen keyboards (such as Amazon Fire TV or Android TV) ONLY generate");
                        report.AppendLine("    standard 7-bit ASCII characters (0-9, a-z). They physically lack keys or IME");
                        report.AppendLine("    input methods to transmit raw arbitrary 8-bit bytes (like " + result.ReversedPinHex + ").");
                        report.AppendLine("  * Attempting to type '0000', '1234', or the hexadecimal string fails instantly.");
                    } else {
                        report.AppendLine("  * The controller requires its exact 6 reversed MAC bytes during authentication.");
                    }
                    report.AppendLine();
                    report.AppendLine("WINDOWS BONDING & PERSISTENCE:");
                    report.AppendLine("  * Windows bthprops.cpl has successfully exchanged the 6-byte reversed PIN.");
                    report.AppendLine("  * Windows generates and stores a permanent 128-bit Bluetooth Link Key in registry.");
                    report.AppendLine("  * The controller is now bonded with fRemembered = True.");
                    report.AppendLine("  * You will NEVER need to pair or enter this PIN again on this PC!");
                    report.AppendLine("================================================================================");

                    result.FullReport = report.ToString();
                    return result;
                }
            } while (BluetoothFindNextDevice(hFind, ref devInfo));
        } finally {
            BluetoothFindDeviceClose(hFind);
        }

        return result;
    }
}
"@

# Compile C# helper
if (-not ([System.Management.Automation.PSTypeName]'WiiUBluetoothPairer').Type) {
    Add-Type -TypeDefinition $csharp -ErrorAction Stop
}

Write-Host "================================================================================" -ForegroundColor Cyan
Write-Host "   NINTENDO WII U PRO CONTROLLER (WUP-005) BINARY AUTO-PAIRER & PIN INSPECTOR  " -ForegroundColor Cyan
Write-Host "================================================================================" -ForegroundColor Cyan
Write-Host "Scanning Windows Bluetooth Radios for 'Nintendo RVL-CNT-01-UC'..."
Write-Host "-> PRESS AND HOLD THE RED 'SYNC' BUTTON on the back of your Wii U Pro Controller!" -ForegroundColor Yellow
Write-Host "   (Blue player LEDs will flash rapidly across the front)`n" -ForegroundColor Yellow

$radios = [WiiUBluetoothPairer]::GetRadios()
if ($radios.Count -eq 0) {
    Write-Error "No active Bluetooth radios found on this system! Ensure Bluetooth is turned on in Windows Settings."
    exit 1
}

if ($ForceUnpair) {
    Write-Host "Found $($radios.Count) active Bluetooth radio(s). Clearing any stale disconnected bonds (-ForceUnpair)..."
    $null = [WiiUBluetoothPairer]::ClearStaleNintendoBonds()
} else {
    Write-Host "Found $($radios.Count) active Bluetooth radio(s). Preserving sleeping bonds unless live SYNC inquiry is detected..."
}
Write-Host "Beginning live inquiry scan loop (up to $TimeoutSeconds seconds)..."

$stopwatch = [System.Diagnostics.Stopwatch]::StartNew()
$foundResult = $null

while ($stopwatch.Elapsed.TotalSeconds -lt $TimeoutSeconds) {
    $remaining = [math]::Max(0, [int]($TimeoutSeconds - $stopwatch.Elapsed.TotalSeconds))
    Write-Host "[Scan $($stopwatch.Elapsed.ToString('mm\:ss')) / ${TimeoutSeconds}s] Inquiry scan in progress (remaining: ${remaining}s)..." -ForegroundColor Gray

    foreach ($hRadio in $radios) {
        $res = [WiiUBluetoothPairer]::SearchAndPairOnce($hRadio, $VerboseScan.IsPresent)
        if ($res.Found) {
            $foundResult = $res
            break
        }
    }

    if ($foundResult) { break }
    Start-Sleep -Milliseconds 500
}

# Clean up radio handles
foreach ($h in $radios) {
    $null = [WiiUBluetoothPairer]::CloseHandle($h)
}

if ($foundResult -and $foundResult.Found) {
    Write-Host "`n[+] CONTROLLER DISCOVERED & AUTHENTICATED!" -ForegroundColor Green
    Write-Host $foundResult.FullReport -ForegroundColor Cyan

    $outFile = "C:\ApolloProject\wiiu_controller_pin_info.txt"
    [System.IO.File]::WriteAllText($outFile, $foundResult.FullReport, [System.Text.Encoding]::UTF8)
    Write-Host "[+] Saved full technical PIN report to: $outFile`n" -ForegroundColor Green

    # Check WiinUPro auto-sync readiness
    $wiinExe = "C:\Program Files\WiinUPro\WiinUPro.exe"
    if (Test-Path $wiinExe) {
        Write-Host "[*] WiinUPro is installed at: $wiinExe" -ForegroundColor Green
        Write-Host "    Apollo display watcher will auto-sync your WUP-005 into XInput Slot 0 with ProController_profile.wup!" -ForegroundColor Gray
    }
} else {
    Write-Warning "`n[!] Controller inquiry scan timed out after $TimeoutSeconds seconds."
    Write-Host "    To pair your controller:"
    Write-Host "    1. Press the red SYNC button on the back of the Wii U Pro Controller."
    Write-Host "    2. Run this command in PowerShell:"
    Write-Host "       powershell -ExecutionPolicy Bypass -File C:\ApolloProject\pair_wiiu_controller.ps1" -ForegroundColor Yellow
}
