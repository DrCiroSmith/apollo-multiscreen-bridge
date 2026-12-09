# Apollo Multi-Screen Bridge - Dynamic Bootstrap & Config Generator
[CmdletBinding()]
param(
    [string]$ProfilesPath = "",
    [switch]$ForceRebuild = $false
)

$ErrorActionPreference = "Stop"

if (-not $ProfilesPath) {
    $ProfilesPath = Join-Path $PSScriptRoot "..\config\profiles.json"
}

if (-not (Test-Path $ProfilesPath)) {
    $samplePath = Join-Path $PSScriptRoot "..\config\profiles.sample.json"
    if (Test-Path $samplePath) {
        Write-Host "Profiles config not found. Generating from sample: $samplePath" -ForegroundColor Yellow
        Copy-Item $samplePath $ProfilesPath -Force
    } else {
        Write-Error "Cannot locate profiles.json or profiles.sample.json."
        exit 1
    }
}

$rawJson = Get-Content $ProfilesPath -Raw | ConvertFrom-Json
$sunshineDir = $rawJson.general.sunshine_dir

if (-not (Test-Path $sunshineDir)) {
    Write-Error "Sunshine/Apollo base directory not found at $sunshineDir. Please update profiles.json."
    exit 1
}

Write-Host "==========================================================" -ForegroundColor Cyan
Write-Host "       APOLLO MULTI-SCREEN BRIDGE: BOOTSTRAP ENGINE        " -ForegroundColor White
Write-Host "==========================================================" -ForegroundColor Cyan

$usedPorts = @{}
$usedGuids = @{}

