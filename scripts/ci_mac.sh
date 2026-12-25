#!/usr/bin/env bash
# The checks that need a Mac: the session search tests, a Debug build, and the Swift logic probe.
# They run on a dev Mac because GitHub's macOS runners often never arrive.
#
#   scripts/ci_mac.sh --post [commit]   check the commit (default HEAD) merged with origin/main,
#                                       and post the result on it as the "Mac checks" status.
#                                       Parts the changes cannot affect are skipped.
#   scripts/ci_mac.sh [commit]          the same, without posting
#   scripts/ci_mac.sh --here            check this checkout as it is, everything (GitHub's job)
#
# It builds and runs the commit's code on this Mac: never use it on a PR from a fork.
set -euo pipefail

# Floors equal the current counts, so a section or test that stops running turns this red.
EXPECTED_ASSERTIONS=3072
EXPECTED_SEARCH_TESTS=84

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
STATUS_NAME="Mac checks"
DEADLINE=1800
LSREGISTER=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister

fail() { echo "error: $*" >&2; exit 1; }

search_tests() {
  local files passed
  files=$(sed -n 's/^  MACOS_TEST_FILES: "\(.*\)"/\1/p' .github/workflows/ci.yml)
  [[ -n "$files" ]] || fail "no MACOS_TEST_FILES in ci.yml"
  # shellcheck disable=SC2086  # splitting the list into words is the point
  node --test --test-reporter=tap $files >"$logs/search.log" 2>&1 ||
    { tail -40 "$logs/search.log" >&2; fail "session search tests failed"; }
  # The last match: captured test output is prefixed with "# " too.
  passed=$(awk '/^# pass [0-9]+$/ { v = $3 } END { if (v != "") print v }' "$logs/search.log")
  # Node exits 0 over a file with no tests.
  [[ -n "$passed" && "$passed" -ge "$EXPECTED_SEARCH_TESTS" ]] ||
    fail "${passed:-0} session search tests passed, expected at least $EXPECTED_SEARCH_TESTS"
  echo "$passed search tests"
}

# The assertion floor cannot see a new section that nothing calls.
probe_sections() {
  local f=Sources/Canopy/_SidebarLogicProbe.swift defined called
  defined=$(sed -nE 's/^    private static func (section[0-9]+)\(\).*/\1/p' "$f" | sort)
  called=$(sed -nE 's/^        (section[0-9]+)\(\)$/\1/p' "$f" | sort)
  [[ -n "$defined" && "$defined" == "$called" ]] || {
    diff <(echo "$defined") <(echo "$called") >&2 || true
    fail "probe sections defined and called in runAllTests() differ"
  }
}

# Debug, because the probe is compiled out of Release and the app would then launch for real.
# Signed like build_debug_stable.sh where its certificate exists: an ad-hoc build is a new app to
# the Keychain every time, and the probe then waits on a password dialog. A GitHub runner has neither.
build_app() {
  local cert team
  cert=$(sed -n 's/^CERT_CN="\(.*\)"/\1/p' scripts/build_debug_stable.sh)
  team=$(sed -n 's/^TEAM_ID="\(.*\)"/\1/p' scripts/build_debug_stable.sh)
  [[ -n "$cert" && -n "$team" ]] || fail "no CERT_CN or TEAM_ID in build_debug_stable.sh"
  if ! grep -qF "\"$cert\"" <<<"$(security find-identity -v -p codesigning)"; then
    [[ -n "${GITHUB_ACTIONS:-}" ]] || fail "the certificate $cert is not in this Mac's keychain"
    cert="-"
    team=""
  fi
  xcodegen generate >"$logs/build.log" 2>&1 &&
    xcodebuild \
      -project Canopy.xcodeproj \
      -scheme Canopy \
      -configuration Debug \
      -destination 'platform=macOS' \
      -derivedDataPath "$derived" \
      -clonedSourcePackagesDirPath "$packages" \
      -quiet \
      CODE_SIGN_STYLE=Manual \
      CODE_SIGN_IDENTITY="$cert" \
      DEVELOPMENT_TEAM="$team" \
      PROVISIONING_PROFILE_SPECIFIER="" \
      build >>"$logs/build.log" 2>&1 ||
    { grep 'error:' "$logs/build.log" >&2 || tail -40 "$logs/build.log" >&2; fail "the build failed"; }
}

