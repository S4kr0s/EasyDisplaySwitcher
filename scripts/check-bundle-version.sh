#!/bin/bash
# Checks an app's versions: CFBundleShortVersionString equals VERSION, CFBundleVersion is the build number
# (the commit count: a positive integer, and equal to <build> when given).
# Usage: scripts/check-bundle-version.sh <App.app> [build]
set -euo pipefail
app=$1; build=${2:-}
want=$(tr -d '[:space:]' < "$(dirname "$0")/../VERSION")
read_key() { /usr/libexec/PlistBuddy -c "Print :$1" "$app/Contents/Info.plist" 2>/dev/null || echo missing; }
short=$(read_key CFBundleShortVersionString); number=$(read_key CFBundleVersion)
[[ "$short" == "$want" ]] || { echo "CFBundleShortVersionString is '$short', VERSION is '$want'" >&2; exit 1; }
[[ "$number" =~ ^[1-9][0-9]*$ ]] || { echo "CFBundleVersion is '$number', not a commit count" >&2; exit 1; }
[[ -z "$build" || "$number" == "$build" ]] || { echo "CFBundleVersion is '$number', expected $build" >&2; exit 1; }
echo "bundle version OK: $short ($number)"
