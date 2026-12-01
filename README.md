![EasyDisplaySwitcher](docs/images/banner.jpg)

# EasyDisplaySwitcher

Switch your external monitor inputs from the macOS menu bar or with a global keyboard shortcut.

If you share your desk monitors between a Mac and a PC or console, reaching behind the screen to poke through an on-screen menu gets old fast. EasyDisplaySwitcher sits in your menu bar and sends DDC/CI input-switch commands directly to your external displays, so one click—or one shortcut—moves everything back to your Mac.

![EasyDisplaySwitcher menu bar panel showing two monitors with named inputs and four presets with shortcuts](docs/images/1-menu-bar.jpg)

## What it does

- **Switch any connected display from the menu bar** — click the menu bar icon to pick an input for each external monitor.
- **Rename and tidy up inputs** — label inputs after what is plugged in ("Mac mini", "Windows PC", "Switch 2") and hide ports you never use.
- **Automatic Gigabyte support** — detects Gigabyte (`GBT`) monitors and uses their vendor command automatically, even when the monitor is showing another input.

![Settings → Displays for a Gigabyte AORUS monitor using the Gigabyte vendor command with renamed inputs](docs/images/2-displays.jpg)
*Rename displays and inputs, hide unused ports, and see which switching method a monitor uses.*

- **Presets with global shortcuts** — switch several monitors at once with a single click or keyboard shortcut (starts with a default **Back to Mac** preset on `⌃⌥⌘M`).

![Settings → Presets and shortcuts showing multi-monitor presets with global hotkeys](docs/images/3-presets.jpg)
*Group multiple monitors into presets and bind each one to a global shortcut.*

- **Discover non-standard input codes** — add custom hex codes or click **Read current input** to let the monitor tell you its code.
- **Clear status feedback** — tells you when a monitor doesn't report its input, refuses DDC/CI, or sits behind a dock or adapter that blocks it.
- **English and German** — follows your macOS language settings.

![Settings → Displays for a Philips monitor using standard DDC/CI with hex input codes and Read current input](docs/images/4-inputs.jpg)
*Add custom hex codes or use **Read current input** to discover what your monitor reports.*

## Download & install

