# Changelog

All notable changes to EasyDisplaySwitcher are listed here. Versions follow [Semantic Versioning](https://semver.org).

## Unreleased

- LG monitors that ignore the standard input command can switch with LG's alternate one (VCP 0xF4): pick it as the switching method in Settings → Displays. Contributed by Marcel Gongora.

## 1.1.0

- Coalesced display discovery and config writes, hardened DDC/CI and Settings bindings, and eliminated runtime crash hazards.
- Updated `EasyKit` to 1.0.1 for lower idle CPU, smaller memory footprint, and deferred updater startup.

## 1.0.0

First public release, free and open source under the GPL-3.0.

- Switch monitor inputs from the menu bar over DDC/CI, including Gigabyte monitors that need their vendor command.
- Presets switch several displays at once and can have a global shortcut. The first launch creates "Back to Mac" (⌃⌥⌘M).
- The panel says why a display can't be controlled: no external display, a DisplayLink adapter or dock in between, DDC/CI turned off, or a monitor that ignored the switch.
- Identical monitors are told apart by port.
- Shortcuts that another preset already uses, or that macOS refuses, are flagged.
- A monitor that doesn't answer is given up on after one I2C timeout instead of being retried.
- German and English.
- New name and bundle ID (`de.sakros.EasyDisplaySwitcher`). Settings from Display Switcher move over on first launch. Turn on Launch at login again.
- Updates through Sparkle (Check for Updates… and an automatic-check setting); signed with Developer ID and notarized.
- About window, and Copy Diagnostics for bug reports (copied to the clipboard, never sent). Right-click the menu bar icon for About, updates, diagnostics and Quit.
