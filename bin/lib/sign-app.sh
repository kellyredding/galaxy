#!/usr/bin/env bash
# Usage: sign-app.sh (op|adhoc) <bundle>
#
# op:    signs with the release identity, fetched from 1Password into a
#        throwaway keychain that is deleted on exit. The login keychain is
#        never used: a key there needs the user's login password, which
#        surfaces as a dialog mid-build.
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
# shellcheck disable=SC2329 # run by the trap below
gx_remove_work() { rm -rf "${work:?}"; }
trap gx_remove_work EXIT

# op gives up on the desktop app within a few seconds, often while its
# approval prompt is still on screen, so retry until the approval lands.
# MEASURED: op run from a Galaxy whose bundle was just replaced fails at once
# with "not currently signed in", and works once Galaxy is relaunched.
last_error=""
for attempt in $(seq 1 20); do
  # bin/signing-identity stores the file as field `p12` in section `signing`.
  if last_error="$(op read --account "$OP_ACCOUNT" --out-file "$work/signing.p12" --force "$OP_ITEM/signing/p12" 2>&1 >/dev/null)"; then
    break
  fi
  if [[ "$last_error" == *"not currently signed in"* ]] && (( attempt >= 2 )); then
    echo "1Password's CLI says it is not signed in (op said: $last_error)" >&2
    echo "Run from Galaxy right after installing it, op fails this way until Galaxy is relaunched: relaunch Galaxy, then run again." >&2
    echo "Otherwise, check that the 1Password app is running and unlocked." >&2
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
identity="$(op read --account "$OP_ACCOUNT" "$OP_ITEM/sha1")"

# The search list is saved and changed only once the identity is in hand.
kc="$work/galaxy-signing.keychain-db"
kcpass="$(/usr/bin/openssl rand -hex 24)"
orig_list=()
while IFS= read -r line; do
  line="${line#"${line%%[![:space:]]*}"}"; line="${line%\"}"; line="${line#\"}"
  [[ -n "$line" ]] && orig_list+=("$line")
done < <(security list-keychains -d user)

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
security import "$work/signing.p12" -k "$kc" -P "$p12pass" -T /usr/bin/codesign >/dev/null
security set-key-partition-list -S apple-tool:,apple:,codesign: -s -k "$kcpass" "$kc" >/dev/null
# codesign --keychain only searches keychains already on the search list.
security list-keychains -d user -s "${orig_list[@]}" "$kc"

codesign --force --keychain "$kc" --sign "$identity" --timestamp=none "$bundle" 2>&1 \
  | { grep -v "replacing existing signature" || true; }
