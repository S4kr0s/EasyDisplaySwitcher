#!/bin/bash
# Checks that every string the compiler marks as localizable has an English and a German entry, and that the
# .strings files have no stale keys or mismatched format specifiers.
# Usage: scripts/check-strings.sh   (--self-test checks only the format specifier parser, without a build)
set -euo pipefail
cd "$(dirname "$0")/.."
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
if [[ ${1:-} == --self-test ]]; then mkdir "$work/strings"; set -- "--self-test"; else set -- "$work/strings"
swift build --scratch-path "$work/build" -Xswiftc -emit-localized-strings \
    -Xswiftc -emit-localized-strings-path -Xswiftc "$work/strings" > "$work/build.log" 2>&1 \
    || { tail -40 "$work/build.log"; exit 1; }
fi
python3 - "$1" Resources/en.lproj/Localizable.strings Resources/de.lproj/Localizable.strings <<'PY'
import glob, json, os, re, subprocess, sys
folder, *files = sys.argv[1:]
# Only the app's own sources; EasyKit's strings live in EasyKit's bundle.
self_test = folder == "--self-test"
ours = set() if self_test else {os.path.splitext(name)[0] for name in os.listdir("Sources/DisplaySwitcher") if name.endswith(".swift")}
source = set()
for path in [] if self_test else glob.glob(f"{folder}/*.stringsdata"):
    if os.path.splitext(os.path.basename(path))[0] not in ours: continue
    for entries in json.load(open(path)).get("tables", {}).values():
        source.update(entry["key"] for entry in entries)
# Longest length modifiers first, so "%lld" is one lld and "%1$lf" is lf, not l.
spec = re.compile(r"%(?:(\d+)\$)?(lld|llu|ld|lu|lf|[@dulfsx])")
def specs(text):
    # (argument position, kind): unnumbered specifiers take positions 1, 2, … in order, so "%1$lld … %1$lld"
    # for "%lld … %lld" is caught (it would show the first value twice).
    # "%%" is a literal percent sign: drop it first, so "%%1$lld" isn't read as a specifier.
    found = spec.findall(text.replace("%%", ""))
    return sorted((int(pos) if pos else index + 1, kind) for index, (pos, kind) in enumerate(found))
# Labels the compiler doesn't extract: Text(verbatim:) and a literal joined with "+", on either side (a String,
# not a key).
# A line can opt out with "// not localized: <reason>".
# Every SwiftUI initializer and modifier whose first argument is a LocalizedStringKey title or label.
unextracted = re.compile(r'verbatim:|\b(?:Text|Label|LabeledContent|Button|Toggle|Section|Picker|Menu|Link|NavigationLink|'
                         r'TextField|SecureField|Stepper|Slider|DisclosureGroup|GroupBox|ContentUnavailableView|'
                         r'help|navigationTitle|accessibilityLabel|accessibilityHint|alert|confirmationDialog)\(\s*'
                         r'(?:"(?:[^"\\]|\\.)*"\s*\+|[\w.]+\s*\+\s*"|String\(format:)'
                         # A shown value argument (LabeledContent's value:) is a String: any literal in it is
                         # shown as written, unless it goes through String(localized:).
                         r'|\bvalue:(?![^,)\n]*String\(localized:)[^,)\n]*"')
def findings(text):
    # Over the whole file, so a label whose argument starts on the next line is caught too ("\s" spans line
    # breaks). The opt-out may sit on any line the match spans.
    lines = text.split("\n")
    found = []
    for match in unextracted.finditer(text):
        first = text.count("\n", 0, match.start())
        last = text.count("\n", 0, match.end())
        if any("// not localized" in line for line in lines[first:last + 1]): continue
        found.append((first + 1, " ".join(line.strip() for line in lines[first:last + 1])))
    return found
def unlocalized(text):
    return bool(findings(text))
# German text that is the English text: a value copied over and never translated. These words are the same in
# German; any other key needs its own German value.
same_in_german = {"Name", "Online", "Offline", "Preset", "Presets", "Preset %@", "Updates"}
def untranslated(english, german):
    return sorted(key for key, value in german.items() if key not in same_in_german and english.get(key) == value)
