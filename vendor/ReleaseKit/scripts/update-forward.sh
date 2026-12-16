# shellcheck shell=bash
# The update and doctor commands of an app whose program is bash: each
# forwards to releasekit-update beside the program, and says ReleaseKit's
# line when there is none, or, for the update, when the one there can't be
# run (README.md, "The app's `update` forwards to it", and
# "`releasekit-update --doctor`"). The app's program sources this, sets
# RK_DISPLAY_NAME or RK_TOOL, and calls rk_update_forward or
# rk_doctor_forward. Sourcing it runs nothing.

# The one line every app's update says when there is no releasekit-update
# beside it, the same word for word whatever the program is written in.
# APP is the app's name, FOLDER the folder its program is in, links resolved.
# Usage: rk_update_forward_line APP FOLDER
rk_update_forward_line() {
  printf "Error: there's no releasekit-update in %s, so this copy of %s can't update itself; run the installed copy's update, or install %s again.\n" \
    "$2" "$1" "$1"
}

# The one line every app's update says when there is a releasekit-update
# beside it that can't be run (not executable, or not a program), as
# rk_update_forward_line is for none there.
# Usage: rk_update_forward_cant_run_line APP FOLDER
rk_update_forward_cant_run_line() {
  printf "Error: %s/releasekit-update is there but can't be run, so this copy of %s can't update itself; install %s again.\n" \
    "$2" "$1" "$1"
}

# Whether HELPER is a file this user may run that is a program: a script's
# #! or a Mach-O file's magic number first. Bash would run any other file it
# is given as a script of its own.
# Usage: rk_update_forward_runnable HELPER
rk_update_forward_runnable() {
  local rkuf_magic
  [[ -f "$1" && -x "$1" ]] || return 1
  rkuf_magic="$(od -An -N4 -tx1 -- "$1" 2>/dev/null)" || return 1
  rkuf_magic="${rkuf_magic//[[:space:]]/}"
  case "$rkuf_magic" in
    2321*|cffaedfe|cefaedfe|cafebabe|cafebabf) return 0 ;;
  esac
  return 1
}

# The one line every app's doctor says when there is no releasekit-update
# beside it, as rk_update_forward_line is for its update.
# Usage: rk_doctor_forward_line APP FOLDER
rk_doctor_forward_line() {
  printf "Error: there's no releasekit-update in %s, so this copy of %s can't check its install; run the installed copy's doctor, or install %s again.\n" \
    "$2" "$1" "$1"
}

# The folder PROGRAM is in, links resolved, where its releasekit-update is.
# Usage: rk_update_forward_folder PROGRAM
rk_update_forward_folder() {
  local rkuf_program="$1" rkuf_target rkuf_folder rkuf_hops=0
  while [[ -L "$rkuf_program" ]] && (( rkuf_hops < 32 )); do
    rkuf_target="$(readlink "$rkuf_program")"
    [[ "$rkuf_target" == /* ]] || rkuf_target="$(dirname "$rkuf_program")/$rkuf_target"
    rkuf_program="$rkuf_target"
    rkuf_hops=$((rkuf_hops + 1))
  done
  rkuf_folder="$(dirname "$rkuf_program")"
  rkuf_folder="$(CDPATH='' cd -P -- "$rkuf_folder" 2>/dev/null && pwd -P)" || rkuf_folder="$(dirname "$rkuf_program")"
  printf '%s' "$rkuf_folder"
}

# Runs releasekit-update --doctor beside PROGRAM (as $0 names it), links
# resolved, never on PATH, as a child, with the WORDS after it (--apps-dir
# DIR, say) and the caller's stdin, stdout and stderr, and returns its status,
# 128 + N when a signal N ended it, so the app's doctor goes on to its own
# checks and ends non-zero when any is off. Returns 1, saying
# rk_doctor_forward_line on stderr, when there is no helper there.
# Usage: rk_doctor_forward PROGRAM [WORD]...
rk_doctor_forward() {
  local rkuf_folder rkuf_status=0
  rkuf_folder="$(rk_update_forward_folder "$1")"
  shift
  if [[ ! -f "$rkuf_folder/releasekit-update" || ! -x "$rkuf_folder/releasekit-update" ]]; then
    rk_doctor_forward_line "${RK_DISPLAY_NAME:-${RK_TOOL:-this app}}" "$rkuf_folder" >&2
    return 1
  fi
  "$rkuf_folder/releasekit-update" --doctor "$@" || rkuf_status=$?
  return "$rkuf_status"
}

# Runs releasekit-update beside PROGRAM (the app's program, as $0 names it),
# links resolved, never on PATH, as a child, never exec, with the WORDS after
# `update` as they were given and the caller's stdin, stdout and stderr, so
# anything the app holds around the run stays held until the helper ends.
# Exits with the helper's status, 128 + N when a signal N ended it, or 1,
# saying rk_update_forward_line on stderr when there is no helper there, and
# rk_update_forward_cant_run_line when the one there can't be run.
# Never returns. Usage: rk_update_forward PROGRAM [WORD]...
rk_update_forward() {
  local rkuf_folder rkuf_status=0
  rkuf_folder="$(rk_update_forward_folder "$1")"
  shift
  if [[ ! -e "$rkuf_folder/releasekit-update" ]]; then
    rk_update_forward_line "${RK_DISPLAY_NAME:-${RK_TOOL:-this app}}" "$rkuf_folder" >&2
    exit 1
  fi
  if ! rk_update_forward_runnable "$rkuf_folder/releasekit-update"; then
    rk_update_forward_cant_run_line "${RK_DISPLAY_NAME:-${RK_TOOL:-this app}}" "$rkuf_folder" >&2
    exit 1
  fi
  # A signal the helper gets as well (^C) is its to act on: bash waits for it
  # and exits with its status, rather than dying first.
  trap : INT TERM HUP QUIT
  "$rkuf_folder/releasekit-update" "$@" || rkuf_status=$?
  exit "$rkuf_status"
}
