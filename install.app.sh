# shellcheck shell=bash
# shellcheck disable=SC2034 # read by ReleaseKit's install-core.sh and cores
# Galaxy's names and hooks for ReleaseKit's installer: vendor/ReleaseKit/bin/assemble
# writes install.sh from this file and install-core.sh. ReleaseKit's cores read
# the names it shares from here too, so the packaging and the release agree.

RK_TOOL="galaxy"
RK_DISPLAY_NAME="Galaxy"
RK_REPO="kellyredding/galaxy"
RK_ASSET="galaxy-darwin.tar.gz"
RK_ROOT_DIR="$HOME/.claude/galaxy"
RK_MIN_MACOS=15
RK_ARCHS="arm64 x86_64"
RK_BINARIES="galaxy galaxy-statusline galaxy-ledger galaxy-artifacts galaxy-timeline galaxy-agents galaxy-diff galaxy-files"
RK_HELPERS="releasekit-update"
RK_LAUNCH_SERVICES=true
RK_PRIVACY_GRANTS="full-disk-access"
RK_CERTIFICATE="certificates/release.der"
RK_IDENTITY="Galaxy Release Signing"
# The tools read their root from GALAXY_DIR, which the specs point at a sandbox.
RK_ROOT_VAR="GALAXY_DIR"

# The tools that keep skills and hooks of their own under ~/.claude.
# shellcheck disable=SC2329 # ReleaseKit's hook, called by install-core.sh
rk_before_record() {
  local t
  for t in ledger artifacts diff files; do
    "$RK_ROOT_DIR/bin/galaxy-$t" install </dev/null >/dev/null
  done
  rk_step "Set up skills and hooks"
}