if self_test:
    lines = [('Text(verbatim: "New English-only help")', True), ('Text("Help " + name)', True), ('Text(name + " is offline")', True),
             ('Button(title + " (beta)") {', True),
             ('.help("Shortcut " + label)', True), ('Text("Help \\(name)")', False), ('Text(name)', False),
             ('Text(verbatim: model) // not localized: a model number', False),
             ('Text(\n    name + " is offline")', True), ('Label(\n    "Help "\n    + name, systemImage: "x")', True),
             ('Text(\n    "Help \\(name)")', False),
             ('Text(\n    name + " (beta)") // not localized: a product name', False),
             ('Text(String(format: "Display %d", count))', True), ('.help(\n    String(format: "%@ ready", name))', True),
             ('LabeledContent(name + " is offline") {', True), ('Link("Docs " + version, destination: url)', True),
             ('TextField("Name " + suffix, text: $name)', True), ('Stepper(label + " ms", value: $delay)', True),
             ('.accessibilityLabel(name + " input")', True), ('.navigationTitle("Settings " + name)', True),
             ('LabeledContent("Display \\(name)") {', False),
             ('LabeledContent("Display", value: name + " is offline")', True),
             ('LabeledContent("Display", value: name)', False),
             ('LabeledContent("Display", value: online ? "Ready" : "Disconnected")', True),
             ('LabeledContent("Display", value: online ? String(localized: "Ready") : name)', False),
             ('Slider(value: $delay, in: 0...5)', False)]
    wrong = [line for line, want in lines if unlocalized(line) != want]
    for line in wrong: print(f"self-test: {line!r} judged wrong")
    cases = [("%lld displays", "%1$lld Displays", True), ("%lld of %lld", "%1$lld von %1$lld", False),
             ("%@ on %@", "%2$@ auf %1$@", True), ("%lld", "%1$lf", False), ("%lld", "%1$ld", False),
             ("%lld displays", "%%1$lld Displays", False), ("100%% %@", "100 %% %@", True)]
    bad = [(a, b) for a, b, same in cases if (specs(a) == specs(b)) != same]
    for a, b in bad: print(f"self-test: {a!r} vs {b!r} judged wrong")
    english = {"Read current input": "Read current input", "Name": "Name", "Dismiss": "Dismiss"}
    tables = [({"Read current input": "Read current input", "Name": "Name", "Dismiss": "Ausblenden"}, ["Read current input"]),
              ({"Read current input": "Aktuellen Eingang lesen", "Name": "Name", "Dismiss": "Ausblenden"}, [])]
    copied = [german for german, want in tables if untranslated(english, german) != want]
    for german in copied: print(f"self-test: untranslated values in {german!r} judged wrong")
    count = len(cases) + len(lines) + len(tables)
    print("self-test " + ("failed" if bad or wrong or copied else f"passed ({count} cases)"))
    sys.exit(1 if bad or wrong or copied else 0)
ok = True
for name in sorted(os.listdir("Sources/DisplaySwitcher")):
    if not name.endswith(".swift"): continue
    for number, line in findings(open(f"Sources/DisplaySwitcher/{name}").read()):
        print(f"Sources/DisplaySwitcher/{name}:{number}: label isn't localizable: {line}"); ok = False
for path in files:
    table = json.loads(subprocess.check_output(["plutil", "-convert", "json", "-o", "-", path]))
    missing = sorted(source - table.keys())
    stale = sorted(table.keys() - source)
    for key in missing: print(f"{path}: missing {key!r}"); ok = False
    for key in stale: print(f"{path}: stale {key!r}"); ok = False
    for key, value in table.items():
        if specs(key) != specs(value):
            print(f"{path}: format specifiers differ for {key!r}"); ok = False
english, *others = [json.loads(subprocess.check_output(["plutil", "-convert", "json", "-o", "-", path])) for path in files]
for path, table in zip(files[1:], others):
    for key in untranslated(english, table): print(f"{path}: {key!r} is the English text"); ok = False
# Info.plist values the system shows (Finder's Get Info, the About panel): each language translates them.
plist = json.loads(subprocess.check_output(["plutil", "-convert", "json", "-o", "-", "Resources/Info.plist"]))
shown = ["NSHumanReadableCopyright"]
for path in [f.replace("Localizable.strings", "InfoPlist.strings") for f in files]:
    if not os.path.exists(path): print(f"{path}: missing (needed for {', '.join(shown)})"); ok = False; continue
    table = json.loads(subprocess.check_output(["plutil", "-convert", "json", "-o", "-", path]))
    for key in shown:
        if key not in table: print(f"{path}: missing {key!r}"); ok = False
    for key in table.keys() - plist.keys(): print(f"{path}: {key!r} isn't in Info.plist"); ok = False
print(f"{len(source)} source strings; " + ("all translated" if ok else "problems above"))
sys.exit(0 if ok else 1)
PY
