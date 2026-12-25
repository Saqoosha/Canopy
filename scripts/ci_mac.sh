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
# It builds and runs the commit's code on this Mac: read a stranger's PR before using it on one.
set -euo pipefail

# Floors equal the current counts, so a section or test that stops running turns this red.
EXPECTED_ASSERTIONS=3072
EXPECTED_SEARCH_TESTS=84

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
STATUS_NAME="Mac checks"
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
# Ad-hoc signed: the probe exits before anything that needs a TCC grant.
build_app() {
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
      CODE_SIGN_IDENTITY="-" \
      DEVELOPMENT_TEAM="" \
      build >>"$logs/build.log" 2>&1 ||
    { grep 'error:' "$logs/build.log" >&2 || tail -40 "$logs/build.log" >&2; fail "the build failed"; }
}

run_probe() {
  local status=0 passed pid watchdog
  CANOPY_RUN_LOGIC_PROBE=1 "$app/Contents/MacOS/Canopy" >"$logs/probe.log" 2>&1 &
  pid=$!
  (for _ in $(seq 300); do sleep 1; kill -0 "$pid" 2>/dev/null || exit 0; done; kill "$pid") >/dev/null 2>&1 &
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

# The search tests run beside the build. Both are subshells, so `set -e` and `fail` work in them.
run_checks() {
  local pids="" pid ok=1
  : >"$logs/summary"
  if [[ "$need_search" == 1 ]]; then (search_tests >>"$logs/summary") & pids="$!"; fi
  if [[ "$need_app" == 1 ]]; then (app_checks >>"$logs/summary") & pids="$pids $!"; fi
  for pid in $pids; do wait "$pid" || ok=0; done
  [[ "$ok" == 1 ]]
}

post_status() {
  [[ "$post" == 1 ]] || return 0
  gh api "repos/$repo/statuses/$sha" -f state="$1" -f context="$STATUS_NAME" -f description="$2" >/dev/null 2>"$logs/post.log" ||
    { cat "$logs/post.log" >&2; echo "error: could not post the status; is $sha pushed?" >&2; return 1; }
}

post=0
here=0
case "${1:-}" in
  --post) post=1; shift ;;
  --here) here=1; shift ;;
  -*) fail "unknown option $1" ;;
esac

work=$(mktemp -d "${TMPDIR:-/tmp}/canopy-ci.XXXXXX")
logs="$work/logs"
mkdir "$logs"
derived="$work/derived"
app="$derived/Build/Products/Debug/Canopy.app"
tree="$work/tree"
sha=""
posted_pending=0

finish() {
  local rc=$?
  trap - EXIT
  cd "$ROOT_DIR"
  # An interrupted run must not leave the status pending for good.
  if [[ $rc -ne 0 && "$posted_pending" == 1 ]]; then post_status failure "Failed on a dev Mac" || true; fi
  # The build registers the app with LaunchServices, under the Debug build's bundle id.
  if [[ -d "$app" ]]; then "$LSREGISTER" -u "$app" 2>/dev/null || true; fi
  if [[ -e "$tree" ]]; then git -C "$ROOT_DIR" worktree remove --force "$tree" || true; fi
  if [[ $rc -eq 0 ]]; then rm -rf "$work"; else rm -rf "$derived"; echo "logs: $logs" >&2; fi
  exit "$rc"
}
trap finish EXIT
trap 'exit 130' INT TERM

need_app=1
need_search=1
cd "$ROOT_DIR"

if [[ "$here" == 1 ]]; then
  packages="$ROOT_DIR/.spm-cache"
  run_checks
  paste -sd, "$logs/summary"
  exit 0
fi

packages="$HOME/Library/Caches/canopy-ci/packages"
mkdir -p "$packages"
sha=$(git rev-parse --verify "${1:-HEAD}^{commit}")
git fetch -q origin main
base=$(git merge-base origin/main "$sha")
# Only paths known not to matter are skipped, so a new kind of file gets checked. `-z`, because
# git quotes unusual names otherwise. An empty diff leaves both at 0.
need_app=0
need_search=0
git diff -z --name-only --no-renames "$base" "$sha" >"$logs/changed"
while IFS= read -r -d '' file; do
  case "$file" in
    Resources/vscode-shim/*) ;;
    Resources/*) need_app=1; need_search=1 ;;
    Sources/* | project.yml) need_app=1 ;;
    test/find-sessions* | .github/*) need_search=1 ;;
    test/* | docs/* | images/* | *.md) ;;
    *) need_app=1; need_search=1 ;;
  esac
done <"$logs/changed"

repo=""
if [[ "$post" == 1 ]]; then repo=$(gh repo view --json nameWithOwner --jq .nameWithOwner 2>/dev/null); fi

if [[ "$need_app$need_search" == 00 ]]; then
  post_status success "Nothing to check: no change here affects the Mac app"
  echo "nothing to check"
  exit 0
fi

post_status pending "Running on a dev Mac"
posted_pending=$post

# Merged with main, like GitHub's PR job, and a clean checkout, so no local file helps it pass.
git worktree add -q --detach "$tree" "$sha"
cd "$tree"
git merge -q --no-commit --no-ff origin/main >"$logs/merge.log" 2>&1 ||
  { cat "$logs/merge.log" >&2; fail "origin/main does not merge cleanly into ${sha:0:7}"; }

run_checks
summary=$(paste -sd, "$logs/summary")
post_status success "Passed: ${summary//,/, }"
posted_pending=0
echo "passed: ${summary//,/, }"
