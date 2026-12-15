# shellcheck shell=bash
# shellcheck disable=SC2154 # the app's settings, set before this is sourced
# Where an app's release identity lives in 1Password, the pin every signing
# checks against, and the key source hook. Sourced by sign.sh,
# package-core.sh, release-core.sh and signing-identity, after the app has set:
#
#   RK_SIGNING_OP_ACCOUNT_VAR  the name of the variable holding the 1Password
#                              account (op --account): its sign-in address or
#                              account ID
#   RK_SIGNING_OP_ITEM_VAR     the name of the variable holding the identity's
#                              item, op://VAULT/ITEM
#   RK_RELEASE_SHA1            the identity's certificate SHA-1, upper case
#                              without colons; empty until the identity exists
#   RK_IDENTITY                the identity's common name
#
# and, optionally:
#
#   RK_SIGNING_NAME            the signing's name, passed to the key source hook
#                              (default: RK_TOOL)
#   RK_PIN_WHERE               where the app keeps its pin, for messages
#                              (default: RK_RELEASE_SHA1 in the app's settings)
#   RK_KEY_SOURCE_NAME         what the key source hook is called in messages
#                              about a remote key (default: the key source)
#
# The two variables the *_VAR settings name are set in the maintainer's own
# shell profile, never in a repository, and neither has a default.
#
# The key source hook. With neither function defined, the key comes from
# 1Password at this machine (rk_signing_at_machine).
#
#   rk_key_source SIGNING LABEL WHAT FETCH FILE
#       Gets the identity into FILE. Returns 0 having set RK_KEY_VIA to one of
#       two words, the hook's whole answer: local, when FETCH ran in this shell
#       at this machine and wrote FILE and the password (rk_signing_at_machine
#       LABEL FETCH does that), or remote, when the hook wrote FILE itself and
#       set RK_KEY_PASSWORD. Either way the key is then the hook's: ReleaseKit
#       never reads 1Password again. Any other status refuses the signing and
#       is the exit status of sign.sh, bin/package and bin/release, unchanged;
#       ReleaseKit gives no code a meaning of its own. A hook that would rather
#       fall back to 1Password than refuse runs rk_signing_at_machine itself
#       and answers local. It is called bare, so set -e holds inside it. WHAT
#       says what is being signed, for whoever approves it. Within sign.sh,
#       TMPDIR is then the signing's own folder, removed when it ends.
#   rk_key_done SIGNING signed|failed [MESSAGE]
#       Called once, after a remote key, with how the signing ended, last of
#       all, once the throwaway keychain is deleted and off the search list.
#       Its own status is ignored. It must end on its own; Ctrl-C still stops
#       it.
#   rk_fetch_failed ERROR
#       Called once when 1Password at this machine gives up for good (once
#       its wait is up, or at once when op isn't signed in), with op's last error,
#       after ReleaseKit's own lines (rk_signing_at_machine),
#       everything it prints going to stderr: advice only the app knows. Its
#       status is ignored. A key source hook that fetches some other way calls
#       it itself when its own fetch gives up.

RK_SIGNING_NAME="${RK_SIGNING_NAME:-${RK_TOOL:-}}"
[[ -n "${RK_PIN_WHERE:-}" ]] || RK_PIN_WHERE="RK_RELEASE_SHA1 in the app's settings"

# Succeeds when op's ERROR says its CLI isn't signed in, which no approval
# changes. op exits 1 for every failure, so its words are all there is to tell:
# op 2.34.0's are "You are not currently signed in", "You are not currently
# signed in this account" and "account is not signed in". MEASURED by an
# adopting app: op run from that app, just replaced, fails so until it relaunches.
# Usage: rk_op_signed_out ERROR
rk_op_signed_out() {
  [[ "$1" == *"not currently signed in"* || "$1" == *"account is not signed in"* ]]
}

