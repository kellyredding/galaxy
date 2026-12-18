# shellcheck shell=bash
# The 1Password wait at this machine: asks op through the caller's FETCH until
# it provides what it should, the wait or the tries run out, op's CLI turns
# out not to be signed in or not installed, op finds no such account or item,
# or the caller's STOP says so. Sourced by
# signing-env.sh, and by an app's own script that signs without sign.sh, so
# everything here keeps to these rules:
#
#   every name it defines, reads or keeps in a local starts with rk_op_ or
#   RK_OP_, and none follows a letter, a digit or _, so no local of its hides
#   a caller's variable from FETCH, which runs in this shell; it calls nothing
#   outside this file but date, sleep, mktemp, tail and rm; it sets no shell
#   option and no trap; it prints only to stderr; and it runs under bash 3.2
#   and 5.x, with or without set -euo pipefail.
#
# Read when called:
#
#   RK_OP_WAIT   seconds to wait, from the first ask (unset: 120; set to
#                anything but a whole number above 0, empty included, it says
#                so before the first ask and 120 holds)
#   RK_OP_TRIES  a whole number above 0 caps the asks; anything else is no cap
#   RK_OP_PAUSE  seconds between asks, a fraction allowed (unset, empty or not
#                a number: 3)
#   TMPDIR       where op's errors are kept while it asks
#
# The clock is date +%s and the pause sleep, each found on PATH at every call,
# so a test's own date and sleep there replace them; never SECONDS, which a
# test's sleep that returns at once never moves.

RK_OP_SIGN_IN_ADVICE="Check that the 1Password app is running and unlocked, with its command-line integration on, then run it again."

# Succeeds when op's ERROR says its CLI isn't signed in, which no approval
# changes. op exits 1 for every failure, so its words are all there is to tell:
# op 2.34.0's are "You are not currently signed in", "You are not currently
# signed in this account" and "account is not signed in". MEASURED by an
# adopting app: op run from that app, just replaced, fails so until it relaunches.
# Usage: rk_op_signed_out ERROR
rk_op_signed_out() {
  [[ "$1" == *"not currently signed in"* || "$1" == *"account is not signed in"* ]]
}

# Prints how op's ERROR ends a wait at once, since no approval changes it, and
# succeeds: signedout (rk_op_signed_out), noaccount ("no account found for
# filter EXAMPLE", the account named isn't on this machine) or noitem ("…
# isn't an item in the "Vault" vault." or "… isn't an item in any vault.").
# Fails, printing nothing, for any other error. Usage: rk_op_ended_by ERROR
rk_op_ended_by() {
  if rk_op_signed_out "$1"; then
    printf '%s' signedout
  elif [[ "$1" == *"no account found for filter"* ]]; then
    printf '%s' noaccount
  elif [[ "$1" == *"isn't an item in"* ]]; then
    printf '%s' noitem
  else
    return 1
  fi
}

# Prints the clock in whole seconds; fails when date fails or prints anything
# else. Usage: rk_op_now
rk_op_now() {
  local rk_op_reading
  rk_op_reading="$(date +%s)" || return 1
  [[ "$rk_op_reading" =~ ^[0-9]+$ ]] || return 1
  printf '%s' "$rk_op_reading"
}

# Usage: rk_op_sleep SECONDS
rk_op_sleep() { sleep "$1"; }

