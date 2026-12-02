#!/bin/sh

# Smoke tests running activity.sh in clones of a local bare remote.

# shellcheck source-path=SCRIPTDIR
# shellcheck source=lib.sh
. "$(dirname -- "$0")/lib.sh"

MARKER="# Last GitHub activity at: "
LIVENESS=.github/.github_liveness.txt


# Fail unless the clone in the current directory is on branch $1, or detached at commit $1.
assert_on() {
  _ao_branch=$(git rev-parse --abbrev-ref HEAD)
  if [ "$_ao_branch" = "HEAD" ]; then
    assert_eq "$1" "$(git rev-parse HEAD)" "detached commit"
  else
    assert_eq "$1" "$_ao_branch" "current branch"
  fi
}


# Fail unless remote main is one marker commit on top of commit $1, marking file $2.
assert_pushed() {
  assert_eq "$1" "$(remote_head main^)" "parent of remote main"
  git --git-dir="${REMOTE#file://}" show "main:$2" > "$WORKDIR/pushed.txt"
  assert_contains "$WORKDIR/pushed.txt" "$MARKER"
}


test_recent() {
  make_remote
  push_other c.txt
  _t_head=$(remote_head main)
  git clone -q "$REMOTE" w
  cd w
  assert_status 0 run_activity
  assert_eq "$_t_head" "$(remote_head main)" "remote main"
  assert_on main
}

test_full() {
  make_remote
  _t_head=$(remote_head main)
  git clone -q "$REMOTE" w
  cd w
  assert_status 0 run_activity
  assert_pushed "$_t_head" "$LIVENESS"
  assert_on main
}

test_notice() {
  make_remote
  git clone -q "$REMOTE" w
  cd w
  GITHUB_ACTIONS_TEST=true assert_status 0 run_activity
  assert_contains "$LAST_LOG" "::notice::No activity for "
  assert_contains "$LAST_LOG" "::notice::Pushed activity to main"
  assert_status 0 run_activity
  assert_lacks "$LAST_LOG" "::notice::"
}

test_shallow() {
  make_remote
  _t_head=$(remote_head main)
  git clone -q --depth 1 --branch feature --single-branch "$REMOTE" w
  cd w
  assert_status 0 run_activity
  assert_pushed "$_t_head" "$LIVENESS"
  assert_on feature
  assert_eq true "$(git rev-parse --is-shallow-repository)" "shallow"
}

test_detached() {
  make_remote
  _t_head=$(remote_head main)
  git clone -q --depth 1 --branch feature --single-branch "$REMOTE" w
  cd w
  _t_commit=$(git rev-parse HEAD)
  git checkout -q "$_t_commit"
  assert_status 0 run_activity
  assert_pushed "$_t_head" "$LIVENESS"
  assert_on "$_t_commit"
}

test_unpushed() {
  make_remote
  _t_head=$(remote_head main)
  git clone -q "$REMOTE" w
  cd w
  commit_at c.txt "$STALE"
  git switch -q feature
  assert_status 1 run_activity
  assert_contains "$LAST_LOG" "unpushed commits"
  assert_eq "$_t_head" "$(remote_head main)" "remote main"
  assert_on feature
}

test_rejected() {
  make_remote
  _t_head=$(remote_head main)
  reject_pushes
  git clone -q "$REMOTE" w
  cd w
  git switch -q feature
  assert_status 1 run_activity
  assert_contains "$LAST_LOG" "Cannot push"
  assert_eq "$_t_head" "$(remote_head main)" "remote main"
  assert_on feature
}

# Another commit lands on the remote after the pull: the push is not a fast-forward.
test_race_after_pull() {
  make_remote
  git clone -q "$REMOTE" other
  git clone -q "$REMOTE" w
  cd w
  git switch -q feature
  # The hook runs inside the commit, so the git variables it inherits must not leak into the other clone.
  cat > .git/hooks/pre-commit <<EOF
#!/bin/sh
unset \$(git rev-parse --local-env-vars)
cd "${PWD%/*}/other"
date > race.txt
git add race.txt
git commit -q -m race
git push -q origin HEAD:main
EOF
  chmod +x .git/hooks/pre-commit
  assert_status 1 run_activity
  assert_contains "$LAST_LOG" "Cannot push"
  assert_eq "$(git -C ../other rev-parse HEAD)" "$(remote_head main)" "remote main"
  assert_on feature
}

