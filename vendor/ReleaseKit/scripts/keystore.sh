# shellcheck shell=bash
# shellcheck disable=SC2154 # the app's settings, set before this is sourced
# A release key for a build for another platform, a PKCS12 keystore kept in
# 1Password beside its password, as the app's signing identity is. What
# keystore-core.sh and keystore-new.sh share, and what an app's own script may
# use (its device script's check of an installed package, say). Sourced after
# signing-env.sh, whose account it reads. The app sets, where all three see
# them (its shared signing settings):
#
#   RK_KEYSTORE_ITEM_VAR      the name of the variable holding the key's item,
#                             op://VAULT/ITEM, in RK_SIGNING_OP_ACCOUNT_VAR's
#                             account; set in the maintainer's shell profile
#   RK_KEYSTORE_CERT_SHA256   the key's certificate SHA-256, lower case without
#                             colons (keystore-core.sh)
#   RK_KEYSTORE_ALIAS         the key's alias in the keystore
#   RK_KEYSTORE_SIGNING_NAME  the signing's name, given to the key source
#                             (keystore-core.sh)
#   RK_KEYSTORE_LABEL         what is signed, to whoever approves it
#                             (keystore-core.sh)
#   RK_KEYSTORE_FILE_VAR      the names of the variables the build reads the
#   RK_KEYSTORE_PASSWORD_VAR  keystore's path and its password from
#                             (keystore-core.sh)
#   RK_KEYSTORE_TITLE         the item's title when keystore-new.sh makes it in
#                             the account's built-in vault
#   RK_KEYSTORE_DNAME         the new key's subject (keystore-new.sh)
#   RK_KEYSTORE_NOTE          the new item's note (keystore-new.sh; optional)
#   RK_KEYSTORE_TAGS          the new item's tags, words (keystore-new.sh;
#                             optional)
#
# keytool is JAVA_HOME's when JAVA_HOME is set, else the one on PATH.

rk_keystore_keytool() { printf '%s' "${JAVA_HOME:+$JAVA_HOME/bin/}keytool"; }

# Exits 2 naming each setting the caller needs that is unset or malformed,
# never echoing a value. FOR is build (keystore-core.sh, the default),
# throwaway (keystore-core.sh --throwaway) or make (keystore-new.sh, for which
# an unset item variable means the account's built-in vault). With the item
# set, RK_ITEM_VAULT and RK_ITEM_TITLE hold its vault and title.
# Usage: rk_keystore_check_settings WHO [build|throwaway|make]
rk_keystore_check_settings() {
  local who="$1" for="${2:-build}" ok=1 name
  # Usage: rkks_need NAME PATTERN WHAT
  rkks_need() {
    if [[ -z "${!1:-}" ]]; then
      echo "$who: the app sets no $1" >&2
      ok=0
    elif [[ ! "${!1}" =~ $2 ]]; then
      echo "$who: $1 must be $3" >&2
      ok=0
    fi
  }
  rkks_need RK_KEYSTORE_ALIAS '^[A-Za-z0-9_.-]+$' "a keystore alias: letters, digits, '_', '.' or '-'"
  if [[ "$for" != make ]]; then
    for name in RK_KEYSTORE_FILE_VAR RK_KEYSTORE_PASSWORD_VAR; do
      rkks_need "$name" '^[A-Za-z_][A-Za-z0-9_]*$' "the name of a variable"
      if [[ "${!name:-}" == OP_* ]]; then
        echo "$who: $name must not name an OP_ variable: the build is given none" >&2
        ok=0
      fi
    done
  fi
  if [[ "$for" == build ]]; then
    rkks_need RK_KEYSTORE_SIGNING_NAME '.' "the signing's name"
    rkks_need RK_KEYSTORE_LABEL '.' "what is signed"
    if [[ -z "${RK_KEYSTORE_CERT_SHA256:-}" ]]; then
      echo "$who: no release key is pinned: RK_KEYSTORE_CERT_SHA256 is empty." >&2
      echo "  Pin the SHA-256 printed when the key was made, lower case without colons, in a commit." >&2
      ok=0
    elif [[ ! "$RK_KEYSTORE_CERT_SHA256" =~ ^[0-9a-f]{64}$ ]]; then
      echo "$who: RK_KEYSTORE_CERT_SHA256 is not a SHA-256 in lower case without colons." >&2
      ok=0
    fi
  fi
  if [[ "$for" != throwaway ]]; then
    rk_require_signing_account "$who" || ok=0
    if [[ -z "${RK_KEYSTORE_ITEM_VAR:-}" ]]; then
      echo "$who: the app sets no RK_KEYSTORE_ITEM_VAR" >&2
      ok=0
    elif [[ "$for" == make && -z "${!RK_KEYSTORE_ITEM_VAR:-}" ]]; then
      # shellcheck disable=SC2034 # read by keystore-new.sh
      RK_ITEM_VAULT="" RK_ITEM_TITLE=""
      rkks_need RK_KEYSTORE_TITLE '.' "the new item's title"
    else
      rk_split_item "$who" "$RK_KEYSTORE_ITEM_VAR" "the script that makes the key" || ok=0
    fi
  fi
  [[ "$for" != make ]] || rkks_need RK_KEYSTORE_DNAME '^CN=' "the new key's subject, CN=…"
  unset -f rkks_need
  (( ok )) || exit 2
}

# The certificate SHA-256 of the key at FILE, as keytool shows it: upper case,
# colons between bytes; nothing, and 1, when PASSWORD doesn't open it. The
# password reaches keytool through its environment, never its arguments.
# Usage: rk_keystore_fingerprint FILE PASSWORD
rk_keystore_fingerprint() {
  local listing
  listing="$(RKKS_STOREPASS="$2" "$(rk_keystore_keytool)" -list -v -keystore "$1" -storetype PKCS12 \
    -alias "$RK_KEYSTORE_ALIAS" -storepass:env RKKS_STOREPASS 2>/dev/null)" || return 1
  listing="$(sed -n 's/^[[:space:]]*SHA256: \([0-9A-F:]*\)[[:space:]]*$/\1/p' <<<"$listing")"
  listing="${listing%%$'\n'*}"
  [[ -n "$listing" ]] || return 1
  printf '%s\n' "$listing"
}

# The same, lower case without colons, as RK_KEYSTORE_CERT_SHA256 pins it.
# Usage: rk_keystore_sha256 FILE PASSWORD
rk_keystore_sha256() {
  local found
  found="$(rk_keystore_fingerprint "$1" "$2")" || return 1
  printf '%s\n' "$found" | tr -d ':' | tr '[:upper:]' '[:lower:]'
}