# Prints the wait RK_OP_WAIT gives, in seconds. Returns 1, still printing the
# default, 120, when it is set to something unusable. Usage: rk_op_bound
rk_op_bound() {
  if [[ -z "${RK_OP_WAIT+set}" ]]; then
    printf '%s' 120
  elif [[ "$RK_OP_WAIT" =~ ^[0-9]+$ ]] && (( 10#$RK_OP_WAIT > 0 )); then
    printf '%s' "$(( 10#$RK_OP_WAIT ))"
  else
    printf '%s' 120
    return 1
  fi
}

# Prints the seconds left of BOUND since START, a reading of rk_op_now: 0 when
# either isn't a number or the clock can't be read now, so a clock it can't
# read ends the wait rather than lengthening it. Usage: rk_op_left START BOUND
rk_op_left() {
  local rk_op_reading rk_op_remaining=0
  if [[ "$1" =~ ^[0-9]+$ && "$2" =~ ^[0-9]+$ ]] && rk_op_reading="$(rk_op_now)"; then
    rk_op_remaining=$(( 10#$2 - (10#$rk_op_reading - 10#$1) ))
    if (( rk_op_remaining < 0 )); then rk_op_remaining=0; fi
    if (( rk_op_remaining > 10#$2 )); then rk_op_remaining=$(( 10#$2 )); fi
  fi
  printf '%s' "$rk_op_remaining"
}

# Sleeps RK_OP_PAUSE, or what is left of the wait when its whole seconds are
# at least that. Usage: rk_op_pause START BOUND
rk_op_pause() {
  local rk_op_for="${RK_OP_PAUSE:-3}" rk_op_remaining
  [[ "$rk_op_for" =~ ^([0-9]+\.?[0-9]*|\.[0-9]+)$ ]] || rk_op_for=3
  rk_op_remaining="$(rk_op_left "$1" "$2")"
  if (( 10#0${rk_op_for%%.*} >= rk_op_remaining )); then rk_op_for="$rk_op_remaining"; fi
  rk_op_sleep "$rk_op_for"
}

# A wait in words: "2 minutes", "1 minute", "90 seconds".
# Usage: rk_op_wait_words SECONDS
rk_op_wait_words() {
  local rk_op_count="$1" rk_op_unit=second
  if (( rk_op_count >= 60 && rk_op_count % 60 == 0 )); then
    rk_op_count=$(( rk_op_count / 60 )) rk_op_unit=minute
  fi
  if (( rk_op_count != 1 )); then rk_op_unit="${rk_op_unit}s"; fi
  printf '%s %s' "$rk_op_count" "$rk_op_unit"
}

# Usage: rk_op_say_waiting BOUND
rk_op_say_waiting() {
  echo "Waiting up to $(rk_op_wait_words "$1") for it; Ctrl-C stops." >&2
}

# Usage: rk_op_say_bad_wait VALUE
rk_op_say_bad_wait() {
  echo "The signing wait \"$1\" isn't a number of seconds; waiting the default 2 minutes." >&2
}

# Asks 1Password through FETCH, a function in the caller's shell that reads
# what it needs with op, sets the caller's variables and writes its files,
# returning non-zero at its first failing op call with op's error on stderr.
# FETCH runs in this shell inside an if, so set -e is off in it: it ends each
# op call with || return. Its stdout goes nowhere, its stderr to a file under
# TMPDIR, removed on every return. STOP, when given, is called inside an if as
# STOP ERROR after any failure but one rk_op_ended_by names, before anything
# is said of it: status 0 ends the ask there.
#
# Returns 0 once FETCH succeeds, RK_OP_ERROR and RK_OP_ENDED empty. Otherwise
# returns 1, RK_OP_ERROR the last line op printed and RK_OP_ENDED one of:
# signedout, noaccount or noitem (rk_op_ended_by: asked once, nothing said),
# missing (FETCH returned 127, a command not found: asked once, nothing said,
# STOP never called), stopped (STOP said so, nothing said of that failure) or
# never (the wait or the tries ran out).
# It prints, each at
# most once: the bad wait (rk_op_say_bad_wait) before the first ask, "Approve
# the 1Password prompt to sign LABEL (op said: ERROR)" after the first
# failure, and the wait (rk_op_say_waiting) before the first pause. It prints
# no last line, which rk_op_say_ended does, and calls no hook. The wait
# is checked only between asks, never cutting one short, since its prompt may
# be being approved. Usage: rk_op_ask LABEL FETCH [STOP]
rk_op_ask() {
  local rk_op_label="$1" rk_op_fetch="$2" rk_op_stop="${3:-}"
  local rk_op_bounded rk_op_start rk_op_errors rk_op_asks=0 rk_op_cap="" rk_op_remaining rk_op_status
  RK_OP_ERROR="" RK_OP_ENDED=""
  rk_op_bounded="$(rk_op_bound)" || rk_op_say_bad_wait "${RK_OP_WAIT-}"
  if [[ "${RK_OP_TRIES-}" =~ ^[0-9]+$ ]] && (( 10#$RK_OP_TRIES > 0 )); then
    rk_op_cap=$(( 10#$RK_OP_TRIES ))
  fi
  if ! rk_op_errors="$(mktemp "${TMPDIR:-/tmp}/releasekit-op.XXXXXX")"; then
    RK_OP_ERROR="no file for op's errors could be made in ${TMPDIR:-/tmp}" RK_OP_ENDED=never
    return 1
  fi
  rk_op_start="$(rk_op_now)" || rk_op_start=""
  while :; do
    rk_op_asks=$(( rk_op_asks + 1 ))
    if "$rk_op_fetch" >/dev/null 2>"$rk_op_errors"; then
      rm -f "${rk_op_errors:?}"
      RK_OP_ERROR=""
      return 0
    else
      rk_op_status=$?
    fi
    RK_OP_ERROR="$(tail -n 1 "$rk_op_errors")"
    # No op on PATH: no approval or wait can bring one.
    if (( rk_op_status == 127 )); then
      RK_OP_ENDED=missing
      break
    fi
    # Signed out, no such account or no such item: no approval changes it.
    if RK_OP_ENDED="$(rk_op_ended_by "$RK_OP_ERROR")"; then
      break
    fi
    if [[ -n "$rk_op_stop" ]] && "$rk_op_stop" "$RK_OP_ERROR"; then
      RK_OP_ENDED=stopped
      break
    fi
    if (( rk_op_asks == 1 )); then
      echo "Approve the 1Password prompt to sign $rk_op_label (op said: $RK_OP_ERROR)" >&2
    fi
    rk_op_remaining="$(rk_op_left "$rk_op_start" "$rk_op_bounded")"
    if [[ -n "$rk_op_cap" ]] && (( rk_op_asks >= rk_op_cap )) || (( rk_op_remaining <= 0 )); then
      RK_OP_ENDED=never
      break
    fi
    if (( rk_op_asks == 1 )); then rk_op_say_waiting "$rk_op_bounded"; fi
    rk_op_pause "$rk_op_start" "$rk_op_bounded"
  done
  rm -f "${rk_op_errors:?}"
  return 1
}

# The last lines for how the last rk_op_ask ended, on stderr: signedout,
# noaccount, noitem, missing and never each say so, stopped and an ask that
# succeeded say nothing, since whoever stopped it says why.
# Usage: rk_op_say_ended LABEL
rk_op_say_ended() {
  case "${RK_OP_ENDED:-}" in
    signedout)
      echo "Nothing was signed: 1Password's CLI isn't signed in at this machine, so no approval can provide what $1 needs. op said: ${RK_OP_ERROR:-}" >&2
      echo "$RK_OP_SIGN_IN_ADVICE" >&2
      ;;
    noaccount)
      echo "Nothing was signed: the 1Password account this app names isn't on this machine, so no approval can provide what $1 needs. op said: ${RK_OP_ERROR:-}" >&2
      ;;
    noitem)
      echo "Nothing was signed: the item this app names isn't in 1Password, so no approval can provide what $1 needs. op said: ${RK_OP_ERROR:-}" >&2
      ;;
    missing)
      echo "Nothing was signed: 1Password's CLI (op) isn't installed at this machine, so nothing can provide what $1 needs." >&2
      ;;
    never)
      echo "1Password never provided what $1 needs. Last error from op: ${RK_OP_ERROR:-}" >&2
      ;;
  esac
  return 0
}

# Runs nothing and returns 0, whatever HOOK names, defined or not. It ran the
# one hook of the app's a key source could, the app's advice once 1Password at
# this machine gave up, which the release after 0.6.0 took away: the kit gives
# no app's advice. It stays so a key source that still calls it, or guards on
# it, loads and signs as one that doesn't. Usage: rk_op_hook HOOK [ARG]...
rk_op_hook() {
  return 0
}
