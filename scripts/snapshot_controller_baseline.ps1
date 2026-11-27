<#
.SYNOPSIS
  Captures a versioned, restorable snapshot of the Wii U Pro controller stack
  (WiinUPro, ScpVBus, HidHide, Steam controller settings, watcher scripts, NIC tuning).

.EXAMPLE
  powershell -ExecutionPolicy Bypass -File snapshot_controller_baseline.ps1 -Version 1.0 -Name "baseline wiiupro joystick cursor config"

  Writes C:\ApolloProject\baselines\v1.0_baseline-wiiupro-joystick-cursor-config\ with:
    files\       exact copies of every config file in the stack
    state\       live system state (HidHide lists, env vars, Run key, NIC, tasks, devices)
    MANIFEST.txt SHA-256 of every captured file
#>
param(
    [Parameter(Mandatory)][string]$Version,
    [Parameter(Mandatory)][string]$Name,
    [string]$Root = "C:\ApolloProject\baselines"
)
$ErrorActionPreference = "Continue"
$slug = ($Name.ToLower() -replace '[^a-z0-9]+', '-').Trim('-')
$dest = Join-Path $Root ("v{0}_{1}" -f $Version, $slug)
if (Test-Path $dest) { throw "Snapshot already exists: $dest (snapshots are immutable; pick a new version)" }
$files = Join-Path $dest "files"; $state = Join-Path $dest "state"
New-Item -ItemType Directory -Force -Path $files, $state | Out-Null

$steamUser = Get-ChildItem "C:\Program Files (x86)\Steam\userdata" -Directory -ErrorAction SilentlyContinue |
    Where-Object { Test-Path (Join-Path $_.FullName "config\localconfig.vdf") } |
    Sort-Object { (Get-Item (Join-Path $_.FullName "config\localconfig.vdf")).LastWriteTime } -Descending | Select-Object -First 1
$sources = [ordered]@{
    "apollo\apollo_display_watcher.ps1"   = "C:\ApolloProject\apollo_display_watcher.ps1"
    "apollo\run_workstation_bridge.ps1"   = "C:\ApolloProject\run_workstation_bridge.ps1"
    "apollo\tune_nic_low_latency.ps1"     = "C:\ApolloProject\tune_nic_low_latency.ps1"
    "apollo\configure_hidhide.ps1"        = "C:\ApolloProject\configure_hidhide.ps1"
    "apollo\pair_wiiu_controller.ps1"     = "C:\ApolloProject\pair_wiiu_controller.ps1"
    "apollo\ProController_profile.wup"    = "C:\ApolloProject\ProController_profile.wup"
    "wiinupro\ProController_profile.wup"  = "$env:USERPROFILE\OneDrive\Documents\ProController_profile.wup"
    "steam\localconfig.vdf"               = if ($steamUser) { Join-Path $steamUser.FullName "config\localconfig.vdf" }
}
foreach ($k in $sources.Keys) {
    $src = $sources[$k]
    if ($src -and (Test-Path $src)) {
        $out = Join-Path $files $k
        New-Item -ItemType Directory -Force -Path (Split-Path $out) | Out-Null
        Copy-Item -LiteralPath $src -Destination $out
    } else { "MISSING: $k <- $src" | Add-Content (Join-Path $state "missing.txt") }
}
# WiinUPro prefs (global + every per-device pref)
$wupDir = Join-Path $env:APPDATA "WiinUPro"
New-Item -ItemType Directory -Force -Path (Join-Path $files "wiinupro\appdata") | Out-Null
Get-ChildItem -LiteralPath $wupDir -File -ErrorAction SilentlyContinue |
    ForEach-Object { Copy-Item -LiteralPath $_.FullName -Destination (Join-Path $files "wiinupro\appdata\$($_.Name)") }