foreach ($prof in $rawJson.profiles) {
    Write-Host "`n>>> Processing Profile: $($prof.name) [$($prof.id)]" -ForegroundColor Green
    
    $targetDir = Join-Path $sunshineDir $prof.config_dir
    if (-not (Test-Path $targetDir)) {
        New-Item -ItemType Directory -Path $targetDir -Force | Out-Null
        Write-Host "  [+] Created directory: $targetDir"
    }

    # Port collision check
    if ($usedPorts.ContainsKey($prof.port_base)) {
        Write-Error "Port collision! Port $($prof.port_base) is already assigned to profile $($usedPorts[$prof.port_base])."
        exit 1
    }
    $usedPorts[$prof.port_base] = $prof.id

    # 1. State File & UniqueID Generation
    $statePath = Join-Path $targetDir "sunshine_state.json"
    $stateData = $null
    
    if (Test-Path $statePath) {
        try {
            $stateData = Get-Content $statePath -Raw | ConvertFrom-Json
        } catch {
            Write-Warning "Existing state file invalid. Re-initializing: $statePath"
        }
    }

    if (-not $stateData -or $ForceRebuild -or (-not $stateData.root.uniqueid)) {
        $guid = [guid]::NewGuid().ToString().ToUpper()
        while ($usedGuids.ContainsKey($guid)) {
            $guid = [guid]::NewGuid().ToString().ToUpper()
        }
        $usedGuids[$guid] = $prof.id

        # Inherit WebUI credentials dynamically from base config2 if present
        $baseStatePath = Join-Path $sunshineDir "config2\sunshine_state.json"
        $baseUsername = "admin"
        $basePassword = ""
        $baseSalt = ""
        if (Test-Path $baseStatePath) {
            try {
                $baseJson = Get-Content $baseStatePath -Raw | ConvertFrom-Json
                if ($baseJson.username) { $baseUsername = $baseJson.username }
                if ($baseJson.password) { $basePassword = $baseJson.password }
                if ($baseJson.salt) { $baseSalt = $baseJson.salt }
            } catch {}
        }

        $stateData = [PSCustomObject]@{
            username = $baseUsername
            password = $basePassword
            salt     = $baseSalt
            root     = [PSCustomObject]@{
                uniqueid      = $guid
                named_devices = @()
            }
        }
        Write-Host "  [+] Generated new Machine UniqueID: $guid"
    } else {
        $guid = $stateData.root.uniqueid
        $usedGuids[$guid] = $prof.id
        Write-Host "  [=] Retaining existing Machine UniqueID: $guid"
    }

    # Ensure named_devices JSON booleans and integers are strictly typed
    $stateJson = $stateData | ConvertTo-Json -Depth 10
    Set-Content -Path $statePath -Value $stateJson -Encoding utf8

    # 2. Base Apps & Credentials Setup
    $appsPath = Join-Path $targetDir "apps.json"
    if (-not (Test-Path $appsPath)) {
        $defaultAppsPath = Join-Path $sunshineDir "config2\apps.json"
        if (Test-Path $defaultAppsPath) {
            Copy-Item $defaultAppsPath $appsPath -Force
        } else {
            @{ env = @{}; apps = @(@{ name = "Desktop"; output = ""; cmd = "" }) } | ConvertTo-Json | Set-Content $appsPath -Encoding utf8
        }
        Write-Host "  [+] Initialized apps list: $appsPath"
    }

    # 3. Generate sunshine.conf (only if missing or explicitly forced)
    $confPath = Join-Path $targetDir "sunshine.conf"
    if (-not (Test-Path $confPath) -or $ForceRebuild) {
        $adapterName = if ($rawJson.general.adapter_name) { $rawJson.general.adapter_name } else { "NVIDIA GeForce RTX 5080 Laptop GPU" }
        $encoderType = if ($rawJson.general.encoder) { $rawJson.general.encoder } else { "nvenc" }
        $fecLines = if ($prof.id -match "xiaomi|wired|roam") { @("fec_percentage = 20") } else { @() }
        $lines = @(
            "adapter_name = $adapterName",
            "always_use_virtual_display = enabled",
            "capture = wgc",
            "dd_configuration_option = ensure_active",
            "dd_config_revert_delay = 5",
            "dd_config_revert_on_disconnect = enabled",
            "dd_manual_refresh_rate = $($prof.display.refresh_rate)",
            "dd_manual_resolution = $($prof.display.resolution)",
            "dd_refresh_rate_option = manual",
            "dd_resolution_option = manual",
            "encoder = $encoderType"
        ) + $fecLines + @(
            "file_apps = $appsPath",
            "file_state = $statePath",
            "framerate_limit = 0",
            "hide_tray_controls = disabled",
            "log_path = $(Join-Path $targetDir 'sunshine.log')",
            "min_fps_factor = 1",
            "minimum_fps_target = 0",
            "nvenc_preset = 1",
            "output_name = $($prof.display.output_name)",
            "port = $($prof.port_base)",
            'server_cmd = [{"cmd":"bubbles.scr","elevated":false,"name":"Bubbles"}]',
            "stream_audio = disabled",
            "sunshine_name = $($prof.name)",
            "tray = enabled",
            "upnp = disabled"
        )
        [System.IO.File]::WriteAllLines($confPath, $lines, [System.Text.UTF8Encoding]::new($false))
        Write-Host "  [+] Config written: $confPath"
    } else {
        Write-Host "  [=] Retaining existing config: $confPath"
    }

    # 4. Firewall Automation - Enforce Wired-Only Isolation when enabled
    $ruleNameAllow = "Apollo $($prof.name) Allow"
    $ruleNameBlock = "Block $($prof.name) WiredOnly"
    Remove-NetFirewallRule -DisplayName "$ruleNameAllow*" -ErrorAction SilentlyContinue
    Remove-NetFirewallRule -DisplayName "$ruleNameBlock*" -ErrorAction SilentlyContinue
    Remove-NetFirewallRule -DisplayName "Block $($prof.name)*" -ErrorAction SilentlyContinue

    $pBase = $prof.port_base
    $tcpPorts = @("$($pBase - 5)", "$pBase", "$($pBase + 1)", "$($pBase + 21)")
    $udpPorts = @("$($pBase + 9)-$($pBase + 13)", "$($pBase + 21)")

    if ($prof.network.enforce_wired_only -eq $true -and $prof.network.interface_alias) {
        $wiredAlias = $prof.network.interface_alias
        New-NetFirewallRule -DisplayName "$ruleNameAllow TCP ($wiredAlias)" -Direction Inbound -Action Allow -Protocol TCP -LocalPort $tcpPorts -InterfaceAlias $wiredAlias -Profile Any | Out-Null
        New-NetFirewallRule -DisplayName "$ruleNameAllow UDP ($wiredAlias)" -Direction Inbound -Action Allow -Protocol UDP -LocalPort $udpPorts -InterfaceAlias $wiredAlias -Profile Any | Out-Null
        New-NetFirewallRule -DisplayName "$ruleNameAllow Outbound TCP ($wiredAlias)" -Direction Outbound -Action Allow -Protocol TCP -LocalPort $tcpPorts -InterfaceAlias $wiredAlias -Profile Any | Out-Null
        New-NetFirewallRule -DisplayName "$ruleNameAllow Outbound UDP ($wiredAlias)" -Direction Outbound -Action Allow -Protocol UDP -LocalPort $udpPorts -InterfaceAlias $wiredAlias -Profile Any | Out-Null

        $blockIfs = if ($prof.network.block_on_interfaces -and $prof.network.block_on_interfaces.Count -gt 0) { $prof.network.block_on_interfaces } else { @("Wi-Fi", "Tailscale") }
        foreach ($bIf in $blockIfs) {
            foreach ($dir in @("Inbound", "Outbound")) {
                New-NetFirewallRule -DisplayName "$ruleNameBlock $dir TCP on $bIf" -Direction $dir -Action Block -Protocol TCP -LocalPort $tcpPorts -InterfaceAlias $bIf -Profile Any | Out-Null
                New-NetFirewallRule -DisplayName "$ruleNameBlock $dir UDP on $bIf" -Direction $dir -Action Block -Protocol UDP -LocalPort $udpPorts -InterfaceAlias $bIf -Profile Any | Out-Null
            }
        }
        Write-Host "  [+] Firewall enforced: Wired-Only Allow on '$wiredAlias' + Block Inbound/Outbound on ($($blockIfs -join ', ')) [$pBase]" -ForegroundColor Cyan
    } else {
        New-NetFirewallRule -DisplayName "$ruleNameAllow TCP" -Direction Inbound -Action Allow -Protocol TCP -LocalPort $tcpPorts -Profile Any | Out-Null
        New-NetFirewallRule -DisplayName "$ruleNameAllow UDP" -Direction Inbound -Action Allow -Protocol UDP -LocalPort $udpPorts -Profile Any | Out-Null
        Write-Host "  [+] Firewall enforced: Universal Inbound Allow ($pBase) on Profile Any" -ForegroundColor Cyan
    }
}

Write-Host "`n[SUCCESS] Bootstrap complete. All instances synthesized with distinct UniqueIDs." -ForegroundColor Green
