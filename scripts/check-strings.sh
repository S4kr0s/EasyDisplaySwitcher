#!/bin/bash
# Checks compiler-extracted localizable strings against EN/DE tables. Usage: scripts/check-strings.sh [--self-test]
set -euo pipefail; cd "$(dirname "$0")/.."
work=$(mktemp -d); trap 'rm -rf "$work"' EXIT
if [[ ${1:-} == --self-test ]]; then mkdir "$work/strings"; set -- "--self-test"; else set -- "$work/strings"
  swift build --scratch-path "$work/build" -Xswiftc -emit-localized-strings -Xswiftc -emit-localized-strings-path -Xswiftc "$work/strings" > "$work/build.log" 2>&1 || { tail -40 "$work/build.log"; exit 1; }
fi
python3 - "$1" Resources/en.lproj/Localizable.strings Resources/de.lproj/Localizable.strings <<'PY'
import glob, json, os, re, subprocess, sys
plist = lambda p: json.loads(subprocess.check_output(["plutil", "-convert", "json", "-o", "-", p]))
folder, *files = sys.argv[1:]
self_test = folder == "--self-test"
ours = set() if self_test else {os.path.splitext(n)[0] for n in os.listdir("Sources/DisplaySwitcher") if n.endswith(".swift")}
source = set()
for path in [] if self_test else glob.glob(f"{folder}/*.stringsdata"):
    if os.path.splitext(os.path.basename(path))[0] not in ours: continue
    for entries in json.load(open(path)).get("tables", {}).values(): source.update(e["key"] for e in entries)
spec = re.compile(r"%(?:(\d+)\$)?(lld|llu|ld|lu|lf|[@dulfsx])")
specs = lambda t: sorted((int(p) if p else i + 1, k) for i, (p, k) in enumerate(spec.findall(t.replace("%%", ""))))
unextracted = re.compile(
    r'verbatim:|\b(?:Text|Label|LabeledContent|Button|Toggle|Section|Picker|Menu|Link|NavigationLink|'
    r'TextField|SecureField|Stepper|Slider|DisclosureGroup|GroupBox|ContentUnavailableView|'
    r'help|navigationTitle|accessibilityLabel|accessibilityHint|alert|confirmationDialog)\(\s*'
    r'(?:"(?:[^"\\]|\\.)*"\s*\+|[\w.]+\s*\+\s*"|String\(format:)|\bvalue:(?![^,)\n]*String\(localized:)[^,)\n]*"')
def findings(text):
    lines, found = text.split("\n"), []
    for m in unextracted.finditer(text):
        a, b = text.count("\n", 0, m.start()), text.count("\n", 0, m.end())
        if any("// not localized" in l for l in lines[a:b + 1]): continue
        found.append((a + 1, " ".join(l.strip() for l in lines[a:b + 1])))
    return found
same_in_german = {"Name", "Online", "Offline", "Preset", "Presets", "Preset %@", "Updates"}
untranslated = lambda en, de: sorted(k for k, v in de.items() if k not in same_in_german and en.get(k) == v)
if self_test:
    lines = [('Text(verbatim: "New English-only help")', True), ('Text("Help " + name)', True), ('Text(name + " is offline")', True),
             ('Button(title + " (beta)") {', True), ('.help("Shortcut " + label)', True), ('Text("Help \\(name)")', False), ('Text(name)', False),
             ('Text(verbatim: model) // not localized: a model number', False), ('Text(\n    name + " is offline")', True),
             ('Label(\n    "Help "\n    + name, systemImage: "x")', True), ('Text(\n    "Help \\(name)")', False),
             ('Text(\n    name + " (beta)") // not localized: a product name', False), ('Text(String(format: "Display %d", count))', True),
             ('.help(\n    String(format: "%@ ready", name))', True), ('LabeledContent(name + " is offline") {', True),
             ('Link("Docs " + version, destination: url)', True), ('TextField("Name " + suffix, text: $name)', True),
             ('Stepper(label + " ms", value: $delay)', True), ('.accessibilityLabel(name + " input")', True),
             ('.navigationTitle("Settings " + name)', True), ('LabeledContent("Display \\(name)") {', False),
             ('LabeledContent("Display", value: name + " is offline")', True), ('LabeledContent("Display", value: name)', False),
             ('LabeledContent("Display", value: online ? "Ready" : "Disconnected")', True),
             ('LabeledContent("Display", value: online ? String(localized: "Ready") : name)', False), ('Slider(value: $delay, in: 0...5)', False)]
    wrong = [l for l, w in lines if bool(findings(l)) != w]
    cases = [("%lld displays", "%1$lld Displays", True), ("%lld of %lld", "%1$lld von %1$lld", False), ("%@ on %@", "%2$@ auf %1$@", True),
             ("%lld", "%1$lf", False), ("%lld", "%1$ld", False), ("%lld displays", "%%1$lld Displays", False), ("100%% %@", "100 %% %@", True)]
    bad = [(a, b) for a, b, s in cases if (specs(a) == specs(b)) != s]
    en = {"Read current input": "Read current input", "Name": "Name", "Dismiss": "Dismiss"}
    tables = [({"Read current input": "Read current input", "Name": "Name", "Dismiss": "Ausblenden"}, ["Read current input"]),
              ({"Read current input": "Aktuellen Eingang lesen", "Name": "Name", "Dismiss": "Ausblenden"}, [])]
    copied = [g for g, w in tables if untranslated(en, g) != w]
    for l in wrong: print(f"self-test: {l!r} judged wrong")
    for a, b in bad: print(f"self-test: {a!r} vs {b!r} judged wrong")
    for g in copied: print(f"self-test: untranslated values in {g!r} judged wrong")
    print("self-test " + ("failed" if bad or wrong or copied else f"passed ({len(cases) + len(lines) + len(tables)} cases)"))
    sys.exit(1 if bad or wrong or copied else 0)
ok = True
for name in sorted(n for n in os.listdir("Sources/DisplaySwitcher") if n.endswith(".swift")):
    for num, line in findings(open(f"Sources/DisplaySwitcher/{name}").read()):
        print(f"Sources/DisplaySwitcher/{name}:{num}: label isn't localizable: {line}"); ok = False
tables = [plist(p) for p in files]
for path, table in zip(files, tables):
    for k in sorted(source - table.keys()): print(f"{path}: missing {k!r}"); ok = False
    for k in sorted(table.keys() - source): print(f"{path}: stale {k!r}"); ok = False
    for k, v in table.items():
        if specs(k) != specs(v): print(f"{path}: format specifiers differ for {k!r}"); ok = False
for path, table in zip(files[1:], tables[1:]):
    for k in untranslated(tables[0], table): print(f"{path}: {k!r} is the English text"); ok = False
info, shown = plist("Resources/Info.plist"), ["NSHumanReadableCopyright"]
for path in [f.replace("Localizable.strings", "InfoPlist.strings") for f in files]:
    if not os.path.exists(path): print(f"{path}: missing (needed for {', '.join(shown)})"); ok = False; continue
    t = plist(path)
    for k in shown:
        if k not in t: print(f"{path}: missing {k!r}"); ok = False
    for k in t.keys() - info.keys(): print(f"{path}: {k!r} isn't in Info.plist"); ok = False
print(f"{len(source)} source strings; " + ("all translated" if ok else "problems above"))
sys.exit(0 if ok else 1)
PY
