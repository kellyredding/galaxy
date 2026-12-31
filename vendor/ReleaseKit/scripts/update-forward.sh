# shellcheck shell=bash
# The update and doctor commands of an app whose program is bash: each
# forwards to releasekit-update beside the program, and says ReleaseKit's
# line when there is none, or when the one there can't be run (README.md,
# "The app's `update` forwards to it", and "`releasekit-update --doctor`").
# The app's program sources this, sets RK_DISPLAY_NAME or RK_TOOL, may define
# rk_after_update, and calls rk_update_forward or rk_doctor_forward_all.
# Sourcing it runs nothing.
#
# A program in another language runs this file's text, embedded when it was
# built, as bash's command (README.md, "A program in another language"):
#
#   /bin/bash -c TEXT releasekit-forward update APP PROGRAM [WORD]...
#   /bin/bash -c TEXT releasekit-forward doctor [--own-checks ENTRY] APP PROGRAM [WORD]...
#
# APP its name, PROGRAM its own executable's path and WORDS the ones after
# its update or doctor. The program execs bash for either, which keeps its
# process and runs the helper as its child, waiting out SIGINT, SIGQUIT,
# SIGHUP and SIGTERM, as rk_update_forward and rk_doctor_forward do. For the
# doctor, once the helper has ended, or a line said there is none it can run,
# bash execs `PROGRAM ENTRY STATUS`, the program's own checks, given the
# helper's status (1 after a line), or with no --own-checks exits with it.
# With --json among the doctor's WORDS, bash runs those checks as a child
# instead, and prints both parts as one JSON object (rk_doctor_forward_json).
# A step of the program's own after the update goes in an rk_after_update
# defined in TEXT ahead of this file's.

# This forwarder's release, the README status line's, handed to the helper
# alone as RK_FORWARD_RELEASE: releasekit-update ignores it, and
# test/forwarder's stand-in requires it, so a copy or another release's fails.
rkuf_release=0.11.0

# The one line every app's update says when there is no releasekit-update
# beside it, the same word for word whatever the program is written in.
# APP is the app's name, FOLDER the folder its program is in, links resolved.
# Usage: rk_update_forward_line APP FOLDER
rk_update_forward_line() {
  printf "Error: there's no releasekit-update in %s, so this copy of %s can't update itself; run the installed copy's update, or install %s again.\n" \
    "$2" "$1" "$1"
}

# The one line every app's update says when there is a releasekit-update
# beside it that can't be run (not executable, not a program, or one the
# system won't start), as rk_update_forward_line is for none there.
# Usage: rk_update_forward_cant_run_line APP FOLDER
rk_update_forward_cant_run_line() {
  printf "Error: %s/releasekit-update is there but can't be run, so this copy of %s can't update itself; install %s again.\n" \
    "$2" "$1" "$1"
}

# Whether HELPER is a file this user may run that is a program: a script's
# #! or a Mach-O file's magic number first. Bash would run any other file it
# is given as a script of its own. The first four bytes, in the file's order
# (od -tx1): a thin Mach-O's magic is in its architecture's byte order, so
# 64-bit cffaedfe and 32-bit cefaedfe little-endian, feedfacf and feedface
# big-endian (<mach-o/loader.h>: MH_CIGAM_64, MH_CIGAM, MH_MAGIC_64,
# MH_MAGIC); a universal file's header is always big-endian on disk, so
# cafebabe, or cafebabf for 64-bit offsets, and never byte-swapped
# (<mach-o/fat.h>: FAT_MAGIC, FAT_MAGIC_64). artifacts.sh's rk_is_macho holds
# the same six.
# Usage: rk_update_forward_runnable HELPER
rk_update_forward_runnable() {
  local rkuf_magic
  [[ -f "$1" && -x "$1" ]] || return 1
  rkuf_magic="$(od -An -N4 -tx1 -- "$1" 2>/dev/null)" || return 1
  rkuf_magic="${rkuf_magic//[[:space:]]/}"
  case "$rkuf_magic" in
    2321*|cffaedfe|cefaedfe|feedfacf|feedface|cafebabe|cafebabf) return 0 ;;
  esac
  return 1
}

