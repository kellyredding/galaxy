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
# prints as it is), and may declare RK_KEY_SOURCE_COMMAND (the
# command its functions run) and RK_KEY_SOURCE_NAME (its name in messages
# about a remote key). It is sourced inside a function, with set -u off: a
# declare or local at its top level would make a variable of that function's.
#
# What the loader decided is in RK_KEY_SOURCE_STATE: own (the app defines
# one of the four functions itself), none (no path), missing (nothing at the
# path), writable (its group or anyone may write it, so it isn't sourced),
# old (the file lacks a function this ReleaseKit needs, or failed),
# no-command (its command is neither on PATH nor in ~/.local/bin) or ready.

# Loads the key source RK_KEY_SOURCE_PATH names, once: called again, or in a
# subshell after, it returns what it returned before, saying nothing. Returns
# 0 only when the state is ready. Says one line on stderr when the file is
# writable by others, too old or its command missing, and nothing otherwise;
# never exits.
# Usage: rk_key_source_load
rk_key_source_load() {
  case "${RK_KEY_SOURCE_STATE:-}" in
    ready) return 0 ;;
    ?*) return 1 ;;
  esac
  # Any slot the app defines makes the key source its own: loading a file then
  # would replace that slot, or unset it with the file's when the file is old.
  local rkk_slot
  for rkk_slot in rk_key_source rk_key_done rk_key_source_possible rk_key_source_way; do
    if declare -F "$rkk_slot" >/dev/null; then
      RK_KEY_SOURCE_STATE=own
      return 1
    fi
  done
  RK_KEY_SOURCE_STATE=none
  [[ -n "${RK_KEY_SOURCE_PATH:-}" ]] || return 1
  local rkk_file="" rkk_entry rkk_command rkk_loaded=false rkk_nounset=false
  local rkk_name="${RK_KEY_SOURCE_NAME-}" rkk_name_set="${RK_KEY_SOURCE_NAME+set}"
  local rkk_was_command="${RK_KEY_SOURCE_COMMAND-}" rkk_was_command_set="${RK_KEY_SOURCE_COMMAND+set}"
  while IFS= read -r -d : rkk_entry; do
    if [[ -n "$rkk_entry" && -f "$rkk_entry" ]]; then rkk_file="$rkk_entry"; break; fi
  done <<<"$RK_KEY_SOURCE_PATH:"
  if [[ -z "$rkk_file" ]]; then
    RK_KEY_SOURCE_STATE=missing
    return 1
  fi
  # Sourced into the shell that reads the release key, so never a file
  # another user could have changed, as ssh refuses such a key.
  if rk_key_source_writable "$rkk_file"; then
    rk_key_source_say_writable "$rkk_file"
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
  if [[ -n "$rkk_command" ]] && ! type -P "$rkk_command" >/dev/null; then
    if [[ -n "${HOME:-}" && -x "$HOME/.local/bin/$rkk_command" ]]; then
      # Last, never first: the command isn't on PATH, so it is found all the
      # same, and nothing else in that folder shadows a tool already on PATH.
      PATH="${PATH:+$PATH:}$HOME/.local/bin"
    else
      rk_key_source_unload
      rk_key_source_say_no_command "$rkk_file" "$rkk_command"
      RK_KEY_SOURCE_STATE=no-command
      return 1
    fi
  fi
  RK_KEY_SOURCE_STATE=ready
  return 0
}

# The slots a file that can't be used defined, gone, and the two variables it
# may declare as the loader found them. Reads the loader's locals.
rk_key_source_unload() {
  unset -f rk_key_source rk_key_done rk_key_source_possible rk_key_source_way
  if [[ -n "$rkk_name_set" ]]; then RK_KEY_SOURCE_NAME="$rkk_name"; else unset RK_KEY_SOURCE_NAME; fi
  if [[ -n "$rkk_was_command_set" ]]; then RK_KEY_SOURCE_COMMAND="$rkk_was_command"; else unset RK_KEY_SOURCE_COMMAND; fi
}

# FILE, with a leading HOME as ~. Usage: rk_key_source_shown FILE
rk_key_source_shown() {
  if [[ -n "${HOME:-}" && "$1" == "$HOME"/* ]]; then
    printf '%s' "~${1#"$HOME"}"
  else
    printf '%s' "$1"
  fi
}

# Succeeds when FILE (or what a link names) may be written by its group or by
# anyone. Usage: rk_key_source_writable FILE
rk_key_source_writable() {
  local rkk_mode
  rkk_mode="$(ls -lLd -- "$1" 2>/dev/null)" || return 1
  rkk_mode="${rkk_mode%% *}"
  [[ "${rkk_mode:5:1}" == w || "${rkk_mode:8:1}" == w ]]
}

# Usage: rk_key_source_say_writable FILE
rk_key_source_say_writable() {
  local rkk_shown
  rkk_shown="$(rk_key_source_shown "$1")"
  echo "Signing at this machine: the key source at $rkk_shown can be changed by users other than its owner, so it wasn't loaded; to load it, run: chmod go-w $rkk_shown" >&2
}

# Usage: rk_key_source_say_too_old FILE
rk_key_source_say_too_old() {
  echo "Signing at this machine: the key source at $(rk_key_source_shown "$1") is older than ${RK_DISPLAY_NAME:-${RK_TOOL:-this app}}'s signing; install it again" >&2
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
