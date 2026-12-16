# shellcheck shell=bash
# shellcheck disable=SC2034 # read by ReleaseKit's cores, sourced after this
# Galaxy's names for ReleaseKit's cores (vendor/ReleaseKit/scripts), with its
# signing settings. Sourced by bin/package, bin/release and
# bin/signing-identity; each defines its own hooks.

gx_lib="$(dirname "${BASH_SOURCE[0]}")"
# The names the installer shares: the app's, what it runs on and the pin.
# shellcheck source-path=SCRIPTDIR source=../../install.app.sh
. "$gx_lib/../../install.app.sh"

RK_DESCRIPTION_NOUN="the app"
RK_BINARY_ID_PREFIX="com.kellyredding.Galaxy"
# Runs on macOS 15, but builds only on 26, the machine that builds a release.
RK_BUILD_MIN_MACOS=26
# What galaxy update's help says an update replaces.
RK_UPDATE_INSTALLS="Updates the CLI tools and ~/Applications/Galaxy.app."
# What makes a checkout Galaxy's, for galaxy update --local: the default's two
# files are in every ReleaseKit app's checkout, so a file only Galaxy's has too.
RK_UPDATE_MARKERS="bin/package install.sh GalaxyApp/project.yml"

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