# Whether the system starts HELPER, a file rk_update_forward_runnable takes
# for a program: run once with --start-check alone, its input /dev/null, its
# output captured and its errors, bash's own lines about it among them, kept
# from the caller's stderr, it must answer releasekit-update's token alone and
# exit 0. MEASURED (/bin/bash 3.2 and bash 5.3): a file for another
# architecture is refused or killed as it starts, a Mach-O magic number with
# no Mach-O behind it fails with bash's own error, and one with no NUL byte
# bash runs as a script of its own, which may exit 0; none answers the token.
# Usage: rk_update_forward_starts HELPER
rk_update_forward_starts() {
  local rkuf_said
  rkuf_said="$(exec 2>/dev/null; RK_FORWARD_RELEASE="$rkuf_release" "$1" --start-check </dev/null)" || return 1
  [[ "$rkuf_said" == "releasekit-update starts" ]]
}

# The one line every app's doctor says when there is no releasekit-update
# beside it, as rk_update_forward_line is for its update.
# Usage: rk_doctor_forward_line APP FOLDER
rk_doctor_forward_line() {
  printf "Error: there's no releasekit-update in %s, so this copy of %s can't check its install; run the installed copy's doctor, or install %s again.\n" \
    "$2" "$1" "$1"
}

# The one line every app's doctor says when there is a releasekit-update
# beside it that can't be run, as rk_update_forward_cant_run_line is for its
# update. Usage: rk_doctor_forward_cant_run_line APP FOLDER
rk_doctor_forward_cant_run_line() {
  printf "Error: %s/releasekit-update is there but can't be run, so this copy of %s can't check its install; install %s again.\n" \
    "$2" "$1" "$1"
}

# The one line a program in another language says when it runs this file's
# text through /bin/bash (releasekit-forward, below) and /bin/bash itself
# can't be started, the exec or the spawn failing: for its update and its
# doctor alike, word for word, exit 1, never the system's words for why. Bash
# never says it, being what failed; it is here so every app's words are the
# kit's. The words are update-forward-no-bash.txt's, the printf format beside
# this file in the vendored scripts/ (one line, %s the app's name, its own
# newline last), which a program in another language embeds when it is built
# and says itself; a bash program never calls this, so it needn't install that
# file beside this one. Usage: rk_update_forward_no_bash_line APP
rk_update_forward_no_bash_line() {
  local rkuf_file rkuf_format
  rkuf_file="$(dirname "${BASH_SOURCE[0]}")/update-forward-no-bash.txt"
  rkuf_format="$(cat -- "$rkuf_file")" || return 1
  # shellcheck disable=SC2059 # the file is the format, held to one %s
  printf "$rkuf_format\n" "$1"
}

# Whether the helper's status after a run says it never started: 126 or 127,
# which bash gives a program it couldn't start, and the helper no longer
# answering --start-check. The helper passes on its installer's status, or a
# checkout's package script's, so 126 or 127 alone may be theirs.
# Usage: rk_update_forward_never_started STATUS HELPER
rk_update_forward_never_started() {
  [[ "$1" == 126 || "$1" == 127 ]] && ! rk_update_forward_starts "$2"
}

# The app's rk_after_update STATUS, when it defines one, run once, just before
# the update exits: STATUS the helper's, or not-started when no helper started
# (none there, or one that can't be run), never a number a helper could exit
# with. In a subshell under set -e, never in a ||, so a failing command ends
# the hook there; its status is ignored, and the caller's errexit given back.
# Usage: rk_update_forward_after STATUS
rk_update_forward_after() {
  local rkuf_errexit=false
  declare -F rk_after_update >/dev/null || return 0
  case "$-" in *e*) rkuf_errexit=true ;; esac
  set +e
  (set -e; rk_after_update "$1")
  if $rkuf_errexit; then set -e; fi
  return 0
}

