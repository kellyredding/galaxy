# shellcheck shell=bash
# shellcheck disable=SC2154 # the app's settings, set before this is sourced
# Builds the app for another platform, signed with its release key: the
# keystore from 1Password at this machine, or from the app's key source, checked
# against the pin before the build sees it, in a folder of the run's own under
# TMPDIR, removed when it ends. Sourced last, with the script's own arguments,
# by the app's build script:
#
#   . "$root/vendor/ReleaseKit/scripts/keystore-core.sh" "$@"
#
# The app sets the signing settings signing-env.sh lists that locate the
# account, RK_KEY_SOURCE_PATH if it loads a key source, and keystore.sh's
# RK_KEYSTORE_ names, and defines:
#
#   rk_keystore_build   runs the build, which reads the keystore's path and
#                       password from the variables RK_KEYSTORE_FILE_VAR and
#                       RK_KEYSTORE_PASSWORD_VAR name, both exported, with no
#                       OP_ variable left; in a subshell under set -e, its
#                       output the terminal's. RK_KEYSTORE_THROWAWAY is true for
#                       a key made for the run, false otherwise
#
# --throwaway builds with a key made for the run and deleted after it, never
# reading 1Password or a key source: what it makes is signed by a certificate
# nothing pins.
#
# Exits with the build's status; 2 for a setting or an option it can't take;
# 1 for a refusal; or the key source's own status, unchanged.

set -euo pipefail

rkks_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=SCRIPTDIR/settings.sh
. "$rkks_dir/settings.sh"
# First, the names install.app.sh shares (RK_TOOL and RK_DISPLAY_NAME among
# them, which name the run's folder and the app below), read as every core
# reads them, with or without RK_ROOT (rk_settings_shared_app).
# shellcheck source=SCRIPTDIR/signing-env.sh
. "$rkks_dir/signing-env.sh"
# shellcheck source=SCRIPTDIR/keystore.sh
. "$rkks_dir/keystore.sh"

rkks_who="${0##*/}"
RK_KEYSTORE_THROWAWAY=false
while [[ $# -gt 0 ]]; do
  case "$1" in
    --throwaway) RK_KEYSTORE_THROWAWAY=true ;;
    *) echo "$rkks_who: unknown option '$1'" >&2; exit 2 ;;
  esac
  shift
done
declare -F rk_keystore_build >/dev/null || { echo "$rkks_who: the app defines no rk_keystore_build" >&2; exit 2; }
RK_DISPLAY_NAME="${RK_DISPLAY_NAME:-${RK_TOOL:-}}"
if $RK_KEYSTORE_THROWAWAY; then
  rk_keystore_check_settings "$rkks_who" throwaway
else
  rk_keystore_check_settings "$rkks_who" build
fi

# Usage: rkks_needs COMMAND WHAT
rkks_needs() {
  command -v "$1" >/dev/null && return 0
  echo "$rkks_who: needs $2" >&2
  exit 1
}
rkks_needs "$(rk_keystore_keytool)" "keytool, which comes with a JDK (JAVA_HOME's, when it is set)"
if $RK_KEYSTORE_THROWAWAY; then
  rkks_needs openssl "openssl, for the throwaway key's password"
elif ! rk_key_source_can_take "$RK_KEYSTORE_SIGNING_NAME"; then
  rkks_needs op "the 1Password CLI, op"
fi

rkks_work=""
rkks_password=""
rkks_failure="the build failed"
RK_KEY_VIA=""
# The folder goes first, then a key source that brought the key hears how the
# build ended, without the password in its environment.
# shellcheck disable=SC2329 # run by the trap below
rkks_finish() {
  local status=$?
  [[ -z "$rkks_work" ]] || rm -rf "${rkks_work:?}"
  [[ "$RK_KEY_VIA" == remote ]] || return 0
  unset "$RK_KEYSTORE_PASSWORD_VAR" rkks_password
  if (( status == 0 )); then
    rk_signing_done "$RK_KEYSTORE_SIGNING_NAME" signed
  else
    rk_signing_done "$RK_KEYSTORE_SIGNING_NAME" failed "$rkks_failure"
  fi
}
trap rkks_finish EXIT
rkks_work="$(mktemp -d "${TMPDIR:-/tmp}/${RK_TOOL:-releasekit}-keystore.XXXXXX")"
rkks_keystore="$rkks_work/keystore.p12"

