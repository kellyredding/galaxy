# shellcheck shell=bash
# shellcheck disable=SC2034 # read by ReleaseKit's cores, sourced after this
# Galaxy's names for ReleaseKit's cores (vendor/ReleaseKit/scripts), with its
# signing settings and what a release runs on. Sourced by bin/package,
# bin/release, bin/signing-identity and bin/lib/sign-app.sh; each defines its
# own hooks.

RK_TOOL="galaxy"
RK_DISPLAY_NAME="Galaxy"
RK_DESCRIPTION_NOUN="the app"
RK_REPO="kellyredding/galaxy"
RK_ASSET="galaxy-darwin.tar.gz"
RK_BINARY_ID_PREFIX="com.kellyredding.Galaxy"
# Runs on macOS 15, but builds only on 26, the Mac that builds a release.
RK_MIN_MACOS=15
RK_BUILD_MIN_MACOS=26
# galaxy update forwards to ReleaseKit's helper, which bin/package builds and
# install.sh keeps off PATH; this is what its help says an update replaces.
RK_HELPERS="releasekit-update"
RK_UPDATE_INSTALLS=$'Updates the CLI tools and ~/Applications/Galaxy.app. A running Galaxy\nkeeps running; restart it when you are ready to switch.'

# Every tool the archive holds, galaxy first: its binary is galaxy, each
# other's galaxy-<name>.
GX_TOOLS=(galaxy statusline ledger artifacts timeline agents diff files)

# Galaxy's own advice, printed after the ReleaseKit refusal each names
# (ReleaseKit's README, "Tips").
RK_TIP_NOT_ON_MAIN="Merge, then release."
RK_TIP_MISSING_TOOL="See SETUP.md."

gx_lib="$(dirname "${BASH_SOURCE[0]}")"
# shellcheck source-path=SCRIPTDIR source=universal.sh
. "$gx_lib/universal.sh"
RK_ARCHS="$GALAXY_ARCHS"
# shellcheck source-path=SCRIPTDIR source=signing-env.sh
. "$gx_lib/signing-env.sh"

# The binary's name for a tool. Usage: gx_tool_binary TOOL
gx_tool_binary() {
  if [[ "$1" == galaxy ]]; then echo galaxy; else echo "galaxy-$1"; fi
}
