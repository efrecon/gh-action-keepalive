#!/bin/sh

# Unit tests for the functions of activity.sh, sourced without running main.

# shellcheck source-path=SCRIPTDIR
# shellcheck source=lib.sh
. "$(dirname -- "$0")/lib.sh"

# No arguments for the getopts loop of activity.sh
set --
ACTIVITY_SOURCED=1
# shellcheck source=../activity.sh
. "$SCRIPT"

MARKER="# Last GitHub activity at: "


# Create repository r with origin $1, and enter it.
repo_with_origin() {
  git init -q r
  cd r
  git remote add origin "$1"
}

test_origin_ssh() {
  repo_with_origin git@github.com:owner/repo.git
  assert_eq owner/repo "$(origin_repo)"
}

test_origin_https() {
  repo_with_origin https://github.com/owner/repo
  assert_eq owner/repo "$(origin_repo)"
}

test_origin_trailing_slash() {
  repo_with_origin https://github.com/owner/repo.git/
  assert_eq owner/repo "$(origin_repo)"
}

test_origin_missing() {
  git init -q r
  cd r
  assert_status 1 origin_repo
  assert_contains "$LAST_LOG" "No origin remote"
}


test_path_liveness() {
  ACTIVITY_LIVENESS_PATH=.github/sub/live.txt
  assert_eq .github/sub/live.txt "$(workflow_path "")"
  [ -f .github/sub/live.txt ] || fail "liveness file not created"
}

test_path_full() {
  assert_eq ./.github/workflows/a.yml "$(workflow_path ./.github/workflows/a.yml)"
}

test_path_file() {
  assert_eq .github/workflows/a.yaml "$(workflow_path a.yaml)"
}

test_path_name() {
  skip_without yq
  mkdir -p .github/workflows
  printf 'name: other\n' > .github/workflows/a.yml
  printf 'name: keep\n' > .github/workflows/b.yaml
  assert_eq .github/workflows/b.yaml "$(workflow_path keep)"
  assert_eq "" "$(workflow_path unknown)" "unknown name"
}

test_path_no_dir() {
  assert_eq "" "$(workflow_path keep)"
}


test_mark_empty() {
  : > f
  workflow_mark f
  assert_eq 1 "$(wc -l < f | tr -d ' ')" "lines"
  assert_contains f "$MARKER"
}

test_mark_no_newline() {
  printf 'a' > f
  workflow_mark f
  assert_eq a "$(sed -n 1p f)"
  assert_contains f "$MARKER"
  assert_eq 2 "$(wc -l < f | tr -d ' ')" "lines"
}

test_mark_replace_first() {
  printf 'x\n%sold1\ny\n%sold2\n' "$MARKER" "$MARKER" > f
  workflow_mark f
  assert_eq 4 "$(wc -l < f | tr -d ' ')" "lines"
  assert_lacks f old1
  assert_eq "${MARKER}old2" "$(sed -n 4p f)"
  case "$(sed -n 2p f)" in
    "$MARKER"[0-9]*) ;;
    *) fail "line 2 is not a fresh marker";;
  esac
}

test_mark_literal() {
  ACTIVITY_MARKER='[a].*'
  printf '# a\n# [a].* old\n' > f
  workflow_mark f
  assert_eq "# a" "$(sed -n 1p f)"
  assert_lacks f old
  assert_eq 2 "$(wc -l < f | tr -d ' ')" "lines"
}

test_mark_not_at_start() {
  printf 'foo %sx\n' "$MARKER" > f
  workflow_mark f
  assert_eq "foo ${MARKER}x" "$(sed -n 1p f)"
  assert_eq 2 "$(wc -l < f | tr -d ' ')" "lines"
}

test_mark_mode() {
  printf '%sold\n' "$MARKER" > f
  chmod 750 f
  workflow_mark f
  # shellcheck disable=SC2012 # a fixed name, and stat options are not portable
  assert_eq -rwxr-x--- "$(ls -l f | cut -c1-10)"
}


test_fetch_shallow() {
  make_remote
  git clone -q --depth 1 --branch feature --single-branch "$REMOTE" w
  cd w
  fetch_branch main
  assert_eq 1 "$(git rev-list --count origin/main)" "commits on origin/main"
}

test_fetch_full() {
  make_remote
  git clone -q "$REMOTE" w
  cd w
  fetch_branch main
  assert_eq 3 "$(git rev-list --count origin/main)" "commits on origin/main"
}

test_fetch_shallow_local() {
  make_remote
  git clone -q --depth 1 --branch main "$REMOTE" w
  push_other c.txt
  cd w
  fetch_branch main
  # A --depth fetch would make the new tip a root, cut off from the local branch.
  git merge-base --is-ancestor main origin/main || fail "local main is not an ancestor of origin/main"
}


