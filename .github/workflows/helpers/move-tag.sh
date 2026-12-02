#!/bin/sh

# Move the major tag of a release, e.g. v2 for v2.1.0, to that release when it is the latest of its major version.

set -eu
# shellcheck disable=SC3040 # now part of POSIX, but not everywhere yet!
if set -o | grep -q 'pipefail'; then set -o pipefail; fi

# Remote to push the major tag to
: "${MOVETAG_REMOTE:=origin}"

# Log level: 0=error, 1=warn, 2=info, 3=debug, 4=trace
: "${MOVETAG_VERBOSE:=1}"


usage() {
  # Help is built from the comments after each getopts case.
  printf '%s [options] [--] TAG\n' "$0"
  echo "moves the major tag of release TAG to it, when TAG is the latest vX.Y.Z of its major version."
  grep "[[:space:]].)[[:space:]][[:space:]]*#" "$0" |
    sed 's/#//' |
    sed -E 's/([a-zA-Z-])\)/-\1/'
  printf \\nEnvironment:\\n
  set | grep '^MOVETAG_' | sed 's/^MOVETAG_/    MOVETAG_/g'
  exit "${1:-0}"
}

while getopts ":r:vh-" opt; do
  case "$opt" in
    r) # Remote to push the major tag to
      MOVETAG_REMOTE=$OPTARG;;
    v) # Increase verbosity each time repeated
      MOVETAG_VERBOSE=$(( MOVETAG_VERBOSE + 1 ));;
    h) # Show this help
      usage 0;;
    -) # End of options, the tag follows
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
notice() {
  info "$@"
  if [ "${GITHUB_ACTIONS:-}" = "true" ]; then
    _n_fmt="$1"
    shift
    # shellcheck disable=SC2059 # the format string comes from the caller
    printf '::notice::%s\n' "$(escape "$(printf "$_n_fmt" "$@")")"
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


# Print the latest vX.Y.Z tag of major version $1, e.g. v2.
latest() {
  _l_found=
  # Reads to the end: leaving early kills git with SIGPIPE when its output fills the pipe
  git tag -l "$1.*" --sort=-v:refname |
    while read -r _l_tag; do
      if [ -z "$_l_found" ] && is_release "$_l_tag"; then
        _l_found=$_l_tag
        printf '%s\n' "$_l_tag"
      fi
    done
  unset _l_found _l_tag
}


main() {
  [ "$#" -ge 1 ] || usage 1
  silent command -v git || error "git command not found"

  if ! is_release "$1"; then
    notice "%s is not vX.Y.Z, no major tag to move" "$1"
    return 0
  fi
  _m_major=${1%%.*}
  # Releases published since the checkout may be newer than $1
  git fetch -q --tags --force "$MOVETAG_REMOTE"
  _m_latest=$(latest "$_m_major")
  # A patch to an older minor, e.g. v2.0.1 after v2.1.0, leaves the major tag where it is
  if [ "$_m_latest" != "$1" ]; then
    notice "%s is older than %s, %s not moved" "$1" "$_m_latest" "$_m_major"
    unset _m_major _m_latest
    return 0
  fi
  git tag -f "$_m_major" "$1^{commit}"
  git push -f "$MOVETAG_REMOTE" "refs/tags/$_m_major"
  notice "%s now points to %s" "$_m_major" "$1"
  unset _m_major _m_latest
}


main "$@"
