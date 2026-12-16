# shellcheck shell=bash
# shellcheck disable=SC2034 # read by ReleaseKit's cores, sourced after this
# Galaxy's names for ReleaseKit's cores (vendor/ReleaseKit/scripts), with its
# signing settings. Sourced by bin/package, bin/release, bin/signing-identity
# and bin/lib/sign-app.sh; each defines its own hooks.

gx_lib="$(dirname "${BASH_SOURCE[0]}")"
# The names the installer shares: the app's, what it runs on and the pin.
# shellcheck source-path=SCRIPTDIR source=../../install.app.sh
. "$gx_lib/../../install.app.sh"

RK_DESCRIPTION_NOUN="the app"
RK_BINARY_ID_PREFIX="com.kellyredding.Galaxy"
# Runs on macOS 15, but builds only on 26, the machine that builds a release.
RK_BUILD_MIN_MACOS=26
# What galaxy update's help says an update replaces.
RK_UPDATE_INSTALLS=$'Updates the CLI tools and ~/Applications/Galaxy.app. A running Galaxy\nkeeps running; restart it when you are ready to switch.'

# Every tool the archive holds, galaxy first: its binary is galaxy, each
# other's galaxy-<name>.
GX_TOOLS=(galaxy statusline ledger artifacts timeline agents diff files)

# shellcheck source-path=SCRIPTDIR source=static-linking.sh
. "$gx_lib/static-linking.sh"
# shellcheck source-path=SCRIPTDIR source=signing-env.sh
. "$gx_lib/signing-env.sh"

# The binary's name for a tool. Usage: gx_tool_binary TOOL
gx_tool_binary() {
  if [[ "$1" == galaxy ]]; then echo galaxy; else echo "galaxy-$1"; fi
}
