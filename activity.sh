#!/bin/sh

# Push a commit to the default branch of a GitHub repository when it has been inactive for too long.

set -eu
# shellcheck disable=SC3040 # now part of POSIX, but not everywhere yet!
if set -o | grep -q 'pipefail'; then set -o pipefail; fi

# Entrypoint of the GitHub API
: "${ACTIVITY_GHAPI:="https://api.github.com/"}"

# Personal access token, required unless ACTIVITY_BRANCH is set
: "${ACTIVITY_TOKEN=""}"

# Git branch to operate on, empty for the default branch at GitHub
: "${ACTIVITY_BRANCH=""}"

# Seconds since the last commit before generating activity (41 days by default)
: "${ACTIVITY_TIMEOUT:="3542400"}"

# Where workflow files are located within a repository
: "${ACTIVITY_WORKFLOWS_DIR:=".github/workflows"}"

# File to mark when activity is needed and no workflow is given
: "${ACTIVITY_LIVENESS_PATH:=".github/.github_liveness.txt"}"

# Marker added to, or updated in, the marked file
: "${ACTIVITY_MARKER:="Last GitHub activity at:"}"

# Name and email of the commit author
: "${ACTIVITY_AUTHOR_NAME:="github-actions"}"
: "${ACTIVITY_AUTHOR_EMAIL:="github-actions@github.com"}"

# Log level: 0=error, 1=warn, 2=info, 3=debug, 4=trace
: "${ACTIVITY_VERBOSE:=1}"


usage() {
  # Help is built from the comments after each getopts case.
  printf '%s [options] [--] WORKFLOW [OWNER/REPO]\n' "$0"
  echo "keeps a GitHub repository alive. WORKFLOW is the name or path of the workflow to mark, empty for the liveness file."
  echo "OWNER/REPO defaults to the origin of the current git repository."
  grep "[[:space:]].)[[:space:]][[:space:]]*#" "$0" |
    sed 's/#//' |
    sed -E 's/([a-zA-Z-])\)/-\1/'
  printf \\nEnvironment:\\n
  set | grep '^ACTIVITY_' | sed -E 's/^(ACTIVITY_TOKEN=).+/\1<hidden>/' | sed 's/^ACTIVITY_/    ACTIVITY_/g'
  exit "${1:-0}"
}

while getopts ":t:m:l:vh-" opt; do
  case "$opt" in
    t) # Personal access token
      ACTIVITY_TOKEN=$OPTARG;;
    m) # Seconds since the last commit before generating activity
      ACTIVITY_TIMEOUT=$OPTARG;;
    l) # File to mark when activity is needed and no workflow is given
      ACTIVITY_LIVENESS_PATH=$OPTARG;;
    v) # Increase verbosity each time repeated
      ACTIVITY_VERBOSE=$(( ACTIVITY_VERBOSE + 1 ));;
    h) # Show this help
      usage 0;;
    -) # End of options, workflow and repository follow
      break;;
    *)
      usage 1;;
  esac
done
shift $((OPTIND -1))


# Poor man's logging on stderr: _log TAG FORMAT [ARG...]
_log() {
  printf '[%s] [%s] [%s] ' \
    "$(basename "$0")" \
    "${1:-LOG}" \
    "$(date +'%Y%m%d-%H%M%S')" \
    >&2
  shift
  _log_fmt="$1"
  shift
  # shellcheck disable=SC2059 # the format string comes from the caller
  printf "${_log_fmt}\n" "$@" >&2
  unset _log_fmt
}
trace() { [ "$ACTIVITY_VERBOSE" -ge 4 ] && _log TRC "$@" || true; }
debug() { [ "$ACTIVITY_VERBOSE" -ge 3 ] && _log DBG "$@" || true; }
info()  { [ "$ACTIVITY_VERBOSE" -ge 2 ] && _log NFO "$@" || true; }
warn()  { [ "$ACTIVITY_VERBOSE" -ge 1 ] && _log WRN "$@" || true; }
error() { _log ERR "$@"; exit 1; }

# Log at info level and, when running in GitHub Actions, also annotate the run: notice FORMAT [ARG...]
# The annotation goes to fd 3, the script's stdout, so it stays out of captured or piped output.
notice() {
  info "$@"
  if [ "${GITHUB_ACTIONS:-}" = "true" ]; then
    _n_fmt="$1"
    shift
    # shellcheck disable=SC2059 # the format string comes from the caller
    printf '::notice::%s\n' "$(escape "$(printf "$_n_fmt" "$@")")" >&3
    unset _n_fmt
  fi
}


# Print $1 escaped for a workflow command, whose runner decodes %, CR and LF.
escape() {
  _e_cr=$(printf '\r')
  printf '%s\n' "$1" |
    sed -e 's/%/%25/g' -e "s/${_e_cr}/%0D/g" -e '$!s/$/%0A/' |
    tr -d '\n'
  unset _e_cr
}


