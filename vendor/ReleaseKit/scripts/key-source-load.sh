# shellcheck shell=bash
# An installed key source: a file another app installs, found through the
# app's RK_KEY_SOURCE_PATH and sourced into the signing's own shell, whose
# functions are then the key source hook (signing-env.sh). Sourced by
# signing-env.sh, after op-ask.sh, so the file finds ReleaseKit's wait there.
#
# The app sets, optionally:
#
#   RK_KEY_SOURCE_PATH  where the file lives: a path, or several separated by
#                       : as in PATH, the first that exists the one loaded
#
# The file, sourced, must print nothing, set no shell option and no trap, and
# return 0; it defines rk_key_source, rk_key_done and
# rk_key_source_possible SIGNING, may define rk_key_source_way SIGNING LABEL
# (its own line saying where the key is about to come from, which ReleaseKit
# prints as it is) and rk_key_source_help (its own line about how a release's
# signing reaches its approver, for bin/release's help and its refusal of an
# agent's release, printed as it is), and may declare RK_KEY_SOURCE_COMMAND (the
# command its functions run) and RK_KEY_SOURCE_NAME (its name in messages
# about a remote key). It is sourced inside a function, with set -u off: a
# declare or local at its top level would make a variable of that function's.
#
# What the loader decided is in RK_KEY_SOURCE_STATE: own (the app defines
# any of the five functions itself), none (no path), missing (nothing at the
# path), writable (another user could change it: its group or anyone may
# write it or a folder above it, or it or a folder above it is another user's
# than this one's and root's; it isn't sourced),
# old (the file lacks a function this ReleaseKit needs, or failed),
# no-command (its command is neither on PATH nor in ~/.local/bin) or ready.

# shellcheck source=SCRIPTDIR/source-file.sh
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/source-file.sh"

# Loads the key source RK_KEY_SOURCE_PATH names, once: called again, or in a
# subshell after, it returns what it returned before, saying nothing. Returns
# 0 only when the state is ready. Says one line on stderr when another user
# could change the file, it is too old or its command missing, and nothing
# otherwise; never exits. Usage: rk_key_source_load
rk_key_source_load() {
  case "${RK_KEY_SOURCE_STATE:-}" in
    ready) return 0 ;;
    ?*) return 1 ;;
  esac
  # Any slot the app defines makes the key source its own: loading a file then
  # would replace that slot, or unset it with the file's when the file is old.
  local rkk_slot
  for rkk_slot in rk_key_source rk_key_done rk_key_source_possible rk_key_source_way rk_key_source_help; do
    if declare -F "$rkk_slot" >/dev/null; then
      RK_KEY_SOURCE_STATE=own
      return 1
    fi
  done
  RK_KEY_SOURCE_STATE=none
  [[ -n "${RK_KEY_SOURCE_PATH:-}" ]] || return 1
  local rkk_file="" rkk_command rkk_loaded=false rkk_nounset=false
  local rkk_name="${RK_KEY_SOURCE_NAME-}" rkk_name_set="${RK_KEY_SOURCE_NAME+set}"
  local rkk_was_command="${RK_KEY_SOURCE_COMMAND-}" rkk_was_command_set="${RK_KEY_SOURCE_COMMAND+set}"
  if ! rkk_file="$(rk_source_first "$RK_KEY_SOURCE_PATH")"; then
    RK_KEY_SOURCE_STATE=missing
    return 1
  fi
  # Sourced into the shell that reads the release key, so never a file
  # another user could have changed, as ssh refuses such a key.
  if rk_source_unsafe "$rkk_file"; then
    rk_source_say_unsafe "Signing at this machine" "key source" "$rkk_file"
    RK_KEY_SOURCE_STATE=writable
    return 1
  fi
  # Only the file's own declaration counts.
  unset RK_KEY_SOURCE_COMMAND
  # MEASURED (bash 3.2 and 5.3): under set -u, an unset variable in a sourced
  # file ends the whole shell, even inside an if.
  [[ $- != *u* ]] || rkk_nounset=true
  set +u
  # Anything it prints goes to stderr: stdout may be a caller's answer.
  # shellcheck source=/dev/null # the app's installed key source
  if . "$rkk_file" >&2 && declare -F rk_key_source rk_key_done rk_key_source_possible >/dev/null; then
    rkk_loaded=true
  fi
  if $rkk_nounset; then set -u; fi
  if ! $rkk_loaded; then
    rk_key_source_unload
    rk_key_source_say_too_old "$rkk_file"
    RK_KEY_SOURCE_STATE=old
    return 1
  fi
  rkk_command="${RK_KEY_SOURCE_COMMAND:-}"
  if [[ -n "$rkk_command" ]] && ! rk_source_command "$rkk_command"; then
    rk_key_source_unload
    rk_key_source_say_no_command "$rkk_file" "$rkk_command"
    RK_KEY_SOURCE_STATE=no-command
    return 1
  fi
  RK_KEY_SOURCE_STATE=ready
  return 0
}

