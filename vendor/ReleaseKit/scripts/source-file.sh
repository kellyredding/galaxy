# shellcheck shell=bash
# What the two loaders of a file another app installs share, the key source's
# (key-source-load.sh) and the approval source's (approval-source-load.sh):
# finding it on its path list, refusing one another user could change, showing
# it with ~, and finding the command it declares. Internal: an app calls the loaders.

# The first FILE that exists on LIST, entries separated by : as in PATH; 1
# when none does. Usage: rk_source_first LIST
rk_source_first() {
  local rksf_entry
  while IFS= read -r -d : rksf_entry; do
    if [[ -n "$rksf_entry" && -f "$rksf_entry" ]]; then printf '%s' "$rksf_entry"; return 0; fi
  done <<<"$1:"
  return 1
}

# Succeeds when another user could change FILE, so it must never be sourced
# into a shell that reads the release key, and sets rk_source_why: writable
# (its group or anyone may write the file, or what a link names), owner (the
# file isn't this user's; rk_source_who is whose), folder (its group or
# anyone may write rk_source_where, a folder above the file or above what a
# link names, which isn't root's with the sticky bit, as /tmp is) or
# folder-owner (that folder belongs to rk_source_who, neither this user nor
# root).
# Usage: rk_source_unsafe FILE
rk_source_unsafe() {
  local rksf_path="$1" rksf_mode rksf_uid rksf_hops=0 rksf_target
  rk_source_why="" rk_source_where="" rk_source_who=""
  read -r rksf_mode _ rksf_uid _ <<<"$(ls -lnLd -- "$1" 2>/dev/null)"
  [[ -n "$rksf_mode" ]] || return 1
  if [[ "${rksf_mode:5:1}" == w || "${rksf_mode:8:1}" == w ]]; then
    rk_source_why=writable
    return 0
  fi
  if [[ "$rksf_uid" != "$(id -u)" ]]; then
    rk_source_why=owner
    read -r _ _ rk_source_who _ <<<"$(ls -lLd -- "$1" 2>/dev/null)"
    return 0
  fi
  while :; do
    if rk_source_unsafe_folder "$(rk_source_folder_of "$rksf_path")"; then return 0; fi
    [[ -L "$rksf_path" ]] || return 1
    rksf_hops=$((rksf_hops + 1))
    (( rksf_hops <= 32 )) || return 1
    rksf_target="$(readlink "$rksf_path")"
    [[ "$rksf_target" == /* ]] || rksf_target="$(rk_source_folder_of "$rksf_path")/$rksf_target"
    rksf_path="$rksf_target"
  done
}

# The folder PATH is in. Usage: rk_source_folder_of PATH
rk_source_folder_of() {
  if [[ "$1" != */* ]]; then printf '.'; return 0; fi
  local rksf_folder="${1%/*}"
  printf '%s' "${rksf_folder:-/}"
}

# Succeeds, setting rk_source_why and rk_source_where, when DIR or a folder
# above it, followed through links, may be written by its group or anyone and
# isn't root's with the sticky bit (folder), or belongs to another user than
# this one and root (folder-owner; rk_source_who is whose), who could rename
# the file away and put another in its place, as ssh refuses such a folder.
# Usage: rk_source_unsafe_folder DIR
rk_source_unsafe_folder() {
  local rksf_dir rksf_mode rksf_uid rksf_me
  rksf_dir="$(CDPATH='' cd -P -- "$1" 2>/dev/null && pwd -P)" || return 1
  rksf_me="$(id -u)"
  while :; do
    read -r rksf_mode _ rksf_uid _ <<<"$(ls -lnd -- "$rksf_dir" 2>/dev/null)"
    if [[ "${rksf_mode:5:1}" == w || "${rksf_mode:8:1}" == w ]] \
       && ! [[ "${rksf_mode:9:1}" == [tT] && "$rksf_uid" == 0 ]]; then
      rk_source_why=folder rk_source_where="$rksf_dir"
      return 0
    fi
    if [[ -n "$rksf_uid" && "$rksf_uid" != 0 && "$rksf_uid" != "$rksf_me" ]]; then
      rk_source_why=folder-owner rk_source_where="$rksf_dir"
      read -r _ _ rk_source_who _ <<<"$(ls -ld -- "$rksf_dir" 2>/dev/null)"
      return 0
    fi
    [[ "$rksf_dir" != / ]] || return 1
    rksf_dir="${rksf_dir%/*}"
    rksf_dir="${rksf_dir:-/}"
  done
}

# The one line saying why the WHAT at FILE wasn't loaded, on stderr, once
# rk_source_unsafe has said why. Usage: rk_source_say_unsafe CONTEXT WHAT FILE
rk_source_say_unsafe() {
  local rksf_shown rksf_folder rksf_me
  rksf_shown="$(rk_source_shown "$3")"
  case "$rk_source_why" in
    writable)
      echo "$1: the $2 at $rksf_shown can be changed by users other than its owner, so it wasn't loaded; to load it, run: chmod go-w $rksf_shown" ;;
    owner)
      rksf_me="$(id -un)"
      echo "$1: the $2 at $rksf_shown belongs to ${rk_source_who:-another user}, not $rksf_me, so it wasn't loaded; install it again as $rksf_me" ;;
    folder)
      rksf_folder="$(rk_source_shown "$rk_source_where")"
      echo "$1: the $2 at $rksf_shown is in $rksf_folder, which users other than its owner can change, so it wasn't loaded; to load it, run: chmod go-w $rksf_folder" ;;
    folder-owner)
      rksf_folder="$(rk_source_shown "$rk_source_where")"
      rksf_me="$(id -un)"
      echo "$1: the $2 at $rksf_shown is in $rksf_folder, which belongs to ${rk_source_who:-another user}, not $rksf_me, so it wasn't loaded; install it again in a folder of $rksf_me's own" ;;
  esac >&2
}

# FILE, with a leading HOME as ~, HOME's own path or the one its links lead
# to. Usage: rk_source_shown FILE
rk_source_shown() {
  local rksf_home
  for rksf_home in "${HOME:-}" "$(CDPATH='' cd -P -- "${HOME:-/nonexistent}" 2>/dev/null && pwd -P)"; do
    [[ -n "$rksf_home" && "$rksf_home" != / ]] || continue
    if [[ "$1" == "$rksf_home" || "$1" == "$rksf_home"/* ]]; then
      printf '%s' "~${1#"$rksf_home"}"
      return 0
    fi
  done
  printf '%s' "$1"
}

# Succeeds when COMMAND is on PATH, or in ~/.local/bin, which is then added to
# PATH last, never first: in front, a tool there would shadow the one already
# on PATH. Usage: rk_source_command COMMAND
rk_source_command() {
  type -P "$1" >/dev/null && return 0
  [[ -n "${HOME:-}" && -x "$HOME/.local/bin/$1" ]] || return 1
  PATH="${PATH:+$PATH:}$HOME/.local/bin"
}
