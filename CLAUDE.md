# EasyDisplaySwitcher

SwiftPM executable (macOS 15+, Apple Silicon) that switches monitor inputs over DDC/CI; depends on EasyKit and Sparkle.

## Build and test
- `./build.sh` builds `build/EasyDisplaySwitcher.app` (Apple Development or ad hoc); `--install` copies it to /Applications.
- `./build.sh --release` needs a Developer ID identity, `SPARKLE_PUBLIC_KEY` (or `Resources/sparkle_public_key.txt`)
  and notary credentials (`NOTARY_KEY_*` or keychain profile `sakros-notary`). `--release --no-notarize` signs and
  verifies only, into `dist/unnotarized/`. See the header of build.sh.
- Version: `VERSION` (SemVer) → CFBundleShortVersionString; CFBundleVersion = `git rev-list --count HEAD`.
  `scripts/check-bundle-version.sh <app> [build]` checks both.
- `swift test` runs the unit tests (fakes for displays, hotkeys and config in `Tests/EasyDisplaySwitcherTests/Fakes.swift`).
- `scripts/check-strings.sh`: every localizable string in `Sources/DisplaySwitcher` has an entry in
  `Resources/{en,de}.lproj/Localizable.strings`. Run it after changing UI text.
- `scripts/check-localization.sh [app]`: launches the packaged app with `-AppleLanguages` de and en (`--localization`)
  and checks its strings come out in that language.
- `scripts/test-release-scripts.sh`: release helpers and `.github/workflows/release.yml` checks. Without a Developer ID
  identity in the keychain it fails; `--skip-signing` leaves the signed branch out on purpose and reports it as skipped.
- `EasyDisplaySwitcher --diagnose [--write-current]` prints displays, DDC replies and a hotkey check, then exits.
  Use it to compare a signed bundle with `.build/debug/EasyDisplaySwitcher`.

## Testing on hardware
- Hotkeys are Carbon `RegisterEventHotKey`, DDC goes over IOKit: testing needs no TCC permission. Gigabyte (`GBT`)
  monitors switch through vendor VCP 0xE0 sub 0x2D, others through VCP 0x60.
- State lives in `~/Library/Application Support/EasyDisplaySwitcher/config.json` (other bundle IDs: a folder named
  after the ID); remove it to test a first launch. Data of the old `com.philipp.DisplaySwitcher` app is migrated then.
- A tag `v<VERSION>` runs `.github/workflows/release.yml` in the protected `release` environment.

<!-- tix:agents:begin -->
tix holds this repo's tickets. Use it only when Philipp mentions tix or a ticket, or in a tix run (`TIX_RUN` or `TIX_BATCH` set, or a folder under `~/Projects/.tix-wt`); otherwise work on a branch with a PR to main. In a tix run, run `tix claim <id>`; it prints your steps. Coordinators: `tix procedure coordinator --project EDS`.
<!-- tix:agents:end -->
