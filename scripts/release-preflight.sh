#!/bin/bash
# Fails before anything is built if a release secret is missing. Run by release.yml.
set -euo pipefail
required=(
  APPLE_CERTIFICATE APPLE_CERTIFICATE_PASSWORD APPLE_SIGNING_IDENTITY
  APPLE_API_KEY APPLE_API_ISSUER APPLE_API_KEY_P8
  SPARKLE_PRIVATE_KEY SPARKLE_PUBLIC_KEY
)
missing=()
for name in "${required[@]}"; do
  [[ -n "${!name:-}" ]] || missing+=("$name")
done
if (( ${#missing[@]} )); then
  echo "Missing release secrets in the 'release' environment: ${missing[*]}" >&2
  exit 1
fi
if [[ "$APPLE_SIGNING_IDENTITY" != "Developer ID Application:"* ]]; then
  echo "APPLE_SIGNING_IDENTITY must be a 'Developer ID Application: …' identity." >&2
  exit 1
fi
for arg in "$@"; do
  if [[ "$arg" == --no-notarize ]]; then
    echo "Releases are always notarized; --no-notarize is for local checks only." >&2
    exit 1
  fi
done
echo "All release secrets are set."
