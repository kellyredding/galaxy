#!/usr/bin/env bash
# Usage: sign-app.sh (op|adhoc) <bundle>
#
# op:    signs with the release identity, fetched from 1Password into a
#        throwaway keychain that is deleted on exit. Or, when A+ is installed,
#        by the rule in its signing-route.sh: from the file and password A+
#        gives once Kelly approves on his phone. Either way the identity must
#        be the one GX_MAC_RELEASE_SHA1 pins. The login keychain is never
#        used: a key there needs the user's login password, which surfaces as
#        a dialog mid-build.
# adhoc: signs with no identity. macOS treats every ad-hoc build as a new app,
#        so an installed one loses Galaxy's Full Disk Access and every other
#        privacy permission. Never for anything installed.
#
# op needs two variables, set in your own shell profile, never in this
# repository; it exits 2 before doing anything when either is unset, empty or
# malformed:
#
#   GALAXY_SIGNING_OP_ACCOUNT  the 1Password account holding the identity: its
#                              sign-in address or account ID (op --account)
#   GALAXY_SIGNING_OP_ITEM     the identity's item, op://VAULT/ITEM, as
#                              bin/signing-identity create stores it
#
# GX_SIGNING_WHAT, from bin/package, is what the phone's card says is signed.
set -euo pipefail

mode="${1:?usage: sign-app.sh (op|adhoc) <bundle>}"
bundle="${2:?usage: sign-app.sh (op|adhoc) <bundle>}"

if [[ "$mode" == "adhoc" ]]; then
  [[ -e "$bundle" ]] || { echo "sign-app.sh: no such file: $bundle" >&2; exit 1; }
  codesign --force --sign - --timestamp=none "$bundle"
  exit 0
fi
[[ "$mode" == "op" ]] || { echo "sign-app.sh: unknown mode '$mode'" >&2; exit 2; }
# shellcheck source-path=SCRIPTDIR source=signing-env.sh
. "$(dirname "$0")/signing-env.sh"
gx_require_signing_env sign-app.sh
OP_ACCOUNT="$GALAXY_SIGNING_OP_ACCOUNT"
OP_ITEM="$GALAXY_SIGNING_OP_ITEM"
[[ -e "$bundle" ]] || { echo "sign-app.sh: no such file: $bundle" >&2; exit 1; }
command -v op >/dev/null || { echo "sign-app.sh: the 1Password CLI (op) is not installed; it holds the signing identity" >&2; exit 1; }

work="$(mktemp -d)"

# A signing whose password came from the phone tells its card how it ended,
# once, however the script ends.
gx_reported=false
gx_report() {
  [[ "${AP_SIGNING_VIA:-}" == phone && "$gx_reported" == false ]] || return 0
  gx_reported=true
  a-plus signing "done" "$GX_MAC_SIGNING" --outcome "$@" || true
}
gx_fail() {
  gx_report failed --message "$1"
  echo "Nothing was signed: $2" >&2
  exit 1
}

# shellcheck disable=SC2329 # run by the trap below
gx_remove_work() {
  gx_report failed --message "signing Galaxy.app failed on the Mac"
  rm -rf "${work:?}"
}
trap gx_remove_work EXIT

# MEASURED: op run from a Galaxy whose bundle was just replaced fails at once
# with "not currently signed in", and works once Galaxy is relaunched.
gx_relaunch_hint() {
  echo "1Password's CLI says it is not signed in (op said: $1)" >&2
  echo "Run from Galaxy right after installing it, op fails this way until Galaxy is relaunched: relaunch Galaxy, then run again." >&2
  echo "Otherwise, check that the 1Password app is running and unlocked." >&2
}

# For A+'s rule, which runs it in this shell with its stderr captured: fd 3 is
# the terminal's stderr, for the relaunch hint, which ends the run at once.
gx_signed_out=0
gx_signed_out_error=""
gx_fetch() {
  local error
  # bin/signing-identity stores the file as field `p12` in section `signing`.
  if ! error="$(op read --account "$OP_ACCOUNT" --out-file "$work/signing.p12" --force "$OP_ITEM/signing/p12" 2>&1 >/dev/null)"; then
    echo "$error" >&2
    if [[ "$error" == *"not currently signed in"* ]]; then
      gx_signed_out=$((gx_signed_out + 1)) gx_signed_out_error="$error"
      if (( gx_signed_out >= 2 )); then
        gx_relaunch_hint "$error" 2>&3
        exit 1
      fi
    fi
    return 1
  fi
  p12pass="$(op read --account "$OP_ACCOUNT" "$OP_ITEM/password")" || return
}