# To the run's end: the build is given the password too.
rk_no_trace
if $RK_KEYSTORE_THROWAWAY; then
  rkks_password="$(openssl rand -hex 16)"
  RKKS_STOREPASS="$rkks_password" "$(rk_keystore_keytool)" -genkeypair -keystore "$rkks_keystore" -storetype PKCS12 \
    -alias "$RK_KEYSTORE_ALIAS" -keyalg RSA -keysize 2048 -validity 2 -dname "CN=throwaway" \
    -storepass:env RKKS_STOREPASS -keypass:env RKKS_STOREPASS >/dev/null 2>&1 \
    || { echo "$rkks_who: keytool couldn't make a throwaway key" >&2; exit 1; }
else
  # The keystore and its password, each read ending `|| return`, as FETCH runs
  # inside an if.
  # shellcheck disable=SC2329 # run by rk_signing_obtain
  rkks_fetch() {
    local account item
    account="$(rk_signing_account)"
    item="${!RK_KEYSTORE_ITEM_VAR}"
    op read --account "$account" --force --out-file "$rkks_keystore" "$item/keystore" >/dev/null || return
    rkks_password="$(op read --account "$account" --no-newline "$item/password")" || return
  }
  rkks_commit="$(git -C "$(dirname "$0")" rev-parse --short HEAD 2>/dev/null)" || rkks_commit=unknown
  rkks_tmpdir="${TMPDIR-}" rkks_tmpdir_set="${TMPDIR+set}"
  export TMPDIR="$rkks_work"
  # Bare, so set -e holds in the key source, and its status ends this run as
  # it is.
  rk_signing_obtain "$RK_KEYSTORE_SIGNING_NAME" "$RK_KEYSTORE_LABEL" "commit $rkks_commit" rkks_fetch "$rkks_keystore"
  if [[ -n "$rkks_tmpdir_set" ]]; then TMPDIR="$rkks_tmpdir"; else unset TMPDIR; fi
  rkks_from=1Password
  if [[ "$RK_KEY_VIA" == remote ]]; then
    rkks_password="$RK_KEY_PASSWORD"
    RK_KEY_PASSWORD=""
    rkks_from="${RK_KEY_SOURCE_NAME:-the key source}"
  fi

  # A password that opens another keystore, or a swapped file, stops here.
  rkks_cert="$(rk_keystore_sha256 "$rkks_keystore" "$rkks_password")" || rkks_cert=""
  if [[ -z "$rkks_cert" ]]; then
    rkks_failure="the release key's password didn't open it"
    echo "Nothing was signed: the release key's password from $rkks_from didn't open it." >&2
    exit 1
  fi
  if [[ "$rkks_cert" != "$RK_KEYSTORE_CERT_SHA256" ]]; then
    rkks_failure="the release key isn't the pinned one"
    echo "Nothing was signed: the release key from $rkks_from has certificate $rkks_cert, not the pinned $RK_KEYSTORE_CERT_SHA256." >&2
    exit 1
  fi
fi

export "$RK_KEYSTORE_FILE_VAR=$rkks_keystore" "$RK_KEYSTORE_PASSWORD_VAR=$rkks_password"
# The build and its plugins get the key, not the 1Password session that fetched it.
while IFS= read -r rkks_name; do unset "$rkks_name"; done < <(compgen -e | grep '^OP_' || true)

# In a subshell under set -e, never in a ||, so a failing command ends the
# hook there.
set +e
(set -e; rk_keystore_build)
rkks_status=$?
set -e
exit "$rkks_status"
