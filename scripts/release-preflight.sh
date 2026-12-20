#!/bin/bash
# Fails before building if any release secret is missing or invalid. Run by release.yml.
set -euo pipefail
missing=()
for name in APPLE_CERTIFICATE APPLE_CERTIFICATE_PASSWORD APPLE_SIGNING_IDENTITY APPLE_API_KEY APPLE_API_ISSUER APPLE_API_KEY_P8 SPARKLE_PRIVATE_KEY SPARKLE_PUBLIC_KEY; do
  [[ -n "${!name:-}" ]] || missing+=("$name")
done
(( ${#missing[@]} == 0 )) || { echo "Missing release secrets in the 'release' environment: ${missing[*]}" >&2; exit 1; }
[[ "$APPLE_SIGNING_IDENTITY" == "Developer ID Application:"* ]] || { echo "APPLE_SIGNING_IDENTITY must be a 'Developer ID Application: …' identity." >&2; exit 1; }
for arg in "$@"; do [[ "$arg" != --no-notarize ]] || { echo "Releases are always notarized; --no-notarize is for local checks only." >&2; exit 1; }; done
echo "All release secrets are set."
