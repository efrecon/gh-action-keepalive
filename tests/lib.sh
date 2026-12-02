# shellcheck shell=sh

# Shared harness for the test suites: isolated git setup, test runner, assertions and fixtures.
# Test functions run in their own subshell, so their variables need no unset.

set -eu
# shellcheck disable=SC3040 # now part of POSIX, but not everywhere yet!
if set -o | grep -q 'pipefail'; then set -o pipefail; fi

# Shell, possibly with options, that runs activity.sh
: "${TEST_SHELL:=sh}"


ROOTDIR=$(cd -P -- "$(dirname -- "$0")/.." && pwd -P)
SCRIPT="$ROOTDIR/activity.sh"
WORKDIR=$(mktemp -d)
trap 'rm -rf "$WORKDIR"' EXIT
LAST_LOG="$WORKDIR/last.log"
COUNT=0
FAILED=0

# Seconds back for stale commits, and the inactivity timeout they exceed
STALE=86400
TIMEOUT=3600

# Scripts annotate GitHub runs only where a test asks for it, through GITHUB_ACTIONS_TEST.
unset GITHUB_ACTIONS

# Keep the user's and the runner's git configuration out of the tests.
export HOME="$WORKDIR/home"
export GIT_CONFIG_NOSYSTEM=1
export GIT_CONFIG_GLOBAL="$HOME/.gitconfig"
mkdir -p "$HOME"
git config --global user.name "Tester"
git config --global user.email "tester@example.com"
git config --global init.defaultBranch main
git config --global advice.detachedHead false
git config --global commit.gpgsign false


# Run test function $2, named $1, in a subshell within its own directory. Exit code 77 skips it.
run_test() {
  COUNT=$(( COUNT + 1 ))
  _rt_dir="$WORKDIR/t$COUNT"
  mkdir -p "$_rt_dir"
  set +e
  ( set -e; cd "$_rt_dir"; "$2" ) > "$_rt_dir.log" 2>&1
  _rt_rc=$?
  set -e
  case "$_rt_rc" in
    0) printf 'ok %d - %s\n' "$COUNT" "$1";;
    77) printf 'ok %d - %s # SKIP\n' "$COUNT" "$1";;
    *)
      printf 'not ok %d - %s\n' "$COUNT" "$1"
      sed 's/^/#   /' "$_rt_dir.log"
      FAILED=$(( FAILED + 1 ))
      ;;
  esac
  unset _rt_dir _rt_rc
}


# Print the plan and exit 1 when any test failed.
finish() {
  printf '1..%d\n' "$COUNT"
  [ "$FAILED" -eq 0 ] || { printf '# %d of %d tests failed\n' "$FAILED" "$COUNT"; exit 1; }
}


fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }
skip_without() { command -v "$1" >/dev/null 2>&1 || exit 77; }


# Fail unless $1 (expected) equals $2 (actual), $3 describes the check.
assert_eq() {
  [ "$1" = "$2" ] || fail "${3:-value}: expected '$1', got '$2'"
}


# Fail unless file $1 contains the literal text $2.
assert_contains() {
  grep -qF -- "$2" "$1" || fail "$1 does not contain '$2'"
}


# Fail unless file $1 lacks the literal text $2.
assert_lacks() {
  ! grep -qF -- "$2" "$1" || fail "$1 contains '$2'"
}


# Run the command after $1 with errexit, and fail unless it exits with status $1. Output goes to LAST_LOG.
assert_status() {
  _as_want=$1
  shift
  set +e
  ( set -e; "$@" ) > "$LAST_LOG" 2>&1
  _as_rc=$?
  set -e
  [ "$_as_rc" -eq "$_as_want" ] || { cat "$LAST_LOG" >&2; fail "$*: expected status $_as_want, got $_as_rc"; }
  unset _as_want _as_rc
}


# Run script $1 with the test shell and the remaining arguments.
run_sh() {
  # shellcheck disable=SC2086 # TEST_SHELL may carry options, e.g. "bash --posix"
  $TEST_SHELL "$@"
}


# Run activity.sh with the test shell and the given arguments.
run_script() { run_sh "$SCRIPT" "$@"; }


# Run cleanup.sh with the test shell and the given arguments.
run_cleanup() { run_sh "$ROOTDIR/cleanup.sh" "$@"; }


# Run move-tag.sh with the test shell and the given arguments, outside GitHub Actions unless the caller says so.
run_major() {
  GITHUB_ACTIONS="${GITHUB_ACTIONS_TEST:-}" run_sh "$ROOTDIR/.github/workflows/helpers/move-tag.sh" "$@"
}


# Run activity.sh on the default liveness file, or workflow $1, in the current clone.
run_activity() {
  GITHUB_ACTIONS="${GITHUB_ACTIONS_TEST:-}" ACTIVITY_BRANCH=main ACTIVITY_TIMEOUT="$TIMEOUT" \
    run_script -v -- "${1:-}" owner/repo
}


# Commit file $1 as is in the current repository, dated $2 seconds back.
commit_dated() {
  _cd_date="$(( $(date +%s) - ${2:-0} )) +0000"
  git add "$1"
  GIT_AUTHOR_DATE="$_cd_date" GIT_COMMITTER_DATE="$_cd_date" git commit -q -m "Change $1"
  unset _cd_date
}


# Commit a change to file $1 in the current repository, dated $2 seconds back.
commit_at() {
  mkdir -p "$(dirname "$1")"
  date +%s >> "$1"
  commit_dated "$@"
}


# Create remote.git in the current directory: main with 3 stale commits, feature with one more.
make_remote() {
  REMOTE="file://$PWD/remote.git"
  git init -q --bare remote.git
  git clone -q "$REMOTE" seed 2>/dev/null
  (
    cd seed
    commit_at a.txt "$STALE"
    commit_at a.txt "$STALE"
    commit_at a.txt "$STALE"
    git push -q origin HEAD:main
    git switch -q -c feature
    commit_at b.txt "$STALE"
    git push -q origin feature
  )
  rm -rf seed
}


# Print the commit of branch $1 in remote.git.
remote_head() {
  git --git-dir="${REMOTE#file://}" rev-parse "refs/heads/$1"
}


# Push a commit to file $1 on remote main from clone "other", created when missing.
push_other() {
  [ -d other ] || git clone -q "$REMOTE" other
  (
    cd other
    git pull -q origin main
    commit_at "$1"
    git push -q origin HEAD:main
  )
}


# Make the remote refuse every push.
reject_pushes() {
  printf '#!/bin/sh\necho "push refused by test" >&2\nexit 1\n' > "${REMOTE#file://}/hooks/pre-receive"
  chmod +x "${REMOTE#file://}/hooks/pre-receive"
}
