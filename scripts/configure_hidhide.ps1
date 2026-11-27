# Hide every Nintendo Wii U Pro (057E:0330) HID instance from all apps except WiinUPro.
# Prevents Steam Big Picture from taking over the controller when it has focus.
$cli = Get-ChildItem 'C:\Program Files\Nefarius Software Solutions\HidHide' -Recurse -Filter HidHideCLI.exe | Select-Object -First 1 -ExpandProperty FullName
$log = 'C:\ApolloProject\configure_hidhide.log'
"=== $(Get-Date) CLI=$cli" | Out-File $log -Encoding utf8
& $cli --app-reg "C:\Program Files\WiinUPro\WiinUPro.exe" 2>&1 | Out-File $log -Append -Encoding utf8
foreach ($d in (Get-PnpDevice -EA SilentlyContinue | Where-Object { $_.InstanceId -match '^HID\\.*057E.*0330' })) {
    & $cli --dev-hide $d.InstanceId 2>&1 | Out-File $log -Append -Encoding utf8
    "hid: $($d.InstanceId) present=$($d.Present)" | Out-File $log -Append -Encoding utf8
}
& $cli --cloak-on 2>&1 | Out-File $log -Append -Encoding utf8
"--- app-list" | Out-File $log -Append -Encoding utf8; & $cli --app-list 2>&1 | Out-File $log -Append -Encoding utf8
"--- dev-list" | Out-File $log -Append -Encoding utf8; & $cli --dev-list 2>&1 | Out-File $log -Append -Encoding utf8
"--- cloak-state" | Out-File $log -Append -Encoding utf8; & $cli --cloak-state 2>&1 | Out-File $log -Append -Encoding utf8