# Steam per-game controller configs
if ($steamUser) {
    $cc = Join-Path $steamUser.FullName "241100\remote\controller_config"
    if (Test-Path $cc) { Copy-Item -Recurse -LiteralPath $cc -Destination (Join-Path $files "steam\controller_config") }
}

# ---- live state ----
$steamKeys = if ($sources["steam\localconfig.vdf"] -and (Test-Path $sources["steam\localconfig.vdf"])) {
    Select-String -LiteralPath $sources["steam\localconfig.vdf"] -Pattern 'SteamController_' | ForEach-Object { $_.Line.Trim() } }
$steamKeys | Set-Content (Join-Path $state "steam_controller_settings.txt")

$hh = "C:\Program Files\Nefarius Software Solutions\HidHide\x64\HidHideCLI.exe"
if (Test-Path $hh) {
    # HidHideCLI can block on the driver handle; give each query 10 s.
    $out = foreach ($arg in "--cloak-state", "--dev-list", "--app-list") {
        "== HidHideCLI $arg =="
        $tmp = [IO.Path]::GetTempFileName()
        $p = Start-Process -FilePath $hh -ArgumentList $arg -NoNewWindow -PassThru -RedirectStandardOutput $tmp
        if ($p.WaitForExit(10000)) { Get-Content $tmp } else { $p.Kill(); "(timed out)" }
        Remove-Item $tmp -ErrorAction SilentlyContinue
    }
    $out | Set-Content (Join-Path $state "hidhide.txt")
}
$envKey = Get-Item "HKCU:\Environment"
$envKey.GetValueNames() | Where-Object { $_ -like "SDL_*" } | Sort-Object | ForEach-Object { "$_=$($envKey.GetValue($_))" } |
    Set-Content (Join-Path $state "sdl_env_vars.txt")
Get-ItemProperty "HKCU:\Software\Microsoft\Windows\CurrentVersion\Run" | Select-Object WiinUPro |
    Format-List | Out-String | Set-Content (Join-Path $state "run_key.txt")
Get-NetAdapterAdvancedProperty -Name "Wi-Fi" -ErrorAction SilentlyContinue | Select-Object DisplayName, DisplayValue |
    Format-Table -AutoSize | Out-String -Width 200 | Set-Content (Join-Path $state "wifi_advanced.txt")
Get-ScheduledTask -TaskName "Apollo*" -ErrorAction SilentlyContinue | Select-Object TaskName, State |
    Format-Table -AutoSize | Out-String | Set-Content (Join-Path $state "scheduled_tasks.txt")
Get-PnpDevice -PresentOnly -ErrorAction SilentlyContinue |
    Where-Object { $_.InstanceId -match '057E|ScpVBus|XINPUT|VID_045E&PID_028E' } |
    Select-Object Status, Class, FriendlyName, InstanceId | Format-Table -AutoSize | Out-String -Width 300 |
    Set-Content (Join-Path $state "devices.txt")
Get-Service Ds3Service, HidHide -ErrorAction SilentlyContinue | Select-Object Name, Status, StartType |
    Format-Table -AutoSize | Out-String | Set-Content (Join-Path $state "services.txt")
Get-Process WiinUPro, steam, sunshine -ErrorAction SilentlyContinue | Select-Object Name, Id, Path |
    Format-Table -AutoSize | Out-String -Width 300 | Set-Content (Join-Path $state "processes.txt")

# ---- manifest ----
$manifest = @("Snapshot: v$Version  $Name", "Captured: $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss zzz')", "Host: $env:COMPUTERNAME", "")
Get-ChildItem -Recurse -File $dest | Where-Object Name -ne "MANIFEST.txt" | Sort-Object FullName | ForEach-Object {
    $manifest += "{0}  {1}" -f (Get-FileHash -Algorithm SHA256 $_.FullName).Hash.ToLower(), $_.FullName.Substring($dest.Length + 1)
}
$manifest | Set-Content (Join-Path $dest "MANIFEST.txt")
Write-Output "SNAPSHOT_OK $dest"
