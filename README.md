# EasyDisplaySwitcher

A menu bar app for Apple Silicon Macs that switches monitor inputs over DDC/CI (VCP `0x60`),
so you don't have to use the monitor's on-screen menu.

- Click the menu bar icon to choose any input of any connected display.
- **Presets** switch several displays at once and can have a global hotkey
  (default: “Back to Mac”, ⌃⌥⌘M).
- In Settings → Displays you can rename inputs (“Windows PC”, “Switch 2”), hide ones you don't use and add
  non-standard codes. To find an unknown code, switch the monitor with its own buttons once,
  then press **Read current input**.
- If a display can't be controlled (DDC/CI off, a DisplayLink adapter or dock in between, a monitor that ignores the
  command), the panel says so and what to try.
- English and German.

## Requirements

An Apple Silicon Mac with macOS 15 or later. No special permission is needed: DDC/CI goes through IOKit and the
shortcuts use Carbon hotkeys, so the app never asks for Accessibility access.

## Privacy

No telemetry. The only network traffic is the update check: Sparkle fetches the appcast from github.com
(`github.com/S4kr0s/EasyDisplaySwitcher/releases`), and downloads an update from github.com and
release-assets.githubusercontent.com, with system profiling off. Copy Diagnostics (Settings → General, or
right-click the menu bar icon) only puts a report on the clipboard; nothing is sent. The About window's links
(sakros.de and the GitHub page) open in your browser only when you click them.

## Build

```sh
./build.sh            # builds build/EasyDisplaySwitcher.app
./build.sh --install  # installs and launches /Applications/EasyDisplaySwitcher.app
./build.sh --release  # Developer ID, hardened runtime, notarized zip and appcast in dist/
swift test            # unit tests
```

`EasyDisplaySwitcher --diagnose` (the binary inside the app) prints the displays and what they answer over DDC/CI,
for bug reports. It switches nothing.

Config is stored in `~/Library/Application Support/EasyDisplaySwitcher/config.json`. On the first launch after upgrading, the app imports legacy preferences and moves the old configuration folder if the new folder does not already exist.

## Notes

- A monitor that says it doesn’t report its input may have DDC/CI turned off: enable DDC/CI in its OSD.
- **Gigabyte monitors ignore the standard input command (VCP `0x60`)** even though they report it. They switch with
  Gigabyte's vendor command instead: VCP `0xE0`, sub-code `0x2D`, value 0 HDMI 1 / 1 HDMI 2 / 2 DP / 3 USB-C
  (from [ayufan-research/gigabyte-m32u-ddcctl](https://github.com/ayufan-research/gigabyte-m32u-ddcctl)).
  The app detects this automatically for `GBT` displays. It works even while the monitor shows another input.
- Some monitors accept DDC/CI commands but never answer reads (e.g. Philips 279M1RV over DisplayPort). The panel shows
  a warning and keeps input commands available. USB-C → HDMI converters often
  block DDC/CI entirely; prefer USB-C → DisplayPort.
- Standard codes: DP1 `0x0F`, DP2 `0x10`, HDMI1 `0x11`, HDMI2 `0x12`, USB-C `0x1B` (vendors vary).
- Uses the private `IOAVService` I2C API (same as MonitorControl / m1ddc).

## License

GPL-3.0, see [LICENSE](LICENSE). Third-party licenses are in [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).
