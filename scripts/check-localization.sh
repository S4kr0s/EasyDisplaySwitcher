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
def table(name, language):
    path = f"{app}/Contents/Resources/{language}.lproj/{name}.strings"
    return json.loads(subprocess.check_output(["plutil", "-convert", "json", "-o", "-", path]))
def samples(language):
    strings = table("Localizable", language)
    keys = ["Back to Mac", "Add preset", "Dismiss", "Check for Updates…"]
    values = {key: strings[key] for key in keys}
    values["copyright"] = table("InfoPlist", language)["NSHumanReadableCopyright"]
    values["⌃Space"] = "⌃" + strings["Space"]
    return values

try:
    expected = samples(lang)
    english = samples("en") if lang != "en" else {}
except KeyError as error:
    sys.exit(f"{lang}: missing sample {error}")
got = dict(line.split("\t", 1) for line in out.splitlines() if "\t" in line)
want = {"language": lang, "easykit": lang, **expected}
bad = [f"{key}: got {got.get(key)!r}, want {value!r}" for key, value in want.items() if got.get(key) != value]
# The expected text comes from the bundle's own tables: an English table packaged as German would match itself.
# German must differ from English for every sample (none of them is the same word in both languages).
bad += [f"{key}: {value!r} is the English text" for key, value in english.items() if expected[key] == value]
for line in bad: print(f"{lang}: {line}")
print(f"{lang}: " + ("ok" if not bad else "wrong language") + f" ({len(want)} checks)")
sys.exit(1 if bad else 0)
PY
done
exit $((failures > 0))
