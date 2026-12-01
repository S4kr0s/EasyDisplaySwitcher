#!/bin/bash
# Writes the Sparkle feed for one release and checks it (the publishing gate). A feed already at <feed> (the
# previous release's, fetched by release.yml) is merged, so older entries stay. Signs with SPARKLE_PRIVATE_KEY,
# or the key in the login keychain when it's unset.
# Usage: scripts/make-appcast.sh <zip> <Info.plist of the app> <version> <download url prefix> <feed>
set -euo pipefail
[[ $# == 5 ]] || { echo "usage: make-appcast.sh <zip> <Info.plist> <version> <url prefix> <feed>" >&2; exit 2; }
zip=$1 plist=$2 version=$3 prefix=$4 feed=$5
cd "$(dirname "$0")/.."
# Sparkle's tools come with the Sparkle binary package SwiftPM downloads.
sparkle_bin=$(find .build/artifacts -type d -path '*Sparkle*/bin' -print -quit 2>/dev/null || true)
[[ -x "$sparkle_bin/generate_appcast" ]] || { echo "generate_appcast not found under .build/artifacts (Sparkle package missing)" >&2; exit 1; }
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
cp "$zip" "$work/"
if [[ -f $feed ]]; then cp "$feed" "$work/appcast.xml"; fi
args=(--download-url-prefix "$prefix" -o "$work/appcast.xml")
# Sparkle's tool is downloaded code: it gets the Sparkle key it needs, never the notary key.
unset NOTARY_KEY_P8 NOTARY_KEY_PATH NOTARY_KEY_ID NOTARY_ISSUER
if [[ -n "${SPARKLE_PRIVATE_KEY:-}" ]]; then
  printf '%s' "$SPARKLE_PRIVATE_KEY" | "$sparkle_bin/generate_appcast" --ed-key-file - "${args[@]}" "$work"
else
  "$sparkle_bin/generate_appcast" "${args[@]}" "$work"
fi
# Publishing gate: the feed's signature must verify with the key inside the app users will run.
swift scripts/verify-appcast.swift "$work/appcast.xml" "$zip" "$plist" "$version" "$prefix"
cp "$work/appcast.xml" "$feed"
