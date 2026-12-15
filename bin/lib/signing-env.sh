# shellcheck shell=bash
# Galaxy's signing settings for ReleaseKit's cores (vendor/ReleaseKit): where
# the release identity lives in 1Password, the pin every signing checks
# against, the advice only Galaxy can give when 1Password fails, and where A+
# installs the key source ReleaseKit loads. Sourced by bin/lib/app.sh. Two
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
  RK_KEY_SOURCE_PATH="${RK_KEY_SOURCE_PATH:-${HOME:+$HOME/.a-plus/lib/key-source.sh:$HOME/.a-plus/lib/signing-route.sh}}"
}

# MEASURED: op run from a Galaxy whose bundle was just replaced fails at once
# with "not currently signed in", and works once Galaxy is relaunched.
# shellcheck disable=SC2329 # ReleaseKit's hook, called by its signing-env.sh
rk_fetch_failed() {
  [[ "$1" == *"not currently signed in"* ]] || return 0
  echo "Run from Galaxy right after installing it, op fails this way until Galaxy is relaunched: relaunch Galaxy, then run again."
}
