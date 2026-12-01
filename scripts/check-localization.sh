#!/bin/bash
# Launches a packaged app with -AppleLanguages "(de)" and "(en)" and checks that its UI strings, its copyright
# line and EasyKit's language come out in that language, from the bundle's own tables.
# Usage: scripts/check-localization.sh [build/EasyDisplaySwitcher.app]
set -uo pipefail
cd "$(dirname "$0")/.."
app=${1:-build/EasyDisplaySwitcher.app}
binary="$app/Contents/MacOS/EasyDisplaySwitcher"
[[ -x "$binary" ]] || { echo "no app at $app (run ./build.sh first)"; exit 1; }
failures=0
for lang in de en; do
  # At most 15 s: an app without --localization would start its menu bar UI and keep running.
  out=$(perl -e 'alarm shift; exec @ARGV' 15 "$binary" --localization -AppleLanguages "($lang)" 2>&1)
  status=$?
  # The rows alone don't count: the app must also exit cleanly.
  if ((status != 0)); then echo "$lang: the app exited with status $status"; failures=$((failures + 1)); continue; fi
  python3 - "$lang" "$app" "$out" <<'PY' || failures=$((failures + 1))
import json, subprocess, sys
lang, app, out = sys.argv[1:]
def table(name, language=lang):
    path = f"{app}/Contents/Resources/{language}.lproj/{name}.strings"
    return json.loads(subprocess.check_output(["plutil", "-convert", "json", "-o", "-", path]))
strings, info = table("Localizable"), table("InfoPlist")
got = dict(line.split("\t", 1) for line in out.splitlines() if "\t" in line)
want = {"language": lang, "easykit": lang, "copyright": info["NSHumanReadableCopyright"]}
# Every sample must be in the table: a missing one is a failure, not a skipped check.
missing = [key for key in ["Back to Mac", "Add preset", "Dismiss", "Check for Updates…", "Space"] if key not in strings]
for key in missing: print(f"{lang}: {key!r} is missing from {lang}.lproj/Localizable.strings")
if missing: sys.exit(1)
for key in ["Back to Mac", "Add preset", "Dismiss", "Check for Updates…"]: want[key] = strings[key]
# A recorded shortcut is saved as "⌃Space" and shown with the key name in the app's language.
want["⌃Space"] = "⌃" + strings["Space"]
bad = [f"{key}: got {got.get(key)!r}, want {value!r}" for key, value in want.items() if got.get(key) != value]
# The expected text comes from the bundle's own tables: an English table packaged as German would match itself.
# German must differ from English for every sample (none of them is the same word in both languages).
if lang != "en":
    english = {"copyright": table("InfoPlist", "en")["NSHumanReadableCopyright"]}
    english_strings = table("Localizable", "en")
    for key in ["Back to Mac", "Add preset", "Dismiss", "Check for Updates…"]: english[key] = english_strings.get(key, key)
    english["⌃Space"] = "⌃" + english_strings.get("Space", "Space")
    bad += [f"{key}: {value!r} is the English text" for key, value in english.items() if want.get(key) == value]
for line in bad: print(f"{lang}: {line}")
print(f"{lang}: " + ("ok" if not bad else "wrong language") + f" ({len(want)} checks)")
sys.exit(1 if bad else 0)
PY
done
exit $((failures > 0))
