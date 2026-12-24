# shellcheck shell=bash
# shellcheck disable=SC2154 # the app's settings, set before this is sourced
# Makes the release key keystore-core.sh signs with, straight into 1Password:
# a Password item holding the keystore's password, with the PKCS12 keystore
# attached. The password never reaches a command line or the disk outside the
# run's own folder. It reads the item back and holds it to the key it made,
# then prints the certificate's SHA-256, which is public, for the app to pin.
# Sourced last by the app's script for it:
#
#   . "$root/vendor/ReleaseKit/scripts/keystore-new.sh"
#
# The app sets the account's RK_SIGNING_OP_ACCOUNT_VAR and keystore.sh's
# RK_KEYSTORE_ITEM_VAR, RK_KEYSTORE_ALIAS, RK_KEYSTORE_DNAME, and optionally
# RK_KEYSTORE_NOTE and RK_KEYSTORE_TAGS. With the item's variable unset it
# makes the item in the account's built-in vault, titled RK_KEYSTORE_TITLE,
# and prints the reference to set; with it set, it makes that item. An item
# already there is never replaced: a new key couldn't update what the old one
# signed.

set -euo pipefail

rkkn_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# First, the names install.app.sh shares (RK_TOOL among them, which names the
# run's folder), read as every core reads them, with or without RK_ROOT
# (rk_settings_shared_app).
# shellcheck source=SCRIPTDIR/signing-env.sh
. "$rkkn_dir/signing-env.sh"
# shellcheck source=SCRIPTDIR/keystore.sh
. "$rkkn_dir/keystore.sh"