1. Download `EasyDisplaySwitcher-1.0.0.zip` from the [latest GitHub Release](https://github.com/S4kr0s/EasyDisplaySwitcher/releases/latest).
2. Unzip it and move **EasyDisplaySwitcher.app** into `/Applications`.
3. Open the app. It is signed with an Apple Developer ID and notarized, so macOS opens it without Gatekeeper warnings.

On first launch, EasyDisplaySwitcher appears in your menu bar and creates a **Back to Mac** preset (`⌃⌥⌘M`) using the inputs your connected monitors currently report. To start it automatically when you log in, open **Settings → General** and enable **Launch at login**.

**Permissions:** EasyDisplaySwitcher needs no special macOS permissions. DDC/CI runs over IOKit and global shortcuts use Carbon (`RegisterEventHotKey`), so it will never ask for Accessibility access.

## Requirements

- macOS 15 or later
- An **Apple Silicon** Mac (uses the Apple Silicon DDC/CI display path)
- An external monitor that supports DDC/CI input switching (some monitors, such as Gigabyte models, use a vendor command instead of standard DDC/CI)

## Updates

Updates are built in. EasyDisplaySwitcher checks GitHub Releases via Sparkle and offers new versions when they arrive (on the second launch Sparkle asks once whether to check automatically). You can also check manually from the update button in the panel header, via **Check for Updates…** in the right-click menu, or in **Settings → General**.

## Troubleshooting & FAQ

**The panel says "This monitor doesn't report its input"**
First, make sure **DDC/CI** is enabled in your monitor's on-screen menu (OSD). Some monitors (for example, the Philips 279M1RV over DisplayPort) accept switch commands even though they never reply to read requests. EasyDisplaySwitcher shows a warning in that case and keeps the input buttons available so you can still switch.

**My monitor doesn't show up at all**
Built-in displays can't switch inputs. AirPlay, Sidecar, DisplayLink adapters, many Thunderbolt/USB-C docks, and many USB-C → HDMI adapters block DDC/CI. Try connecting the monitor directly over USB-C, DisplayPort, or the Mac's HDMI port (if you use an adapter, prefer USB-C → DisplayPort over USB-C → HDMI).

**My monitor switches on the wrong code or an input is missing**
Standard MCCS codes are DisplayPort 1 `0x0F`, DisplayPort 2 `0x10`, HDMI 1 `0x11`, HDMI 2 `0x12`, HDMI 3 `0x13`, and USB-C `0x1B`, but vendors vary. To find an unknown code, switch the monitor to that input using its physical buttons once, then open **Settings → Displays** and click **Read current input**. If the monitor replies, the app adds the code automatically.

**How do Gigabyte monitors work?**
Gigabyte monitors ignore writes to the standard input command (VCP `0x60`) even though they report it. EasyDisplaySwitcher detects `GBT` displays automatically and switches them via Gigabyte's vendor command (VCP `0xE0`, sub-code `0x2D`: `0` HDMI 1, `1` HDMI 2, `2` DisplayPort, `3` USB-C).

**A preset shortcut doesn't trigger**
EasyDisplaySwitcher warns if two presets share a shortcut or if macOS reserves it. Because Carbon doesn't report conflicts with shortcuts registered by other apps, try a different combination if another app already claims that key.

**My monitor still doesn't switch**
Monitor firmware varies a lot—some displays ignore DDC/CI input commands altogether. If yours doesn't work, please [open an issue](https://github.com/S4kr0s/EasyDisplaySwitcher/issues) with your monitor model, how it's connected, and the output of **Copy Diagnostics** (in **Settings → General** or the right-click menu).

## Building from source

Requires Xcode / Swift 6 on an Apple Silicon Mac running macOS 15 or later.

```sh
./build.sh            # builds build/EasyDisplaySwitcher.app
./build.sh --install  # installs and launches /Applications/EasyDisplaySwitcher.app
./build.sh --release  # Developer ID, hardened runtime, notarized zip and appcast in dist/
swift test            # unit tests
```

For bug reports or debugging, you can also run the binary inside the app bundle with `--diagnose`:

```sh
/Applications/EasyDisplaySwitcher.app/Contents/MacOS/EasyDisplaySwitcher --diagnose
```

It prints the detected displays, their DDC/CI replies, and a hotkey check without switching anything.

Configuration is stored as JSON in `~/Library/Application Support/EasyDisplaySwitcher/config.json` (also reachable from **Settings → General → Show in Finder**). Under the hood, EasyDisplaySwitcher talks to displays via the private `IOAVService` I2C API (the same approach used by MonitorControl and m1ddc).

## Privacy

No telemetry, no accounts, no analytics. The only network traffic is Sparkle checking GitHub Releases (`github.com` and `release-assets.githubusercontent.com`) for updates, with system profiling turned off. **Copy Diagnostics** only puts a summary on your clipboard (without display serial numbers) and never sends anything over the network.

## Credits, support & license

Made by **Sakros** ([sakros.de](https://sakros.de)).

- Gigabyte vendor command documented by [ayufan-research/gigabyte-m32u-ddcctl](https://github.com/ayufan-research/gigabyte-m32u-ddcctl).
- Built with [EasyKit](https://github.com/S4kr0s/EasyKit) and [Sparkle](https://github.com/sparkle-project/Sparkle).

<!-- Support: add GitHub Sponsors and Ko-fi links here once they exist. -->

Licensed under the **GPL-3.0** — see [LICENSE](LICENSE). Third-party notices are in [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).

---

Part of the **Easy apps** by Sakros: [EasyMove](https://github.com/S4kr0s/EasyMove) · [EasyVolume](https://github.com/S4kr0s/EasyVolume) · [EasyDisplaySwitcher](https://github.com/S4kr0s/EasyDisplaySwitcher) · [EasyVirtualAudio](https://github.com/S4kr0s/EasyVirtualAudio) · [EasyMacDSP](https://github.com/S4kr0s/EasyMacDSP) · [EasyUnquarantine](https://github.com/S4kr0s/EasyUnquarantine) · [EasyLauncher](https://github.com/S4kr0s/EasyLauncher) · [EasyKit](https://github.com/S4kr0s/EasyKit)
