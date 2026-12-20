#!/bin/bash
# Writes and verifies Sparkle appcast.xml, merging an existing feed at <feed>.
set -euo pipefail
[[ $# == 5 ]] || { echo "usage: make-appcast.sh <zip> <Info.plist> <version> <url prefix> <feed>" >&2; exit 2; }
zip=$1 plist=$2 version=$3 prefix=$4 feed=$5
cd "$(dirname "$0")/.."
sparkle_bin=$(find .build/artifacts -type d -path '*Sparkle*/bin' -print -quit 2>/dev/null || true)
[[ -x "$sparkle_bin/generate_appcast" ]] || { echo "generate_appcast not found under .build/artifacts (Sparkle package missing)" >&2; exit 1; }
work=$(mktemp -d); trap 'rm -rf "$work"' EXIT
cp "$zip" "$work/"; [[ -f $feed ]] && cp "$feed" "$work/appcast.xml"
args=(--download-url-prefix "$prefix" -o "$work/appcast.xml")
unset NOTARY_KEY_P8 NOTARY_KEY_PATH NOTARY_KEY_ID NOTARY_ISSUER
if [[ -n "${SPARKLE_PRIVATE_KEY:-}" ]]; then printf '%s' "$SPARKLE_PRIVATE_KEY" | "$sparkle_bin/generate_appcast" --ed-key-file - "${args[@]}" "$work"
else "$sparkle_bin/generate_appcast" "${args[@]}" "$work"; fi
swift scripts/verify-appcast.swift "$work/appcast.xml" "$zip" "$plist" "$version" "$prefix"
cp "$work/appcast.xml" "$feed"
