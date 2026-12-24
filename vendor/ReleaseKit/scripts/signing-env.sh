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
#   RK_CERTIFICATE             in its place, the certificate itself, a DER file
#                              under the app's root, whose SHA-1 is the pin;
#                              with an assembled installer, read from
#                              install.app.sh, where it is set once
#   RK_IDENTITY                the identity's common name
#
# and, optionally:
#
#   RK_SIGNING_NAME            the signing's name, passed to the key source hook
#                              (default: RK_TOOL)
#   RK_PIN_WHERE               where the app keeps its pin, for messages
#                              (default: the certificate RK_CERTIFICATE, or
#                              RK_RELEASE_SHA1 in the app's settings)
#   RK_KEY_SOURCE_PATH         where an installed key source lives, whose file
#                              defines the hook below (key-source-load.sh)
#   RK_KEY_SOURCE_NAME         what the key source hook is called in messages
#                              about a remote key (default: the key source); an
#                              installed key source's file sets it itself
#
# The two variables the *_VAR settings name are set in the maintainer's own
# shell profile, never in a repository, and neither has a default.
#
# The key source hook, the app's own or an installed key source's. With
# neither, the key comes from 1Password at this machine (rk_signing_at_machine).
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

# shellcheck source=SCRIPTDIR/settings.sh
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/settings.sh"
# The names an assembled installer's install.app.sh shares (RK_TOOL and
# RK_IDENTITY among them), read there as every core reads them, so sign.sh and
# an app's own signing script get them too; a core that read them first isn't
# read again. The app's root is rk_settings_app_root's: RK_ROOT when set, else
# the app this copy is vendored into, so a script of the app's own that sets
# no RK_ROOT gets them wherever it runs from, and so do keystore-core.sh and
# keystore-new.sh, which source this first. From ReleaseKit's own checkout,
# which is no app's, it reads nothing without RK_ROOT: the caller's settings
# stand as they are.
rk_settings_shared_app "bin/${0##*/}" || exit 2
RK_SIGNING_NAME="${RK_SIGNING_NAME:-${RK_TOOL:-}}"
# The pinned certificate is set once, in an assembled installer's
# install.app.sh, whose SHA-1 bin/assemble writes into install.sh: read from
# there when the app's own settings pin nothing by SHA-1, and refused there
# set to another file than the app's. It is the install.app.sh of the app
# rk_settings_app_root finds, as for the shared names above, so a script of
# the app's own that sets no RK_ROOT gets the pin too, wherever it runs from;
# rk_require_pin finds the file under the same root.
if [[ -z "${RK_RELEASE_SHA1:-}" ]]; then
  rk_settings_from_installer "bin/${0##*/}" "$(rk_settings_app_root)" RK_CERTIFICATE || exit 2
fi
if [[ -z "${RK_PIN_WHERE:-}" && -n "${RK_CERTIFICATE:-}" ]]; then
  RK_PIN_WHERE="the certificate $RK_CERTIFICATE"
elif [[ -z "${RK_PIN_WHERE:-}" ]]; then
  RK_PIN_WHERE="RK_RELEASE_SHA1 in the app's settings"
fi

# The 1Password wait itself (rk_op_ask and its helpers), which reads only its
# own RK_OP_ names: each caller below maps the app's settings onto them in
# locals, an unset RK_SIGNING_WAIT as the default itself. Not a bare local:
# MEASURED, bash 3.2 reads one as set and empty when no global has its name.
# shellcheck source=SCRIPTDIR/op-ask.sh
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/op-ask.sh"
# An installed key source (rk_key_source_load), after the wait it builds on.
# shellcheck source=SCRIPTDIR/key-source-load.sh
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/key-source-load.sh"

# Turns shell tracing (set -x) off for good in the shell that calls it, saying
# so when it was on, before that shell first holds a password: a trace prints
# each value. A bash started after it inherits no tracing through SHELLOPTS.
rk_no_trace() {
  [[ $- == *x* ]] || return 0
  set +x
  echo "Shell tracing is off from here: what follows holds a password." >&2
}