run_probe() {
  local status=0 passed pid watchdog
  CANOPY_RUN_LOGIC_PROBE=1 "$app/Contents/MacOS/Canopy" >"$logs/probe.log" 2>&1 &
  pid=$!
  (for _ in $(seq 300); do sleep 1; kill -0 "$pid" 2>/dev/null || exit 0; done; kill -KILL "$pid") >/dev/null 2>&1 &
  watchdog=$!
  wait "$pid" || status=$?
  wait "$watchdog" || true
  # The last match: the summary is the last line the probe writes.
  passed=$(awk '/^--- [0-9]+ passed/ { v = $2 } END { if (v != "") print v }' "$logs/probe.log")
  # No summary is a crash or a launch failure, not a failed assertion.
  [[ -n "$passed" ]] || { tail -20 "$logs/probe.log" >&2; fail "the probe wrote no '--- N passed' line (exit $status)"; }
  [[ "$status" -eq 0 ]] || { grep '^  FAIL ' "$logs/probe.log" >&2 || true; fail "the probe exited $status"; }
  [[ "$passed" -ge "$EXPECTED_ASSERTIONS" ]] ||
    fail "the probe ran $passed assertions, expected at least $EXPECTED_ASSERTIONS. If some were removed on purpose, lower EXPECTED_ASSERTIONS in scripts/ci_mac.sh"
  if [[ "$passed" -gt "$EXPECTED_ASSERTIONS" ]]; then
    echo "warning: raise EXPECTED_ASSERTIONS in scripts/ci_mac.sh to $passed, or the new assertions can vanish unnoticed" >&2
  fi
  echo "$passed assertions"
}

app_checks() { probe_sections; build_app; run_probe; }

# Every check on this checkout, in a temporary folder that stays when one fails.
check_here() {
  work=$(mktemp -d "${TMPDIR:-/tmp}/canopy-ci-run.XXXXXX")
  logs="$work/logs"
  mkdir "$logs"
  derived="$work/derived"
  app="$derived/Build/Products/Debug/Canopy.app"
  packages="${CI_MAC_PACKAGES:-$ROOT_DIR/.spm-cache}"
  trap finish_here EXIT
  cd "$ROOT_DIR"
  # Not beside the build: some search tests have time limits.
  if [[ "${CI_MAC_SEARCH:-1}" == 1 ]]; then search_tests; else echo "search tests not needed"; fi
  if [[ "${CI_MAC_APP:-1}" == 1 ]]; then probe_sections; build_app; run_probe; else echo "app checks not needed"; fi
}

finish_here() {
  local rc=$?
  # The build registers the app with LaunchServices, under the Debug build's bundle id.
  if [[ -d "$app" ]]; then "$LSREGISTER" -u "$app" 2>/dev/null || true; fi
  if [[ $rc -eq 0 ]]; then rm -rf "$work"; else rm -rf "$derived"; echo "logs: $logs" >&2; fi
  exit "$rc"
}

post_status() {
  [[ "$post" == 1 ]] || return 0
  gh api "repos/$repo/statuses/$sha" -f state="$1" -f context="$STATUS_NAME" -f description="$2" >/dev/null ||
    { echo "error: could not post the status; is $sha pushed?" >&2; return 1; }
}

finish() {
  local rc=$?
  trap '' INT TERM HUP
  cd "$ROOT_DIR"
  # The checks run in a process group of their own, so the build and the probe go with them.
  if [[ -n "$child" ]] && kill -TERM -- "-$child" 2>/dev/null; then
    sleep 2
    kill -KILL -- "-$child" 2>/dev/null || true
  fi
  # Still pending here means it did not get to the end.
  if [[ "$pending" == 1 ]]; then post_status failure "Failed on a dev Mac" || true; fi
  if [[ -e "$tree" ]]; then git worktree remove --force "$tree" || true; fi
  if [[ "$locked" == 1 ]]; then rm -f "$LOCK"; fi
  rm -rf "$work"
  exit "$rc"
}