silent() { "$@" >/dev/null 2>&1 </dev/null; }


# Call the GitHub API for repository path $1, remaining arguments go to curl.
ghapi() {
  _g_api=$1
  _g_rc=0
  shift
  curl \
    --silent \
    --show-error \
    --location \
    --fail \
    --header "Authorization: token ${ACTIVITY_TOKEN}" \
    --header "Accept: application/vnd.github.v3+json" \
      "$@" \
      "${ACTIVITY_GHAPI%/}/repos/${_g_api}" || _g_rc=$?
  set -- "$_g_rc"
  unset _g_api _g_rc
  return "$1"
}


# Print the owner/repo of the origin remote, from either an SSH or an HTTPS URL.
origin_repo() {
  _or_url=$(git config --get remote.origin.url) || error "No origin remote, pass OWNER/REPO"
  _or_url=${_or_url%/}
  _or_url=${_or_url%.git}
  _or_name=${_or_url##*[:/]}
  _or_owner=${_or_url%[:/]*}
  _or_owner=${_or_owner##*[:/]}
  printf '%s/%s\n' "$_or_owner" "$_or_name"
  unset _or_url _or_name _or_owner
}


# Print the branch to operate on for repository $1.
branch() {
  if [ -z "$ACTIVITY_BRANCH" ]; then
    notice "Detecting default branch for %s at GitHub" "$1"
    ghapi "$1" | jq -r '.default_branch // empty'
  else
    printf '%s\n' "$ACTIVITY_BRANCH"
  fi
}


# Print the path of the workflow named $1, or nothing when none matches.
workflow_lookup() {
  [ -d "$ACTIVITY_WORKFLOWS_DIR" ] || return 0
  # No break: draining find keeps it from dying of SIGPIPE, which pipefail would turn into a failure.
  find "$ACTIVITY_WORKFLOWS_DIR" -name '*.yml' -o -name '*.yaml' |
    while IFS= read -r _wl_path; do
      if [ -z "${_wl_found:-}" ] && [ "$(yq -r '.name // ""' "$_wl_path")" = "$1" ]; then
        printf '%s\n' "$_wl_path"
        _wl_found=1
      fi
    done
  unset _wl_path _wl_found
}


# Print the path of the file to mark for workflow $1: a name, a path, or empty for the liveness file.
workflow_path() {
  case "$1" in
    "")
      mkdir -p "$(dirname "$ACTIVITY_LIVENESS_PATH")"
      touch "$ACTIVITY_LIVENESS_PATH"
      printf '%s\n' "$ACTIVITY_LIVENESS_PATH"
      ;;
    *"$ACTIVITY_WORKFLOWS_DIR"*.yml | *"$ACTIVITY_WORKFLOWS_DIR"*.yaml)
      printf '%s\n' "$1";;
    *.yml | *.yaml)
      printf '%s/%s\n' "${ACTIVITY_WORKFLOWS_DIR%/}" "$1";;
    *)
      workflow_lookup "$1";;
  esac
}


# Add, or update, the activity marker with the current date in file $1.
workflow_mark() {
  _wm_marker=$(printf '# %s %s' "$ACTIVITY_MARKER" "$(date -u +'%Y-%m-%dT%H:%M:%SZ')")
  # Literal matching, so the marker may contain any character. No break, to drain grep under pipefail.
  _wm_line=$(
    { grep -nF -- "# $ACTIVITY_MARKER" "$1" || true; } |
      while IFS=: read -r _wm_num _wm_text; do
        case "$_wm_text" in
          "# $ACTIVITY_MARKER"*) [ -n "${_wm_found:-}" ] || printf '%s\n' "$_wm_num"; _wm_found=1;;
        esac
      done
  )
  if [ -n "$_wm_line" ]; then
    _wm_tmp=$(mktemp) || return 1
    {
      head -n "$(( _wm_line - 1 ))" "$1"
      printf '%s\n' "$_wm_marker"
      tail -n "+$(( _wm_line + 1 ))" "$1"
    } > "$_wm_tmp"
    # cat keeps the permissions of the original file
    cat "$_wm_tmp" > "$1"
    rm -f "$_wm_tmp"
  else
    # Command substitution strips a final newline, so anything left means it is missing.
    [ -z "$(tail -c 1 "$1")" ] || printf '\n' >> "$1"
    printf '%s\n' "$_wm_marker" >> "$1"
  fi
  notice "Marked %s with the current date" "$1"
  unset _wm_marker _wm_line _wm_tmp _wm_num _wm_text _wm_found
}


# Fetch branch $1 from origin into origin/$1.
fetch_branch() {
  _fb_refspec="+refs/heads/${1}:refs/remotes/origin/${1}"
  # --depth would truncate the history of a full clone, and would cut a local
  # branch off the fetched tip, so use it only for a branch we don't have yet.
  if [ "$(git rev-parse --is-shallow-repository)" = "true" ] &&
      ! silent git show-ref --verify "refs/heads/$1"; then
    git fetch --depth=1 origin "$_fb_refspec" || error "Cannot fetch %s from origin" "$1"
  else
    git fetch origin "$_fb_refspec" || error "Cannot fetch %s from origin" "$1"
  fi
  unset _fb_refspec
}