# 1Password at this machine alone: FETCH until it succeeds or RK_SIGNING_WAIT
# (default 120 seconds) is up, or at once when op's CLI isn't signed in or
# isn't installed, then ReleaseKit's last lines, which say in plain words what
# went wrong, and no app's. RK_SIGNING_TRIES, a whole number above 0, also caps
# the asks, and RK_SIGNING_PAUSE sets the seconds between them (default 3). The
# retries give a prompt still on screen time to be approved. Tracing stays off
# after it, since the caller then holds what FETCH read.
# Usage: rk_signing_at_machine LABEL FETCH
rk_signing_at_machine() {
  rk_no_trace
  local RK_OP_TRIES="${RK_SIGNING_TRIES-}" RK_OP_PAUSE="${RK_SIGNING_PAUSE-}" RK_OP_WAIT="${RK_SIGNING_WAIT-120}"
  if rk_op_ask "$1" "$2"; then return 0; fi
  rk_op_say_ended "$1"
  return 1
}

# The account the app's setting names, or empty.
rk_signing_account() {
  [[ -n "${RK_SIGNING_OP_ACCOUNT_VAR:-}" ]] || return 0
  printf '%s' "${!RK_SIGNING_OP_ACCOUNT_VAR:-}"
}

# Waits until op reaches the account through the 1Password app, whose approval
# prompt the first call raises. Not `op whoami`: it reports "not signed in"
# without ever prompting. MEASURED (op 2.34.0): an unanswered prompt keeps op
# waiting about a minute, then it fails with "authorization timeout".
# It asks again for as long as signing waits (RK_SIGNING_WAIT, RK_SIGNING_PAUSE
# apart), and no more than RK_OP_WAIT_TRIES, a whole number above 0, when set.
# Refuses at once, with rk_require_signing_account's lines, when there is no
# account to ask for; stops at once, with rk_op_say_ended's lines, when op
# isn't on PATH (status 127) or says what no approval changes, its CLI not
# signed in, or no such account or item (rk_op_ended_by), at the first ask or
# any later one, as rk_op_ask does.
# Usage: rk_wait_for_op <the caller's name>
rk_wait_for_op() {
  local who="$1" tries="" bound start attempt=0 status
  local RK_OP_PAUSE="${RK_SIGNING_PAUSE-}" RK_OP_WAIT="${RK_SIGNING_WAIT-120}" RK_OP_ENDED="" RK_OP_ERROR=""
  rk_require_signing_account "$who" || return 1
  if [[ "${RK_OP_WAIT_TRIES:-}" =~ ^[0-9]+$ ]] && (( 10#$RK_OP_WAIT_TRIES > 0 )); then
    tries=$(( 10#$RK_OP_WAIT_TRIES ))
  fi
  bound="$(rk_op_bound)" || rk_op_say_bad_wait "$RK_OP_WAIT"
  start="$(rk_op_now)" || start=""
  while :; do
    attempt=$(( attempt + 1 ))
    status=0
    # op's errors kept, its output dropped: the last line is what it said.
    RK_OP_ERROR="$(op vault list --account "$(rk_signing_account)" 2>&1 >/dev/null)" || status=$?
    (( status != 0 )) || return 0
    RK_OP_ERROR="${RK_OP_ERROR##*$'\n'}"
    if (( status == 127 )); then
      RK_OP_ENDED=missing
    else
      RK_OP_ENDED="$(rk_op_ended_by "$RK_OP_ERROR")" || true
    fi
    if [[ -n "$RK_OP_ENDED" ]]; then
      rk_op_say_ended "$who"
      return 1
    fi
    if (( attempt == 1 )); then echo "Approve the 1Password prompt to continue..." >&2; fi
    if [[ -n "$tries" ]] && (( attempt >= tries )) || (( $(rk_op_left "$start" "$bound") <= 0 )); then
      break
    fi
    if (( attempt == 1 )); then rk_op_say_waiting "$bound"; fi
    rk_op_pause "$start" "$bound"
  done
  echo "$who: 1Password never approved this shell." >&2
  return 1
}

# Gets the identity into FILE through the key source hook, the app's own or
# the installed key source's (loaded here when nothing loaded it before), or
# 1Password at this machine without one. Sets RK_KEY_VIA (local or remote)
# and, for remote, RK_KEY_PASSWORD. Called bare, under set -e: a hook's
# non-zero status ends the caller with that status. Each call is bare, so
# set -e holds in the hooks, and its status is taken on the next line, so
# without set -e (or below a caller's ||) it is still returned as it is.
# Tracing stays off after it, since the caller then holds the password.
# Usage: rk_signing_obtain SIGNING LABEL WHAT FETCH FILE
rk_signing_obtain() {
  local rkso_status
  # shellcheck disable=SC2034 # read by sign.sh
  RK_KEY_VIA="" RK_KEY_PASSWORD=""
  rk_key_source_load || true
  rk_no_trace
  if declare -F rk_key_source >/dev/null; then
    rk_key_source_say_way "$1" "$2"
    rk_key_source "$@"; rkso_status=$?
    (( rkso_status == 0 )) || return "$rkso_status"
    case "$RK_KEY_VIA" in
      local|remote) return 0 ;;
    esac
    echo "the app's key source answered '$RK_KEY_VIA', not local or remote" >&2
    echo "  (rk_key_source sets RK_KEY_VIA to local or remote.)" >&2
    return 1
  fi
  rk_signing_at_machine "$2" "$4"; rkso_status=$?
  (( rkso_status == 0 )) || return "$rkso_status"
  RK_KEY_VIA=local
}

# Reports how a signing with a remote key ended, when the app defines
# rk_key_done. Usage: rk_signing_done SIGNING signed|failed [MESSAGE]
rk_signing_done() {
  declare -F rk_key_done >/dev/null || return 0
  local rkso_errexit=false
  [[ $- != *e* ]] || rkso_errexit=true
  # In a subshell under set -e, never in a ||, so a failing command in the hook
  # ends it there; its status is then ignored, and the caller's set -e is
  # given back as it was.
  set +e
  (set -e; rk_key_done "$@")
  if $rkso_errexit; then set -e; fi
  return 0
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
# names the variable and returns 1. MAKER says what makes the item, for the
# line when it is unset (default: bin/signing-identity create, which makes
# the release identity's).
# Usage: rk_split_item <who> <variable name> [MAKER]
rk_split_item() {
  local who="$1" name="$2" value="${!2:-}" maker="${3:-bin/signing-identity create}"
  if [[ -z "$value" ]]; then
    echo "$who: $name is not set. Set it in your shell profile to the 1Password item ($maker prints it):" >&2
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

# Exits 2 unless RK_RELEASE_SHA1 holds a SHA-1, saying how to set it. With
# RK_CERTIFICATE, a DER file under the app's root (rk_settings_app_path:
# RK_ROOT, else the app this copy is vendored into, never the working
# directory but in ReleaseKit's own checkout), it sets RK_RELEASE_SHA1 to its
# SHA-1, and refuses an RK_RELEASE_SHA1 the app set beside it.
# Usage: rk_require_pin <the caller's name, for its messages>
rk_require_pin() {
  local who="$1" certificate sha1
  if [[ -n "${RK_CERTIFICATE:-}" ]]; then
    certificate="$(rk_settings_app_path "$RK_CERTIFICATE")"
    if [[ ! -f "$certificate" ]]; then
      echo "$who: no signing identity is pinned: the certificate $RK_CERTIFICATE isn't there." >&2
    elif ! sha1="$(rk_certificate_sha1 "$certificate")"; then
      echo "$who: the certificate $RK_CERTIFICATE isn't a DER certificate." >&2
    elif [[ -n "${RK_RELEASE_SHA1:-}" && "$RK_RELEASE_SHA1" != "${rks_derived_pin:-}" ]]; then
      echo "$who: the app sets both RK_CERTIFICATE ($RK_CERTIFICATE) and RK_RELEASE_SHA1 ($RK_RELEASE_SHA1): keep RK_CERTIFICATE alone, whose SHA-1 is the pin." >&2
      exit 2
    else
      RK_RELEASE_SHA1="$sha1" rks_derived_pin="$sha1"
      return 0
    fi
    echo "  Run bin/signing-identity create the first time, which writes it, or extract it from anything a release signed (README.md, \"Adopting ReleaseKit\", step 10); commit it." >&2
    exit 2
  fi
  [[ "${RK_RELEASE_SHA1:-}" =~ ^[0-9A-F]{40}$ ]] && return 0
  if [[ -z "${RK_RELEASE_SHA1:-}" ]]; then
    echo "$who: no signing identity is pinned: $RK_PIN_WHERE is empty." >&2
  else
    echo "$who: $RK_PIN_WHERE is not a SHA-1 in upper case without colons." >&2
  fi
  echo "  Run bin/signing-identity show (create, the first time), then pin what it prints, in a commit." >&2
  exit 2
}