post=0
case "${1:-}" in
  --here) check_here; exit 0 ;;
  --post) post=1; shift ;;
  -*) fail "unknown option $1" ;;
esac

LOCK="${TMPDIR:-/tmp}/canopy-ci.lock"
work=$(mktemp -d "${TMPDIR:-/tmp}/canopy-ci.XXXXXX")
tree="$work/tree"
child=""
pending=0
locked=0
trap finish EXIT
trap 'exit 130' INT TERM HUP

cd "$ROOT_DIR"
sha=$(git rev-parse --verify "${1:-HEAD}^{commit}")
git fetch -q origin main
base=$(git merge-base origin/main "$sha")
# In the jj checkout HEAD is main, not the PR.
[[ "$base" != "$sha" ]] || fail "${sha:0:7} is already in origin/main; pass the PR's commit"
echo "checking $(git log -1 --format='%h %s' "$sha")"
if [[ "$post" == 1 ]]; then
  repo=$(gh repo view --json nameWithOwner --jq .nameWithOwner) || fail "gh could not name the repository"
fi

# Only paths known not to matter are skipped, so a new kind of file gets checked. `-z`, because
# git quotes unusual names otherwise.
need_app=0
need_search=0
mac_tests=" $(git show "$sha:.github/workflows/ci.yml" | sed -n 's/^  MACOS_TEST_FILES: "\(.*\)"/\1/p') "
git diff -z --name-only --no-renames "$base" "$sha" >"$work/changed"
while IFS= read -r -d '' file; do
  if [[ "$mac_tests" == *" $file "* ]]; then need_search=1; continue; fi
  case "$file" in
    Resources/vscode-shim/*) ;;
    Resources/*) need_app=1; need_search=1 ;;
    Sources/* | project.yml) need_app=1 ;;
    .github/*) need_search=1 ;;
    test/* | docs/* | images/* | *.md) ;;
    *) need_app=1; need_search=1 ;;
  esac
done <"$work/changed"

if [[ "$need_app$need_search" == 00 ]]; then
  post_status success "Nothing to check: no change here affects the Mac app"
  echo "nothing to check"
  exit 0
fi

post_status pending "Running on a dev Mac"
pending=$post

# One run at a time: the probe writes real UserDefaults, and the package cache is shared.
until shlock -f "$LOCK" -p $$; do
  [[ -n "${told:-}" ]] || echo "waiting for another run"
  told=1
  sleep 3
done
locked=1

# A clean checkout merged with main, like GitHub's PR job.
git worktree add -q --detach "$tree" "$sha"
git -C "$tree" merge -q --no-commit --no-ff origin/main >"$work/merge.log" 2>&1 ||
  { cat "$work/merge.log" >&2; fail "origin/main does not merge cleanly into ${sha:0:7}"; }

# The merged tree's own copy, so its floors apply and not this checkout's.
set -m
CI_MAC_APP=$need_app CI_MAC_SEARCH=$need_search CI_MAC_PACKAGES="$HOME/Library/Caches/canopy-ci/packages" \
  "$tree/scripts/ci_mac.sh" --here >"$work/summary" &
child=$!
set +m
for ((i = 0; i < DEADLINE; i++)); do
  kill -0 "$child" 2>/dev/null || break
  sleep 1
done
((i < DEADLINE)) || fail "not finished after $DEADLINE seconds"
wait "$child" || fail "${sha:0:7} failed"

summary=$(paste -sd, "$work/summary")
pending=0
for try in 1 2 3; do
  post_status success "Passed: ${summary//,/, }" && break
  [[ $try -lt 3 ]] || fail "the checks passed, but the status could not be posted"
  sleep 5
done
echo "passed: ${summary//,/, }"