# Runs HELPER with WORDS, as a child, never exec, and sets the caller's
# rkuf_status to its status, 128 + N when a signal N ended it. A signal the
# helper gets as well (^C, or a hang-up or TERM to the whole process group) is
# its to act on, and one sent to the caller alone never reaches it: bash waits
# out SIGINT, SIGQUIT, SIGHUP and SIGTERM until the helper has ended, rather
# than dying first. A trap, not an ignore, so the helper starts with each
# signal's default. The four are given back as the caller had them, so a
# Ctrl-C after the helper stops what follows. The update's and the doctor's
# alike. For rk_doctor_forward_json (rkuf_captures), its stdout goes in the
# caller's rkuf_out, the helper still this shell's own child: the exec makes
# it the substitution's process. Usage: rk_update_forward_run HELPER [WORD]...
rk_update_forward_run() {
  local rkuf_traps
  rkuf_traps="$(trap -p INT QUIT HUP TERM)"
  trap : INT QUIT HUP TERM
  rkuf_status=0
  if [[ -n "${rkuf_captures:-}" ]]; then
    rkuf_out="$(RK_FORWARD_RELEASE="$rkuf_release" exec "$@")" || rkuf_status=$?
  else
    RK_FORWARD_RELEASE="$rkuf_release" "$@" || rkuf_status=$?
  fi
  trap - INT QUIT HUP TERM
  eval "$rkuf_traps"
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

# One of the doctor's two lines on stderr, and for rk_doctor_forward_json in the
# caller's rkuf_said. Usage: rk_doctor_forward_say LINE-FUNCTION APP FOLDER
rk_doctor_forward_say() {
  [[ -z "${rkuf_captures:-}" ]] || rkuf_said="$("$@")"
  "$@" >&2
}

# Runs releasekit-update --doctor beside PROGRAM (as $0 names it), links
# resolved, never on PATH, as a child, with the WORDS after it (--apps-dir
# DIR, say) and the caller's stdin, stdout and stderr, waiting out SIGINT,
# SIGQUIT, SIGHUP and SIGTERM while it runs as rk_update_forward does, and
# returns its status, 128 + N when a signal N ended it, so the app's doctor
# goes on to its own checks: it exits with this status when it isn't 0, and
# otherwise 1 when a check of its own is off (README.md, "The app's
# `doctor`"). Returns 1, saying rk_doctor_forward_line on stderr, when there
# is no helper there, and rk_doctor_forward_cant_run_line when the one there
# can't be run (not executable, not a program, or one the system won't start).
# Usage: rk_doctor_forward PROGRAM [WORD]...
rk_doctor_forward() {
  local rkuf_folder rkuf_name rkuf_status=0
  rkuf_folder="$(rk_update_forward_folder "$1")"
  shift
  rkuf_name="${RK_DISPLAY_NAME:-${RK_TOOL:-this app}}"
  if [[ ! -e "$rkuf_folder/releasekit-update" ]]; then
    rk_doctor_forward_say rk_doctor_forward_line "$rkuf_name" "$rkuf_folder"
    return 1
  fi
  if ! rk_update_forward_runnable "$rkuf_folder/releasekit-update" \
    || ! rk_update_forward_starts "$rkuf_folder/releasekit-update"; then
    rk_doctor_forward_say rk_doctor_forward_cant_run_line "$rkuf_name" "$rkuf_folder"
    return 1
  fi
  rk_update_forward_run "$rkuf_folder/releasekit-update" --doctor "$@"
  if rk_update_forward_never_started "$rkuf_status" "$rkuf_folder/releasekit-update"; then
    rk_doctor_forward_say rk_doctor_forward_cant_run_line "$rkuf_name" "$rkuf_folder"
    return 1
  fi
  return "$rkuf_status"
}

# The whole doctor of a bash program: rk_doctor_forward, then OWN, the
# program's function (or command) that runs its own checks, each printed as a
# line in the line form (README.md, "The app's `doctor`") and its status not 0
# when one is off; "" with none. Exits with the helper's status when that
# isn't 0, else 1 when OWN's isn't, else 0. With --json among the WORDS, both
# parts as one JSON object instead. OWN is called in a `||`, its status its
# answer. Never returns. Usage: rk_doctor_forward_all PROGRAM OWN [WORD]...
rk_doctor_forward_all() {
  local rkuf_app_checks="$2" rkuf_status=0 rkuf_said=""
  if rk_doctor_forward_wants_json "${@:3}"; then
    rk_doctor_forward_json "$1" "${rkuf_app_checks:+rk_doctor_forward_own}" "${@:3}"
    exit "$rkuf_status"
  fi
  rk_doctor_forward "$1" "${@:3}" || rkuf_status=$?
  if [[ -n "$rkuf_app_checks" ]]; then rk_doctor_forward_own "$rkuf_status" || rkuf_status=$?; fi
  exit "$rkuf_status"
}

# The caller's own checks after the helper's STATUS, returning what the doctor
# exits with: rk_doctor_forward_all's rkuf_app_checks, a bash program's; and
# `PROGRAM ENTRY STATUS`, releasekit-forward's, which this process becomes.
# Usage: rk_doctor_forward_own STATUS; rk_doctor_forward_entry STATUS
rk_doctor_forward_own() {
  local rkuf_mine=0
  "$rkuf_app_checks" || rkuf_mine=1
  [[ "$1" == 0 ]] || return "$1"
  return "$rkuf_mine"
}
rk_doctor_forward_entry() { exec "$rkuf_program" "$rkuf_entry" "$1"; }

# Whether --json, the forwarder's own word, is among the doctor's WORDS.
# Usage: rk_doctor_forward_wants_json [WORD]...
rk_doctor_forward_wants_json() {
  local rkuf_word
  for rkuf_word in "$@"; do [[ "$rkuf_word" != --json ]] || return 0; done
  return 1
}

# The doctor as one JSON object on stdout (README.md, "The doctor as JSON"),
# made from what the plain doctor prints: runs rk_doctor_forward with the WORDS
# but --json, then OWN STATUS when OWN isn't "", capturing each one's stdout
# and leaving its stderr, and sets the caller's rkuf_status to what the plain
# doctor exits with and rkuf_said to the line for a helper that never ran. For
# words the helper refuses (2, nothing on stdout) it prints no JSON and runs no
# more. SIGINT, SIGQUIT, SIGHUP and SIGTERM are waited out until the object is
# printed, whole. Usage: rk_doctor_forward_json PROGRAM OWN [WORD]...
rk_doctor_forward_json() {
  local rkuf_captures=true rkuf_program="$1" rkuf_own="$2" rkuf_word rkuf_words=() rkuf_was
  local rkuf_out="" rkuf_install rkuf_given rkuf_name rkuf_quoted rkuf_checks="" rkuf_ok=false
  shift 2
  for rkuf_word in "$@"; do [[ "$rkuf_word" == --json ]] || rkuf_words+=("$rkuf_word"); done
  rkuf_was="$(trap -p INT QUIT HUP TERM)"
  trap : INT QUIT HUP TERM
  rkuf_status=0 rkuf_said=""
  rk_doctor_forward "$rkuf_program" ${rkuf_words[@]+"${rkuf_words[@]}"} || rkuf_status=$?
  if [[ "$rkuf_status" != 2 || -n "$rkuf_out$rkuf_said" ]]; then
    rkuf_install="$rkuf_out" rkuf_given="$rkuf_status" rkuf_name="${RK_DISPLAY_NAME:-${RK_TOOL:-this app}}"
    if [[ -n "$rkuf_own" ]]; then
      rkuf_status=0
      rkuf_out="$("$rkuf_own" "$rkuf_given")" || rkuf_status=$?
    fi
    rk_doctor_forward_part install "ReleaseKit's check of the install" "$rkuf_install" "$rkuf_given" 0 "$rkuf_said"
    if [[ -n "$rkuf_own" ]]; then
      rk_doctor_forward_part app "$rkuf_name's own checks" "$rkuf_out" "$rkuf_status" "$rkuf_given" ""
    fi
    [[ "$rkuf_status" != 0 ]] || rkuf_ok=true
    rk_doctor_forward_quote "$rkuf_name"
    printf '{"schema": 1, "app": %s, "ok": %s, "checks": [%s]}\n' "$rkuf_quoted" "$rkuf_ok" "$rkuf_checks"
  fi
  trap - INT QUIT HUP TERM
  eval "$rkuf_was"
}

# Adds to the caller's rkuf_checks each check in OUT, what PART printed in the
# line form, then one of its own, off and "checked": false, for what the part
# didn't do: SAID when no helper ran, else read from its STATUS. GIVEN is the
# status the part was handed to exit with, which says nothing of the part. WHO
# is what the part is called.
# Usage: rk_doctor_forward_part PART WHO OUT STATUS GIVEN SAID
rk_doctor_forward_part() {
  local LC_ALL=C rkuf_rest="$3"$'\n' rkuf_line rkuf_text rkuf_level="" rkuf_detail="" rkuf_unread=""
  local rkuf_off=false rkuf_signal="" rkuf_why=""
  while [[ -n "$rkuf_rest" ]]; do
    rkuf_line="${rkuf_rest%%$'\n'*}"
    rkuf_rest="${rkuf_rest#*$'\n'}"
    case "$rkuf_line" in
      "All "[0-9]*" checks are ok." | [0-9]*" of "[0-9]*" checks are off.") continue ;;
      "ok "*[!\ ]* | "info "*[!\ ]* | "warn "*[!\ ]* | "off "*[!\ ]*)
        rk_doctor_forward_check "$1" "$rkuf_level" "$rkuf_detail" "$rkuf_unread"
        rkuf_level="${rkuf_line%% *}" rkuf_text="${rkuf_line#* }" rkuf_unread=""
        rkuf_detail="${rkuf_text#"${rkuf_text%%[! ]*}"}"
        [[ "$rkuf_level" != off ]] || rkuf_off=true ;;
      *[![:space:]]*)
        if [[ -n "$rkuf_level" ]]; then
          rkuf_detail="$rkuf_detail"$'\n'"$rkuf_line"
        else
          rkuf_level=off rkuf_unread=true rkuf_off=true
          rkuf_detail="$2 printed a line that starts with no level (ok, info, warn or off), so it can't be read as a check: $rkuf_line"
        fi ;;
    esac
  done
  rk_doctor_forward_check "$1" "$rkuf_level" "$rkuf_detail" "$rkuf_unread"
  if [[ -n "$6" ]]; then
    rkuf_why="${6#Error: }"
  elif [[ "$4" != 0 && "$4" != "$5" ]]; then
    if (( $4 > 128 )); then rkuf_signal="$(kill -l "$(($4 - 128))" 2>/dev/null)" || rkuf_signal=""; fi
    if [[ -n "$rkuf_signal" ]]; then
      rkuf_why="$2 stopped at a signal, SIG$rkuf_signal, and may not have made every check"
    elif [[ ( "$4" == 126 || "$4" == 127 ) && -z "$3" ]]; then
      rkuf_why="$2 couldn't be started"
    elif ! $rkuf_off; then
      rkuf_why="$2 exited $4 with no off line to say why"
    fi
  fi
  if [[ -z "$rkuf_why$rkuf_level" ]]; then rkuf_why="$2 printed no checks"; fi
  if [[ -n "$rkuf_why" ]]; then rk_doctor_forward_check "$1" off "$rkuf_why" true; fi
}

