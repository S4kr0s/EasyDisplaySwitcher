#!/bin/bash
# Fails unless the tag being released is v<VERSION>.  Usage: scripts/check-release-tag.sh <tag>
set -euo pipefail
cd "$(dirname "$0")/.."
tag="${1:?usage: check-release-tag.sh <tag>}"
expected="v$(tr -d '[:space:]' < VERSION)"
if [[ "$tag" != "$expected" ]]; then
  echo "Tag $tag doesn't match VERSION (expected $expected)." >&2
  exit 1
fi
echo "Tag $tag matches VERSION."
