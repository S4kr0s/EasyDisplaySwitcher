#!/bin/zsh
# Builds EasyDisplaySwitcher.app: ./build.sh [--install | --release [--no-notarize]]
set -euo pipefail; cd "$(dirname "$0")"
NAME="EasyDisplaySwitcher"
FEED_URL="https://github.com/S4kr0s/EasyDisplaySwitcher/releases/latest/download/appcast.xml"
DOWNLOAD_PREFIX="https://github.com/S4kr0s/EasyDisplaySwitcher/releases/download"
fail() { print -u2 "build.sh: $*"; exit 1; }

mode=dev; notarize=1
for arg in "$@"; do
  case "$arg" in
    --install) mode=install ;; --release) mode=release ;; --no-notarize) notarize=0 ;;
    -h|--help) print "Usage: ./build.sh [--install | --release [--no-notarize]]"; exit 0 ;;
    *) fail "unknown option $arg (see --help)" ;;
  esac
done
[[ $notarize == 0 && $mode != release ]] && fail "--no-notarize only applies to --release"

version=$(tr -d '[:space:]' < VERSION)
[[ "$version" =~ '^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$' ]] || fail "VERSION must be MAJOR.MINOR.PATCH without leading zeros, found '$version'"
[[ $(git rev-parse --is-shallow-repository 2>/dev/null) != true ]] || fail "shallow clone: fetch full history (fetch-depth: 0)"
build_number=$(git rev-list --count HEAD 2>/dev/null) || fail "can't count commits"
[[ "$build_number" -gt 0 ]] || fail "commit count is $build_number"

