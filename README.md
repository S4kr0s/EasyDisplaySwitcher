![EasyDisplaySwitcher](docs/images/banner.jpg)

# EasyDisplaySwitcher

Switch your external monitors' inputs from the menu bar or with a global keyboard shortcut.

If you share your desk monitors between a Mac and a PC or a console, reaching behind the screen to
click through its on-screen menu gets old fast. EasyDisplaySwitcher sits in the menu bar and sends
DDC/CI input commands straight to your external displays, so one click or one shortcut brings
everything back to your Mac.

![EasyDisplaySwitcher's menu bar panel with two monitors, their named inputs, and presets with shortcuts](docs/images/1-panel.jpg)

## Features

- **Switch from the menu bar**: click the icon and pick an input for each external monitor.
- **Name your inputs**: label them after what's plugged in ("Mac mini", "Windows 11", "Nintendo
  Switch 2") and hide ports you never use.
- **Presets with global shortcuts**: switch several monitors at once with one click or one shortcut.
  The first launch creates a **Back to Mac** preset on ⌃⌥⌘M.
- **Gigabyte support**: Gigabyte (`GBT`) monitors are detected and switched with their vendor
  command, even while they show another input.
- **Find unusual input codes**: add hex codes yourself, or click **Read current input** and let the
  monitor tell you.
- **Clear status**: tells you when a monitor doesn't report its input, refuses DDC/CI, or sits behind
  a dock or adapter that blocks it.

![Settings → Displays for a Gigabyte monitor using the Gigabyte vendor command, with renamed inputs](docs/images/2-displays.jpg)
*Rename displays and inputs, hide unused ports, and see how each monitor is switched.*

![Settings → Presets and shortcuts with presets for several monitors and their global shortcuts](docs/images/3-presets.jpg)
*Group monitors into presets and give each one a global shortcut.*

![Settings → Displays for a Philips monitor using standard DDC/CI, with input codes and Read current input](docs/images/4-inputs.jpg)
*Add hex codes, or use **Read current input** to find out what your monitor reports.*

## Download & install

1. Download `EasyDisplaySwitcher-<version>.zip` from the [latest release](https://github.com/S4kr0s/EasyDisplaySwitcher/releases/latest).
2. Unzip it, move **EasyDisplaySwitcher.app** to `/Applications` and open it. It is signed with an
   Apple Developer ID and notarized, so macOS opens it without warnings.
3. **First launch:** no permission prompts. DDC/CI runs over IOKit and the shortcuts use Carbon
   (`RegisterEventHotKey`), so it never asks for Accessibility. EasyDisplaySwitcher appears in the
   menu bar and creates the **Back to Mac** preset (⌃⌥⌘M) from the inputs your monitors report right
   now. To start it at login, turn on **Launch at login** in **Settings → General**.

### Requirements

- macOS 15 Sequoia or later, Apple Silicon (it uses the Apple Silicon DDC/CI path)
- **Supported hardware:** external monitors that switch inputs over DDC/CI, plus Gigabyte monitors
  through their vendor command
- English and German

### Updates

EasyDisplaySwitcher updates itself with [Sparkle](https://sparkle-project.org). On the second launch
it asks once whether to check for updates automatically. You can check by hand with the update button
in the panel header (shown when an update is available), **Check for Updates…** in the right-click
menu of the menu bar icon, or **Settings → General**, where automatic checks can be turned off.

### Uninstall

Turn off **Launch at login** in **Settings → General**, quit EasyDisplaySwitcher and move it to the Trash.
To remove your inputs, presets and shortcuts too, delete
`~/Library/Application Support/EasyDisplaySwitcher`.

## Privacy

EasyDisplaySwitcher has no accounts, analytics or telemetry. It talks to your monitors over the
display cable, and stores its settings in
`~/Library/Application Support/EasyDisplaySwitcher/config.json`.

It contacts only these servers:

| Server | When | Why |
| --- | --- | --- |
| `github.com` | Update check (can be turned off) | Reads `appcast.xml` from the latest release |
| `release-assets.githubusercontent.com` | When you install an update | Downloads the update |

Update checks send no system profile or identifier. Builds from source have no update feed and make
no network connections. **Copy Diagnostics** only puts a summary on your clipboard, without display
serial numbers.

## FAQ

### The panel says "This monitor doesn't report its input".

First make sure **DDC/CI** is on in the monitor's on-screen menu. Some monitors (for example the
Philips 279M1RV over DisplayPort) accept switch commands but never answer read requests. EasyDisplaySwitcher
shows the warning and keeps the input buttons, so you can still switch.

### My monitor doesn't show up at all.

Built-in displays can't switch inputs. AirPlay, Sidecar, DisplayLink adapters, many Thunderbolt/USB-C
docks and many USB-C → HDMI adapters block DDC/CI. Connect the monitor directly over USB-C,
DisplayPort or the Mac's HDMI port; with an adapter, USB-C → DisplayPort works more often than
USB-C → HDMI.

### It switches to the wrong input, or an input is missing.

The standard MCCS codes are DisplayPort 1 `0x0F`, DisplayPort 2 `0x10`, HDMI 1 `0x11`, HDMI 2 `0x12`,
HDMI 3 `0x13` and USB-C `0x1B`, but vendors differ. To find a code, switch the monitor to that input
with its own buttons once, then click **Read current input** in **Settings → Displays**. If the monitor
answers, the code is added.

### How do Gigabyte monitors work?

They ignore the standard input command (VCP `0x60`) even though they report it. EasyDisplaySwitcher
recognises `GBT` displays and uses Gigabyte's vendor command instead (VCP `0xE0`, sub-code `0x2D`:
`0` HDMI 1, `1` HDMI 2, `2` DisplayPort, `3` USB-C).

### My LG monitor doesn't switch.

Many newer LG monitors ignore VCP `0x60` and switch only on LG's command (VCP `0xF4` from source address
`0x50`, like m1ddc's `input-alt`). Pick **LG alternate (VCP 0xF4)** as the **Switching method** in
**Settings → Displays**. These monitors can't report their input, so the menu can't show which one is active.

### A preset shortcut doesn't work.

EasyDisplaySwitcher warns when two presets share a shortcut or macOS reserves it. Carbon doesn't
report clashes with other apps' shortcuts, so if another app already uses the keys, pick another
combination.

### My monitor still doesn't switch.

Monitor firmware varies a lot, and some displays ignore DDC/CI input commands completely.
[Open an issue](https://github.com/S4kr0s/EasyDisplaySwitcher/issues) with the model, how it's
connected and the output of **Copy Diagnostics** (in **Settings → General** or the right-click menu).

## Build from source

You need Xcode 26 or later (Swift 6).

```sh
./build.sh                         # builds build/EasyDisplaySwitcher.app
./build.sh --install               # installs and opens /Applications/EasyDisplaySwitcher.app
./build.sh --release               # Developer ID build: notarized zip and appcast in dist/
./build.sh --release --no-notarize # the same, signed only
swift test                         # unit tests
scripts/test-release-scripts.sh    # release script tests
```

For bug reports, the app binary has a `--diagnose` mode. It prints the displays it finds, their DDC/CI
replies and a shortcut check, without switching anything:

```sh
/Applications/EasyDisplaySwitcher.app/Contents/MacOS/EasyDisplaySwitcher --diagnose
```

Under the hood it talks to displays through the private `IOAVService` I2C API, the same approach
MonitorControl and m1ddc use.

## Contributing

Bug reports, ideas and pull requests are welcome. Open an
[issue](https://github.com/S4kr0s/EasyDisplaySwitcher/issues) or read [CONTRIBUTING.md](CONTRIBUTING.md)
first. For security issues see [SECURITY.md](SECURITY.md).
Got a monitor that works, or doesn't? An issue with the model and the `--diagnose` output helps
everyone with the same screen.

## Credits & license

Made by **Sakros** ([sakros.de](https://sakros.de)).
The Gigabyte vendor command is documented by
[ayufan-research/gigabyte-m32u-ddcctl](https://github.com/ayufan-research/gigabyte-m32u-ddcctl).
Built with [EasyKit](https://github.com/S4kr0s/EasyKit) and [Sparkle](https://sparkle-project.org); see
[THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).

<!-- Support: add GitHub Sponsors and Ko-fi links here once they exist. -->

Licensed under the [GNU General Public License v3.0](LICENSE).

---

Part of the **Easy apps** by Sakros:
[EasyMove](https://github.com/S4kr0s/EasyMove) · [EasyVolume](https://github.com/S4kr0s/EasyVolume) · [EasyDisplaySwitcher](https://github.com/S4kr0s/EasyDisplaySwitcher) · [EasyVirtualAudio](https://github.com/S4kr0s/EasyVirtualAudio) · [EasyMacDSP](https://github.com/S4kr0s/EasyMacDSP) · [EasyUnquarantine](https://github.com/S4kr0s/EasyUnquarantine) · [EasyLauncher](https://github.com/S4kr0s/EasyLauncher) · [EasyKit](https://github.com/S4kr0s/EasyKit)
