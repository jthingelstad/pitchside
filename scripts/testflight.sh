#!/bin/bash
# Archives Pitchside for the App Store and uploads it to TestFlight, for the Dev
# (internal) group only by default (Config/ExportOptions-TestFlight.plist). Builds come
# from a clean commit on main: Apple's build number is the commit count
# (scripts/version.sh), so it only goes up and a commit uploads once.
#
#   scripts/testflight.sh               internal testers only
#   scripts/testflight.sh --external    a build the Beta group and the App Store can take,
#                                       once Apple's review passes it
#   scripts/testflight.sh --dry-run     the checks and the plan, nothing built or sent
#   scripts/testflight.sh --unsigned    a Release archive for a phone, unsigned, never
#                                       exported or sent (checks the archive builds)
#
# --dry-run and --unsigned go with either of the first two. Every upload is Jamie's call
# (docs/DISTRIBUTION.md).
#
# Needs the team in Config/Signing.local.xcconfig and, from a shell without Xcode's
# sign-in, an App Store Connect API key: a team key with the Admin role, its
# AuthKey_<key id>.p8 in ~/.appstoreconnect/private_keys, and its ids in
# Config/AppStoreConnect.local. Git ignores both files:
#   DEVELOPMENT_TEAM = <team id>          (Config/Signing.local.xcconfig)
#   ASC_KEY_ID=<key id>                   (Config/AppStoreConnect.local)
#   ASC_ISSUER_ID=<issuer id>
# Throwing Wood's two files are the same team and key, so copying them over works.
#
# Signing is automatic and takes the project's own settings, entitlements included
# (CODE_SIGN_ENTITLEMENTS, when the target has one), so nothing here names a capability.
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
cd "$root"

options=Config/ExportOptions-TestFlight.plist
external="" dry="" unsigned=""
for arg in "$@"; do
  case $arg in
    --external) external=1 ;;
    --dry-run) dry=1 ;;
    --unsigned) unsigned=1 ;;
    *) echo "Usage: scripts/testflight.sh [--external] [--dry-run] [--unsigned]" >&2; exit 64 ;;
  esac
done

commit=$(git rev-parse HEAD)
version=$(scripts/version.sh)
build=$(git rev-list --count "$commit")

check_source() {
  local checkout=$1 head changes
  head=$(git -C "$checkout" rev-parse HEAD) || return 1
  changes=$(git -C "$checkout" status --porcelain) || return 1
  if [[ $head != "$commit" || -n $changes ]]; then
    echo "Expected a clean checkout of $commit in $checkout. Stopping the upload." >&2
    return 1
  fi
}

if [[ -z $unsigned ]] &&
  ! grep -qE '^[[:space:]]*DEVELOPMENT_TEAM[[:space:]]*=[[:space:]]*[A-Z0-9]{10}' Config/Signing.local.xcconfig 2>/dev/null; then
  echo "Put DEVELOPMENT_TEAM = <your team ID> in Config/Signing.local.xcconfig first." >&2
  exit 1
fi
check_source "$root"
git fetch -q origin main
if ! git merge-base --is-ancestor "$commit" origin/main; then
  echo "This commit isn't on main. TestFlight builds come from main." >&2
  exit 1
fi

auth=()
if [[ -z $unsigned && -f Config/AppStoreConnect.local ]]; then
  key_id=$(sed -nE 's/^ASC_KEY_ID=([A-Z0-9]+)$/\1/p' Config/AppStoreConnect.local)
  issuer=$(sed -nE 's/^ASC_ISSUER_ID=([0-9a-f-]+)$/\1/p' Config/AppStoreConnect.local)
  key=$HOME/.appstoreconnect/private_keys/AuthKey_$key_id.p8
  if [[ -z $key_id || -z $issuer || ! -f $key ]]; then
    echo "Config/AppStoreConnect.local needs ASC_KEY_ID and ASC_ISSUER_ID, and the key in ~/.appstoreconnect/private_keys." >&2
    exit 1
  fi
  auth=(-authenticationKeyPath "$key" -authenticationKeyID "$key_id" -authenticationKeyIssuerID "$issuer")
fi

out=$root/build/testflight/$version-$build
audience="the Dev group only"
[[ -n $external ]] && audience="the Dev group, and the Beta group and the App Store once Apple's review passes it"
echo "Pitchside $version, build $build ($commit), for $audience"
echo "Archive and export in ${out#"$root"/}"
if [[ -n $unsigned ]]; then
  echo "Unsigned: archive only, nothing exported or sent."