# Another commit lands on the remote between the fetch and the pull: the pull brings it in.
test_race_before_pull() {
  make_remote
  _t_git=$(command -v git)
  git clone -q "$REMOTE" other
  mkdir bin
  cat > bin/git <<EOF
#!/bin/sh
if [ "\$1" = "pull" ]; then
  (
    cd "$PWD/other"
    date > race.txt
    "$_t_git" add race.txt
    "$_t_git" commit -q -m race
    "$_t_git" push -q origin HEAD:main
  )
fi
exec "$_t_git" "\$@"
EOF
  chmod +x bin/git
  _t_race_parent=$(remote_head main)
  git clone -q "$REMOTE" w
  cd w
  git switch -q feature
  PATH="${PWD%/*}/bin:$PATH"
  assert_status 0 run_activity
  assert_pushed "$(git -C ../other rev-parse HEAD)" "$LIVENESS"
  assert_eq "$_t_race_parent" "$(remote_head main~2)" "remote main before the race"
  assert_on feature
}

test_workflow_name() {
  skip_without yq
  make_remote
  git clone -q "$REMOTE" w
  cd w
  mkdir -p .github/workflows
  printf 'name: keep\non: push\n' > .github/workflows/keep.yml
  commit_dated .github/workflows/keep.yml "$STALE"
  git push -q origin main
  _t_head=$(remote_head main)
  assert_status 0 run_activity keep
  assert_pushed "$_t_head" .github/workflows/keep.yml
  git --git-dir="${REMOTE#file://}" show main:.github/workflows/keep.yml > keep.yml
  assert_contains keep.yml "name: keep"
}


# Make checkout c with credentials in temp/, included the way actions/checkout does, plus an unrelated include.
make_checkout() {
  mkdir temp
  export RUNNER_TEMP="$PWD/temp"
  unset CLEANUP_TEMP
  git init -q c
  _mc_git="$PWD/c/.git"
  _mc_cred=git-credentials-0123.config
  touch "temp/$_mc_cred" temp/other.config
  git -C c config "includeIf.gitdir:$_mc_git.path" "$RUNNER_TEMP/$_mc_cred"
  git -C c config "includeIf.gitdir:$_mc_git/worktrees/*.path" "$RUNNER_TEMP/$_mc_cred"
  git -C c config "includeIf.gitdir:/github/workspace/c/.git.path" "/github/runner_temp/$_mc_cred"
  git -C c config include.path "$RUNNER_TEMP/other.config"
}

test_cleanup() {
  make_checkout
  assert_status 0 run_cleanup -v -- c
  [ ! -e c ] || fail "checkout not removed"
  [ ! -e temp/git-credentials-0123.config ] || fail "credentials not removed"
  [ -f temp/other.config ] || fail "unrelated include removed"
}

test_cleanup_container() {
  make_checkout
  git -C c config --unset-all "includeIf.gitdir:$PWD/c/.git.path"
  git -C c config --unset-all "includeIf.gitdir:$PWD/c/.git/worktrees/*.path"
  assert_status 0 run_cleanup -- c
  [ ! -e temp/git-credentials-0123.config ] || fail "credentials not removed"
}

test_cleanup_plain() {
  git init -q c
  assert_status 0 run_cleanup -- c
  [ ! -e c ] || fail "checkout not removed"
  assert_status 0 run_cleanup -- c
}

test_cleanup_no_temp() {
  make_checkout
  unset RUNNER_TEMP
  assert_status 0 run_cleanup -- c
  assert_contains "$LAST_LOG" "No credentials directory"
  [ ! -e c ] || fail "checkout not removed"
}

test_cleanup_args() {
  assert_status 1 run_cleanup
  assert_status 1 run_cleanup -- a b
}


# Clone the remote into w with releases v2.0.0 on main~2 and v2.1.0, annotated, on main~1, and enter it.
make_releases() {
  make_remote
  git clone -q "$REMOTE" w
  cd w
  git tag v2.0.0 main~2
  git tag -a -m v2.1.0 v2.1.0 main~1
  git push -q origin --tags
}


# Print the commit of tag $1 in remote.git, or nothing when it is missing.
remote_tag() {
  git --git-dir="${REMOTE#file://}" rev-parse -q --verify "refs/tags/$1^{commit}" || true
}