test_switch_absent() {
  make_remote
  git clone -q --depth 1 --branch feature --single-branch "$REMOTE" w
  cd w
  fetch_branch main
  switch_default main
  assert_eq main "$(git rev-parse --abbrev-ref HEAD)"
  assert_eq "$(git rev-parse origin/main)" "$(git rev-parse HEAD)"
}

test_switch_in_sync() {
  make_remote
  git clone -q "$REMOTE" w
  cd w
  git switch -q feature
  switch_default main
  assert_eq main "$(git rev-parse --abbrev-ref HEAD)"
}

test_switch_unpushed() {
  make_remote
  git clone -q "$REMOTE" w
  cd w
  commit_at c.txt
  git switch -q feature
  assert_status 1 switch_default main
  assert_contains "$LAST_LOG" "unpushed commits"
}


test_push() {
  make_remote
  _t_old=$(remote_head main)
  git clone -q "$REMOTE" w
  cd w
  : > live.txt
  push_activity live.txt main
  assert_eq "$_t_old" "$(git --git-dir="${REMOTE#file://}" rev-parse main^)" "parent of the pushed commit"
  git --git-dir="${REMOTE#file://}" show main:live.txt > pushed.txt
  assert_contains pushed.txt "$MARKER"
}

test_push_rejected() {
  make_remote
  reject_pushes
  git clone -q "$REMOTE" w
  cd w
  : > live.txt
  assert_status 1 push_activity live.txt main
  assert_contains "$LAST_LOG" "Cannot push"
}


# Install a fake curl that records its arguments, prints $1 and exits with $2.
fake_curl() {
  mkdir -p bin
  cat > bin/curl <<EOF
#!/bin/sh
printf '%s\n' "\$@" > "$PWD/curl.args"
printf '%s\n' '$1'
exit ${2:-0}
EOF
  chmod +x bin/curl
  PATH="$PWD/bin:$PATH"
}

test_branch_api() {
  fake_curl '{"default_branch":"trunk"}'
  ACTIVITY_BRANCH=""
  ACTIVITY_TOKEN=secret
  assert_eq trunk "$(branch owner/repo)"
  assert_contains curl.args "https://api.github.com/repos/owner/repo"
  assert_contains curl.args "Authorization: token secret"
}

test_ghapi_status() {
  fake_curl "" 22
  assert_status 22 ghapi owner/repo
}

test_branch_set() {
  fake_curl '{"default_branch":"trunk"}'
  ACTIVITY_BRANCH=dev
  assert_eq dev "$(branch owner/repo)"
  [ ! -f curl.args ] || fail "API called despite ACTIVITY_BRANCH"
}


test_main_args() {
  assert_status 1 run_script
  assert_status 1 run_script -- a b c
}

test_main_verbose() {
  export ACTIVITY_VERBOSE=abc
  assert_status 1 run_script -- ""
  assert_contains "$LAST_LOG" "must be a level"
}

test_main_token() {
  export ACTIVITY_TOKEN="" ACTIVITY_BRANCH=""
  assert_status 1 run_script -- ""
  assert_contains "$LAST_LOG" "No authorization token"
}


run_test "origin_repo parses SSH URLs" test_origin_ssh
run_test "origin_repo parses HTTPS URLs" test_origin_https
run_test "origin_repo strips a trailing slash" test_origin_trailing_slash
run_test "origin_repo fails without origin" test_origin_missing
run_test "workflow_path creates the liveness file" test_path_liveness
run_test "workflow_path keeps a workflow path" test_path_full
run_test "workflow_path prefixes a workflow file" test_path_file
run_test "workflow_path finds a workflow by name" test_path_name
run_test "workflow_path finds nothing without workflows" test_path_no_dir
run_test "workflow_mark marks an empty file" test_mark_empty
run_test "workflow_mark adds a missing final newline" test_mark_no_newline
run_test "workflow_mark replaces the first marker only" test_mark_replace_first
run_test "workflow_mark matches the marker literally" test_mark_literal
run_test "workflow_mark ignores a marker within a line" test_mark_not_at_start
run_test "workflow_mark keeps the file mode" test_mark_mode
run_test "fetch_branch fetches shallow in a shallow clone" test_fetch_shallow
run_test "fetch_branch keeps the history of a full clone" test_fetch_full
run_test "fetch_branch keeps a local branch connected" test_fetch_shallow_local
run_test "switch_default creates a missing branch" test_switch_absent
run_test "switch_default switches to an existing branch" test_switch_in_sync
run_test "switch_default refuses unpushed commits" test_switch_unpushed
run_test "push_activity pushes a marker commit" test_push
run_test "push_activity fails on a rejected push" test_push_rejected
run_test "branch asks the API for the default branch" test_branch_api
run_test "ghapi returns the curl status" test_ghapi_status
run_test "branch uses ACTIVITY_BRANCH" test_branch_set
run_test "main checks the argument count" test_main_args
run_test "main validates ACTIVITY_VERBOSE" test_main_verbose
run_test "main requires a token or a branch" test_main_token
finish