rkkn_who="${0##*/}"
[[ $# -eq 0 ]] || { echo "$rkkn_who: takes no arguments" >&2; exit 2; }
rk_keystore_check_settings "$rkkn_who" make
rkkn_account="$(rk_signing_account)"
rkkn_title="${RK_ITEM_TITLE:-$RK_KEYSTORE_TITLE}"
rkkn_vault=()
[[ -z "${RK_ITEM_VAULT:-}" ]] || rkkn_vault=(--vault "$RK_ITEM_VAULT")
rkkn_keytool="$(rk_keystore_keytool)"

command -v "$rkkn_keytool" >/dev/null || { echo "$rkkn_who: needs keytool, which comes with a JDK" >&2; exit 1; }
command -v jq >/dev/null || { echo "$rkkn_who: needs jq: brew install jq" >&2; exit 1; }
command -v openssl >/dev/null || { echo "$rkkn_who: needs openssl" >&2; exit 1; }
command -v op >/dev/null || { echo "$rkkn_who: needs the 1Password CLI, op" >&2; exit 1; }
rk_wait_for_op "$rkkn_who" || exit 1
if op item get "$rkkn_title" --account "$rkkn_account" ${rkkn_vault[@]+"${rkkn_vault[@]}"} >/dev/null 2>&1; then
  echo "$rkkn_who: '$rkkn_title' already exists. A new key couldn't update an app the old one signed, so nothing changed." >&2
  exit 1
fi

rkkn_work="$(mktemp -d "${TMPDIR:-/tmp}/${RK_TOOL:-releasekit}-new-key.XXXXXX")"
trap 'rm -rf "${rkkn_work:?}"' EXIT
rkkn_keystore="$rkkn_work/keystore.p12"
# Usage: rkkn_die MESSAGE
rkkn_die() { echo "$rkkn_who: $*" >&2; exit 1; }

rk_no_trace
rkkn_password="$(openssl rand -hex 32)"
RKKS_STOREPASS="$rkkn_password" "$rkkn_keytool" -genkeypair -keystore "$rkkn_keystore" -storetype PKCS12 \
  -alias "$RK_KEYSTORE_ALIAS" -keyalg RSA -keysize 4096 -validity 36500 -dname "$RK_KEYSTORE_DNAME" \
  -storepass:env RKKS_STOREPASS -keypass:env RKKS_STOREPASS >/dev/null 2>&1 \
  || rkkn_die "keytool couldn't make the key"
rkkn_made="$(rk_keystore_fingerprint "$rkkn_keystore" "$rkkn_password")" || rkkn_die "keytool listed no SHA-256 fingerprint"

# The item, from 1Password's Password template: the password reaches jq through
# its environment, never its arguments.
rkkn_template="$(op item template get Password --account "$rkkn_account")" || rkkn_die "op couldn't get the Password template"
rkkn_secret_id="$(jq -r '[.fields[]? | select(.purpose == "PASSWORD")][0].id // empty' <<<"$rkkn_template")"
[[ -n "$rkkn_secret_id" ]] || rkkn_die "1Password's Password template has no password field"
# shellcheck disable=SC2086 # RK_KEYSTORE_TAGS is a list of words
rkkn_tags_json="$(printf '%s\n' ${RK_KEYSTORE_TAGS:-} | jq -R . | jq -s 'map(select(length > 0))')"
rkkn_item="$(RKKN_PASSWORD="$rkkn_password" jq --arg title "$rkkn_title" --arg note "${RK_KEYSTORE_NOTE:-}" \
  --argjson tags "$rkkn_tags_json" '
    .title = $title
    | .tags = $tags
    | .fields = [.fields[]? | if .purpose == "PASSWORD" then .value = env.RKKN_PASSWORD
                              elif .purpose == "NOTES" and $note != "" then .value = $note
                              else . end]' <<<"$rkkn_template")" \
  || rkkn_die "jq couldn't fill in the Password template"

rkkn_created="$(printf '%s' "$rkkn_item" | op item create --account "$rkkn_account" ${rkkn_vault[@]+"${rkkn_vault[@]}"} \
  --format json - "keystore[file]=$rkkn_keystore")" || rkkn_die "op couldn't create '$rkkn_title'"
rkkn_item=""
rkkn_id="$(jq -r '.id' <<<"$rkkn_created")"
rkkn_vault_id="$(jq -r '.vault.id' <<<"$rkkn_created")"
rkkn_vault_name="$(jq -r '.vault.name' <<<"$rkkn_created")"
rkkn_base="op://$rkkn_vault_id/$rkkn_id"

rkkn_files="$(op item get "$rkkn_id" --account "$rkkn_account" --format json | jq -r '[.files[]?.name] | length, .[]')" \
  || rkkn_die "op couldn't read '$rkkn_title' back"
[[ "${rkkn_files%%$'\n'*}" == 1 ]] \
  || rkkn_die "'$rkkn_title' has ${rkkn_files%%$'\n'*} attachments instead of one keystore; delete it and run this again"
rkkn_file_name="${rkkn_files#*$'\n'}"

op read --account "$rkkn_account" --force --out-file "$rkkn_work/read-back.p12" "$rkkn_base/$rkkn_file_name" >/dev/null \
  || rkkn_die "op couldn't read the keystore back from $rkkn_base"
rkkn_back_password="$(op read --account "$rkkn_account" --no-newline "$rkkn_base/$rkkn_secret_id")" \
  || rkkn_die "op couldn't read the password back from $rkkn_base"
rkkn_back="$(rk_keystore_fingerprint "$rkkn_work/read-back.p12" "$rkkn_back_password")" || rkkn_back=""
[[ "$rkkn_back" == "$rkkn_made" ]] \
  || rkkn_die "the key read back from $rkkn_base does not match; delete '$rkkn_title' and run this again"

echo "saved '$rkkn_title' in $rkkn_vault_name and read it back: it matches."
echo "Next:"
echo "  1. In your shell profile: export $RK_KEYSTORE_ITEM_VAR='op://$rkkn_vault_name/$rkkn_title'"
echo "  2. In the app's signing settings, in a commit: RK_KEYSTORE_CERT_SHA256 set to the line below."
echo "SHA-256 certificate fingerprint:"
echo "$rkkn_made"
echo "lower case, no colons:"
printf '%s\n' "$rkkn_made" | tr -d ':' | tr '[:upper:]' '[:lower:]'
