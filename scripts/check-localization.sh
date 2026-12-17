#!/bin/bash
# Checks packaged app UI strings, copyright, and EasyKit language in de and en.
set -uo pipefail; cd "$(dirname "$0")/.."
app=${1:-build/EasyDisplaySwitcher.app}; binary="$app/Contents/MacOS/EasyDisplaySwitcher"
[[ -x "$binary" ]] || { echo "no app at $app (run ./build.sh first)"; exit 1; }
failures=0
for lang in de en; do
  out=$(perl -e 'alarm shift; exec @ARGV' 15 "$binary" --localization -AppleLanguages "($lang)" 2>&1)
  status=$?
  if ((status != 0)); then echo "$lang: the app exited with status $status"; failures=$((failures + 1)); continue; fi
  python3 - "$lang" "$app" "$out" <<'PY' || failures=$((failures + 1))
import json, subprocess, sys
lang, app, out = sys.argv[1:]
table = lambda n, l: json.loads(subprocess.check_output(["plutil", "-convert", "json", "-o", "-", f"{app}/Contents/Resources/{l}.lproj/{n}.strings"]))
def samples(l):
    s = table("Localizable", l)
    return {**{k: s[k] for k in ["Back to Mac", "Add preset", "Dismiss", "Check for Updates…"]},
            "copyright": table("InfoPlist", l)["NSHumanReadableCopyright"], "⌃Space": "⌃" + s["Space"]}
try: expected, english = samples(lang), (samples("en") if lang != "en" else {})
except KeyError as e: sys.exit(f"{lang}: missing sample {e}")
got = dict(line.split("\t", 1) for line in out.splitlines() if "\t" in line)
want = {"language": lang, "easykit": lang, **expected}
bad = [f"{k}: got {got.get(k)!r}, want {v!r}" for k, v in want.items() if got.get(k) != v] + \
      [f"{k}: {v!r} is the English text" for k, v in english.items() if expected[k] == v]
for line in bad: print(f"{lang}: {line}")
print(f"{lang}: " + ("ok" if not bad else "wrong language") + f" ({len(want)} checks)")
sys.exit(1 if bad else 0)
PY
done
exit $((failures > 0))
