#!/bin/sh

# Remove a repository made by actions/checkout, together with the credentials file its git config includes.

set -eu
# shellcheck disable=SC3040 # now part of POSIX, but not everywhere yet!
if set -o | grep -q 'pipefail'; then set -o pipefail; fi

# Directory where actions/checkout keeps its credentials files
: "${CLEANUP_TEMP:="${RUNNER_TEMP:-}"}"

# Log level: 0=error, 1=warn, 2=info, 3=debug, 4=trace
: "${CLEANUP_VERBOSE:=1}"


usage() {
  # Help is built from the comments after each getopts case.
  printf '%s [options] [--] DIR\n' "$0"
  echo "removes the checkout at DIR and the credentials files its git config includes."
  grep "[[:space:]].)[[:space:]][[:space:]]*#" "$0" |
    sed 's/#//' |
    sed -E 's/([a-zA-Z-])\)/-\1/'
  printf \\nEnvironment:\\n
  set | grep '^CLEANUP_' | sed 's/^CLEANUP_/    CLEANUP_/g'
  exit "${1:-0}"
}

while getopts ":t:vh-" opt; do
  case "$opt" in
    t) # Directory where actions/checkout keeps its credentials files
      CLEANUP_TEMP=$OPTARG;;
    v) # Increase verbosity each time repeated
      CLEANUP_VERBOSE=$(( CLEANUP_VERBOSE + 1 ));;
    h) # Show this help
      usage 0;;
    -) # End of options, the directory follows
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
trace() { [ "$CLEANUP_VERBOSE" -ge 4 ] && _log TRC "$@" || true; }
debug() { [ "$CLEANUP_VERBOSE" -ge 3 ] && _log DBG "$@" || true; }
info()  { [ "$CLEANUP_VERBOSE" -ge 2 ] && _log NFO "$@" || true; }
warn()  { [ "$CLEANUP_VERBOSE" -ge 1 ] && _log WRN "$@" || true; }
error() { _log ERR "$@"; exit 1; }


silent() { "$@" >/dev/null 2>&1 </dev/null; }


# Print the names of the checkout credentials files included by the git config of repository $1.
credentials() {
  [ -f "$1/.git/config" ] || return 0
  # Container entries point at /github/runner_temp, hence keeping the file name only.
  { git config --file "$1/.git/config" --get-regexp '^include(if\..*)?\.path$' || true; } |
    while read -r _c_key _c_path; do
      case "${_c_path##*/}" in
        git-credentials-*.config) printf '%s\n' "${_c_path##*/}";;
      esac
    done |
    sort -u
  unset _c_key _c_path
}


main() {
  [ "$#" -eq 1 ] || usage 1
  [ "$CLEANUP_VERBOSE" -ge 0 ] 2>/dev/null ||
    error "CLEANUP_VERBOSE must be a level from 0 to 4, not %s" "$CLEANUP_VERBOSE"
  silent command -v git || error "git command not found"

  # Checkout's own post-job cleanup skips a repository without .git/config, so remove its credentials first.
  if [ -n "$CLEANUP_TEMP" ]; then
    credentials "$1" |
      while IFS= read -r _m_name; do
        rm -f "$CLEANUP_TEMP/$_m_name"
        info "Removed credentials %s" "$CLEANUP_TEMP/$_m_name"
      done
  else
    warn "No credentials directory, set CLEANUP_TEMP or RUNNER_TEMP"
  fi
  rm -rf "$1"
  info "Removed %s" "$1"
  unset _m_name
}


main "$@"
