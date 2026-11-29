#!/bin/bash
# The full suite on this Mac, for one pushed commit, posted to GitHub as the
# `local-tests` commit status on that commit. Everything the full run on main
# (.github/workflows/full.yml) runs, nothing dropped: the vendored engine and
# notation checks, the PitchsideKit tests, and every scoring journey in
# scripts/scoring-journeys.txt on a simulator, one after another.
#
#   scripts/local-check.sh [commit]     default HEAD
#
# It refuses a commit no branch on origin contains, builds in a fresh git
# worktree of exactly that commit (with pk-kubb-score at the commit's PKTAG
# beside it, from the sibling checkout; both removed after), and posts success
# only when every phase passed in this run. Posting is its last step.
#
# The simulator: an existing device, never a new one. It refuses to start while
# two simulators are booted, or when its device is already booted (someone
# else's), boots its device itself and shuts it down when done.
#
#   LOCAL_CHECK_SECONDS   the whole run's limit (default 3600)
#   LOCAL_CHECK_DEVICE    device name (default "iPhone 17") or UDID
#   LOCAL_CHECK_OS        its iOS version (default the newest installed). The
#                         iOS 26.2 simulator crashes in JavaScriptCore on a
#                         macOS 27 host (AGENTS.md); main's full run keeps 26.2.
#   PK_KUBB_SCORE         the pk-kubb-score checkout (default ../pk-kubb-score)
set -uo pipefail

context=local-tests
limit=${LOCAL_CHECK_SECONDS:-3600}
here=$(cd "$(dirname "$0")/.." && pwd)
device=${LOCAL_CHECK_DEVICE:-iPhone 17}
started=$SECONDS

say() { printf '%s\n' "$*" >&2; }
die() { say "local-check: $*"; exit 2; }

common=$(git -C "$here" rev-parse --path-format=absolute --git-common-dir) || die "could not locate the main checkout"
pk=${PK_KUBB_SCORE:-$(dirname "$common")/../pk-kubb-score}

command -v gh >/dev/null || die "gh is needed to post the status"
command -v timeout >/dev/null || die "timeout (coreutils) is needed"
gh auth status >/dev/null 2>&1 || die "gh is not signed in"

sha=$(git -C "$here" rev-parse --verify --quiet "${1:-HEAD}^{commit}") || die "no commit ${1:-HEAD}"
git -C "$here" fetch --quiet --prune origin || die "could not fetch origin"
[[ -n $(git -C "$here" for-each-ref --contains="$sha" --format="%(refname)" refs/remotes/origin/ 2>/dev/null) ]] ||
  die "$sha is on no branch on origin: push it first, so the status lands on what others see"
slug=$(cd "$here" && gh repo view --json nameWithOwner --jq .nameWithOwner) || die "could not name the repository"
xcode=$(xcodebuild -version 2>/dev/null | tr '\n' ' ' | sed -E 's/ Build version / (/; s/ $/)/')
[[ -n $xcode ]] || die "no Xcode"
pktag=$(git -C "$here" show "$sha:scripts/vendor-notation.sh" | sed -nE 's/^PKTAG=([^ #]+).*/\1/p')
[[ -n $pktag ]] || die "no PKTAG in that commit's scripts/vendor-notation.sh"
git -C "$pk" fetch --quiet --tags origin 2>/dev/null
git -C "$pk" rev-parse --verify --quiet "refs/tags/$pktag^{commit}" >/dev/null || die "no $pktag in $pk"

# The device: an existing one, shut down, with two booted at most on this Mac.
# From the JSON listing: a row's name holds parentheses of its own at times, so the
# text listing is not parsed. Prints "<udid> <state>" of the device asked for.
pick() { # <name or udid> <iOS version or empty for the newest>
  xcrun simctl list devices available -j | python3 -c '
import json, re, sys
want, os_ = sys.argv[1], sys.argv[2]
runtimes = {}
for rt, devs in json.load(sys.stdin)["devices"].items():
    m = re.search(r"\.SimRuntime\.iOS-(\d+)-(\d+)", rt)
    if m:
        runtimes.setdefault((int(m[1]), int(m[2])), []).extend(devs)
for d in (d for devs in runtimes.values() for d in devs):
    if d["udid"] == want:
        print(d["udid"], d["state"]); sys.exit()
if not runtimes: sys.exit()
key = tuple(int(x) for x in os_.split(".")[:2]) if os_ else max(runtimes)
for d in runtimes.get(key, []):
    if d["name"] == want:
        print(d["udid"], d["state"]); sys.exit()
' "$1" "$2"
}
device_ready() {
  local listing booted found state
  listing=$(xcrun simctl list devices booted) || return 1
  booted=$(grep -c '(Booted)' <<< "$listing")
  if (( booted >= 2 )); then say "$booted simulators are booted already"; return 1; fi
  read -r found state <<< "$(pick "$1" "${LOCAL_CHECK_OS:-}")"
  if [[ -z $found ]]; then say "no $1 on iOS ${LOCAL_CHECK_OS:-newest}"; return 1; fi
  if [[ $state != Shutdown ]]; then say "device $found is $state"; return 1; fi
  printf '%s\n' "$found"
}
udid=$(device_ready "$device") || die "name an available, shut-down simulator with LOCAL_CHECK_DEVICE"