test_major_latest() {
  make_releases
  assert_status 0 run_major -- v2.0.0 v2.1.0
  assert_eq "$(git rev-parse main~1)" "$(remote_tag v2)" "remote v2"
  assert_eq commit "$(git --git-dir="${REMOTE#file://}" cat-file -t refs/tags/v2)" "v2 type"
}

test_major_stdin() {
  make_releases
  printf 'v2.1.0\nv2.0.0\n' > releases.txt
  assert_status 0 run_major - < releases.txt
  assert_eq "$(git rev-parse main~1)" "$(remote_tag v2)" "remote v2"
}

test_major_forward() {
  make_releases
  git tag v2 v2.0.0
  git push -q origin v2
  git tag v2.2.0 main
  git push -q origin v2.2.0
  assert_status 0 run_major -- v2.2.0 v2.0.0 v2.1.0
  assert_eq "$(git rev-parse main)" "$(remote_tag v2)" "remote v2"
}

test_major_older() {
  make_releases
  git tag v2.0.1 main
  git push -q origin v2.0.1
  assert_status 0 run_major -- v2.0.0 v2.1.0 v2.0.1
  assert_eq "$(git rev-parse main~1)" "$(remote_tag v2)" "remote v2"
}

test_major_all() {
  make_releases
  git tag v1.0.0 main~2
  git tag v1.10.0 main
  git tag v1.9.0 main~1
  git push -q origin --tags
  assert_status 0 run_major -- v1.0.0 v1.9.0 v1.10.0 v2.0.0 v2.1.0
  assert_eq "$(git rev-parse main)" "$(remote_tag v1)" "remote v1"
  assert_eq "$(git rev-parse main~1)" "$(remote_tag v2)" "remote v2"
}

test_major_newer() {
  make_releases
  git clone -q "$REMOTE" ../other
  git -C ../other tag v2.2.0 main
  git -C ../other push -q origin v2.2.0
  assert_status 0 run_major -- v2.1.0 v2.2.0
  assert_eq "$(git rev-parse main)" "$(remote_tag v2)" "remote v2"
}

test_major_unchanged() {
  make_releases
  assert_status 0 run_major -- v2.1.0
  assert_status 0 run_major -v -- v2.1.0
  assert_contains "$LAST_LOG" "v2 already points to v2.1.0"
  assert_lacks "$LAST_LOG" "now points"
}

test_major_skipped() {
  make_releases
  git tag v2.2.0-rc1 main
  git push -q origin v2.2.0-rc1
  assert_status 0 run_major -v -- v2.2.0-rc1 v2.1.0
  assert_contains "$LAST_LOG" "v2.2.0-rc1 is not vX.Y.Z"
  assert_eq "$(git rev-parse main~1)" "$(remote_tag v2)" "remote v2"
}

test_major_missing() {
  make_releases
  assert_status 1 run_major -- v2.9.0
  assert_eq "" "$(remote_tag v2)" "remote v2"
}

test_major_notice() {
  make_releases
  assert_status 0 run_major -- v2.1.0
  assert_lacks "$LAST_LOG" "::notice::"
  git push -q origin :refs/tags/v2
  GITHUB_ACTIONS_TEST=true assert_status 0 run_major -- v2.1.0 "v2-%0A$(printf 'a\rb')"
  assert_contains "$LAST_LOG" "::notice::v2 now points to v2.1.0"
  assert_contains "$LAST_LOG" "::notice::v2-%250Aa%0Db is not vX.Y.Z"
}

test_major_args() {
  assert_status 1 run_major
}


run_test "recent activity pushes nothing" test_recent
run_test "full clone pushes activity" test_full
run_test "activity notices only on GitHub" test_notice
run_test "shallow clone of another branch pushes activity" test_shallow
run_test "detached HEAD pushes activity and returns" test_detached
run_test "unpushed local commits stop the run" test_unpushed
run_test "rejected push fails and switches back" test_rejected
run_test "commit racing the push fails and switches back" test_race_after_pull
run_test "commit racing the pull is merged" test_race_before_pull
run_test "workflow found by name is marked" test_workflow_name
run_test "cleanup removes the checkout and its credentials" test_cleanup
run_test "cleanup finds credentials from container entries" test_cleanup_container
run_test "cleanup removes a checkout without credentials" test_cleanup_plain
run_test "cleanup still removes the checkout without a temp dir" test_cleanup_no_temp
run_test "cleanup checks the argument count" test_cleanup_args
run_test "major tag moves to the latest release" test_major_latest
run_test "major tag reads releases from stdin" test_major_stdin
run_test "major tag moves forward to a newer release" test_major_forward
run_test "major tag stays on the latest minor despite a newer patch" test_major_older
run_test "major tags of all majors move in one run" test_major_all
run_test "major tag moves to a release newer than the checkout" test_major_newer
run_test "major tag already in place is not pushed" test_major_unchanged
run_test "major tag skips tags that aren't vX.Y.Z" test_major_skipped
run_test "major tag fails on a release without a tag" test_major_missing
run_test "major tag notices only on GitHub" test_major_notice
run_test "major tag requires releases" test_major_args
finish
