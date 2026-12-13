# shellcheck shell=bash
# Sourced by bin/lib/sign-app.sh, bin/package, bin/release and
# bin/signing-identity: which release identity signs Galaxy.app, and where it
# lives in 1Password. Two
# variables name it, set in the maintainer's own shell profile, never in this
# repository, and neither has a default:
#
#   GALAXY_SIGNING_OP_ACCOUNT  the 1Password account holding the identity: its
#                              sign-in address or account ID (op --account)
#   GALAXY_SIGNING_OP_ITEM     the identity's item, op://VAULT/ITEM, as
#                              bin/signing-identity create stores it

# The release identity's ("Galaxy Release Signing") certificate SHA-1, upper
# case without colons, as `security find-identity` prints it. It is public,
# and Galaxy's Full Disk Access is tied to it: signing refuses any other
# identity, and install.sh keeps a copy of it (scripts/test-signing checks the
# two match).
# shellcheck disable=SC2034 # read by bin/lib/sign-app.sh and bin/release
GX_MAC_RELEASE_SHA1="71C7DBBBF17C1A4AE4D2973A4864334691DB172A"

# The signing's name in A+'s signing bundle, which A+'s phone card and CLI pass
# along as plain data.
# shellcheck disable=SC2034 # read by bin/lib/sign-app.sh
GX_MAC_SIGNING="galaxy-mac-release"

# Where A+ installs signing-route.sh, the shared rule for when Kelly's phone
# approves a signing. GALAXY_SIGNING_ROUTE_LIB overrides it.
# TODO: A+'s installed path for signing-route.sh goes here once A+ names it.
GX_SIGNING_ROUTE_INSTALLED=""

# Prints the path of A+'s signing-route.sh, or returns 1 when there is none, and
# Galaxy.app then signs with 1Password at the Mac alone.
gx_signing_route_lib() {
  local lib="${GALAXY_SIGNING_ROUTE_LIB:-$GX_SIGNING_ROUTE_INSTALLED}"
  [[ -n "$lib" && -f "$lib" ]] || return 1
  printf '%s\n' "$lib"
}

# Prints the SHA-1 of the certificate that signed an app, upper case without
# colons, or returns 1. Usage: gx_app_cert_sha1 <app> <an empty scratch folder>
gx_app_cert_sha1() {
  local sum
  codesign -d --extract-certificates="$2/cert" "$1" >/dev/null 2>&1 && [[ -s "$2/cert0" ]] || return 1
  sum="$(shasum -a 1 "$2/cert0")" || return 1
  printf '%s\n' "${sum%% *}" | tr a-f A-F
}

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
