# Apollo Multi-Screen Bridge - Clean Shutdown Engine
[CmdletBinding()]
param()

$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $isAdmin) {
    & schtasks.exe /run /tn "ApolloStopBridge" 2>&1 | Out-Null
    exit 0
}

$ErrorActionPreference = "Continue"

Write-Host "==========================================================" -ForegroundColor Cyan
Write-Host "     APOLLO MULTI-SCREEN BRIDGE: SHUTDOWN ENGINE          " -ForegroundColor White
Write-Host "==========================================================" -ForegroundColor Cyan

# 1. Terminate any running supervisor scripts
Write-Host "`n>>> [1/4] Terminating Background Supervisor Watchdogs..." -ForegroundColor Yellow
$pidFile = "C:\ApolloProject\supervisor.pid"
if (Test-Path $pidFile) {
    try {
        $oldPid = [int](Get-Content $pidFile -Raw).Trim()
        if ($oldPid -and $oldPid -ne $PID) {
            $oldProc = Get-Process -Id $oldPid -ErrorAction SilentlyContinue
            if ($oldProc) {
                Stop-Process -Id $oldPid -Force -ErrorAction SilentlyContinue
                Write-Host "  [-] Stopped supervisor (PID: $oldPid)" -ForegroundColor Green
            }
        }
    } catch {}
    Remove-Item $pidFile -Force -ErrorAction SilentlyContinue
    Remove-Item "C:\ApolloProject\bridge_state.json" -Force -ErrorAction SilentlyContinue
}

# Also kill any powershell running run_workstation_bridge.ps1, launch_and_heal, bridge_daemon, apollo_display_watcher, or dhcp_responder
try {
    Get-CimInstance Win32_Process | Where-Object { 
        $_.Name -eq "powershell.exe" -and 
        $_.ProcessId -ne $PID -and 
        ($_.CommandLine -match "run_workstation_bridge\.ps1|launch_and_heal|bridge_daemon|apollo_display_watcher|dhcp_responder") 
    } | ForEach-Object {
        Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue
        Write-Host "  [-] Stopped supervisor/watchdog/DHCP process (PID: $($_.ProcessId))" -ForegroundColor Green
    }
} catch {}

# 2. Graceful Shutdown via Native API & Window Messages
Write-Host "`n>>> [2/4] Requesting Graceful Clean Shutdown (HTTP API & Tray Cleanup)..." -ForegroundColor Yellow
$webUIs = @(47990, 48090, 48190, 48290)
$authHeader = "Basic " + [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes("sunshine:3764"))
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12 -bor [Net.SecurityProtocolType]::Tls13
[Net.ServicePointManager]::ServerCertificateValidationCallback = { $true }

foreach ($port in $webUIs) {
    try {
        $req = [System.Net.HttpWebRequest]::Create("https://127.0.0.1:$port/api/quit")
        $req.Method = "POST"
        $req.Headers["Authorization"] = $authHeader
        $req.Timeout = 1200
        $req.ContentLength = 0
        $resp = $req.GetResponse()
        Write-Host "  [+] Sent graceful quit to instance on port $port" -ForegroundColor Green
    } catch {}
}

# Also try CloseMainWindow on running sunshine processes
Get-Process -Name "sunshine" -ErrorAction SilentlyContinue | ForEach-Object {
    try { $_.CloseMainWindow() | Out-Null } catch {}
}

# Wait up to 2 seconds for graceful cleanup
$waitCycles = 4
while ($waitCycles -gt 0) {
    $procs = Get-Process -Name "sunshine" -ErrorAction SilentlyContinue
    if (-not $procs) { break }
    Start-Sleep -Milliseconds 500
    $waitCycles--
}

# Reap Any Lingering Processes
$remainingProcs = Get-Process -Name "sunshine" -ErrorAction SilentlyContinue
foreach ($p in $remainingProcs) {
    try {
        Stop-Process -Id $p.Id -Force -ErrorAction SilentlyContinue
        Write-Host "  [-] Force terminated stubborn sunshine.exe (PID: $($p.Id))" -ForegroundColor Yellow
    } catch {}
}