# Adds one check to the caller's rkuf_checks, none for no LEVEL; UNREAD not ""
# for one that couldn't be made or read.
# Usage: rk_doctor_forward_check PART LEVEL DETAIL UNREAD
rk_doctor_forward_check() {
  local rkuf_quoted
  [[ -n "$2" ]] || return 0
  rk_doctor_forward_quote "$3"
  rkuf_checks="$rkuf_checks${rkuf_checks:+,}"$'\n'"  {\"part\": \"$1\", \"level\": \"$2\", \"detail\": $rkuf_quoted${4:+, \"checked\": false}}"
}

# TEXT as a JSON string, in the caller's rkuf_quoted.
# Usage: rk_doctor_forward_quote TEXT
rk_doctor_forward_quote() {
  local LC_ALL=C rkuf_text="$1" rkuf_n rkuf_escape
  local rkuf_controls=$'\001\002\003\004\005\006\007\010\011\012\013\014\015\016\017\020\021\022\023\024\025\026\027\030\031\032\033\034\035\036\037'
  rkuf_text=${rkuf_text//\\/\\\\}
  rkuf_text=${rkuf_text//\"/\\\"}
  if [[ "$rkuf_text" == *[$'\001'-$'\037']* ]]; then
    for ((rkuf_n = 0; rkuf_n < 31; rkuf_n++)); do
      printf -v rkuf_escape '\\u%04x' "$((rkuf_n + 1))"
      rkuf_text=${rkuf_text//"${rkuf_controls:rkuf_n:1}"/$rkuf_escape}
    done
  fi
  rkuf_quoted="\"$rkuf_text\""
}

# Runs releasekit-update beside PROGRAM (the app's program, as $0 names it),
# links resolved, never on PATH, as a child, never exec, with the WORDS after
# `update` as they were given and the caller's stdin, stdout and stderr, so
# anything the app holds around the run stays held until the helper ends.
# Exits with the helper's status, 128 + N when a signal N ended it, or 1,
# saying rk_update_forward_line on stderr when there is no helper there, and
# rk_update_forward_cant_run_line when the one there can't be run (not
# executable, not a program, or one the system won't start: it is asked
# rk_update_forward_starts first). With --doctor its first word, the kit's
# doctor through the update (README.md, "Two ways reach ReleaseKit's
# doctor"), it says the doctor's lines for each instead,
# rk_doctor_forward_line and rk_doctor_forward_cant_run_line. Just before
# the exit, the app's rk_after_update STATUS runs, when the app defines it:
# once the helper has ended, however it ended, given its status, and when no
# helper started, given not-started, after the line (README.md, "Hooks").
# With --json after that --doctor, it prints the doctor's part as JSON
# (rk_doctor_forward_json), rk_after_update's stdout then sent to stderr.
# Never returns. Usage: rk_update_forward PROGRAM [WORD]...
rk_update_forward() {
  local rkuf_folder rkuf_helper rkuf_name rkuf_status=0 rkuf_said=""
  local rkuf_none=rk_update_forward_line rkuf_cant_run=rk_update_forward_cant_run_line
  if [[ "${2:-}" == --doctor ]] && rk_doctor_forward_wants_json "${@:3}"; then
    rk_doctor_forward_json "$1" "" "${@:3}"
    if [[ -n "$rkuf_said" ]]; then
      rk_update_forward_after not-started >&2
    else
      rk_update_forward_after "$rkuf_status" >&2
    fi
    exit "$rkuf_status"
  fi
  rkuf_folder="$(rk_update_forward_folder "$1")"
  shift
  rkuf_helper="$rkuf_folder/releasekit-update"
  rkuf_name="${RK_DISPLAY_NAME:-${RK_TOOL:-this app}}"
  if [[ "${1:-}" == --doctor ]]; then
    rkuf_none=rk_doctor_forward_line rkuf_cant_run=rk_doctor_forward_cant_run_line
  fi
  if [[ ! -e "$rkuf_helper" ]]; then
    "$rkuf_none" "$rkuf_name" "$rkuf_folder" >&2
    rk_update_forward_after not-started
    exit 1
  fi
  if ! rk_update_forward_runnable "$rkuf_helper" || ! rk_update_forward_starts "$rkuf_helper"; then
    "$rkuf_cant_run" "$rkuf_name" "$rkuf_folder" >&2
    rk_update_forward_after not-started
    exit 1
  fi
  # The four signals waited out while the helper runs, then given back as the
  # caller had them, for the hook: a Ctrl-C now stops it.
  rk_update_forward_run "$rkuf_helper" "$@"
  if rk_update_forward_never_started "$rkuf_status" "$rkuf_helper"; then
    "$rkuf_cant_run" "$rkuf_name" "$rkuf_folder" >&2
    rk_update_forward_after not-started
    exit 1
  fi
  rk_update_forward_after "$rkuf_status"
  exit "$rkuf_status"
}

# Run as bash's command, the text of this file, by a program in another
# language (above): never when sourced, which runs nothing.
if [[ -z "${BASH_SOURCE[0]:-}" && "$0" == releasekit-forward ]]; then
  rkuf_entry=""
  if [[ "${1:-}" == doctor && "${2:-}" == --own-checks ]]; then
    rkuf_entry="${3:-}"
    set -- doctor "${@:4}"
    [[ -n "$rkuf_entry" ]] || set --
  fi
  if [[ $# -lt 3 || ( "$1" != update && "$1" != doctor ) ]]; then
    echo "usage: bash -c TEXT releasekit-forward update APP PROGRAM [WORD]..." >&2
    echo "       bash -c TEXT releasekit-forward doctor [--own-checks ENTRY] APP PROGRAM [WORD]..." >&2
    exit 2
  fi
  RK_DISPLAY_NAME="$2"
  if [[ "$1" == update ]]; then
    rk_update_forward "$3" "${@:4}"
  fi
  rkuf_status=0
  if rk_doctor_forward_wants_json "${@:4}"; then
    rk_doctor_forward_json "$3" "${rkuf_entry:+rk_doctor_forward_entry}" "${@:4}"
    exit "$rkuf_status"
  fi
  rk_doctor_forward "$3" "${@:4}" || rkuf_status=$?
  [[ -n "$rkuf_entry" ]] || exit "$rkuf_status"
  exec "$3" "$rkuf_entry" "$rkuf_status"
fi