# How long 1Password at this machine is waited for, in seconds: RK_SIGNING_WAIT
# (default 120), from the first ask. It is checked only between op's calls,
# never cutting one short, since its prompt may be being approved, so the
# longest wait is the bound plus one call. Set to anything but a whole number
# above 0, it says so in one line and the default holds. Usage: rk_op_wait;
# prints it.
rk_op_wait() {
  local bound="${RK_SIGNING_WAIT-}"
  if [[ -z "${RK_SIGNING_WAIT+set}" ]]; then
    printf '%s' 120
  elif [[ "$bound" =~ ^[0-9]+$ ]] && (( 10#$bound > 0 )); then
    printf '%s' "$(( 10#$bound ))"
  else
    echo "The signing wait \"$bound\" isn't a number of seconds; waiting the default 2 minutes." >&2
    printf '%s' 120
  fi
}

# Says, once op has failed and will be asked again, how long it is waited for,
# in words: "2 minutes", "90 seconds". Usage: rk_op_say_waiting BOUND
rk_op_say_waiting() {
  local count="$1" unit=second
  if (( count >= 60 && count % 60 == 0 )); then count=$(( count / 60 )) unit=minute; fi
  if (( count != 1 )); then unit+=s; fi
  echo "Waiting up to $count $unit for it; Ctrl-C stops." >&2
}

# Succeeds when op is to be asked again after failing ATTEMPT times: the wait,
# begun at START (SECONDS), isn't up, and TRIES, when given, aren't all made.
# Usage: rk_op_again START BOUND ATTEMPT [TRIES]
rk_op_again() {
  [[ -z "${4:-}" ]] || (( $3 < $4 )) || return 1
  (( SECONDS - $1 < $2 ))
}

# Sleeps RK_SIGNING_PAUSE (seconds, default 3), or what is left of the wait
# when that is less. Usage: rk_op_pause START BOUND
rk_op_pause() {
  local pause="${RK_SIGNING_PAUSE:-3}" left=$(( $2 - (SECONDS - $1) )) whole
  whole="${pause%%.*}"
  (( left > 0 )) || left=0
  if [[ "${whole:-0}" =~ ^[0-9]+$ ]] && (( 10#${whole:-0} >= left )); then pause="$left"; fi
  sleep "$pause"
}

# 1Password at this machine alone: FETCH until it succeeds or the wait
# (rk_op_wait) is up, or at once when op's CLI isn't signed in. RK_SIGNING_TRIES,
# when set, also caps the tries. The retries give a prompt still on screen time
# to be approved. Usage: rk_signing_at_machine LABEL FETCH
rk_signing_at_machine() {
  local label="$1" fetch="$2" tries="${RK_SIGNING_TRIES:-}" bound start
  local errors attempt=0 last_error=""
  bound="$(rk_op_wait)"
  errors="$(mktemp "${TMPDIR:-/tmp}/releasekit-op.XXXXXX")"
  start=$SECONDS
  while :; do
    attempt=$(( attempt + 1 ))
    if "$fetch" >/dev/null 2>"$errors"; then
      rm -f "${errors:?}"
      return 0
    fi
    last_error="$(tail -n 1 "$errors")"
    if rk_op_signed_out "$last_error"; then
      rm -f "${errors:?}"
      echo "Nothing was signed: 1Password's CLI isn't signed in at this machine, so no approval can provide what $label needs. op said: $last_error" >&2
      echo "Check that the 1Password app is running and unlocked, with its command-line integration on, then run it again." >&2
      rk_signing_fetch_failed "$last_error"
      return 1
    fi
    if (( attempt == 1 )); then echo "Approve the 1Password prompt to sign $label (op said: $last_error)" >&2; fi
    rk_op_again "$start" "$bound" "$attempt" "$tries" || break
    if (( attempt == 1 )); then rk_op_say_waiting "$bound"; fi
    rk_op_pause "$start" "$bound"
  done
  rm -f "${errors:?}"
  echo "1Password never provided what $label needs. Last error from op: $last_error" >&2
  rk_signing_fetch_failed "$last_error"
  return 1
}

# 1Password at this machine gave up for good: the app's rk_fetch_failed ERROR,
# when it defines one, with op's last error, all its output on stderr, for
# advice only the app knows. In a subshell under set -e, never in a ||; its
# status is ignored, and the caller's own set -e is as it was.
# Usage: rk_signing_fetch_failed ERROR
rk_signing_fetch_failed() {
  declare -F rk_fetch_failed >/dev/null || return 0
  local errexit=false
  [[ $- != *e* ]] || errexit=true
  set +e
  (set -e; rk_fetch_failed "$1") >&2
  if $errexit; then set -e; fi
  return 0
}

# The account the app's setting names, or empty.
rk_signing_account() {
  [[ -n "${RK_SIGNING_OP_ACCOUNT_VAR:-}" ]] || return 0
  printf '%s' "${!RK_SIGNING_OP_ACCOUNT_VAR:-}"
}

# Waits until op reaches the account through the 1Password app, whose approval
# prompt the first call raises. Not `op whoami`: it reports "not signed in"
# without ever prompting. op gives up on the app within a few seconds, often
# while its prompt is still on screen, hence the retries, for as long as
# signing waits (rk_op_wait), and no more than RK_OP_WAIT_TRIES when set.
# Usage: rk_wait_for_op <the caller's name>
rk_wait_for_op() {
  local who="$1" tries="${RK_OP_WAIT_TRIES:-}" bound start attempt=0
  bound="$(rk_op_wait)"
  start=$SECONDS
  while :; do
    attempt=$(( attempt + 1 ))
    op vault list --account "$(rk_signing_account)" >/dev/null 2>&1 && return 0
    if (( attempt == 1 )); then echo "Approve the 1Password prompt to continue..." >&2; fi
    rk_op_again "$start" "$bound" "$attempt" "$tries" || break
    if (( attempt == 1 )); then rk_op_say_waiting "$bound"; fi
    rk_op_pause "$start" "$bound"
  done
  echo "$who: 1Password never approved this shell." >&2
  return 1
}

# Gets the identity into FILE through the app's key source hook, or 1Password
# at this machine without one. Sets RK_KEY_VIA (local or remote) and, for
# remote, RK_KEY_PASSWORD. Called bare, under set -e: a hook's non-zero status
# ends the caller with that status. Usage: rk_signing_obtain SIGNING LABEL WHAT FETCH FILE
rk_signing_obtain() {
  # shellcheck disable=SC2034 # read by sign.sh
  RK_KEY_VIA="" RK_KEY_PASSWORD=""
  if declare -F rk_key_source >/dev/null; then
    rk_key_source "$@"
    case "$RK_KEY_VIA" in
      local|remote) return 0 ;;
    esac
    echo "the app's key source answered '$RK_KEY_VIA', not local or remote" >&2
    echo "  (rk_key_source sets RK_KEY_VIA to local or remote.)" >&2
    return 1
  fi
  # Bare, so set -e holds in the app's rk_fetch_failed, which it may call.
  rk_signing_at_machine "$2" "$4"
  RK_KEY_VIA=local
}

# Reports how a signing with a remote key ended, when the app defines
# rk_key_done. Usage: rk_signing_done SIGNING signed|failed [MESSAGE]
rk_signing_done() {
  declare -F rk_key_done >/dev/null || return 0
  # In a subshell under set -e, never in a ||, so a failing command in the hook
  # ends it there; its status is then ignored.
  set +e
  (set -e; rk_key_done "$@")
  set -e
}

# Returns 1 naming the account variable when it is unset or empty, never
# echoing its value. Usage: rk_require_signing_account <the caller's name>
rk_require_signing_account() {
  local who="$1"
  if [[ -z "${RK_SIGNING_OP_ACCOUNT_VAR:-}" ]]; then
    echo "$who: the app sets no RK_SIGNING_OP_ACCOUNT_VAR" >&2
    return 1
  fi
  [[ -n "$(rk_signing_account)" ]] && return 0
  echo "$who: $RK_SIGNING_OP_ACCOUNT_VAR is not set. Set it in your shell profile to the 1Password account that holds the signing keys, its sign-in address or account ID:" >&2
  echo "  export $RK_SIGNING_OP_ACCOUNT_VAR='<account>.1password.com'" >&2
  return 1
}

# Splits an op://VAULT/ITEM reference into RK_ITEM_VAULT and RK_ITEM_TITLE, or
# names the variable and returns 1. Usage: rk_split_item <who> <variable name>
rk_split_item() {
  local who="$1" name="$2" value="${!2:-}"
  if [[ -z "$value" ]]; then
    echo "$who: $name is not set. Set it in your shell profile to the 1Password item (bin/signing-identity create prints it):" >&2
    echo "  export $name='op://<vault>/<item>'" >&2
    return 1
  fi
  if [[ "$value" =~ ^op://([^/]*[^/[:space:]][^/]*)/([^/]*[^/[:space:]][^/]*)$ ]]; then
    RK_ITEM_VAULT="${BASH_REMATCH[1]}"
    RK_ITEM_TITLE="${BASH_REMATCH[2]}"
    return 0
  fi
  echo "$who: $name must be a 1Password item, op://VAULT/ITEM, with no field:" >&2
  echo "  export $name='op://<vault>/<item>'" >&2
  return 1
}

# The signing identity. Exits 2 naming each variable that is unset, empty or
# malformed; otherwise sets RK_SIGNING_VAULT and RK_SIGNING_TITLE.
# Usage: rk_require_signing_env <the caller's name, for its messages>
rk_require_signing_env() {
  local who="$1" ok=1
  rk_require_signing_account "$who" || ok=0
  if [[ -z "${RK_SIGNING_OP_ITEM_VAR:-}" ]]; then
    echo "$who: the app sets no RK_SIGNING_OP_ITEM_VAR" >&2
    ok=0
  elif rk_split_item "$who" "$RK_SIGNING_OP_ITEM_VAR"; then
    # shellcheck disable=SC2034 # read by the app's scripts
    RK_SIGNING_VAULT="$RK_ITEM_VAULT"
    # shellcheck disable=SC2034 # read by the app's scripts
    RK_SIGNING_TITLE="$RK_ITEM_TITLE"
  else
    ok=0
  fi
  (( ok )) || exit 2
}

# Exits 2 unless RK_RELEASE_SHA1 holds a SHA-1, saying how to set it.
# Usage: rk_require_pin <the caller's name, for its messages>
rk_require_pin() {
  local who="$1"
  [[ "${RK_RELEASE_SHA1:-}" =~ ^[0-9A-F]{40}$ ]] && return 0
  if [[ -z "${RK_RELEASE_SHA1:-}" ]]; then
    echo "$who: no signing identity is pinned: $RK_PIN_WHERE is empty." >&2
  else
    echo "$who: $RK_PIN_WHERE is not a SHA-1 in upper case without colons." >&2
  fi
  echo "  Run bin/signing-identity show (create, the first time), then pin what it prints, in a commit." >&2
  exit 2
}