from="1Password's"
route_lib=""
# A+'s rule calls a-plus from PATH and routes to the Mac, silently, when it
# can't, so a PATH without it never reaches the phone.
if route_lib="$(gx_signing_route_lib)" && ! command -v a-plus >/dev/null; then
  if [[ -n "${HOME:-}" && -x "$HOME/.local/bin/a-plus" ]]; then
    PATH="$HOME/.local/bin:$PATH"
  else
    echo "Signing at the Mac: A+'s signing route is installed but a-plus isn't on PATH or in ~/.local/bin" >&2
    route_lib=""
  fi
fi
if [[ -n "$route_lib" ]]; then
  # shellcheck source=/dev/null # A+'s, installed with A+
  . "$route_lib"
  echo "A+'s signing route for Galaxy.app: $(ap_signing_route "$GX_MAC_SIGNING")" >&2
  exec 3>&2
  status=0
  # Its own temporary files go in the work folder, removed however this ends.
  TMPDIR="$work" ap_signing_obtain "$GX_MAC_SIGNING" "Galaxy.app" "${GX_SIGNING_WHAT:-Galaxy.app}" \
    gx_fetch "$work/signing.p12" || status=$?
  if (( status != 0 )); then
    (( gx_signed_out == 0 )) || gx_relaunch_hint "$gx_signed_out_error"
    exit "$status"
  fi
  if [[ "$AP_SIGNING_VIA" == phone ]]; then
    from="A+'s"
    p12pass="$AP_SIGNING_PASSWORD" AP_SIGNING_PASSWORD=""
  fi
else
  # op gives up on the desktop app within a few seconds, often while its
  # approval prompt is still on screen, so retry until the approval lands.
  last_error=""
  for attempt in $(seq 1 20); do
    # bin/signing-identity stores the file as field `p12` in section `signing`.
    if last_error="$(op read --account "$OP_ACCOUNT" --out-file "$work/signing.p12" --force "$OP_ITEM/signing/p12" 2>&1 >/dev/null)"; then
      break
    fi
    if [[ "$last_error" == *"not currently signed in"* ]] && (( attempt >= 2 )); then
      gx_relaunch_hint "$last_error"
      exit 1
    fi
    if (( attempt == 1 )); then
      echo "Approve the 1Password prompt to sign Galaxy.app (op said: $last_error)" >&2
    fi
    if (( attempt == 20 )); then
      echo "1Password never provided the signing identity. Last error from op: $last_error" >&2
      echo "Run it from a terminal that can show 1Password's prompt; bin/signing-identity show checks the item exists." >&2
      exit 1
    fi
    sleep 3
  done
  p12pass="$(op read --account "$OP_ACCOUNT" "$OP_ITEM/password")"
fi
identity="$GX_MAC_RELEASE_SHA1"

# The search list is saved and changed only once the identity is in hand.
kc="$work/galaxy-signing.keychain-db"
kcpass="$(/usr/bin/openssl rand -hex 24)"
orig_list=()
while IFS= read -r line; do
  line="${line#"${line%%[![:space:]]*}"}"; line="${line%\"}"; line="${line#\"}"
  [[ -n "$line" ]] && orig_list+=("$line")
done < <(security list-keychains -d user)

# shellcheck disable=SC2329 # run by the trap below
gx_cleanup() {
  security list-keychains -d user -s "${orig_list[@]}" || true
  security delete-keychain "$kc" 2>/dev/null || true
  gx_remove_work
}
trap gx_cleanup EXIT

security create-keychain -p "$kcpass" "$kc"
# No auto-lock and no lock on sleep: a keychain that locks mid-run raises a
# password dialog for a password no one knows.
security set-keychain-settings "$kc"
security unlock-keychain -p "$kcpass" "$kc"
if ! security import "$work/signing.p12" -k "$kc" -P "$p12pass" -T /usr/bin/codesign >/dev/null; then
  [[ "${AP_SIGNING_VIA:-}" == phone ]] || exit 1
  gx_fail "the password didn't open the identity" "the password from A+ didn't open its identity file."
fi
p12pass=""
security set-key-partition-list -S apple-tool:,apple:,codesign: -s -k "$kcpass" "$kc" >/dev/null

# The identity in the file must be the pinned one, wherever it came from. Not
# `find-identity -v`: MEASURED by A+ on macOS 26, it lists no self-signed
# identity.
found="$(security find-identity -p codesigning "$kc")"
awk -v pin="$identity" \
  '$1 ~ /^[0-9]+\)$/ && toupper($2) == pin { hit = 1 } END { exit !hit }' <<<"$found" \
  || gx_fail "the identity isn't the pinned one" "$from identity isn't the pinned $identity (GX_MAC_RELEASE_SHA1)."

# codesign --keychain only searches keychains already on the search list.
security list-keychains -d user -s "${orig_list[@]}" "$kc"

codesign --force --keychain "$kc" --sign "$identity" --timestamp=none "$bundle" 2>&1 \
  | { grep -v "replacing existing signature" || true; }
gx_report signed
