#!/bin/bash
# Fails unless tag == v<VERSION>. Usage: scripts/check-release-tag.sh <tag>
set -euo pipefail; cd "$(dirname "$0")/.."
tag="${1:?usage: check-release-tag.sh <tag>}" expected="v$(tr -d '[:space:]' < VERSION)"
[[ "$tag" == "$expected" ]] || { echo "Tag $tag doesn't match VERSION (expected $expected)." >&2; exit 1; }
echo "Tag $tag matches VERSION."
