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

## Tickets (tix)
Work is tracked in tix. Your ticket id is in your prompt.
- Start: `tix claim <id>`. Never work on a ticket you have not claimed.
- Plan gate: if `tix claim` says so, post your plan (Markdown checklist) with `tix plan <id> -f plan.md` before editing code and wait for approval (`tix plan <id> --wait` keeps waiting).
- Stuck on a question for Philipp: `tix status <id> "needs input" -m "<question>"`, then stop.
- Questions or information for Philipp go through `tix ask <id> "<question>"` (it waits for his answer; `--fyi` when none is needed), never only in the chat. For a decision between options add `--choice key:Label` per option and `--default key --timeout 3m`, so you never stall. When it says Philipp is in quiet hours, use a default or `--fyi` and keep going. Use "needs input" only when you cannot go on at all.
- Scope: finish the job properly. Fix the bugs and gaps you find in the code your ticket touches, and make nearby improvements that clearly help the product, as long as together they add less than about 30 minutes or 20% to the diff; list them in the PR under "Also fixed".
- Bug in another area, or bigger than that: `tix bug <id> "<short title>" -b "<what, where>"`.
- Idea you did not do: `tix suggest "<short title>" -b "<details>"`. Do not create tickets otherwise.
- Bugs and suggestions: keep the title short (one line, at most 80 characters) and put the details in the body (`-b`, or after a newline in the text).
- Acceptance criteria: before `tix done`, tick each one you met with `tix check <id> <n> -m "<evidence>"` (`tix check <id>` lists them).
- Finished: push, open a PR, `tix done <id> --pr <url>`. If it prints review findings, fix them, push, answer each blocking finding by its number (`tix respond <id> <n> fixed -m "<commit, evidence>"`, or `disputed -m "<reason, evidence>"`, or `asked <inbox-id>` after a `tix ask` about it), and run `tix done` again.
- Handoff: add `--handoff "## Done … ## Left … ## Gotchas … ## Commands that worked …"` to `tix done` or `tix release` (or run `tix handoff <id> -f <file>`), so the next run starts where you stopped.
- Philipp may message you from the dashboard: it arrives on your next `tix` call (on stderr, `Philipp (message): …`). Run `tix answers` at milestones (after planning, before a big refactor, before `tix done`) to pick up his answers and messages, and follow them.
- Other live runs in this project: `tix peers` (tickets, branches, areas they touch). Avoid duplicate work and edits to the same files.
- Durable project knowledge future agents need (general, not about this ticket): propose it with `tix note --project <K> "<note>"`.
- Cloud runs only: at each milestone `tix progress <id> "<one line, e.g. 3/5 tests pass>"`; before finishing, `tix usage <id> --in <n> --out <n>`.
