# Controller baseline v1.0: "baseline wiiupro joystick cursor config"

Captured 2026-11-26 22:18 EST, right after a working session: the Wii U Pro controller
played Subnautica 2 (Steam AppID 1962700) from 19:22 to 22:14 with full input.

## Stack at this baseline

| Layer | State |
| :--- | :--- |
| Controller | Wii U Pro (RVL-CNT-01-UC), Bluetooth HID VID 057E PID 0330 |
| Translator | WiinUPro, profile `ProController_profile.wup` (original mapping), virtual Xbox 360 pad on ScpVBus slot 0 |
| HidHide | Cloak on; the 057E/0330 HID instance hidden; only WiinUPro.exe (and HidHideCLI) whitelisted |
| Steam | Xbox support on; Switch support and Generic gamepad support off; game template `controller_xbox360_gamepad_joystick.vdf` |
| Watcher | `scripts/apollo_display_watcher.ps1`: Home via XInputGetStateEx, 3 s stable-link debounce before resync, mode 0x12 rewritten only on genuine 0x30 reports, raw-vs-XInput freeze detector, HidHide auto-apply on new HID instances, focus Big Picture on input |
| Wi-Fi | Throughput Booster disabled (Bluetooth coexistence) |
| Services | Ds3Service stopped (Manual) |
| Env | `SDL_*` user variables in `state/sdl_env_vars.txt` (most were experiments with no measured effect) |

## Files

- `wiinupro/`: WiinUPro `prefs.config`, per-device `.pref` files, profile `.wup`
- `state/`: live system state at capture time

The full local snapshot (including Steam `localconfig.vdf` and per-game controller configs,
which stay out of git) lives at `C:\ApolloProject\baselines\v1.0_baseline-wiiupro-joystick-cursor-config\`
with a SHA-256 `MANIFEST.txt`.

## Restore

1. Run `ApolloStopBridge`, close WiinUPro.
2. Copy `wiinupro/*.pref` and `prefs.config` to `%APPDATA%\WiinUPro\`, the `.wup` to `Documents\`.
3. Copy the four scripts from the snapshot `files\apollo\` to `C:\ApolloProject\`.
4. Run `ApolloWorkstationBridge` (relaunches watcher and WiinUPro).

New versions: `scripts/snapshot_controller_baseline.ps1 -Version <x.y> -Name "<name>"`.