post() { # <state> <description>
  gh api --silent -X POST "repos/$slug/statuses/$sha" \
    -f state="$1" -f context="$context" -f description="${2:0:140}"
}

tmp=$(mktemp -d "${TMPDIR:-/tmp}/pitchside-local-check.XXXXXX")
work=$tmp/pitchside
booted_here=0
cleanup() {
  (( booted_here )) && xcrun simctl shutdown "$udid" 2>/dev/null
  booted_here=0
  git -C "$here" worktree remove --force "$work" 2>/dev/null
  git -C "$pk" worktree remove --force "$tmp/pk-kubb-score" 2>/dev/null
  rm -rf "$tmp"
}
interrupted() {
  cleanup
  post failure "interrupted after $(( (SECONDS - started) / 60 ))m, $xcode"
  exit 130
}
trap interrupted INT TERM HUP

git -C "$here" worktree add --quiet --detach "$work" "$sha" &&
  git -C "$pk" worktree add --quiet --detach "$tmp/pk-kubb-score" "refs/tags/$pktag" ||
  { cleanup; die "could not make the worktrees"; }
say "local-check: $slug at $sha, $xcode, device $udid, in $work"
post pending "running on a Mac, $xcode" || say "local-check: could not post pending (going on)"

result=success
failed=""
timings=()
phase() { # <name> <command...>
  local name=$1 t0=$SECONDS left
  shift
  left=$(( limit - (SECONDS - started) ))
  if (( left <= 0 )); then
    result=failure; failed=${failed:-"$name (out of time)"}; timings+=("$name: not run"); return 1
  fi
  say ""
  say "== $name"
  (cd "$work" && timeout "$left" "$@")
  local code=$?
  timings+=("$name: $(( SECONDS - t0 ))s$( (( code )) && echo ", FAILED ($code)")")
  if (( code )); then result=failure; failed=${failed:-$name}; fi
  return "$code"
}

journeys=$(sed -nE 's/^[0-9]+ +(test[A-Za-z0-9_]+) *$/\1/p' "$work/scripts/scoring-journeys.txt")
[[ -n $journeys ]] || { cleanup; post failure "no journeys in scripts/scoring-journeys.txt"; exit 1; }
only=()
for t in $journeys; do only+=("-only-testing:PitchsideUITests/ScoringTests/$t"); done

phase "vendored engine" scripts/vendor-engine.sh check
phase "vendored notation" env PK_KUBB_SCORE="$tmp/pk-kubb-score" scripts/vendor-notation.sh check
# The reader comparison silently skips Node or an unavailable archive.
if phase "reader prerequisites" node -e 'require("fs").readdirSync(process.argv[1])' "$tmp/pk-kubb-score/games"; then
  phase "kit tests" swift test --package-path PitchsideKit
fi
if device_ready "$udid" >/dev/null; then
  if phase "simulator boot" xcrun simctl boot "$udid"; then
    booted_here=1
    if phase "simulator ready" xcrun simctl bootstatus "$udid"; then
      phase "scoring journeys" xcodebuild -project Pitchside.xcodeproj -scheme Pitchside \
        -destination "id=$udid" -derivedDataPath build/dd -parallel-testing-enabled NO \
        "${only[@]}" CODE_SIGNING_ALLOWED=NO test
    fi
  fi
else
  result=failure
  failed=${failed:-"simulator unavailable"}
fi

trap - INT TERM HUP
cleanup
took=$(( SECONDS - started ))
say ""
say "== timings"
for t in "${timings[@]}"; do say "  $t"; done
say "  total: ${took}s"
if [[ $result == success ]]; then
  post success "full suite passed in $((took / 60))m$((took % 60))s, $xcode" || die "the suite passed but the status could not be posted"
  say "local-check: posted success to $sha"
  exit 0
fi
post failure "$failed failed, after $((took / 60))m$((took % 60))s, $xcode" || die "the suite failed and the status could not be posted"
say "local-check: posted failure to $sha ($failed)"
exit 1