elif [[ ${#auth[@]} -gt 0 ]]; then
  echo "Signing with the App Store Connect API key in Config/AppStoreConnect.local."
else
  echo "Signing with the account signed in to Xcode (no Config/AppStoreConnect.local)."
fi
if [[ -n $dry ]]; then
  echo "Dry run: nothing built or sent."
  exit 0
fi

mkdir -p "$out"
out=$(mktemp -d "$out/attempt.XXXXXX")
if [[ -n $unsigned ]]; then
  xcodebuild -project Pitchside.xcodeproj -scheme Pitchside -configuration Release \
    -destination 'generic/platform=iOS' -archivePath "$out/Pitchside.xcarchive" \
    -derivedDataPath "$out/dd" CODE_SIGNING_ALLOWED=NO -quiet archive
  plutil -p "$out/Pitchside.xcarchive/Products/Applications/Pitchside.app/Info.plist" |
    grep -E 'CFBundle(ShortVersionString|Version|Identifier)"'
  echo "Archived, unsigned. Nothing was sent."
  exit 0
fi
echo "Release evidence: $out"
scripts/local-check.sh "$commit" 2>&1 | tee "$out/full-suite.log"
check_source "$root"

# Archive the tested tree. Only its ignored signing configuration comes from the
# developer checkout; build products and test evidence go in the attempt directory.
tmp=$(mktemp -d "${TMPDIR:-/tmp}/pitchside-release.XXXXXX")
source_tree=$tmp/pitchside
cleanup() {
  cd "$root"
  git worktree remove --force "$source_tree" 2>/dev/null || true
  rm -rf "$tmp"
}
trap cleanup EXIT
trap 'exit 130' HUP INT TERM
git worktree add --quiet --detach "$source_tree" "$commit"
ln -s "$root/Config/Signing.local.xcconfig" "$source_tree/Config/Signing.local.xcconfig"
cd "$source_tree"
options=$source_tree/$options
if [[ -n $external ]]; then
  # Apple: builds uploaded as internal only "can only be added to internal tester
  # groups", so a build for outside testers and the App Store leaves the key out.
  cp "$options" "$out/ExportOptions-external.plist"
  options=$out/ExportOptions-external.plist
  plutil -remove testFlightInternalTestingOnly "$options"
fi
xcodebuild -project Pitchside.xcodeproj -scheme Pitchside -configuration Release \
  -destination 'generic/platform=iOS' -archivePath "$out/Pitchside.xcarchive" \
  -derivedDataPath "$out/dd" -allowProvisioningUpdates ${auth[@]+"${auth[@]}"} -quiet archive
info="$out/Pitchside.xcarchive/Products/Applications/Pitchside.app/Info.plist"
if [[ $(plutil -extract PitchsideCommit raw "$info") != "$commit" ||
      $(plutil -extract CFBundleVersion raw "$info") != "$build" ||
      $(plutil -extract CFBundleShortVersionString raw "$info") != "$version" ]]; then
  echo "The archive does not identify tested commit $commit, version $version, build $build." >&2
  exit 1
fi
check_source "$source_tree"
check_source "$root"
xcodebuild -exportArchive -archivePath "$out/Pitchside.xcarchive" \
  -exportOptionsPlist "$options" -exportPath "$out/export" \
  -allowProvisioningUpdates ${auth[@]+"${auth[@]}"}
echo "Uploaded. App Store Connect takes a few minutes to process it; then it is in TestFlight."
description="Pitchside $version build $build uploaded after full suite"
status=(gh api --silent -X POST "repos/jthingelstad/pitchside/statuses/$commit"
  -f state=success -f context=release-tests -f "description=$description")
{
  echo "$description"
  echo "Commit: $commit"
  echo "Upload completed (UTC): $(date -u +%FT%TZ)"
  echo "To record the GitHub status if the request failed, run:"
  printf '%q ' "${status[@]}"
  echo
} > "$out/upload-receipt.txt"
if ! "${status[@]}"; then
  echo "Apple accepted the upload. To retry only the GitHub status, use the command in $out/upload-receipt.txt." >&2
  exit 1
fi
echo "Recorded release-tests for $commit."
