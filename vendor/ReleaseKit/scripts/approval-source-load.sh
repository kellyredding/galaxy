# shellcheck shell=bash
# An installed approval source: a file another app installs, found through the
# app's RK_APPROVAL_SOURCE_PATH and sourced into bin/release's own shell, whose
# functions are then the approval hooks, rk_app_option and rk_approve, with
# the help it adds to bin/release --help. Sourced by release-core.sh, which
# loads it once its own rk_say, rk_die and rk_usage_die and approval.sh are
# defined, so the file's guard finds them, and before it reads its options.
#
# The app sets, optionally:
#
#   RK_APPROVAL_SOURCE_PATH  where the file lives: a path, or several
#                            separated by : as in PATH, the first that exists
#                            the one loaded
#
# The file, sourced inside a function with set -u off and its output on
# stderr, prints nothing, sets no shell option and no trap, uses no declare or
# local at its top level, and returns 0. It defines rk_app_option and
# rk_approve, may define rk_approval_help, and may declare
# RK_APPROVAL_SOURCE_COMMAND, the command its functions run. Its first line is
# one declare -F over every ReleaseKit function it calls, then || return 0.
#
# What the loader decided is in RK_APPROVAL_SOURCE_STATE: own (the app
# defines one of the three functions itself), none (no path), missing (nothing
# at the path), writable (another user could change it: its group or anyone
# may write it or a folder above it, or it or a folder above it is another
# user's than this one's and root's; it isn't sourced), old (the file lacks a function this ReleaseKit needs, or failed),
# or ready. A file whose command is neither on PATH nor in ~/.local/bin is
# ready all the same, with a line saying so: it checks its command itself
# where it needs it.

# shellcheck source=SCRIPTDIR/source-file.sh
# The folder as dirname finds it, in bash: "." for a bare name.
rkas_dir="${BASH_SOURCE[0]%/*}"
[[ "${BASH_SOURCE[0]}" == */* ]] || rkas_dir=.
. "$(cd "${rkas_dir:-/}" && pwd)/source-file.sh"

# Loads the approval source RK_APPROVAL_SOURCE_PATH names, once: called again
# it returns what it returned before, saying nothing. Returns 0 only when the
# state is ready. Says one line on stderr when the file is missing, another
# user could change it, it is too old or its command missing, and nothing otherwise; never
# exits. Usage: rk_approval_source_load
rk_approval_source_load() {
  case "${RK_APPROVAL_SOURCE_STATE:-}" in
    ready) return 0 ;;
    ?*) return 1 ;;
  esac
  local rkas_slot
  for rkas_slot in rk_app_option rk_approve rk_approval_help; do
    if declare -F "$rkas_slot" >/dev/null; then
      RK_APPROVAL_SOURCE_STATE=own
      return 1
    fi
  done
  RK_APPROVAL_SOURCE_STATE=none
  [[ -n "${RK_APPROVAL_SOURCE_PATH:-}" ]] || return 1
  local rkas_file rkas_shown rkas_loaded=false rkas_nounset=false rkas_command
  local rkas_was_command="${RK_APPROVAL_SOURCE_COMMAND-}" rkas_was_command_set="${RK_APPROVAL_SOURCE_COMMAND+set}"
  if ! rkas_file="$(rk_source_first "$RK_APPROVAL_SOURCE_PATH")"; then
    echo "Approving at this machine: there's no approval source at $(rk_source_shown "${RK_APPROVAL_SOURCE_PATH%%:*}")" >&2
    RK_APPROVAL_SOURCE_STATE=missing
    return 1
  fi
  rkas_shown="$(rk_source_shown "$rkas_file")"
  # Sourced into the shell that tags and publishes, so never a file another
  # user could have changed.
  if rk_source_unsafe "$rkas_file"; then
    rk_source_say_unsafe "Approving at this machine" "approval source" "$rkas_file"
    RK_APPROVAL_SOURCE_STATE=writable
    return 1
  fi
  # Only the file's own declaration counts.
  unset RK_APPROVAL_SOURCE_COMMAND
  [[ $- != *u* ]] || rkas_nounset=true
  set +u
  # shellcheck source=/dev/null # the app's installed approval source
  if . "$rkas_file" >&2 && declare -F rk_app_option rk_approve >/dev/null; then
    rkas_loaded=true
  fi
  if $rkas_nounset; then set -u; fi
  if ! $rkas_loaded; then
    unset -f rk_app_option rk_approve rk_approval_help
    if [[ -n "$rkas_was_command_set" ]]; then RK_APPROVAL_SOURCE_COMMAND="$rkas_was_command"; else unset RK_APPROVAL_SOURCE_COMMAND; fi
    # Older or newer than this ReleaseKit, or failing: the loader can't tell
    # which, so the line holds either way.
    echo "Approving at this machine: the approval source at $rkas_shown is a different version from what $(rk_app_name)'s release takes; update whichever of the two is older" >&2
    RK_APPROVAL_SOURCE_STATE=old
    return 1
  fi
  rkas_command="${RK_APPROVAL_SOURCE_COMMAND:-}"
  if [[ -n "$rkas_command" ]] && ! rk_source_command "$rkas_command"; then
    echo "Approving at this machine: the approval source at $rkas_shown needs $rkas_command, which isn't on PATH or in ~/.local/bin" >&2
  fi
  RK_APPROVAL_SOURCE_STATE=ready
  return 0
}
