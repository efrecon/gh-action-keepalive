#!/bin/sh

# Point each major tag, e.g. v2, to the latest vX.Y.Z release of its major version.

set -eu
# shellcheck disable=SC3040 # now part of POSIX, but not everywhere yet!
if set -o | grep -q 'pipefail'; then set -o pipefail; fi

# Remote to fetch release tags from and push the major tags to
: "${MOVETAG_REMOTE:=origin}"

# Log level: 0=error, 1=warn, 2=info, 3=debug, 4=trace
: "${MOVETAG_VERBOSE:=1}"


usage() {
  # Help is built from the comments after each getopts case.
  printf '%s [options] [--] RELEASE... | -\n' "$0"
  echo "points each major tag to the latest vX.Y.Z of its major version among the RELEASE tags, or the lines of stdin."
  grep "[[:space:]].)[[:space:]][[:space:]]*#" "$0" |
    sed 's/#//' |
    sed -E 's/([a-zA-Z-])\)/-\1/'
  printf \\nEnvironment:\\n
  set | grep '^MOVETAG_' | sed 's/^MOVETAG_/    MOVETAG_/g'
  exit "${1:-0}"
}

while getopts ":r:vh-" opt; do
  case "$opt" in
    r) # Remote to fetch release tags from and push the major tags to
      MOVETAG_REMOTE=$OPTARG;;
    v) # Increase verbosity each time repeated
      MOVETAG_VERBOSE=$(( MOVETAG_VERBOSE + 1 ));;
    h) # Show this help
      usage 0;;
    -) # End of options, the release tags follow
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
trace() { [ "$MOVETAG_VERBOSE" -ge 4 ] && _log TRC "$@" || true; }
debug() { [ "$MOVETAG_VERBOSE" -ge 3 ] && _log DBG "$@" || true; }
info()  { [ "$MOVETAG_VERBOSE" -ge 2 ] && _log NFO "$@" || true; }
warn()  { [ "$MOVETAG_VERBOSE" -ge 1 ] && _log WRN "$@" || true; }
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


# Succeed when $1 is a release tag of the form vX.Y.Z.
is_release() {
  printf '%s\n' "$1" | grep -Eq '^v[0-9]+\.[0-9]+\.[0-9]+$'
}


# Print the vX.Y.Z tags among $@, or among the lines of stdin when $1 is -, and notice the others.
releases() {
  if [ "$#" -eq 1 ] && [ "$1" = "-" ]; then cat; else printf '%s\n' "$@"; fi |
    while IFS= read -r _r_tag; do
      if is_release "$_r_tag"; then
        printf '%s\n' "$_r_tag"
      elif [ -n "$_r_tag" ]; then
        notice "%s is not vX.Y.Z, skipped" "$_r_tag"
      fi
    done
  unset _r_tag
}


# Point major tag $1 to release $2 on the remote, unless it already does.
move() {
  _mv_commit=$(git rev-parse -q --verify "refs/tags/$2^{commit}") ||
    error "Release %s has no tag at %s" "$2" "$MOVETAG_REMOTE"
  # From the remote, as a local tag may be stale. Peeled ^{} sorts last for an annotated tag.
  _mv_current=$(git ls-remote --tags "$MOVETAG_REMOTE" "refs/tags/$1" "refs/tags/$1^{}" </dev/null |
    tail -n 1 |
    cut -f 1)
  if [ "$_mv_current" = "$_mv_commit" ]; then
    info "%s already points to %s" "$1" "$2"
  else
    # No stdin: it carries the release list, and ssh would read it
    git tag -f "$1" "$_mv_commit" </dev/null
    git push -f "$MOVETAG_REMOTE" "refs/tags/$1" </dev/null
    notice "%s now points to %s" "$1" "$2"
  fi
  unset _mv_commit _mv_current
}


main() {
  [ "$#" -ge 1 ] || usage 1
  silent command -v git || error "git command not found"

  exec 3>&1
  # Tags of releases published since the checkout
  git fetch -q --tags --force "$MOVETAG_REMOTE"
  _m_prev=
  # By major ascending, then newest first, so the first tag of each major is its latest
  releases "$@" |
    sort -u -t. -k1.2,1n -k2,2nr -k3,3nr |
    while read -r _m_tag; do
      _m_major=${_m_tag%%.*}
      if [ "$_m_major" != "$_m_prev" ]; then
        _m_prev=$_m_major
        move "$_m_major" "$_m_tag"
      fi
    done
  unset _m_prev _m_tag _m_major
}


main "$@"