# Switch to default branch $1, without resetting an existing local branch.
switch_default() {
  if silent git show-ref --verify "refs/heads/$1"; then
    # The push would also publish its unpushed commits.
    [ -z "$(git rev-list "origin/$1..$1")" ] ||
      error "Local %s has unpushed commits, push or drop them first" "$1"
    git switch "$1"
  else
    git switch -c "$1" "origin/$1"
  fi
}


# Mark file $1 and push the change to branch $2. Returns 1 on failure.
push_activity() {
  # Each step returns explicitly: set -e is off when the caller tests the result.
  git config user.name "$ACTIVITY_AUTHOR_NAME" || return 1
  git config user.email "$ACTIVITY_AUTHOR_EMAIL" || return 1
  git pull -f origin "$2" || { warn "Cannot pull %s" "$2"; return 1; }
  workflow_mark "$1" || { warn "Cannot mark %s" "$1"; return 1; }
  git add "$1" || return 1
  git commit -m "Forced activity to bypass GH workflows liveness toggling" || return 1
  git push origin "HEAD:$2" || { warn "Cannot push activity to %s" "$2"; return 1; }
  notice "Pushed activity to %s" "$2"
}


main() {
  [ "$#" -ge 1 ] && [ "$#" -le 2 ] || usage 1
  [ "$ACTIVITY_VERBOSE" -ge 0 ] 2>/dev/null ||
    error "ACTIVITY_VERBOSE must be a level from 0 to 4, not %s" "$ACTIVITY_VERBOSE"
  silent command -v git || error "git command not found"
  # The API, hence curl and jq, is only needed to detect the default branch.
  if [ -z "$ACTIVITY_BRANCH" ]; then
    for _m_dep in curl jq; do
      silent command -v "$_m_dep" || error "%s command not found" "$_m_dep"
    done
  fi
  case "$1" in
    "" | *.yml | *.yaml) ;;
    *) silent command -v yq || error "yq command not found, needed to find workflow %s by name" "$1";;
  esac
  [ -n "$ACTIVITY_TOKEN" ] || [ -n "$ACTIVITY_BRANCH" ] || error "No authorization token provided"

  exec 3>&1
  _m_repo=${2:-"$(origin_repo)"}
  notice "Operating on %s" "$_m_repo"

  _m_default=$(branch "$_m_repo") || error "Cannot detect default branch of %s" "$_m_repo"
  [ -n "$_m_default" ] || error "Cannot detect default branch of %s" "$_m_repo"
  _m_current=$(git rev-parse --abbrev-ref HEAD)
  # Pull request and tag runs are on a detached HEAD, where the branch is "HEAD"
  _m_commit=$(git rev-parse HEAD)
  notice "Default branch: %s, currently on: %s" "$_m_default" "$_m_current"

  # A shallow checkout only has the ref that triggered the workflow.
  fetch_branch "$_m_default"
  _m_last=$(git log -1 --format=%ct "origin/$_m_default" 2>/dev/null) ||
    error "Cannot find latest commit on %s" "$_m_default"
  _m_elapsed=$(( $(date +%s) - _m_last ))
  if [ "$_m_elapsed" -le "$ACTIVITY_TIMEOUT" ]; then
    debug "Last activity %ss ago, within %ss" "$_m_elapsed" "$ACTIVITY_TIMEOUT"
    unset _m_dep _m_repo _m_default _m_current _m_commit _m_last _m_elapsed
    return 0
  fi
  notice "No activity for %ss. (> %ss.)" "$_m_elapsed" "$ACTIVITY_TIMEOUT"

  # Activity detection at GitHub happens on the default branch.
  switch_default "$_m_default"

  _m_status=0
  _m_file=$(workflow_path "$1")
  if [ -n "$_m_file" ] && [ -f "$_m_file" ]; then
    # Failures must not skip switching back below.
    push_activity "$_m_file" "$_m_default" || _m_status=1
  else
    warn "Cannot find workflow %s (looked in %s)" "$1" "$ACTIVITY_WORKFLOWS_DIR"
    _m_status=1
  fi

  if [ "$_m_current" = "HEAD" ]; then
    git switch --detach "$_m_commit"
  elif [ "$_m_current" != "$_m_default" ]; then
    git switch "$_m_current"
  fi

  set -- "$_m_status"
  unset _m_dep _m_repo _m_default _m_current _m_commit _m_last _m_elapsed _m_status _m_file
  return "$1"
}


# Tests source the script for its functions only.
[ -n "${ACTIVITY_SOURCED:-}" ] || main "$@"
