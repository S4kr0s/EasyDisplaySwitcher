#!/bin/bash
# Tests the release helper scripts with stubs.
# Usage: scripts/test-release-scripts.sh [--skip-signing] [--tap FILE]
#   The signed branch (build.sh --release --no-notarize) needs a Developer ID Application identity in the keychain.
#   Without one the run fails, unless --skip-signing says on purpose that it is left out; it is then reported as
#   skipped, in the summary too. --tap FILE also writes every result to FILE as TAP 13 (the plan comes last).
set -uo pipefail
skip_signing= tap=/dev/null
while [[ $# -gt 0 ]]; do
  case $1 in
    --skip-signing) skip_signing=1 ;;
    --tap) [[ $# -ge 2 ]] || { echo "--tap needs a file" >&2; exit 2; }; tap=$2; shift ;;
    *) echo "usage: $0 [--skip-signing] [--tap FILE]" >&2; exit 2 ;;
  esac
  shift
done
[[ $tap == /* || $tap == /dev/null ]] || tap="$(pwd)/$tap"
cd "$(dirname "$0")/.."
root=$(pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
echo "TAP version 13" > "$tap"
failures=0 skipped=0 skip_names=
pass() { echo "ok   $1"; echo "ok - $1" >> "$tap"; }
bad() { echo "FAIL $1"; echo "not ok - $1" >> "$tap"; failures=$((failures + 1)); }
skip() { echo "skip $1 ($2)"; echo "ok - $1 # SKIP $2" >> "$tap"; skipped=$((skipped + 1)); skip_names+="  skipped: $1 ($2)"$'\n'; }
expect() { # expect <name> <expected exit: 0|nonzero> <command…>
  local name=$1 want=$2; shift 2
  "$@" > "$work/out" 2>&1; local got=$?
  if [[ $want == 0 && $got == 0 ]] || [[ $want != 0 && $got != 0 ]]; then pass "$name"; else bad "$name (exit $got)"; cat "$work/out"; fi
}

version=$(tr -d '[:space:]' < VERSION)
expect "tag matches VERSION" 0 scripts/check-release-tag.sh "v$version"
expect "tag mismatch fails" 1 scripts/check-release-tag.sh "v0.0.1"
# build.sh takes VERSION as SemVer: no leading zeros (1.00.0 would sort and show differently from 1.0.0).
mkdir -p "$work/vrepo"; cp build.sh "$work/vrepo/"
for bad_version in 1.00.0 01.0.0 1.0.07 1.0; do
  echo "$bad_version" > "$work/vrepo/VERSION"
  if [[ $(cd "$work/vrepo" && zsh ./build.sh 2>&1) == *"VERSION must be"* ]]; then pass "build.sh refuses VERSION $bad_version"
  else bad "build.sh refuses VERSION $bad_version"; fi
done
echo 10.0.0 > "$work/vrepo/VERSION"
if [[ $(cd "$work/vrepo" && zsh ./build.sh 2>&1) == *"VERSION must be"* ]]; then bad "build.sh takes VERSION 10.0.0"
else pass "build.sh takes VERSION 10.0.0"; fi

secrets=(APPLE_CERTIFICATE APPLE_CERTIFICATE_PASSWORD APPLE_SIGNING_IDENTITY APPLE_API_KEY APPLE_API_ISSUER
         APPLE_API_KEY_P8 SPARKLE_PRIVATE_KEY SPARKLE_PUBLIC_KEY)
all_env=()
for name in "${secrets[@]}"; do all_env+=("$name=dummy"); done
all_env+=("APPLE_SIGNING_IDENTITY=Developer ID Application: Test (TEAMID)")
expect "preflight passes with every secret" 0 env -i PATH="$PATH" "${all_env[@]}" scripts/release-preflight.sh
for name in "${secrets[@]}"; do
  env -i PATH="$PATH" "${all_env[@]}" "$name=" scripts/release-preflight.sh > "$work/out" 2>&1
  if [[ $? != 0 ]] && grep -q "$name" "$work/out"; then pass "preflight names missing $name"; else bad "preflight without $name"; fi
done
expect "preflight refuses a non Developer ID identity" 1 \
  env -i PATH="$PATH" "${all_env[@]}" "APPLE_SIGNING_IDENTITY=Apple Development: Test" scripts/release-preflight.sh
expect "preflight refuses --no-notarize" 1 env -i PATH="$PATH" "${all_env[@]}" scripts/release-preflight.sh --no-notarize

# fetch-previous-appcast.sh against a stub gh, in a copy of the scripts so dist/ stays untouched.
mkdir -p "$work/repo/scripts" "$work/bin"
cp scripts/fetch-previous-appcast.sh "$work/repo/scripts/"
cat > "$work/bin/gh" <<'STUB'
#!/bin/bash
case "$GH_STUB" in
  feed) dir=; while [[ $# -gt 0 ]]; do [[ $1 == --dir ]] && dir=$2; shift; done
        echo '<rss/>' > "$dir/appcast.xml" ;;
  missing) echo "release not found" >&2; exit 1 ;;
  noasset) echo "no assets match the file pattern" >&2; exit 1 ;;
  auth) echo "HTTP 401: Bad credentials" >&2; exit 1 ;;
esac
STUB
chmod +x "$work/bin/gh"
fetch() { GH_STUB=$1 PATH="$work/bin:$PATH" "$work/repo/scripts/fetch-previous-appcast.sh"; }
expect "fetch: previous feed downloaded" 0 fetch feed
[[ -f "$work/repo/dist/appcast.xml" ]] && pass "fetch: feed file present" || bad "fetch: feed file present"
expect "fetch: first release proceeds" 0 fetch missing
[[ ! -f "$work/repo/dist/appcast.xml" ]] && pass "fetch: no feed on first release" || bad "fetch: no feed on first release"
expect "fetch: a release without appcast.xml stops (older entries would be lost)" 1 fetch noasset
expect "fetch: other errors fail" 1 fetch auth
echo '<rss>local</rss>' > "$work/repo/dist/appcast.xml"
expect "fetch: a failed download fails" 1 fetch auth
[[ "$(cat "$work/repo/dist/appcast.xml" 2>/dev/null)" == '<rss>local</rss>' ]] && pass "fetch: a failed download keeps the local feed" \
  || bad "fetch: a failed download keeps the local feed"

expect "workflow checks pass" 0 ruby scripts/check-workflow.rb
sed 's/environment: release/environment: staging/' .github/workflows/release.yml > "$work/bad1.yml"
expect "workflow check catches a missing environment" 1 ruby scripts/check-workflow.rb "$work/bad1.yml"
sed 's/tags: \["v\*"\]/branches: [main]/' .github/workflows/release.yml > "$work/bad2.yml"
expect "workflow check catches a branch trigger" 1 ruby scripts/check-workflow.rb "$work/bad2.yml"
sed 's| dist/appcast.xml||' .github/workflows/release.yml > "$work/bad3.yml"
expect "workflow check catches a missing appcast asset" 1 ruby scripts/check-workflow.rb "$work/bad3.yml"
sed 's/ --verify-tag//' .github/workflows/release.yml > "$work/bad17.yml"
expect "workflow check catches a release that can recreate a deleted tag" 1 ruby scripts/check-workflow.rb "$work/bad17.yml"
python3 - "$work/bad18.yml" <<'MUTATE'
import sys
s = open(".github/workflows/release.yml").read()
s = s.replace(" dist/appcast.xml \\\n", "  \\\n", 1).replace("--verify-tag", "--verify-tag # dist/appcast.xml", 1)
open(sys.argv[1], "w").write(s)
MUTATE
expect "workflow check reads gh release create's own arguments (a comment doesn't count)" 1 ruby scripts/check-workflow.rb "$work/bad18.yml"
sed 's/fetch-depth: 0/fetch-depth: 1/' .github/workflows/release.yml > "$work/bad4.yml"
expect "workflow check catches a shallow checkout" 1 ruby scripts/check-workflow.rb "$work/bad4.yml"

# Move the dependency build ahead of preflight, and give it a secret: both must fail.
python3 - .github/workflows/release.yml "$work/bad5.yml" "$work/bad6.yml" <<'PY'
import sys, re
text = open(sys.argv[1]).read()
steps = re.split(r'(?m)^(?=      - )', text)
deps = next(i for i, s in enumerate(steps) if 'swift build -c release' in s)
pre = next(i for i, s in enumerate(steps) if 'release-preflight.sh' in s)
moved = steps[:]; step = moved.pop(deps); moved.insert(pre, step)
open(sys.argv[2], 'w').write(''.join(moved))
secret = steps[:]; secret[deps] = secret[deps].rstrip('\n') + '\n        env:\n          SPARKLE_PRIVATE_KEY: ${{ secrets.SPARKLE_PRIVATE_KEY }}\n'
open(sys.argv[3], 'w').write(''.join(secret))
PY
expect "workflow check catches dependencies built before preflight" 1 ruby scripts/check-workflow.rb "$work/bad5.yml"
expect "workflow check catches a secret in the dependency build" 1 ruby scripts/check-workflow.rb "$work/bad6.yml"
# The private key in a later step too (the publish step): every step is checked, not only the first match.
python3 - .github/workflows/release.yml "$work/bad9.yml" <<'PY'
import sys, re
steps = re.split(r'(?m)^(?=      - )', open(sys.argv[1]).read())
publish = next(i for i, s in enumerate(steps) if 'gh release create' in s)
steps[publish] = steps[publish].rstrip('\n') + '\n        env:\n          SPARKLE_PRIVATE_KEY: ${{ secrets.SPARKLE_PRIVATE_KEY }}\n'
open(sys.argv[2], 'w').write(''.join(steps))
PY
expect "workflow check catches the private key in the publish step" 1 ruby scripts/check-workflow.rb "$work/bad9.yml"
python3 - .github/workflows/release.yml "$work/bad10.yml" "$work/bad11.yml" <<'PY'
import sys, re
text = open(sys.argv[1]).read()
open(sys.argv[2], 'w').write(re.sub(r'(?m)^concurrency:\n(  .*\n)+', '', text))
steps = re.split(r'(?m)^(?=      - )', text)
publish = next(i for i, s in enumerate(steps) if 'gh release create' in s)
steps[publish] = steps[publish].rstrip('\n') + '\n        env:\n          APPLE_API_KEY_P8: ${{ secrets.APPLE_API_KEY_P8 }}\n'
open(sys.argv[3], 'w').write(''.join(steps))
PY
expect "workflow check catches releases that can run at the same time" 1 ruby scripts/check-workflow.rb "$work/bad10.yml"
expect "workflow check catches the notary key outside the release build" 1 ruby scripts/check-workflow.rb "$work/bad11.yml"
# A guard step that can be skipped or fail without stopping the release guards nothing.
python3 - .github/workflows/release.yml "$work/bad12.yml" "$work/bad13.yml" <<'PY'
import sys, re
text = open(sys.argv[1]).read()
steps = re.split(r'(?m)^(?=      - )', text)
preflight = next(i for i, s in enumerate(steps) if 'release-preflight.sh' in s)
for out, extra in ((sys.argv[2], 'if: false'), (sys.argv[3], 'continue-on-error: true')):
    changed = list(steps)
    changed[preflight] = re.sub(r'(?m)^(      - .*\n)', lambda m: m.group(1) + '        ' + extra + '\n', changed[preflight], count=1)
    assert changed[preflight] != steps[preflight]
    open(out, 'w').write(''.join(changed))
PY
expect "workflow check catches a disabled preflight" 1 ruby scripts/check-workflow.rb "$work/bad12.yml"
expect "workflow check catches a preflight whose failure doesn't stop the release" 1 ruby scripts/check-workflow.rb "$work/bad13.yml"
# The checkout must not leave the job's write token in .git/config, where build steps (EasyKit's embed script)
# could use it; and the tag and main checks must run before anything is built or published.
grep -v 'persist-credentials: false' .github/workflows/release.yml > "$work/bad14.yml"
expect "workflow check catches a checkout that keeps the token" 1 ruby scripts/check-workflow.rb "$work/bad14.yml"
python3 - .github/workflows/release.yml "$work/bad15.yml" <<'PY'
import sys, re
text = open(sys.argv[1]).read()
steps = re.split(r'(?m)^(?=      - )', text)
tag = next(i for i, s in enumerate(steps) if 'check-release-tag.sh' in s)
moved = steps.pop(tag)
steps.append('\n' + moved.strip('\n') + '\n')
open(sys.argv[2], 'w').write(''.join(steps))
PY
expect "workflow check catches the tag and main checks after publishing" 1 ruby scripts/check-workflow.rb "$work/bad15.yml"
sed 's|run: scripts/release-preflight.sh$|run: scripts/release-preflight.sh \|\| true|' .github/workflows/release.yml > "$work/bad16.yml"
grep -q 'release-preflight.sh || true' "$work/bad16.yml" || bad "bad16 fixture"
expect "workflow check catches a preflight whose failure is masked" 1 ruby scripts/check-workflow.rb "$work/bad16.yml"
sed 's/run: swift build -c release --arch arm64$/run: swift build -c debug --arch arm64/' \
  .github/workflows/release.yml > "$work/bad7.yml"
expect "workflow check catches a dependency build that differs from build.sh's" 1 ruby scripts/check-workflow.rb "$work/bad7.yml"
grep -v 'PREBUILT: "1"' .github/workflows/release.yml > "$work/bad8.yml"
expect "workflow check catches a release build that compiles with secrets" 1 ruby scripts/check-workflow.rb "$work/bad8.yml"

# Bundle versions: short version = VERSION, build = commit count.
mkdir -p "$work/ok.app/Contents" "$work/semver.app/Contents" "$work/short.app/Contents"
plist() { /usr/libexec/PlistBuddy -c "Add :CFBundleShortVersionString string $2" -c "Add :CFBundleVersion string $3" "$1/Contents/Info.plist" > /dev/null; }
plist "$work/ok.app" "$version" 57
plist "$work/semver.app" "$version" "$version"
plist "$work/short.app" 0.0.0 57
expect "bundle version check passes with VERSION and a commit count" 0 scripts/check-bundle-version.sh "$work/ok.app" 57
expect "bundle version check catches a SemVer build number" 1 scripts/check-bundle-version.sh "$work/semver.app"
expect "bundle version check catches a wrong short version" 1 scripts/check-bundle-version.sh "$work/short.app"
expect "bundle version check catches a different commit count" 1 scripts/check-bundle-version.sh "$work/ok.app" 58

# build.sh is zsh: assigning a special parameter (status, path, options …) dies or changes PATH at runtime.
zsh_names() { ! grep -nE '^[[:space:]]*(local[[:space:]]+)?(status|path|options|pipestatus|argv|signals|commands|functions|parameters|ERRNO)=' "$1"; }
expect "build.sh assigns no zsh special parameter" 0 zsh_names build.sh

# Release identity: two certificates with one name are ambiguous, even though the names match.
mkdir -p "$work/secbin"
cat > "$work/secbin/security" <<'STUB'
#!/bin/bash
for hash in $SECURITY_STUB; do echo "  1) $hash \"Developer ID Application: Test (TEAMID)\""; done
echo "     ${#SECURITY_STUB} valid identities found"
STUB
chmod +x "$work/secbin/security"
identity_check() { # identity_check <hashes>: prints build.sh's identity complaint, if any
  local out
  out=$(SECURITY_STUB=$1 SIGN_IDENTITY= SPARKLE_PUBLIC_KEY= PATH="$work/secbin:$PATH" ./build.sh --release 2>&1)
  grep "Developer ID Application identities" <<< "$out"
}
expect "build.sh refuses two Developer ID identities with one name" 0 identity_check "AAAA BBBB"
expect "build.sh takes a single Developer ID identity" 1 identity_check "AAAA"
# A release without notary credentials stops before building: partial NOTARY_KEY_*, or no working profile.
printf '#!/bin/bash\nexit 1\n' > "$work/secbin/xcrun" && chmod +x "$work/secbin/xcrun"
notary_check() { # notary_check <expected complaint> <env…>
  local want=$1; shift
  env SECURITY_STUB=AAAA SIGN_IDENTITY= SPARKLE_PUBLIC_KEY="$(head -c 32 /dev/zero | base64)" NOTARY_KEY_ID= NOTARY_ISSUER= \
    NOTARY_KEY_P8= NOTARY_KEY_PATH= PATH="$work/secbin:$PATH" "$@" ./build.sh --release > "$work/notary.log" 2>&1
  [[ $? != 0 ]] && grep -q "$want" "$work/notary.log" && ! grep -q "Compiling\|Build complete" "$work/notary.log"
}
expect "build.sh --release refuses partial notary credentials" 0 notary_check "must all be set" NOTARY_KEY_ID=x
expect "build.sh --release refuses a missing notary profile" 0 notary_check "no notarytool credentials" NOTARY_PROFILE=none
# A release without a Sparkle public key stops before building; a key from the environment or from
# Resources/sparkle_public_key.txt gets past that check (to the notary check, stubbed to fail). Runs in a copy, so
# a key file committed later doesn't hide the missing-key case.
git init -q "$work/keyless" && mkdir -p "$work/keyless/Resources" && cp build.sh VERSION "$work/keyless/"
git -C "$work/keyless" add -A && git -C "$work/keyless" -c user.name=t -c user.email=t@t commit -qm 1
sparkle_check() { # sparkle_check <expected complaint> <env…>
  local want=$1; shift
  (cd "$work/keyless" && env SECURITY_STUB=AAAA SIGN_IDENTITY= SPARKLE_PUBLIC_KEY= NOTARY_KEY_ID= NOTARY_ISSUER= \
    NOTARY_KEY_P8= NOTARY_KEY_PATH= NOTARY_PROFILE=none PATH="$work/secbin:$PATH" "$@" ./build.sh --release) \
    > "$work/sparkle.log" 2>&1
  [[ $? != 0 ]] && grep -q "$want" "$work/sparkle.log" && ! grep -q "Compiling\|Build complete" "$work/sparkle.log"
}
expect "build.sh --release refuses a missing Sparkle public key" 0 sparkle_check "no Sparkle public key"
expect "build.sh --release refuses a Sparkle public key that isn't 32 bytes" 0 sparkle_check "must be 32 bytes" \
  SPARKLE_PUBLIC_KEY="$(head -c 16 /dev/zero | base64)"
expect "build.sh --release takes SPARKLE_PUBLIC_KEY" 0 sparkle_check "no notarytool credentials" \
  SPARKLE_PUBLIC_KEY="$(head -c 32 /dev/zero | base64)"
head -c 32 /dev/zero | base64 > "$work/keyless/Resources/sparkle_public_key.txt"
expect "build.sh --release takes Resources/sparkle_public_key.txt" 0 sparkle_check "no notarytool credentials"
rm "$work/keyless/Resources/sparkle_public_key.txt"
# --release --no-notarize signs into dist/unnotarized and writes no appcast (needs a real Developer ID identity).
dist_manifest() { # every file and symlink under dist/ but dist/unnotarized (the run's own) with its hash or target
  python3 - <<'MANIFEST'
import hashlib, os
skip = {"dist/unnotarized", "dist/.unnotarized-kept-by-test"}
for root, dirs, files in os.walk("dist"):
    dirs[:] = sorted(d for d in dirs if os.path.join(root, d) not in skip and not os.path.islink(os.path.join(root, d)))
    links = [d for d in os.listdir(root) if os.path.islink(os.path.join(root, d)) and os.path.join(root, d) not in skip]
    for name in sorted(set(files) | set(links)):
        path = os.path.join(root, name)
        if os.path.islink(path): print(path, "->", os.readlink(path))
        else: print(path, hashlib.sha256(open(path, "rb").read()).hexdigest())
MANIFEST
}
remove_placeholder() { # removes the test's stand-in app only while it is still just that (a real build may replace it)
  [[ $(ls -A "$1" 2>/dev/null) == placeholder && $(cat "$1/placeholder" 2>/dev/null) == "staged by the test" ]] || return 0
  rm -rf "$1"
}
mkdir -p "$work/staged-real.app" && echo "staged by the test" > "$work/staged-real.app/placeholder" && touch "$work/staged-real.app/Info.plist"
mkdir -p "$work/staged-test.app" && echo "staged by the test" > "$work/staged-test.app/placeholder"
remove_placeholder "$work/staged-real.app"; remove_placeholder "$work/staged-test.app"
real_kept() { [[ -e "$work/staged-real.app/Info.plist" && ! -e "$work/staged-test.app" ]]; }
expect "test cleanup keeps a real app that replaced its placeholder" 0 real_kept
restore_unnotarized() { # puts back the dist/unnotarized the test moved aside, and removes its placeholder
  if [[ -n ${placeholder:-} ]]; then remove_placeholder "$placeholder"; [[ -n ${made_stage:-} ]] && rmdir dist/stage 2>/dev/null; fi
  placeholder= made_stage=
  [[ -d dist/.unnotarized-kept-by-test ]] || return 0
  rm -rf dist/unnotarized
  mv dist/.unnotarized-kept-by-test/unnotarized dist/unnotarized 2>/dev/null
  rm -rf dist/.unnotarized-kept-by-test
}
# An interrupted earlier run left its backup: moving dist/unnotarized onto it would fail, and the cleanup would then
# delete the newer build. The test stops instead.
backup_free() { [[ ! -e "$1/.unnotarized-kept-by-test" ]]; }
mkdir -p "$work/dist-left/.unnotarized-kept-by-test"
expect "the signing-only test refuses to run over a backup an interrupted run left" 1 backup_free "$work/dist-left"
if ! backup_free dist; then
  bad "dist/.unnotarized-kept-by-test is left from an interrupted run: put its unnotarized/ back into dist/ by hand"
elif security find-identity -v -p codesigning 2>/dev/null | grep -q '"Developer ID Application:'; then
  # The run may write only dist/unnotarized: the earlier one is moved aside (inside dist/, so an interrupted run
  # loses nothing) and put back. Everything else in dist/ (a feed, archives, a notarized app in dist/stage) is
  # left in place and must come out unchanged; with no staged app, a placeholder stands in for one.
  placeholder= made_stage=
  [[ -e dist/stage ]] || made_stage=1
  if [[ ! -e dist/stage/EasyDisplaySwitcher.app ]]; then
    placeholder=dist/stage/EasyDisplaySwitcher.app
    mkdir -p "$placeholder" && echo "staged by the test" > "$placeholder/placeholder"
  fi
  mkdir -p dist/.unnotarized-kept-by-test
  [[ -e dist/unnotarized ]] && mv dist/unnotarized dist/.unnotarized-kept-by-test/
  trap 'restore_unnotarized; rm -rf "$work"' EXIT
  dist_manifest > "$work/dist-before"
  SPARKLE_PUBLIC_KEY="$(head -c 32 /dev/urandom | base64)" ./build.sh --release --no-notarize > "$work/unnotarized.log" 2>&1
  unnotarized_status=$?
  if [[ $unnotarized_status == 0 && -f "dist/unnotarized/EasyDisplaySwitcher-$version-unnotarized.zip" ]]
  then pass "build.sh --release --no-notarize writes the unnotarized archive"
  else bad "build.sh --release --no-notarize writes the unnotarized archive (exit $unnotarized_status)"; tail -3 "$work/unnotarized.log"; fi
  dist_kept() { diff "$work/dist-before" <(dist_manifest); }
  expect "build.sh --release --no-notarize leaves the rest of dist/ (feed, archives, staged app) as it was" 0 dist_kept
  restore_unnotarized
elif [[ -n $skip_signing ]]; then
  skip "build.sh --release --no-notarize writes the unnotarized archive" "no Developer ID identity, --skip-signing"
  skip "build.sh --release --no-notarize leaves the rest of dist/ (feed, archives, staged app) as it was" \
    "no Developer ID identity, --skip-signing"
else
  bad "build.sh --release --no-notarize writes the unnotarized archive"
  echo "     no Developer ID Application identity in the keychain; pass --skip-signing to leave it out on purpose"
fi
# A failed rerun must leave an earlier release in dist/: the staple check runs before the feed is written, and the
# zip reaches dist/ only after both.
zip_order() {
  ! grep -qF 'ditto -c -k --keepParent "$APP" "dist/$zip_name"' build.sh || return 1
  awk '/make-appcast.sh "\$work\/release/ {feed=NR} /spctl -a -vv -t exec "\$work\/check/ {check=NR}
       /mv -f "\$work\/release\/\$zip_name" "dist\// {mv=NR} END {exit !(feed && check && check < feed && mv > feed)}' build.sh
}
expect "build.sh moves the release zip into dist/ only after its checks" 0 zip_order
# A shallow clone counts too few commits: build.sh must refuse it before anything is stamped.
git init -q "$work/history" && cp build.sh VERSION "$work/history/"
for n in 1 2; do git -C "$work/history" add -A && git -C "$work/history" -c user.name=t -c user.email=t@t commit -qm "$n" --allow-empty; done
git clone -q --depth 1 "file://$work/history" "$work/shallow" 2>/dev/null
shallow_out=$(cd "$work/shallow" && SECURITY_STUB=AAAA SIGN_IDENTITY= PATH="$work/secbin:$PATH" ./build.sh --release 2>&1)
if [[ $? != 0 ]] && grep -q "shallow clone" <<<"$shallow_out"; then pass "build.sh refuses a shallow clone"
else bad "build.sh refuses a shallow clone"; echo "$shallow_out" | tail -3; fi
# Sparkle's generate_appcast runs in the release step: it must not see the notary key.
mkdir -p "$work/feedrepo/scripts" "$work/feedrepo/.build/artifacts/sparkle/Sparkle/bin"
cp scripts/make-appcast.sh "$work/feedrepo/scripts/"
printf '#!/bin/bash\nenv > "$FEED_ENV_DUMP"\nexit 1\n' > "$work/feedrepo/.build/artifacts/sparkle/Sparkle/bin/generate_appcast"
chmod +x "$work/feedrepo/.build/artifacts/sparkle/Sparkle/bin/generate_appcast"
touch "$work/feed.zip"
FEED_ENV_DUMP="$work/feed-env" NOTARY_KEY_P8=leak NOTARY_KEY_PATH=leak NOTARY_KEY_ID=leak NOTARY_ISSUER=leak SPARKLE_PRIVATE_KEY= \
  "$work/feedrepo/scripts/make-appcast.sh" "$work/feed.zip" /dev/null 1.0.0 https://example.invalid/ "$work/feed.xml" > /dev/null 2>&1
if [[ -s "$work/feed-env" ]] && ! grep -q '=leak$' "$work/feed-env"; then pass "generate_appcast sees no notary key"
else bad "generate_appcast sees no notary key"; grep '=leak$' "$work/feed-env" 2>/dev/null; fi
# The notary key file is gone before the feed step runs downloaded code (generate_appcast).
key_rm=$(grep -n 'rm -f "$work/AuthKey.p8"' build.sh | head -1 | cut -d: -f1)
feed_step=$(grep -n '^scripts/make-appcast.sh' build.sh | head -1 | cut -d: -f1)
if [[ -n "$key_rm" && -n "$feed_step" && "$key_rm" -lt "$feed_step" ]]; then pass "build.sh deletes the notary key before the feed step"
else bad "build.sh deletes the notary key before the feed step"; fi
# EasyKit's embed script runs inside build.sh: it must not see the Sparkle or notary keys.
mkdir -p "$work/kit/Scripts"
printf '#!/bin/bash\nenv > "$EMBED_ENV_DUMP"\nexec "$REAL_EMBED" "$@"\n' > "$work/kit/Scripts/embed-sparkle.sh"
chmod +x "$work/kit/Scripts/embed-sparkle.sh"
EMBED_ENV_DUMP="$work/embed-env" REAL_EMBED="$root/.build/checkouts/EasyKit/Scripts/embed-sparkle.sh" EASYKIT_DIR="$work/kit" \
  SPARKLE_PRIVATE_KEY=leak NOTARY_KEY_P8=leak NOTARY_KEY_ID=leak NOTARY_ISSUER=leak NOTARY_KEY_PATH=leak \
  ./build.sh > "$work/embed-build.log" 2>&1
embed_status=$?
# The real script must have run too: build.sh succeeded and Sparkle is in the app.
if [[ $embed_status == 0 && -d build/EasyDisplaySwitcher.app/Contents/Frameworks/Sparkle.framework ]]; then pass "build.sh embeds Sparkle through the wrapped script"
else bad "build.sh embeds Sparkle through the wrapped script (exit $embed_status)"; tail -3 "$work/embed-build.log"; fi
# The packaged app (not the bare binary, which has no .lproj) shows German and English as -AppleLanguages says.
expect "the packaged app runs in German and in English" 0 scripts/check-localization.sh build/EasyDisplaySwitcher.app
# The check itself, against a stand-in app that prints the right rows: it must fail when the app then exits with
# an error, and when a sample key is missing from a table (not skip it).
fake=$work/fake/EasyDisplaySwitcher.app
mkdir -p "$fake/Contents/MacOS" "$fake/Contents/Resources" && cp -R Resources/*.lproj "$fake/Contents/Resources/"
cat > "$fake/Contents/MacOS/EasyDisplaySwitcher" <<'FAKE'
#!/usr/bin/python3
import json, os, subprocess, sys
lang = sys.argv[sys.argv.index("-AppleLanguages") + 1].strip("()")
res = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "Resources", f"{lang}.lproj")
table = lambda name: json.loads(subprocess.check_output(["plutil", "-convert", "json", "-o", "-", f"{res}/{name}.strings"]))
s, i = table("Localizable"), table("InfoPlist")
print(f"language\t{lang}\neasykit\t{lang}\ncopyright\t{i['NSHumanReadableCopyright']}")
for key in ["Back to Mac", "Add preset", "Dismiss", "Check for Updates…"]: print(f"{key}\t{s.get(key, key)}")
print(f"⌃Space\t⌃{s.get('Space', 'Space')}")
sys.exit(int(os.environ.get("FAKE_EXIT", "0")))
FAKE
chmod +x "$fake/Contents/MacOS/EasyDisplaySwitcher"
expect "check-localization accepts a stand-in app with the right rows" 0 scripts/check-localization.sh "$fake"
expect "check-localization fails an app that exits with an error after the rows" 1 env FAKE_EXIT=1 scripts/check-localization.sh "$fake"
grep -v '^"Dismiss"' Resources/de.lproj/Localizable.strings > "$fake/Contents/Resources/de.lproj/Localizable.strings"
expect "check-localization fails a sample key missing from a table" 1 scripts/check-localization.sh "$fake"
cp Resources/en.lproj/*.strings "$fake/Contents/Resources/de.lproj/"
expect "check-localization fails English tables packaged as German" 1 scripts/check-localization.sh "$fake"
if [[ -s "$work/embed-env" ]] && ! grep -q '=leak$' "$work/embed-env"; then pass "the embed script sees no release keys"
else bad "the embed script sees no release keys"; grep '=leak$' "$work/embed-env" 2>/dev/null || tail -3 "$work/embed-build.log"; fi
{ cat build.sh; echo 'status=$(true)'; } > "$work/bad-build.sh"
expect "zsh name check catches status=" 1 zsh_names "$work/bad-build.sh"

# verify-appcast.swift, the publishing gate, with throwaway Ed25519 keys made here (never a real Sparkle key).
mkdir -p "$work/feed"
cat > "$work/feed/make.swift" <<'SWIFT'
import CryptoKit
import Foundation
let dir = URL(fileURLWithPath: CommandLine.arguments[1])
let zip = Data("not really a zip".utf8)
try zip.write(to: dir.appendingPathComponent("App-1.2.3.zip"))
let key = Curve25519.Signing.PrivateKey(), other = Curve25519.Signing.PrivateKey()
let signature = try key.signature(for: zip).base64EncodedString()
for (name, k) in [("Info.plist", key), ("Info-other.plist", other)] {
    let plist = ["SUPublicEDKey": k.publicKey.rawRepresentation.base64EncodedString(), "CFBundleVersion": "7"] as NSDictionary
    plist.write(to: dir.appendingPathComponent(name), atomically: true)
}
func feed(length: Int, build: String = "7", enclosureBuild: String? = nil,
          url: String = "https://example.invalid/v1.2.3/App-1.2.3.zip") -> String {
    """
    <?xml version="1.0" encoding="utf-8"?>
    <rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
    <channel><item><title>1.2.3</title><sparkle:version>\(build)</sparkle:version>
    <sparkle:shortVersionString>1.2.3</sparkle:shortVersionString>
    <enclosure url="\(url)" length="\(length)" type="application/octet-stream"
     \(enclosureBuild.map { "sparkle:version=\"\($0)\"" } ?? "") sparkle:edSignature="\(signature)"/></item></channel></rss>
    """
}
try feed(length: zip.count).write(to: dir.appendingPathComponent("appcast.xml"), atomically: true, encoding: .utf8)
try feed(length: zip.count + 1).write(to: dir.appendingPathComponent("appcast-length.xml"), atomically: true, encoding: .utf8)
try feed(length: zip.count, build: "1").write(to: dir.appendingPathComponent("appcast-build.xml"), atomically: true, encoding: .utf8)
try feed(length: zip.count).replacingOccurrences(of: "<channel><item>", with: "<item>")
    .replacingOccurrences(of: "</item></channel>", with: "</item><channel/>")
    .write(to: dir.appendingPathComponent("appcast-outside.xml"), atomically: true, encoding: .utf8)
try feed(length: zip.count, enclosureBuild: "1").write(to: dir.appendingPathComponent("appcast-split.xml"), atomically: true, encoding: .utf8)
try feed(length: zip.count, enclosureBuild: "7").write(to: dir.appendingPathComponent("appcast-both.xml"), atomically: true, encoding: .utf8)
try feed(length: zip.count, url: "https://example.invalid/elsewhere/App-1.2.3.zip")
    .write(to: dir.appendingPathComponent("appcast-url.xml"), atomically: true, encoding: .utf8)
SWIFT
if swift "$work/feed/make.swift" "$work/feed" > "$work/out" 2>&1; then
  f=$work/feed
  expect "verify-appcast accepts a matching signature" 0 swift scripts/verify-appcast.swift "$f/appcast.xml" "$f/App-1.2.3.zip" "$f/Info.plist" 1.2.3
  expect "verify-appcast refuses a mismatched key" 1 swift scripts/verify-appcast.swift "$f/appcast.xml" "$f/App-1.2.3.zip" "$f/Info-other.plist" 1.2.3
  expect "verify-appcast refuses a wrong length" 1 swift scripts/verify-appcast.swift "$f/appcast-length.xml" "$f/App-1.2.3.zip" "$f/Info.plist" 1.2.3
  expect "verify-appcast refuses a missing version" 1 swift scripts/verify-appcast.swift "$f/appcast.xml" "$f/App-1.2.3.zip" "$f/Info.plist" 1.2.4
  expect "verify-appcast refuses a sparkle:version that isn't the app's build" 1 \
    swift scripts/verify-appcast.swift "$f/appcast-build.xml" "$f/App-1.2.3.zip" "$f/Info.plist" 1.2.3
  expect "verify-appcast refuses an item outside the channel (Sparkle wouldn't see it)" 1 \
    swift scripts/verify-appcast.swift "$f/appcast-outside.xml" "$f/App-1.2.3.zip" "$f/Info.plist" 1.2.3
  expect "verify-appcast refuses an enclosure sparkle:version that isn't the app's build (Sparkle reads it first)" 1 \
    swift scripts/verify-appcast.swift "$f/appcast-split.xml" "$f/App-1.2.3.zip" "$f/Info.plist" 1.2.3
  expect "verify-appcast accepts a matching sparkle:version in both places" 0 \
    swift scripts/verify-appcast.swift "$f/appcast-both.xml" "$f/App-1.2.3.zip" "$f/Info.plist" 1.2.3
  expect "verify-appcast accepts the enclosure under the download prefix" 0 \
    swift scripts/verify-appcast.swift "$f/appcast.xml" "$f/App-1.2.3.zip" "$f/Info.plist" 1.2.3 https://example.invalid/v1.2.3/
  expect "verify-appcast refuses an enclosure outside the download prefix" 1 \
    swift scripts/verify-appcast.swift "$f/appcast-url.xml" "$f/App-1.2.3.zip" "$f/Info.plist" 1.2.3 https://example.invalid/v1.2.3/
else bad "make a test feed"; cat "$work/out"; fi

expect "check-strings parses format specifiers" 0 scripts/check-strings.sh --self-test

# make-appcast.sh (build.sh's feed step) with Sparkle's real generate_appcast, a throwaway key and the 0.9.0 feed
# a previous release left: the new feed must keep the 0.9.0 entry and its URL, and add a signed 1.0.0 entry.
g=$work/gen
mkdir -p "$g/app/X.app/Contents/MacOS"
cat > "$g/key.swift" <<'SWIFT'
import CryptoKit
let k = Curve25519.Signing.PrivateKey(), other = Curve25519.Signing.PrivateKey()
print(k.rawRepresentation.base64EncodedString())
print(k.publicKey.rawRepresentation.base64EncodedString())
print(other.publicKey.rawRepresentation.base64EncodedString())
SWIFT
if swift "$g/key.swift" > "$g/keys" 2>&1; then
  priv=$(sed -n 1p "$g/keys"); pub=$(sed -n 2p "$g/keys"); other_pub=$(sed -n 3p "$g/keys")
  info() { cat <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict><key>CFBundleIdentifier</key><string>test.x</string>
<key>CFBundleExecutable</key><string>X</string><key>CFBundleVersion</key><string>20</string>
<key>CFBundleShortVersionString</key><string>1.0.0</string><key>LSMinimumSystemVersion</key><string>15.0</string>
<key>SUPublicEDKey</key><string>$1</string></dict></plist>
PLIST
  }
  info "$pub" > "$g/app/X.app/Contents/Info.plist"
  info "$other_pub" > "$g/Info-other.plist"
  printf '#!/bin/sh\n' > "$g/app/X.app/Contents/MacOS/X"; chmod +x "$g/app/X.app/Contents/MacOS/X"
  (cd "$g/app" && ditto -c -k --keepParent X.app "$g/X-1.0.0.zip")
  previous() { cat > "$1" <<'FEED'
<?xml version="1.0" standalone="yes"?>
<rss xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle" version="2.0"><channel><title>X</title>
<item><title>0.9.0</title><pubDate>Mon, 01 Jun 2026 10:00:00 +0000</pubDate><sparkle:version>10</sparkle:version>
<sparkle:shortVersionString>0.9.0</sparkle:shortVersionString><sparkle:minimumSystemVersion>15.0</sparkle:minimumSystemVersion>
<enclosure url="https://example.invalid/v0.9.0/X-0.9.0.zip" length="123" type="application/octet-stream" sparkle:edSignature="AAAA"/></item>
</channel></rss>
FEED
  }
  previous "$g/appcast.xml"
  expect "make-appcast merges the previous feed and signs" 0 env SPARKLE_PRIVATE_KEY="$priv" \
    scripts/make-appcast.sh "$g/X-1.0.0.zip" "$g/app/X.app/Contents/Info.plist" 1.0.0 https://example.invalid/v1.0.0/ "$g/appcast.xml"
  if grep -q 'url="https://example.invalid/v0.9.0/X-0.9.0.zip"' "$g/appcast.xml" \
     && grep -q 'url="https://example.invalid/v1.0.0/X-1.0.0.zip"' "$g/appcast.xml"; then pass "make-appcast keeps 0.9.0 and adds 1.0.0"
  else bad "make-appcast keeps 0.9.0 and adds 1.0.0"; cat "$g/appcast.xml"; fi
  previous "$g/appcast-other.xml"
  # Refused for the key, not for any other reason (a missing Sparkle tool would exit nonzero too).
  env SPARKLE_PRIVATE_KEY="$priv" scripts/make-appcast.sh "$g/X-1.0.0.zip" "$g/Info-other.plist" 1.0.0 \
    https://example.invalid/v1.0.0/ "$g/appcast-other.xml" > "$work/out" 2>&1
  if [[ $? != 0 ]] && grep -q "public and private key don't match" "$work/out"; then pass "make-appcast refuses an app with another public key"
  else bad "make-appcast refuses an app with another public key"; cat "$work/out"; fi
  if grep -q "v1.0.0" "$g/appcast-other.xml"; then bad "a refused feed is not written"; else pass "a refused feed is not written"; fi
else bad "make throwaway keys"; cat "$g/keys"; fi

echo "1..$(grep -cE '^(not )?ok ' "$tap")" >> "$tap"
echo
printf '%s' "$skip_names"
if (( failures )); then echo "$failures failed$( (( skipped )) && echo ", $skipped skipped")"; exit 1; fi
if (( skipped )); then echo "release script tests passed, $skipped skipped"; else echo "all release script tests passed"; fi
