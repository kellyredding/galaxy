# shellcheck shell=bash
# Sourced by bin/lib/sign-app.sh, bin/package, bin/release and
# bin/signing-identity: where the release identity lives in 1Password. Two
# variables name it, set in the maintainer's own shell profile, never in this
# repository, and neither has a default:
#
#   GALAXY_SIGNING_OP_ACCOUNT  the 1Password account holding the identity: its
#                              sign-in address or account ID (op --account)
#   GALAXY_SIGNING_OP_ITEM     the identity's item, op://VAULT/ITEM, as
#                              bin/signing-identity create stores it

# Exits 2 naming each variable that is unset, empty or malformed, never echoing
# its value; otherwise sets GX_SIGNING_VAULT and GX_SIGNING_TITLE from the item.
# Usage: gx_require_signing_env <the caller's name, for its messages>
gx_require_signing_env() {
  local who="$1" ok=1
  if [[ -z "${GALAXY_SIGNING_OP_ACCOUNT:-}" ]]; then
    echo "$who: GALAXY_SIGNING_OP_ACCOUNT is not set. Set it in your shell profile to the 1Password account that holds the signing identity, its sign-in address or account ID:" >&2
    echo "  export GALAXY_SIGNING_OP_ACCOUNT='<account>.1password.com'" >&2
    ok=0
  fi
  if [[ -z "${GALAXY_SIGNING_OP_ITEM:-}" ]]; then
    echo "$who: GALAXY_SIGNING_OP_ITEM is not set. Set it in your shell profile to the signing identity's 1Password item:" >&2
    echo "  export GALAXY_SIGNING_OP_ITEM='op://<vault>/<item>'" >&2
    ok=0
  elif [[ "$GALAXY_SIGNING_OP_ITEM" =~ ^op://([^/]*[^/[:space:]][^/]*)/([^/]*[^/[:space:]][^/]*)$ ]]; then
    # shellcheck disable=SC2034 # read by bin/signing-identity
    GX_SIGNING_VAULT="${BASH_REMATCH[1]}"
    # shellcheck disable=SC2034 # read by bin/signing-identity
    GX_SIGNING_TITLE="${BASH_REMATCH[2]}"
  else
    echo "$who: GALAXY_SIGNING_OP_ITEM must be the signing identity's 1Password item, op://VAULT/ITEM, with no field:" >&2
    echo "  export GALAXY_SIGNING_OP_ITEM='op://<vault>/<item>'" >&2
    ok=0
  fi
  (( ok )) || exit 2
}
