#!/bin/bash
# Downloads the latest release's appcast.xml to dist/ so the new feed keeps the older entries.
# No release yet is fine (first release). A latest release without appcast.xml stops the release: a new feed
# would drop the older entries. Any other error stops it too.
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p dist
# Into a folder of its own first: a failed download leaves dist/appcast.xml as it was.
download=$(mktemp -d)
trap 'rm -rf "$download"' EXIT
if output=$(gh release download --pattern appcast.xml --dir "$download" 2>&1); then
  mv -f "$download/appcast.xml" dist/appcast.xml
  echo "Fetched the previous appcast.xml."
elif grep -qi "release not found" <<<"$output"; then
  # A local feed from an earlier test run isn't the published one: the first feed starts empty.
  rm -f dist/appcast.xml
  echo "No previous release: starting a new feed."
elif grep -qi "no assets match" <<<"$output"; then
  echo "The latest release has no appcast.xml; attach the previous feed to it before releasing again." >&2
  exit 1
else
  echo "Couldn't fetch the previous appcast.xml: $output" >&2
  exit 1
fi