identities=$(security find-identity -v -p codesigning)
if [[ $mode == release ]]; then
  if [[ -n "${SIGN_IDENTITY:-}" ]]; then
    [[ "$SIGN_IDENTITY" == "Developer ID Application:"* ]] || fail "SIGN_IDENTITY must be a Developer ID Application identity, got '$SIGN_IDENTITY'"
    matches=$(print -r -- "$identities" | grep -cF "\"$SIGN_IDENTITY\"" || true)
    [[ "$matches" == 1 ]] || fail "SIGN_IDENTITY '$SIGN_IDENTITY' matches $matches keychain identities, expected 1"
    identity="$SIGN_IDENTITY"
  else
    names=("${(@f)$(print -r -- "$identities" | sed -n 's/.*"\(Developer ID Application: [^"]*\)".*/\1/p')}"); names=(${names:#})
    (( ${#names} == 1 )) || fail "found ${#names} Developer ID Application identities; keep one, or set SIGN_IDENTITY"
    identity="${names[1]}"
  fi
else
  identity=$(print -r -- "$identities" | sed -n 's/.*"\(Apple Development: [^"]*\)".*/\1/p' | head -1); identity="${identity:--}"
fi

public_key=""
if [[ $mode == release ]]; then
  public_key="${SPARKLE_PUBLIC_KEY:-}"
  [[ -z "$public_key" && -f Resources/sparkle_public_key.txt ]] && public_key=$(tr -d '[:space:]' < Resources/sparkle_public_key.txt)
  [[ -n "$public_key" ]] || fail "no Sparkle public key: set SPARKLE_PUBLIC_KEY or commit Resources/sparkle_public_key.txt"
  [[ $(print -rn -- "$public_key" | base64 -D 2>/dev/null | wc -c | tr -d ' ') == 32 ]] || fail "the Sparkle public key must be 32 bytes of base64"
fi

notary_args=()
if [[ $mode == release && $notarize == 1 ]]; then
  if [[ -n "${NOTARY_KEY_ID:-}${NOTARY_ISSUER:-}${NOTARY_KEY_PATH:-}${NOTARY_KEY_P8:-}" ]]; then
    [[ -n "${NOTARY_KEY_ID:-}" && -n "${NOTARY_ISSUER:-}" ]] && [[ -n "${NOTARY_KEY_P8:-}" || -f "${NOTARY_KEY_PATH:-/nonexistent}" ]] \
      || fail "NOTARY_KEY_ID, NOTARY_ISSUER and NOTARY_KEY_P8/NOTARY_KEY_PATH must all be set"
    notary_args=(--key-id "$NOTARY_KEY_ID" --issuer "$NOTARY_ISSUER")
  else
    profile="${NOTARY_PROFILE:-sakros-notary}"
    xcrun notarytool history --keychain-profile "$profile" > /dev/null 2>&1 \
      || fail "no notarytool credentials: keychain profile '$profile' doesn't work and no NOTARY_KEY_* is set"
    notary_args=(--keychain-profile "$profile")
  fi
fi

bin_dir=$(swift build -c release --arch arm64 --show-bin-path)
if [[ "${PREBUILT:-}" == 1 ]]; then
  [[ -x "$bin_dir/$NAME" ]] || fail "PREBUILT=1 but $bin_dir/$NAME is missing"
else
  swift build -c release --arch arm64
fi
out=build; [[ $mode == release ]] && out=dist/stage; [[ $mode == release && $notarize == 0 ]] && out=dist/unnotarized/stage
APP="$out/$NAME.app"; plist="$APP/Contents/Info.plist"
rm -rf "$APP" && mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$bin_dir/$NAME" "$APP/Contents/MacOS/"; cp Resources/Info.plist "$plist"
cp -R Resources/AppIcon.icns Resources/*.lproj LICENSE THIRD_PARTY_NOTICES.md "$bin_dir"/*.bundle(N) "$APP/Contents/Resources/"
/usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $version" -c "Set :CFBundleVersion $build_number" -c "Add :SUEnableSystemProfiling bool false" "$plist"
scripts/check-bundle-version.sh "$APP" "$build_number" > /dev/null
[[ -n "$public_key" ]] && /usr/libexec/PlistBuddy -c "Add :SUFeedURL string $FEED_URL" -c "Add :SUPublicEDKey string $public_key" "$plist"

embed="${EASYKIT_DIR:-.build/checkouts/EasyKit}/Scripts/embed-sparkle.sh"
[[ -x "$embed" ]] || fail "$embed not found (resolve packages first, or set EASYKIT_DIR)"
embed_args=(--sign "$identity" --framework "$bin_dir/Sparkle.framework"); [[ $mode == release ]] && embed_args+=(--timestamp)
env -u SPARKLE_PRIVATE_KEY -u NOTARY_KEY_P8 -u NOTARY_KEY_PATH -u NOTARY_KEY_ID -u NOTARY_ISSUER "$embed" "$APP" "${embed_args[@]}"

if [[ $mode == release ]]; then
  codesign --force --options runtime --timestamp --sign "$identity" "$APP"
  codesign --verify --deep --strict --verbose=2 "$APP"
else codesign --force --sign "$identity" "$APP"; fi
echo "Built $APP ($version, build $build_number, signed by ${identity/#-/ad hoc})"

if [[ $mode == install ]]; then
  pkill -x "$NAME" 2>/dev/null || true; rm -rf "/Applications/$NAME.app"; cp -R "$APP" /Applications/
  open "/Applications/$NAME.app"; echo "Installed to /Applications"
fi
[[ $mode == release ]] || exit 0

zip_name="$NAME-$version.zip"
if [[ $notarize == 0 ]]; then
  mkdir -p dist/unnotarized; spctl -a -vv -t exec "$APP" 2>&1 || true
  ditto -c -k --keepParent "$APP" "dist/unnotarized/$NAME-$version-unnotarized.zip"
  echo "NOT notarized: dist/unnotarized/$NAME-$version-unnotarized.zip (no appcast written)"; exit 0
fi

work=$(mktemp -d); trap 'rm -rf "$work"' EXIT
if [[ -n "${NOTARY_KEY_P8:-}" ]]; then (umask 077; print -r -- "$NOTARY_KEY_P8" > "$work/AuthKey.p8"); notary_args+=(--key "$work/AuthKey.p8")
elif [[ -n "${NOTARY_KEY_PATH:-}" ]]; then notary_args+=(--key "$NOTARY_KEY_PATH"); fi
ditto -c -k --keepParent "$APP" "$work/submit.zip"
xcrun notarytool submit "$work/submit.zip" "${notary_args[@]}" --wait --output-format json > "$work/notary.json"
notary_status=$(plutil -extract status raw "$work/notary.json" 2>/dev/null || echo unknown)
if [[ "$notary_status" != Accepted ]]; then
  id=$(plutil -extract id raw "$work/notary.json" 2>/dev/null || echo "")
  [[ -n "$id" ]] && xcrun notarytool log "$id" "${notary_args[@]}" >&2 || true
  fail "notarization status: $notary_status"
fi
rm -f "$work/AuthKey.p8"; unset NOTARY_KEY_P8 NOTARY_KEY_PATH NOTARY_KEY_ID NOTARY_ISSUER
xcrun stapler staple "$APP"; xcrun stapler validate "$APP"; spctl -a -vv -t exec "$APP"

mkdir -p dist "$work/release" "$work/check"
ditto -c -k --keepParent "$APP" "$work/release/$zip_name"
ditto -x -k "$work/release/$zip_name" "$work/check"
xcrun stapler validate "$work/check/$NAME.app"
spctl -a -vv -t exec "$work/check/$NAME.app"

scripts/make-appcast.sh "$work/release/$zip_name" "$plist" "$version" "$DOWNLOAD_PREFIX/v$version/" dist/appcast.xml \
  || fail "appcast generation or verification failed"
mv -f "$work/release/$zip_name" "dist/$zip_name"
echo "Release ready: dist/$zip_name and dist/appcast.xml"