Start-Sleep -Milliseconds 300
$finalCount = @(Get-Process -Name "sunshine" -ErrorAction SilentlyContinue).Count
if ($finalCount -eq 0) {
    Write-Host "  [+] All Sunshine processes terminated cleanly." -ForegroundColor Green
} else {
    Write-Warning "There are still $finalCount sunshine process(es) running."
}

# 3. Collapse Desktop Display Topology to Internal Laptop Screen Only
Write-Host "`n>>> [3/4] Collapsing Display Topology to Internal Screen Only (Zero Lingering Heads)..." -ForegroundColor Yellow
$switcherCode = @"
using System;
using System.Threading;
using System.Runtime.InteropServices;

public class ThreadDesktopSwitcher {
    [DllImport("user32.dll", SetLastError = true)]
    public static extern IntPtr OpenDesktop(string lpszDesktop, uint dwFlags, bool fInherit, uint dwDesiredAccess);

    [DllImport("user32.dll", SetLastError = true)]
    public static extern bool SetThreadDesktop(IntPtr hDesktop);

    [DllImport("user32.dll", SetLastError = true)]
    public static extern bool CloseDesktop(IntPtr hDesktop);

    [DllImport("user32.dll", SetLastError = true)]
    public static extern int SetDisplayConfig(
        uint numPathArrayElements,
        IntPtr pathArray,
        uint numModeInfoArrayElements,
        IntPtr modeInfoArray,
        uint flags);

    public const uint DESKTOP_ALL = 0x01FF;
    public const uint SDC_TOPOLOGY_INTERNAL = 0x00000001;
    public const uint SDC_APPLY = 0x00000080;

    public static int SwitchToInternal() {
        int result = -1;
        Thread t = new Thread(() => {
            IntPtr hDefault = OpenDesktop("Default", 0, false, DESKTOP_ALL);
            if (hDefault != IntPtr.Zero) {
                SetThreadDesktop(hDefault);
            }

            result = SetDisplayConfig(0, IntPtr.Zero, 0, IntPtr.Zero, SDC_TOPOLOGY_INTERNAL | SDC_APPLY);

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

try {
    if (-not ([System.Management.Automation.PSTypeName]'ThreadDesktopSwitcher').Type) {
        Add-Type -TypeDefinition $switcherCode -ErrorAction SilentlyContinue
    }
    $ccdRes = [ThreadDesktopSwitcher]::SwitchToInternal()
    if ($ccdRes -eq 0) {
        Write-Host "  [+] CCD SetDisplayConfig: Desktop topology collapsed to Internal display (Code: 0 SUCCESS)" -ForegroundColor Green
    } else {
        Write-Warning "  [-] CCD SetDisplayConfig returned: $ccdRes"
    }
} catch {
    Write-Warning "Failed to invoke CCD switcher: $_"
}

# 4. Clean Registry PerMonitorSettings Cache & Verify Screens
Write-Host "`n>>> [4/4] Purging Registry Monitor Cache & Verifying Desktop..." -ForegroundColor Yellow
try {
    $regBase = "HKCU:\Control Panel\Desktop\PerMonitorSettings"
    if (Test-Path $regBase) {
        Get-ChildItem $regBase | Where-Object { $_.PSChildName -like "*MTT1337*" } | Remove-Item -Recurse -Force -ErrorAction SilentlyContinue
        Write-Host "  [+] Purged stale MTT1337 PerMonitorSettings entries." -ForegroundColor Green
    }
} catch {}

try {
    Add-Type -AssemblyName System.Windows.Forms -ErrorAction SilentlyContinue
    $screens = [System.Windows.Forms.Screen]::AllScreens
    Write-Host "`nActive Desktop Screens ($($screens.Count) active):" -ForegroundColor Cyan
    foreach ($s in $screens) {
        Write-Host "  - $($s.DeviceName) [Primary: $($s.Primary)] Bounds: $($s.Bounds.Width)x$($s.Bounds.Height)" -ForegroundColor White
    }
} catch {}

Write-Host "`n==========================================================" -ForegroundColor Green
Write-Host " [SUCCESS] APOLLO BRIDGE & VIRTUAL HEADS SHUT DOWN CLEANLY " -ForegroundColor White
Write-Host "==========================================================" -ForegroundColor Green
