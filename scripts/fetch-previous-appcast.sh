#!/bin/bash
# Downloads latest release's appcast.xml to dist/ (keeps older entries; stops if latest lacks appcast.xml).
set -euo pipefail; cd "$(dirname "$0")/.."; mkdir -p dist
download=$(mktemp -d); trap 'rm -rf "$download"' EXIT
if output=$(gh release download --pattern appcast.xml --dir "$download" 2>&1); then
  mv -f "$download/appcast.xml" dist/appcast.xml; echo "Fetched the previous appcast.xml."
elif grep -qi "release not found" <<<"$output"; then
  rm -f dist/appcast.xml; echo "No previous release: starting a new feed."
elif grep -qi "no assets match" <<<"$output"; then
  echo "The latest release has no appcast.xml; attach the previous feed to it before releasing again." >&2; exit 1
else
  echo "Couldn't fetch the previous appcast.xml: $output" >&2; exit 1
fi