# The slots a file that can't be used defined, gone, and the two variables it
# may declare as the loader found them. Reads the loader's locals.
rk_key_source_unload() {
  unset -f rk_key_source rk_key_done rk_key_source_possible rk_key_source_way rk_key_source_help
  if [[ -n "$rkk_name_set" ]]; then RK_KEY_SOURCE_NAME="$rkk_name"; else unset RK_KEY_SOURCE_NAME; fi
  if [[ -n "$rkk_was_command_set" ]]; then RK_KEY_SOURCE_COMMAND="$rkk_was_command"; else unset RK_KEY_SOURCE_COMMAND; fi
}

# FILE, with a leading HOME as ~. Usage: rk_key_source_shown FILE
rk_key_source_shown() { rk_source_shown "$1"; }

# The file failed, or lacks a slot this ReleaseKit calls (one guarded on a
# function this ReleaseKit lacks defines none): said as what it is, never as
# a guess at which of the two is older. Usage: rk_key_source_say_too_old FILE
rk_key_source_say_too_old() {
  echo "Signing at this machine: the key source at $(rk_key_source_shown "$1") doesn't define what $(rk_app_name)'s signing needs; install it again" >&2
}

# Usage: rk_key_source_say_no_command FILE COMMAND
rk_key_source_say_no_command() {
  echo "Signing at this machine: the key source at $(rk_key_source_shown "$1") needs $2, which isn't on PATH or in ~/.local/bin" >&2
}

# The key source's own line for this signing, when it defines
# rk_key_source_way: the first line it printed, as it is, on stderr; nothing
# when it printed none or failed. The slot runs in a subshell under set -e,
# the caller's own set -e given back as it was. ReleaseKit adds no words.
# Usage: rk_key_source_say_way SIGNING LABEL
rk_key_source_say_way() {
  declare -F rk_key_source_way >/dev/null || return 0
  local rkk_line rkk_status rkk_errexit=false
  [[ $- != *e* ]] || rkk_errexit=true
  set +e
  rkk_line="$(set -e; rk_key_source_way "$1" "$2" 2>/dev/null)"
  rkk_status=$?
  if $rkk_errexit; then set -e; fi
  [[ $rkk_status -eq 0 ]] || return 0
  rkk_line="${rkk_line%%$'\n'*}"
  [[ -z "$rkk_line" ]] || printf '%s\n' "$rkk_line" >&2
  return 0
}

# The key source's own help line, when it defines rk_key_source_help: the
# first line it printed, as it is, on stdout; nothing when it printed none,
# failed or isn't defined. Loads the key source first, saying nothing, when
# it isn't loaded. Run like rk_key_source_way, in a subshell under set -e.
# ReleaseKit adds no words. Usage: rk_key_source_help_line
rk_key_source_help_line() {
  rk_key_source_load 2>/dev/null || true
  declare -F rk_key_source_help >/dev/null || return 0
  local rkk_line rkk_status rkk_errexit=false
  [[ $- != *e* ]] || rkk_errexit=true
  set +e
  rkk_line="$(set -e; rk_key_source_help 2>/dev/null)"
  rkk_status=$?
  if $rkk_errexit; then set -e; fi
  [[ $rkk_status -eq 0 ]] || return 0
  rkk_line="${rkk_line%%$'\n'*}"
  [[ -z "$rkk_line" ]] || printf '%s\n' "$rkk_line"
  return 0
}

# Succeeds when a key source could take SIGNING now: loaded (or the app's own)
# and its rk_key_source_possible SIGNING succeeding, having printed nothing.
# The slot runs in a subshell under set -e, the caller's own set -e given back
# as it was; but bash 5 ignores set -e there when this is called in an if, ||,
# && or !, as a test is (MEASURED, bash 5.3; bash 3.2 keeps it), so the slot
# answers with its status alone. Prints nothing but the load's one line, if
# any. Usage: rk_key_source_can_take SIGNING
rk_key_source_can_take() {
  rk_key_source_load || true
  case "${RK_KEY_SOURCE_STATE:-}" in
    ready|own) ;;
    *) return 1 ;;
  esac
  declare -F rk_key_source_possible >/dev/null || return 1
  local rkk_said rkk_status rkk_errexit=false
  [[ $- != *e* ]] || rkk_errexit=true
  set +e
  rkk_said="$(set -e; rk_key_source_possible "$1" 2>&1)"
  rkk_status=$?
  if $rkk_errexit; then set -e; fi
  if [[ $rkk_status -eq 0 && -z "$rkk_said" ]]; then return 0; fi
  return 1
}
