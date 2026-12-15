# shellcheck shell=bash
# Galaxy's signing settings for ReleaseKit's cores (vendor/ReleaseKit): where
# the release identity lives in 1Password, the pin every signing checks
# against, the advice only Galaxy can give when 1Password fails, and the one
# seam onto A+'s installed signing-route.sh. Sourced by bin/lib/app.sh. Two
# variables name the identity, set in the maintainer's own shell profile,
# never in this repository, and neither has a default:
#
#   GALAXY_SIGNING_OP_ACCOUNT  the 1Password account holding the identity: its
#                              sign-in address or account ID (op --account)
#   GALAXY_SIGNING_OP_ITEM     the identity's item, op://VAULT/ITEM, as
#                              bin/signing-identity create stores it

# The release identity's ("Galaxy Release Signing") certificate SHA-1, upper
# case without colons, as `security find-identity` prints it. It is public,
# and Galaxy's Full Disk Access is tied to it: signing refuses any other
# identity, and install.sh keeps a copy of it (scripts/test-signing checks the
# two match). Its certificate is committed as certificates/galaxy-release.der.
GX_MAC_RELEASE_SHA1="71C7DBBBF17C1A4AE4D2973A4864334691DB172A"

# shellcheck disable=SC2034 # read by ReleaseKit's signing-env.sh and sign.sh
{
  RK_IDENTITY="Galaxy Release Signing"
  RK_RELEASE_SHA1="$GX_MAC_RELEASE_SHA1"
  RK_PIN_WHERE="GX_MAC_RELEASE_SHA1 in bin/lib/signing-env.sh"
  RK_SIGNING_OP_ACCOUNT_VAR=GALAXY_SIGNING_OP_ACCOUNT
  RK_SIGNING_OP_ITEM_VAR=GALAXY_SIGNING_OP_ITEM
  # The signing's name in A+'s signing bundle (a-plus signing keys enroll).
  RK_SIGNING_NAME="galaxy-mac-release"
  # What the 1Password prompt and the phone's Sign card call it.
  RK_SIGNING_LABEL="Galaxy.app"
  RK_SIGNING_PROGRESS_LABEL="Galaxy.app and the tools"
  # A key A+'s route brings from Kelly's phone, in signing's messages.
  RK_KEY_SOURCE_NAME="A+"
}

# MEASURED: op run from a Galaxy whose bundle was just replaced fails at once
# with "not currently signed in", and works once Galaxy is relaunched.
# shellcheck disable=SC2329 # ReleaseKit's hook, called by its signing-env.sh
rk_fetch_failed() {
  [[ "$1" == *"not currently signed in"* ]] || return 0
  echo "Run from Galaxy right after installing it, op fails this way until Galaxy is relaunched: relaunch Galaxy, then run again."
}

# Where every A+ install writes signing-route.sh, the shared rule for when
# Kelly's phone approves a signing. GALAXY_SIGNING_ROUTE_LIB overrides it.
GX_SIGNING_ROUTE_INSTALLED="${HOME:+$HOME/.a-plus/lib/signing-route.sh}"

# Prints the path of A+'s signing-route.sh, or returns 1 when there is none, and
# signing then asks 1Password at this machine alone.
gx_signing_route_lib() {
  local lib="${GALAXY_SIGNING_ROUTE_LIB:-$GX_SIGNING_ROUTE_INSTALLED}"
  [[ -n "$lib" && -f "$lib" ]] || return 1
  printf '%s\n' "$lib"
}

# The seam. Sources A+'s route when it is installed, a-plus can be reached and
# the route answers ReleaseKit's key source hook, putting ~/.local/bin on PATH
# when a-plus isn't, then defines rk_key_source over the route's, saying which
# way the route goes. Returns 1, signing at this machine alone, when any is
# missing. Never call it in a subshell: PATH and the hooks are for the caller.
gx_signing_load_route() {
  local route_lib
  route_lib="$(gx_signing_route_lib)" || return 1
  # A+'s rule calls a-plus from PATH and routes to the machine, silently, when it
  # can't, so a PATH without it never reaches the phone.
  if ! command -v a-plus >/dev/null; then
    if [[ -n "${HOME:-}" && -x "$HOME/.local/bin/a-plus" ]]; then
      PATH="$HOME/.local/bin:$PATH"
    else
      echo "Signing at this machine: A+'s signing route is installed but a-plus isn't on PATH or in ~/.local/bin" >&2
      return 1
    fi
  fi
  # shellcheck source=/dev/null # A+'s, installed with A+
  source "$route_lib"
  if ! declare -F ap_rk_key_source >/dev/null || ! declare -F rk_key_done >/dev/null; then
    echo "Signing at this machine: A+'s installed signing route is older than Galaxy's signing; install A+ again to sign from the phone" >&2
    return 1
  fi
  # Defined after the route's own, so it replaces it.
  # shellcheck disable=SC2329 # ReleaseKit's hook, called by its signing-env.sh
  rk_key_source() {
    local gx_route_where="this machine"
    if [[ "$(ap_signing_route "$1")" == phone ]]; then gx_route_where="the phone"; fi
    echo "A+'s signing route for $2: $gx_route_where" >&2
    ap_rk_key_source "$@"
  }
}
