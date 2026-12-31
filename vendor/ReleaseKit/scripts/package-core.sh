# shellcheck shell=bash
# shellcheck disable=SC2154 # the app's settings, set before this is sourced
# Packages an app: once the app's checks pass, builds its artifacts, signs
# each, and writes one archive for its install.sh:
#
#   <out>/RK_ASSET
#   <out>/RK_ASSET.sha256
#
# The archive holds one folder, RK_TOOL, with bin/<each binary>, each .app
# bundle, the paths RK_STAGED_PATHS names, VERSION and manifest.json. Sourced,
# with the script's own arguments, by the app's bin/package:
#
#   . "$root/vendor/ReleaseKit/scripts/package-core.sh" "$@"
#
# The app sets first, with an assembled installer each of the names
# install.app.sh shares (RK_TOOL, RK_DISPLAY_NAME, RK_REPO, RK_ASSET,
# RK_IDENTITY, RK_MIN_MACOS, RK_ARCHS, RK_BINARIES, RK_HELPERS,
# RK_PRIVACY_GRANTS and RK_LAUNCH_SERVICES) once, there, where this reads them
# first (settings.sh, rk_settings_shared); set as well where this sees it, a
# name must be the same words:
#
#   RK_TOOL              its name: the archive's folder, and its main binary
#   RK_ASSET             the archive's name, as its releases carry it
#   RK_BINARY_ID_PREFIX  each binary is signed as RK_BINARY_ID_PREFIX.<its
#                        name>; each bundle's CFBundleIdentifier is this prefix
#                        or starts with it and a dot
#   RK_MIN_MACOS         the oldest macOS release it runs on (a major version);
#                        with an assembled installer, read from install.app.sh,
#                        where it is set once (so is RK_ARCHS)
#   RK_BUILD_MIN_MACOS   the oldest it builds on (optional; default
#                        RK_MIN_MACOS)
#   RK_TOOLS             the commands its checks and build need, beyond the
#                        core's own (optional)
#   RK_XCODE_COMPONENTS  Xcode's components its build needs, each refused in
#                        the preflight, and by --xcode-components, unless
#                        xcodebuild -showComponent says it is installed
#                        (optional; xcode-components.sh)
#   RK_DISPLAY_NAME      its name in messages (optional; default RK_TOOL)
#   RK_SIGNING_LABEL     what is signed, to whoever approves the signing
#                        (optional; default RK_DISPLAY_NAME)
#   RK_SIGNING_PROGRESS_LABEL  what the "Signing LABEL (op)" line names
#                        (optional; default RK_SIGNING_LABEL)
#   RK_BINARY_COPIES     COPY=SOURCE words: bin/COPY is a copy of the signed
#                        binary SOURCE, made after signing, carrying its
#                        signature (optional)
#   RK_STAGED_PATHS      SRC=DEST words: SRC, under the app's root, staged as
#                        DEST in the archive folder, as it is and unsigned
#                        (optional)
#   RK_ALLOWED_LIBRARY_ROOTS  roots under Homebrew or /usr/local an artifact
#                        may load libraries from (optional; default none)
#   RK_ENTITLEMENTS      IDENTIFIER=PLIST words: the code signed as IDENTIFIER
#                        carries PLIST's entitlements, with the hardened
#                        runtime, PLIST under the app's root (optional)
#   RK_HELPERS           binaries in bin/ that only the app's own commands run,
#                        never RK_TOOL (optional; with an assembled installer,
#                        read from install.app.sh, where it is set once).
#                        releasekit-update among them
#                        is ReleaseKit's update helper, built here from
#                        vendor/ReleaseKit with swift for RK_ARCHS (default
#                        arm64) and RK_MIN_MACOS, its settings written
#                        into the manifest as "update" from RK_REPO, RK_ASSET,
#                        RK_DISPLAY_NAME, fetch and:
#     RK_UPDATE_INSTALLS        what an install replaces, for its help; a
#                               newline starts another line (required)
#     RK_UPDATE_COMMAND         what the user types (default "RK_TOOL update")
#     RK_UPDATE_MARKERS         files that make a checkout the app's (default
#                               "bin/package install.sh")
#                        Any other helper is a binary the app's builds make.
#   RK_PRIVACY_GRANTS    the privacy grants its bundles hold, words:
#                        full-disk-access, recorded in the manifest for
#                        releasekit-update --doctor (optional; unset, an
#                        assembled installer's install.app.sh's)
#   RK_LAUNCH_SERVICES   whether its installer registers its bundles with
#                        Launch Services, true or false, recorded in the
#                        manifest for releasekit-update --doctor (optional;
#                        unset, an assembled installer's install.app.sh's, or
#                        its default, false; with an installer of the app's
#                        own, not recorded)
#   RK_PACKAGE_GATES     the app's checks before signing, make targets, run
#                        beside the build; one a gate's record says passed on
#                        this very tree isn't run again (gates.sh) (optional)
#   RK_PACKAGE_JOBS      the app's builds, make targets, run side by side beside
#                        the gates and releasekit-update every time, which no
#                        gate's record skips: each program or bundle it ships,
#                        whose path rk_build then prints, and one
#                        rk_after_build runs, its smoke test's say (optional)
#
# Its hooks and jobs read RK_INSTALL_TEST: true in the run bin/install-test
# starts, false in every other. Its hooks, gates, jobs and build run with
# MACOSX_DEPLOYMENT_TARGET exported as RK_MIN_MACOS.0, whatever the
# environment held, so a build that names no macOS of its own aims at the
# oldest the app runs on.
#
# and defines:
#
#   rk_build    prints the path of each artifact RK_PACKAGE_JOBS built,
#               optimized, one a line, and nothing else on stdout: a binary, or
#               a .app bundle, which the core stamps with VERSION and the commit
#               (rk_stamp_bundle). Each path's target is one of those jobs, and
#               phony, or an earlier build's file ships. It runs beside them, so
#               it doesn't look at the files: the core does, once every job has
#               passed. An app with one short build may run it here instead
#
# and, optionally:
#
#   rk_preflight          more of what this machine needs to build a release,
#                         run with --preflight and before every build; a
#                         non-zero status refuses the build
#   rk_manifest_fields VERSION
#                         prints manifest fields of the app's own, one a line,
#                         each "key": <one line of JSON>
#   rk_binary_version NAME
#                         prints bin/NAME's version, X.Y.Z, for the manifest's
#                         binary_versions (RK_TOOL's is VERSION's, and a
#                         helper has none); nothing leaves it out
#   rk_after_build ARTIFACT...
#                         a step of the app's own once every job has ended
#                         (the build, releasekit-update, the gates), before
#                         anything is signed: given each path rk_build
#                         printed, and RK_UPDATE_BUILT, the built helper's
#                         path (empty without one); its output logged, and a
#                         non-zero status stops the packaging with it
#
# with the signing settings signing-env.sh lists. The package gates, the app's
# builds, rk_build and releasekit-update run side by side (side-by-side.sh),
# each a job with a log of its own, rk_build's named build, all with gh's GitHub
# sign-in lent to git (git-credentials.sh); rk_say prints a step's line,
# rk_run_logged NAME COMMAND... keeps a step's output in a log shown only when
# it fails, rk_gate_check NAME COMMAND... runs a check inside rk_build that a
# gate's record of NAME stands in for, and writes one when it passes on a
# clean commit, and RK_LOG_DIR holds those logs, a job's in its jobs folder
# (jobs/NAME.log). rk_say writes to file descriptor 3, which reaches the
# terminal from every hook and job, a logged step's command or a hook whose
# output is captured too; a command may write there itself (>&3). The app's root
# is RK_ROOT, by default the folder above its bin/package; VERSION there holds
# X.Y.Z, and releasekit.conf its choices (settings.sh).

# Each folder as dirname finds it, in bash: "." for a bare name.
rkp_dir="${BASH_SOURCE[0]%/*}"
[[ "${BASH_SOURCE[0]}" == */* ]] || rkp_dir=.
rkp_dir="$(cd "${rkp_dir:-/}" && pwd)"
rkp_bin="${0%/*}"
[[ "$0" == */* ]] || rkp_bin=.
RK_ROOT="${RK_ROOT:-$(cd "$rkp_bin/.." && pwd)}"
# shellcheck source=SCRIPTDIR/settings.sh
. "$rkp_dir/settings.sh"
# shellcheck source=SCRIPTDIR/artifacts.sh
. "$rkp_dir/artifacts.sh"
# shellcheck source=SCRIPTDIR/git-credentials.sh
. "$rkp_dir/git-credentials.sh"
# shellcheck source=SCRIPTDIR/gates.sh
. "$rkp_dir/gates.sh"
# shellcheck source=SCRIPTDIR/side-by-side.sh
. "$rkp_dir/side-by-side.sh"
# shellcheck source=SCRIPTDIR/xcode-components.sh
. "$rkp_dir/xcode-components.sh"

# A step's line goes where this script's own output goes, whatever a hook's
# output is logged or captured into. Within rk_build, whose stdout is its list
# of artifacts, the descriptor is stderr instead.
exec 3>&1
rk_say() { printf '==> %s\n' "$*" >&3; }
rk_die() { printf 'bin/package: %s\n' "$*" >&2; exit 1; }

rkp_usage() {
  local signs="Signs with the release identity or fails, never falling back
               to ad hoc (local_sign=op)."
  [[ "$rkp_local_sign" != auto ]] || signs="Signs with the release identity when op is installed or a
               key source could take the signing, ad-hoc otherwise."
  cat <<USAGE
Builds $RK_DISPLAY_NAME optimized, once its checks pass, signs it, and writes
one archive for install.sh: <out>/$RK_ASSET and its .sha256.

Usage: bin/package [--local] [--sign op|adhoc] [--out DIR]
       bin/package --preflight
       bin/package --toolchain
       bin/package --xcode-components

  --local      Allow uncommitted changes (for an update from a checkout).
               $signs Pass --sign adhoc to skip 1Password on purpose.
  --sign       Force a signing mode. A release (no --local) always uses op.
  --out        Where to write the archive (default: dist/).
  --preflight  Check only that this machine can build a release (Apple
               Silicon, macOS, the tools), then stop. bin/release runs it first.
  --toolchain  Print what the checks and build depend on beyond the commit,
               which a gate's record holds, then stop.
  --xcode-components
               Check only that Xcode has the components the build needs
               (RK_XCODE_COMPONENTS), trusting a pass already seen with this
               Xcode, then stop. make releasekit-xcode-components runs it.
USAGE
}

set -euo pipefail

# The names an assembled installer's install.app.sh shares, set once, there
# (settings.sh, rk_settings_shared_names), read before anything else, under
# RK_ROOT, as every core reads them.
rk_settings_shared_app bin/package || exit 2
for rkp_setting in RK_TOOL RK_ASSET RK_BINARY_ID_PREFIX RK_MIN_MACOS; do
  [[ -n "${!rkp_setting:-}" ]] || { echo "bin/package: the app sets no $rkp_setting" >&2; exit 2; }
done
[[ "$RK_MIN_MACOS" =~ ^[0-9]+$ ]] \
  || { echo "bin/package: RK_MIN_MACOS takes a whole major version, such as 15, not '$RK_MIN_MACOS'" >&2; exit 2; }
rk_archs_named bin/package >/dev/null || exit 2
read -r -a rkp_arch_words <<<"${RK_ARCHS:-arm64}"
rkp_archs="${rkp_arch_words[*]}"
declare -F rk_build >/dev/null || { echo "bin/package: the app defines no rk_build" >&2; exit 2; }
# Forward only: the checks before the build are make targets now, run beside
# it and trusted from a gate's record.
if declare -F rk_checks >/dev/null; then
  echo "bin/package: the app's checks before signing are make targets now, which bin/package runs beside the build." >&2
  echo "    name them in RK_PACKAGE_GATES and remove rk_checks (README.md, \"A gate's record\")" >&2
  exit 2
fi
read -r -a rkp_gates <<<"${RK_PACKAGE_GATES:-}"
rkp_seen=" "
for rkp_word in ${rkp_gates[@]+"${rkp_gates[@]}"}; do
  rk_gate_name "$rkp_word" && [[ "$rkp_word" != build && "$rkp_word" != releasekit-update ]] \
    || { echo "bin/package: RK_PACKAGE_GATES takes make targets other than build and releasekit-update, not '$rkp_word'" >&2; exit 2; }
  [[ "$rkp_seen" != *" $rkp_word "* ]] \
    || { echo "bin/package: RK_PACKAGE_GATES names $rkp_word twice" >&2; exit 2; }
  rkp_seen+="$rkp_word "
done
# The app's builds, which are no checks, so no record ever stands in for one,
# and each target runs once: none is also a gate.
read -r -a rkp_package_jobs <<<"${RK_PACKAGE_JOBS:-}"
for rkp_word in ${rkp_package_jobs[@]+"${rkp_package_jobs[@]}"}; do
  rk_gate_name "$rkp_word" && [[ "$rkp_word" != build && "$rkp_word" != releasekit-update ]] \
    || { echo "bin/package: RK_PACKAGE_JOBS takes make targets other than build and releasekit-update, not '$rkp_word'" >&2; exit 2; }
  [[ "$rkp_seen" != *" $rkp_word "* ]] \
    || { echo "bin/package: RK_PACKAGE_JOBS names $rkp_word twice, or as one of RK_PACKAGE_GATES too" >&2; exit 2; }
  rkp_seen+="$rkp_word "
done
RK_DISPLAY_NAME="${RK_DISPLAY_NAME:-$RK_TOOL}"
RK_SIGNING_LABEL="${RK_SIGNING_LABEL:-$RK_DISPLAY_NAME}"
RK_SIGNING_PROGRESS_LABEL="${RK_SIGNING_PROGRESS_LABEL:-$RK_SIGNING_LABEL}"
rk_settings_check bin/package "$RK_ROOT" || exit 2
rkp_local_sign="$(rk_setting local_sign "$RK_ROOT")"

rkp_local=false
rkp_preflight=false
rkp_toolchain_only=false
rkp_xcode_components_only=false
rkp_sign=""
rkp_out="$RK_ROOT/dist"
while [[ $# -gt 0 ]]; do
  case "$1" in
    --local) rkp_local=true ;;
    --preflight) rkp_preflight=true ;;
    --toolchain) rkp_toolchain_only=true ;;
    --xcode-components) rkp_xcode_components_only=true ;;
    --sign) rkp_sign="${2:?--sign needs op or adhoc}"; shift ;;
    --out) rkp_out="${2:?--out needs a directory}"; shift ;;
    -h|--help) rkp_usage; exit 0 ;;
    *) echo "bin/package: unknown option '$1'" >&2; exit 2 ;;
  esac
  shift
done
[[ -z "$rkp_sign" || "$rkp_sign" == op || "$rkp_sign" == adhoc ]] \
  || { echo "bin/package: --sign takes op or adhoc, not '$rkp_sign'" >&2; exit 2; }
[[ "$rkp_out" == /* ]] || rkp_out="$PWD/$rkp_out"
if $rkp_toolchain_only; then
  rk_gate_toolchain
  exit 0
fi
# Xcode's components alone, in the preflight's words, a pass already stamped
# for this Xcode trusted: what a build target that depends on releasekit.mk's
# releasekit-xcode-components runs first.
if $rkp_xcode_components_only; then
  rk_xcode_components_named bin/package || exit 2
  rk_xcode_components_check bin/package "$RK_DISPLAY_NAME" --stamped || exit 1
  exit 0
fi
# bin/release has run the preflight already when it started this very run, its
# own child: RK_RELEASE_RUN holds its process id, and, after --fresh, the time
# its run began, before which no gate's record is trusted. Anyone else's value,
# a nested run's included, changes nothing.
rkp_preflighted=false
rkp_since=0
if [[ -n "${RK_RELEASE_RUN:-}" ]]; then
  read -r rkp_word rkp_since_word <<<"$RK_RELEASE_RUN" || true
  if [[ "$rkp_word" == "$PPID" && "${rkp_since_word:-}" =~ ^[0-9]+$ ]]; then
    rkp_preflighted=true
    rkp_since="$rkp_since_word"
  fi
fi
unset RK_RELEASE_RUN
# bin/install-test's own run, its child: RK_INSTALL_TEST_RUN holds its
# process id. The app's hooks and jobs then see RK_INSTALL_TEST=true, so a
# step only a real package needs (a release smoke test, say) may stand aside;
# every other run sees false, whatever the environment said.
RK_INSTALL_TEST=false
if [[ -n "${RK_INSTALL_TEST_RUN:-}" && "$RK_INSTALL_TEST_RUN" == "$PPID" ]] && $rkp_local && ! $rkp_preflighted; then
  RK_INSTALL_TEST=true
fi
unset RK_INSTALL_TEST_RUN
export RK_INSTALL_TEST
# Every build here aims at the oldest macOS the app runs on, not the one that
# builds it: clang reads MACOSX_DEPLOYMENT_TARGET when its command line names
# no macOS, and so does every build that links through it. An inherited value
# is replaced, so no shell's leftover aims a release elsewhere. Set before the
# preflight and the gates, so a gate runs, and releasekit-gate-why asks make,
# in the environment the build gets. MEASURED (macOS 26.6, Apple clang 21,
# GNU Make 3.81, Swift 6.4.4): a build's own setting outranks it (clang's
# -mmacosx-version-min, a Makefile's `=`, a Swift package's platforms), and
# rk_check_min_macos holds that one to RK_MIN_MACOS instead, with RK_ARCHS.
export MACOSX_DEPLOYMENT_TARGET="$RK_MIN_MACOS.0"

# The app's word lists, refused here rather than after the build.
rkp_copies=()
for rkp_word in ${RK_BINARY_COPIES:-}; do
  [[ "$rkp_word" =~ ^[^=/]+=[^=/]+$ ]] \
    || { echo "bin/package: RK_BINARY_COPIES takes COPY=SOURCE words, not '$rkp_word'" >&2; exit 2; }
  rkp_copies+=("$rkp_word")
done
rkp_staged_paths=()
for rkp_word in ${RK_STAGED_PATHS:-}; do
  rkp_dest="${rkp_word#*=}"
  [[ "$rkp_word" == ?*=?* && "$rkp_dest" != /* && "/$rkp_dest/" != */../* \
     && "$rkp_dest" != bin && "$rkp_dest" != bin/* && "$rkp_dest" != VERSION \
     && "$rkp_dest" != manifest.json && "${rkp_dest%%/*}" != *.app ]] \
    || { echo "bin/package: RK_STAGED_PATHS takes SRC=DEST words, DEST a new path in the archive folder (not bin/, VERSION, manifest.json or a bundle), not '$rkp_word'" >&2; exit 2; }
  rkp_staged_paths+=("$rkp_word")
done
rk_entitlements_check bin/package || exit 2
rk_xcode_components_named bin/package || exit 2
# The privacy grants the app's bundles hold, for the install record, where
# releasekit-update --doctor reads them: as an assembled installer's
# install.app.sh sets RK_PRIVACY_GRANTS, read above, or the app's settings.
read -r -a rkp_grant_words <<<"${RK_PRIVACY_GRANTS:-}"
for rkp_word in ${rkp_grant_words[@]+"${rkp_grant_words[@]}"}; do
  [[ "$rkp_word" == full-disk-access ]] \
    || { echo "bin/package: RK_PRIVACY_GRANTS takes full-disk-access, not '$rkp_word'" >&2; exit 2; }
done
# Whether the installer registers the bundles with Launch Services, for the
# same record: an assembled one doesn't unless told to, and what one of the
# app's own does isn't known unless the app says.
rkp_launch_services="${RK_LAUNCH_SERVICES:-}"
if [[ -z "$rkp_launch_services" && "$(rk_setting installer "$RK_ROOT")" == assembled ]]; then
  rkp_launch_services=false
fi
case "$rkp_launch_services" in
  ''|true|false) ;;
  *) echo "bin/package: RK_LAUNCH_SERVICES takes true or false, not '$rkp_launch_services'" >&2; exit 2 ;;
esac
rkp_helpers=()
rkp_update_helper=false
for rkp_word in ${RK_HELPERS:-}; do
  [[ "$rkp_word" =~ ^[A-Za-z0-9._+-]+$ && "$rkp_word" != "$RK_TOOL" ]] \
    || { echo "bin/package: RK_HELPERS takes the names of binaries in bin/ other than $RK_TOOL, not '$rkp_word'" >&2; exit 2; }
  rkp_helpers+=("$rkp_word")
  [[ "$rkp_word" != releasekit-update ]] || rkp_update_helper=true
done
if $rkp_update_helper; then
  rkp_update_command="${RK_UPDATE_COMMAND:-$RK_TOOL update}"
  rkp_update_markers="${RK_UPDATE_MARKERS:-bin/package install.sh}"
  [[ -n "${RK_REPO:-}" ]] || { echo "bin/package: releasekit-update installs from RK_REPO's releases: set it where bin/package sees it" >&2; exit 2; }
  [[ -n "${RK_UPDATE_INSTALLS:-}" ]] \
    || { echo "bin/package: releasekit-update's help says what an install replaces: set RK_UPDATE_INSTALLS" >&2; exit 2; }
  # Usage: rkp_one_line NAME VALUE
  rkp_one_line() {
    [[ "$2" != *[[:cntrl:]]* ]] \
      || { echo "bin/package: $1 holds a control character: releasekit-update's settings are one line each" >&2; exit 2; }
  }
  rkp_one_line RK_UPDATE_COMMAND "$rkp_update_command"
  rkp_one_line RK_REPO "$RK_REPO"
  rkp_one_line RK_DISPLAY_NAME "$RK_DISPLAY_NAME"
  rkp_one_line RK_UPDATE_MARKERS "$rkp_update_markers"
  [[ "${RK_UPDATE_INSTALLS//$'\n'/}" != *[[:cntrl:]]* ]] \
    || { echo "bin/package: RK_UPDATE_INSTALLS holds a control character other than a newline" >&2; exit 2; }
  (( 10#$RK_MIN_MACOS >= 14 )) \
    || { echo "bin/package: releasekit-update runs on macOS 14 or later, but RK_MIN_MACOS is $RK_MIN_MACOS" >&2; exit 2; }
  # Built for each architecture the app runs on, once each.
  rkp_update_archs=()
  for rkp_word in ${RK_ARCHS:-arm64}; do
    [[ "$rkp_word" == arm64 || "$rkp_word" == x86_64 ]] \
      || { echo "bin/package: RK_ARCHS takes arm64 and x86_64, not $rkp_word" >&2; exit 2; }
    [[ " ${rkp_update_archs[*]-} " == *" $rkp_word "* ]] || rkp_update_archs+=("$rkp_word")
  done
fi

# --- Preflight ---------------------------------------------------------------

# Once a release: skipped in the run bin/release started, which ran it first.
if $rkp_preflight || ! $rkp_preflighted; then
  [[ "$(uname -m)" == "arm64" ]] || rk_die "$RK_DISPLAY_NAME releases are built on Apple Silicon (arm64) only."
  rkp_macos="$(sw_vers -productVersion)"
  rkp_build_macos="${RK_BUILD_MIN_MACOS:-$RK_MIN_MACOS}"
  (( ${rkp_macos%%.*} >= rkp_build_macos )) || rk_die "macOS $rkp_build_macos or later is required (this machine runs $rkp_macos)."
  rkp_more_tools=""
  ! $rkp_update_helper || rkp_more_tools=swift
  [[ -z "${RK_XCODE_COMPONENTS:-}" ]] || rkp_more_tools+=" xcodebuild"
  [[ -z "${RK_ARCHS:-}" ]] || rkp_more_tools+=" vtool"
  # The tools the kit runs a gate with, which a gate's record holds too.
  (( ${#rkp_gates[@]} + ${#rkp_package_jobs[@]} == 0 )) || rkp_more_tools+=" $rk_gate_kit_tools"
  # shellcheck disable=SC2086 # RK_TOOLS is a list of words
  for rkp_cmd in git gh xcrun tar shasum otool lipo codesign ditto $rkp_more_tools ${RK_TOOLS:-}; do
    command -v "$rkp_cmd" >/dev/null || rk_die "'$rkp_cmd' is not installed."
  done
  # Asked every time, never trusting a stamp, though a pass is stamped for the
  # build targets that run --xcode-components.
  rk_xcode_components_check bin/package "$RK_DISPLAY_NAME" || exit 1
  # Called bare in a subshell, so set -e holds inside the hook. The last line it
  # prints, on stdout or stderr, is its reason when it refuses.
  if declare -F rk_preflight >/dev/null; then
    set +e
    rkp_said="$(set -e; cd "$RK_ROOT"; rk_preflight 2>&1)"
    rkp_status=$?
    set -e
    if (( rkp_status == 0 )); then
      [[ -z "$rkp_said" ]] || printf '%s\n' "$rkp_said" >&2
    else
      rkp_reason="${rkp_said##*$'\n'}"
      [[ "$rkp_said" != *$'\n'* ]] || printf '%s\n' "${rkp_said%$'\n'*}" >&2
      rk_die "this machine can't build $RK_DISPLAY_NAME${rkp_reason:+: ${rkp_reason%.}}."
    fi
  fi
fi
$rkp_preflight && exit 0

cd "$RK_ROOT"
# The commit and whether the files are its own, read before anything builds and
# again once everything has been built and staged (rkp_tree_changes, "The
# checkout again" below). Untracked files are asked for by name, both times: a
# person's status.showUntrackedFiles=no would hide them.
rkp_began_on="$(git rev-parse HEAD)"
rkp_dirty=false
[[ -n "$(git status --porcelain --untracked-files=normal)" ]] && rkp_dirty=true
if ! $rkp_local && $rkp_dirty; then
  rk_die "the working tree has changes. Commit them, or use --local."
fi
# Which package gates passed on this very tree, by a gate's record (gates.sh),
# read before anything is loaded that could change what the toolchain reads.
# A tree with changes trusts none. The commit and tree, kit and toolchain
# serve rk_gate_check too.
rkp_gates_run=()
rkp_gates_trusted=()
rkp_head=""
if ! $rkp_dirty; then
  rkp_head="$(rk_gate_head "$RK_ROOT")"
  rk_gate_is_head "$rkp_head" || rkp_head=""
  rkp_kit="$(rk_gate_kit "$rkp_dir")"
  rkp_toolchain="$(rk_gate_toolchain)"
fi
if (( ${#rkp_gates[@]} > 0 )) && [[ -n "$rkp_head" ]]; then
  for rkp_word in "${rkp_gates[@]}"; do
    if rk_gate_trusted "$rkp_word" "$rkp_head" "$rkp_kit" "$rkp_toolchain" "$rkp_since"; then
      rkp_gates_trusted+=("$rk_gate_trusted_commit make $rkp_word")
    else
      rkp_gates_run+=("$rkp_word")
    fi
  done
else
  rkp_gates_run=(${rkp_gates[@]+"${rkp_gates[@]}"})
fi
# A check of the app's own that rk_build runs, held to a gate's record as a
# package gate is: on a clean tree, a record of NAME for this tree, kit and
# toolchain (and, in a release's --fresh run, written since it began) stands
# in for it, said in one line; otherwise COMMAND runs, bare, so a failure
# fails the build, and once it passes on the clean tree the package began
# on, NAME's record is written, which a gate or a later package then trusts.
# It is trusted by commit, never by the tree alone: the app's Makefile, which
# names what reads more than the tree (RK_GATE_BY_COMMIT), isn't read here.
# Usage: rk_gate_check NAME COMMAND...
# shellcheck disable=SC2329 # called by the app's rk_build
rk_gate_check() {
  local rkp_check="$1"
  shift
  rk_gate_name "$rkp_check" || rk_die "rk_gate_check takes a name a make target could have, not '$rkp_check'"
  (( $# > 0 )) || rk_die "rk_gate_check $rkp_check names no command to run"
  if [[ -n "$rkp_head" ]] && rk_gate_trusted "$rkp_check" "$rkp_head" "$rkp_kit" "$rkp_toolchain" "$rkp_since"; then
    rk_say "$(rk_gate_said_trusted "$rk_gate_trusted_commit $rkp_check")"
    return 0
  fi
  "$@"
  [[ -n "$rkp_head" && "$(rk_gate_head "$RK_ROOT")" == "$rkp_head" ]] || return 0
  if rk_gate_write "$rkp_check" "$rkp_head" commit "$rkp_kit" "$rkp_toolchain" 2>/dev/null; then
    rk_say "$rkp_check passed on ${rkp_head:0:12}: recorded"
  fi
}
# A gate the environment or make's options would narrow is refused before
# anything is built, as its last line would refuse to record it. Asked every
# time, a gate to run or none: a variable the Makefile names may be read by a
# build's make too, a job of RK_PACKAGE_JOBS or one rk_build runs itself, which
# a record trusted for its gate never covers.
rkp_gate_why="$(rk_gate_why)"
[[ -z "$rkp_gate_why" ]] || rk_die "the checks wouldn't run as their Makefile says: $rkp_gate_why, then package again."

# Local builds sign with the release identity whenever op is installed, and
# fail rather than fall back: an ad-hoc build makes macOS announce a launch
# agent that runs it as new, which is easy to miss in the output, and an app
# whose installer holds the archive to its pin refuses one anyway. With
# local_sign=op, the default, a local build without op or a key source is
# refused instead of signed ad hoc. Without op, local_sign=auto still signs
# through a key source that could take this signing now: one only loaded may
# still need op, and auto never fails for it.
if [[ -z "$rkp_sign" ]]; then
  if ! $rkp_local || [[ "$rkp_local_sign" == op ]] || command -v op >/dev/null; then
    rkp_sign=op
  else
    # shellcheck source=SCRIPTDIR/signing-env.sh
    . "$rkp_dir/signing-env.sh"
    if rk_key_source_can_take "$RK_SIGNING_NAME"; then rkp_sign=op; else rkp_sign=adhoc; fi
  fi
fi
# An installed key source is loaded now, before the checks and the build, so
# a line about it comes before minutes of building, and the refusal below sees
# what it loaded; signing then finds it loaded.
if [[ "$rkp_sign" == "op" ]]; then
  # shellcheck source=SCRIPTDIR/signing-env.sh
  . "$rkp_dir/signing-env.sh"
  rk_key_source_load || true
fi
# An ad hoc build installs nowhere a pinned install.sh runs, but the installer test.
rkp_adhoc_note=""
if [[ "$(rk_setting installer "$RK_ROOT")" == assembled && -n "$(rk_install_app_pin bin/package "$RK_ROOT" 2>/dev/null || true)" ]]; then
  rkp_adhoc_note=" (a pinned install.sh refuses it; make install-test passes it)"
fi
if $rkp_local && [[ "$rkp_local_sign" == op && "$rkp_sign" == op ]] \
   && ! command -v op >/dev/null && ! declare -F rk_key_source >/dev/null; then
  echo "bin/package: local_sign=op signs a local build with the release identity, and the 1Password CLI (op) is not installed." >&2
  echo "To build without it: bin/package --local --sign adhoc$rkp_adhoc_note" >&2
  exit 1
fi
if ! $rkp_local && [[ "$rkp_sign" != "op" ]]; then
  rk_die "a release must be signed with the release identity (--sign op)."
fi
# Checked before the build, so a missing variable or pin costs seconds, not
# minutes. Each check exits, so each runs in a subshell and both are reported.
if [[ "$rkp_sign" == "op" ]]; then
  rkp_ready=true
  (rk_require_signing_env bin/package) || rkp_ready=false
  (rk_require_pin bin/package) || rkp_ready=false
  if ! $rkp_ready; then
    $rkp_local && echo "To build without them: bin/package --local --sign adhoc$rkp_adhoc_note" >&2
    exit 2
  fi
  # Again in this shell, now that it passes, for the pin the manifest records:
  # with RK_CERTIFICATE, the certificate's SHA-1.
  rk_require_pin bin/package
fi

rkp_version="$(tr -d '[:space:]' < VERSION)"
rkp_commit="$(git rev-parse --short=12 "$rkp_began_on")"
rkp_built_at="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
rkp_built_from="$rkp_commit"
$rkp_dirty && rkp_built_from+=", uncommitted changes"

# Private packages are fetched with gh's sign-in, lent to this build alone.
rk_git_credentials_from_gh bin/package || exit 1

rk_say "Packaging $RK_DISPLAY_NAME $rkp_version ($rkp_built_from), signing: $rkp_sign"

# Build tools are loud on stderr even when they succeed. Keep each step's
# output in a log and show its tail only when the step fails.
RK_LOG_DIR="$(mktemp -d "${TMPDIR:-/tmp}/$RK_TOOL-package.XXXXXX")"
# shellcheck disable=SC2329 # called by the app's rk_build
rk_run_logged() {
  local name="$1"; shift
  local log="$RK_LOG_DIR/$name.log"
  if ! "$@" > "$log" 2>&1; then
    tail -40 "$log" >&2
    rk_sbs_metal_moved "$log" >&2
    rk_die "$name failed; nothing was packaged or signed. Full log: $log"
  fi
}

# ReleaseKit's update helper, from the vendored source beside these scripts:
# the same in every app, built here so no app keeps a copy of its own, for the
# app's architectures and RK_MIN_MACOS. MEASURED (Swift 6.4.4): SwiftPM builds
# for the package's own floor unless a triple names another, and a triple
# holds one architecture, so each is built alone and the slices joined.
# Usage: rkp_update_slice_ok FILE ARCH: FILE is the helper for ARCH alone, and
# for RK_MIN_MACOS.
rkp_update_slice_ok() {
  [[ -f "$1" && -x "$1" && "$(lipo -archs "$1" 2>/dev/null)" == "$2" ]] || return 1
  [[ "$(otool -l "$1" 2>/dev/null | awk '$1 == "minos" && !seen { print $2; seen = 1 }')" == "$RK_MIN_MACOS.0" ]]
}
# The build folder is kept under TMPDIR from one packaging to the next, so only
# the first build after a change is cold. Its name is a checksum of all the
# build depends on, so nothing else ever builds there.
# Usage: rkp_update_key PACKAGE
rkp_update_key() {
  {
    printf '%s\n' "$1" "${rkp_update_archs[*]}" "$RK_MIN_MACOS"
    swift --version 2>&1
    xcrun --show-sdk-path 2>&1
    xcrun --show-sdk-build-version 2>&1
    (cd "$1" && find Package.swift Sources -type f -exec shasum -a 256 {} + | LC_ALL=C sort -k 2)
    if [[ -f "$1/VERSION" ]]; then cat "$1/VERSION"; fi
  } | shasum -a 256 | cut -c 1-16
}
# Usage: rkp_update_private FOLDER: FOLDER is this user's alone, not a link.
rkp_update_private() {
  [[ -d "$1" && ! -L "$1" && -O "$1" && "$(stat -f %Lp "$1")" == 700 ]]
}
# Builds and checks ARCH's slice under FOLDER/ARCH, swift's output on stdout
# and stderr, leaving the slice's path in rkp_update_out/ARCH.path; 1 when it
# fails, saying why in rkp_update_out/ARCH.why unless swift's build failed.
# Usage: rkp_update_slice ARCH FOLDER
rkp_update_slice() {
  local slice swift
  # Behind clean-env, since a build saves the environment it is given.
  swift=("$rkp_dir/../bin/clean-env" swift build -c release --product releasekit-update --package-path "$rkp_update_pkg"
    --scratch-path "$2/$1" --triple "$1-apple-macosx$RK_MIN_MACOS.0")
  "${swift[@]}" || return 1
  slice="$("${swift[@]}" --show-bin-path 2>/dev/null)" \
    || { echo "swift couldn't say where it built releasekit-update for $1" >"$rkp_update_out/$1.why"; return 1; }
  slice+=/releasekit-update
  rkp_update_slice_ok "$slice" "$1" \
    || { echo "swift built no releasekit-update for $1 and macOS $RK_MIN_MACOS at $slice" >"$rkp_update_out/$1.why"; return 1; }
  printf '%s\n' "$slice" >"$rkp_update_out/$1.path"
}
# Builds and checks each slice under FOLDER, two side by side, each in a job
# of its own with its own log, into rkp_update_slices, setting rkp_update_built.
# When one fails, rkp_update_why says why, or, empty when swift's build failed,
# rkp_update_failed names the slices and rkp_update_log holds their logs.
# Called bare: the runner refuses an if, || or &&. Usage: rkp_update_build FOLDER
rkp_update_build() {
  local rkp_arch rkp_slice rkp_status=0 rkp_scratch="$1"
  rkp_update_slices=()
  rkp_update_why=""
  rkp_update_failed=""
  rkp_update_built=true
  rm -rf "${rkp_update_out:?}"
  mkdir -p "$rkp_update_out"
  if (( ${#rkp_update_archs[@]} == 1 )); then
    rkp_update_slice "${rkp_update_archs[0]}" "$rkp_scratch" >"$rkp_update_log" 2>&1 || rkp_status=1
  else
    # In this job's own shell, so the package's rk_job is untouched.
    # shellcheck disable=SC2329 # called by rk_side_by_side
    rk_job() { rkp_update_slice "$1" "$rkp_scratch"; }
    RK_FAILED=()
    set +e
    rk_side_by_side --stop-on-failure "$rkp_update_out" "${rkp_update_archs[@]}" >"$rkp_update_log" 2>&1
    rkp_status=$?
    set -e
    (( ${#RK_FAILED[@]} == 0 )) || rkp_update_failed=" for $(rkp_join "${RK_FAILED[@]}")"
  fi
  for rkp_arch in "${rkp_update_archs[@]}"; do
    if [[ -z "$rkp_update_why" && -f "$rkp_update_out/$rkp_arch.why" ]]; then
      read -r rkp_update_why <"$rkp_update_out/$rkp_arch.why" || true
    fi
    if [[ -f "$rkp_update_out/$rkp_arch.path" ]]; then
      read -r rkp_slice <"$rkp_update_out/$rkp_arch.path"
      rkp_update_slices+=("$rkp_slice")
    fi
  done
  (( rkp_status == 0 && ${#rkp_update_slices[@]} == ${#rkp_update_archs[@]} )) || rkp_update_built=false
}
# Usage: rkp_update_folder FOLDER: FOLDER, made if need be, when it is private;
# otherwise the run's own, where the build starts cold.
rkp_update_folder() {
  mkdir -m 700 "$1" 2>/dev/null || true
  if rkp_update_private "$1"; then echo "$1"; else echo "$RK_LOG_DIR/releasekit-update"; fi
}
rkp_update_bin="$RK_LOG_DIR/helper/releasekit-update"
# The helper's build, a job beside the app's: into rkp_update_bin, or a
# failure saying why. Usage: rkp_update_job
rkp_update_job() {
  rk_say "Building ReleaseKit's releasekit-update"
  rkp_update_pkg="$(cd "$rkp_dir/.." && pwd)"
  rkp_update_log="$RK_LOG_DIR/releasekit-update.log"
  rkp_update_out="$RK_LOG_DIR/releasekit-update-slices"
  rkp_update_sum="$(rkp_update_key "$rkp_update_pkg")" \
    || rk_die "couldn't read what releasekit-update's build depends on in $rkp_update_pkg"
  rkp_update_dir="$(rkp_update_folder "${TMPDIR:-/tmp}/releasekit-update-build.$rkp_update_sum")"
  rkp_update_build "$rkp_update_dir"
  # Anything in a kept folder may be what failed, so it goes, and the build
  # starts again cold.
  if ! $rkp_update_built && [[ "$rkp_update_dir" != "$RK_LOG_DIR/releasekit-update" ]]; then
    rm -rf "${rkp_update_dir:?}"
    rkp_update_dir="$(rkp_update_folder "$rkp_update_dir")"
    rkp_update_build "$rkp_update_dir"
  fi
  if ! $rkp_update_built; then
    [[ -z "$rkp_update_why" ]] || rk_die "$rkp_update_why"
    cat "$rkp_update_log" >&2
    rk_die "swift couldn't build releasekit-update$rkp_update_failed; its log: $rkp_update_log"
  fi
  mkdir -p "$RK_LOG_DIR/helper"
  # One slice as it is: lipo would wrap it in a universal header.
  if (( ${#rkp_update_slices[@]} == 1 )); then
    cp "${rkp_update_slices[0]}" "$rkp_update_bin"
  else
    lipo -create -output "$rkp_update_bin" "${rkp_update_slices[@]}" \
      || rk_die "lipo couldn't join releasekit-update's slices into one binary"
  fi
}

# --- The gates, the app's builds and releasekit-update, side by side ---------

# Usage: rkp_join WORD...: the words, comma-separated.
rkp_join() { local IFS=,; printf '%s\n' "$*" | sed 's/,/, /g'; }
if (( ${#rkp_gates_trusted[@]} > 0 )); then
  while IFS= read -r rkp_line; do rk_say "$rkp_line"; done <<<"$(rk_gate_said_trusted "${rkp_gates_trusted[@]}")"
fi
rkp_jobs=()
for rkp_word in ${rkp_gates_run[@]+"${rkp_gates_run[@]}"}; do rkp_jobs+=("make $rkp_word"); done
(( ${#rkp_jobs[@]} == 0 )) || rk_say "Checking beside the build: $(rkp_join "${rkp_jobs[@]}")"
rkp_jobs=()
for rkp_word in ${rkp_package_jobs[@]+"${rkp_package_jobs[@]}"}; do rkp_jobs+=("make $rkp_word"); done
(( ${#rkp_jobs[@]} == 0 )) || rk_say "Building: $(rkp_join "${rkp_jobs[@]}")"
rkp_jobs=(${rkp_gates_run[@]+"${rkp_gates_run[@]}"} ${rkp_package_jobs[@]+"${rkp_package_jobs[@]}"} build)
! $rkp_update_helper || rkp_jobs+=(releasekit-update)
rkp_built="$RK_LOG_DIR/built"
mkdir -p "$RK_LOG_DIR/jobs"
# The app's own rk_job, for a run of its own inside a hook, is put back in the
# build's job and here once the run ends.
rkp_app_job="$(declare -f rk_job || true)"
rkp_own_job() { if [[ -n "$rkp_app_job" ]]; then eval "$rkp_app_job"; else unset -f rk_job; fi; }
rk_job() {
  case "$1" in
    build) rkp_own_job; rk_build >"$rkp_built" ;;
    releasekit-update) rkp_update_job ;;
    *) make --no-print-directory "$1" ;;
  esac
}
# Called bare, so set -e holds in every job; the first failure stops the rest,
# and nothing is staged or signed unless every one passed. What rk_build
# printed is read only then, so it may name what a job was still making.
set +e
rk_side_by_side --stop-on-failure "$RK_LOG_DIR/jobs" "${rkp_jobs[@]}" >&3
rkp_status=$?
set -e
rkp_own_job
if (( rkp_status != 0 )); then
  (( ${#RK_FAILED[@]} > 0 )) || rk_die "the checks and the build couldn't run; nothing was packaged or signed."
  rk_die "$(rkp_join "${RK_FAILED[@]}") failed; nothing was packaged or signed."
fi

rkp_build_prints="  (rk_build prints each artifact's path, one a line, and nothing else on stdout.)"
rkp_binaries=()
rkp_bundles=()
rkp_printed=()
while IFS= read -r rkp_line; do
  [[ -n "$rkp_line" ]] || continue
  rkp_printed+=("$rkp_line")
  if rk_is_bundle "$rkp_line"; then
    rkp_bundles+=("$rkp_line")
  elif [[ -x "$rkp_line" && -f "$rkp_line" ]]; then
    rkp_binaries+=("$rkp_line")
  else
    rk_die "the app's build named $rkp_line, which is no built binary or .app bundle."$'\n'"$rkp_build_prints"
  fi
done < "$rkp_built"
(( ${#rkp_binaries[@]} + ${#rkp_bundles[@]} > 0 )) || rk_die "the app's build named no binary or .app bundle."$'\n'"$rkp_build_prints"
if $rkp_update_helper; then
  for rkp_binary in ${rkp_binaries[@]+"${rkp_binaries[@]}"}; do
    [[ "$(basename "$rkp_binary")" != releasekit-update ]] \
      || rk_die "the app's build made a releasekit-update, which bin/package builds itself from ReleaseKit's source"
  done
  rkp_binaries+=("$rkp_update_bin")
fi

# The app's own step once every job has ended, the build and releasekit-update
# both built and every gate passed, so it runs on a machine the run no longer
# loads: given each artifact rk_build printed, in its order, and the built
# helper's path in RK_UPDATE_BUILT (empty without one). In a subshell under
# set -e, its output in a log of its own shown only when it fails, which stops
# the packaging with the step's own status before anything is signed.
if declare -F rk_after_build >/dev/null; then
  rk_say "Running the app's own step after the build"
  rkp_after_log="$RK_LOG_DIR/after-build.log"
  rkp_after_helper=""
  ! $rkp_update_helper || rkp_after_helper="$rkp_update_bin"
  set +e
  (set -e; export RK_UPDATE_BUILT="$rkp_after_helper"; rk_after_build "${rkp_printed[@]}") </dev/null >"$rkp_after_log" 2>&1
  rkp_after_status=$?
  set -e
  if (( rkp_after_status != 0 )); then
    tail -40 "$rkp_after_log" >&2
    rk_sbs_metal_moved "$rkp_after_log" >&2
    echo "bin/package: the app's own step after the build failed; nothing was packaged or signed. Its log: $rkp_after_log" >&2
    exit "$rkp_after_status"
  fi
fi

# A bundle's name, version and identifier, refused before anything is staged.
for rkp_bundle in ${rkp_bundles[@]+"${rkp_bundles[@]}"}; do
  rkp_name="${rkp_bundle##*/}"
  [[ "$rkp_name" != *[\"\\]* ]] || rk_die "the bundle $rkp_name has a quote or a backslash in its name"
  rkp_plist="$rkp_bundle/Contents/Info.plist"
  [[ -f "$rkp_plist" ]] || rk_die "$rkp_name has no Contents/Info.plist"
  rkp_exe="$(rk_plist_value "$rkp_plist" CFBundleExecutable)"
  rk_is_macho "$rkp_bundle/Contents/MacOS/$rkp_exe" \
    || rk_die "$rkp_name's CFBundleExecutable, '$rkp_exe', is no Mach-O file in Contents/MacOS"
  rkp_bundle_id="$(rk_plist_value "$rkp_plist" CFBundleIdentifier)"
  [[ "$rkp_bundle_id" == "$RK_BINARY_ID_PREFIX" || "$rkp_bundle_id" == "$RK_BINARY_ID_PREFIX".* ]] \
    || rk_die "$rkp_name's CFBundleIdentifier, '$rkp_bundle_id', is not $RK_BINARY_ID_PREFIX or under it"
done

# --- Stage -------------------------------------------------------------------

rkp_work="$(mktemp -d "${TMPDIR:-/tmp}/$RK_TOOL-stage.XXXXXX")"
rkp_packaged=false
# shellcheck disable=SC2329 # run by the trap below
rkp_cleanup() {
  rm -rf "${rkp_work:?}"
  # Logs survive a failure, so the path in the error message still exists.
  $rkp_packaged && rm -rf "${RK_LOG_DIR:?}"
  return 0
}
trap rkp_cleanup EXIT
rkp_stage="$rkp_work/$RK_TOOL"
mkdir -p "$rkp_stage/bin"
rkp_staged=()
for rkp_binary in ${rkp_binaries[@]+"${rkp_binaries[@]}"}; do
  rkp_name="${rkp_binary##*/}"
  [[ ! -e "$rkp_stage/bin/$rkp_name" ]] || rk_die "the app's build made two binaries named $rkp_name"
  cp "$rkp_binary" "$rkp_stage/bin/$rkp_name"
  rkp_staged+=("$rkp_stage/bin/$rkp_name")
done
for rkp_bundle in ${rkp_bundles[@]+"${rkp_bundles[@]}"}; do
  rkp_name="${rkp_bundle##*/}"
  [[ ! -e "$rkp_stage/$rkp_name" ]] || rk_die "the app's build made two bundles named $rkp_name"
  ditto "$rkp_bundle" "$rkp_stage/$rkp_name"
  # The staged copy is stamped, never the build's own, before it is signed.
  rk_stamp_bundle "$rkp_stage/$rkp_name" "$rkp_version" "$rkp_commit"
  rkp_staged+=("$rkp_stage/$rkp_name")
done
for rkp_copy in ${rkp_copies[@]+"${rkp_copies[@]}"}; do
  [[ -f "$rkp_stage/bin/${rkp_copy#*=}" ]] \
    || rk_die "RK_BINARY_COPIES copies ${rkp_copy#*=}, which the app's build made no binary of"
  [[ ! -e "$rkp_stage/bin/${rkp_copy%%=*}" ]] \
    || rk_die "RK_BINARY_COPIES makes ${rkp_copy%%=*}, which the app's build already made"
done
for rkp_helper in ${rkp_helpers[@]+"${rkp_helpers[@]}"}; do
  [[ -f "$rkp_stage/bin/$rkp_helper" || " ${rkp_copies[*]-} " == *" $rkp_helper="* ]] \
    || rk_die "RK_HELPERS names $rkp_helper, which the app's build made no binary of"
done
for rkp_path in ${rkp_staged_paths[@]+"${rkp_staged_paths[@]}"}; do
  rkp_src="${rkp_path%%=*}"
  rkp_dest="${rkp_path#*=}"
  [[ -e "$RK_ROOT/$rkp_src" ]] || rk_die "RK_STAGED_PATHS stages $rkp_src, which isn't there"
  [[ ! -e "$rkp_stage/$rkp_dest" ]] || rk_die "RK_STAGED_PATHS stages two things as $rkp_dest"
  ditto "$RK_ROOT/$rkp_src" "$rkp_stage/$rkp_dest"
done

# The build's programs and the installer's, held to each other before anything
# is signed: one alone in either would never install.
rkp_copy_names=()
for rkp_copy in ${rkp_copies[@]+"${rkp_copies[@]}"}; do rkp_copy_names+=("${rkp_copy%%=*}"); done
rk_check_program_list bin/package "$rkp_stage" ${rkp_copy_names[@]+"${rkp_copy_names[@]}"}

for rkp_artifact in "${rkp_staged[@]}"; do
  rk_remove_build_paths "$rkp_artifact"
  rk_check_libraries "$rkp_artifact"
  rk_check_archs "$rkp_artifact"
  rk_check_min_macos "$rkp_artifact"
done

# --- The checkout again ------------------------------------------------------

# What is no longer as it was when a clean package began, a line each: the
# commit the checkout is on now, when that moved, and each file git says isn't
# that commit's, untracked ones included, as a gate's record reads the tree;
# nothing when both are as they were. 1 when git can't say.
rkp_tree_changes() {
  local rkp_now rkp_files
  rkp_now="$(git rev-parse HEAD)" || return 1
  rkp_files="$(git status --porcelain --untracked-files=normal)" || return 1
  [[ "$rkp_now" == "$rkp_began_on" ]] || printf '    now on commit %s\n' "${rkp_now:0:12}"
  [[ -z "$rkp_files" ]] || printf '%s\n' "$rkp_files" | sed 's/^/    /'
}
# Every artifact is stamped with the commit read before minutes of building,
# and the manifest says whether the files were its own, so both are held to
# the checkout once everything that builds has ended and everything staged is
# copied, RK_STAGED_PATHS' files straight from the checkout among it, and
# before anything is signed. A release is refused; a local package is marked as
# one of a checkout with changes, on the commit it began on, though the files
# may be another commit's own by now: what was built is neither's. One that
# began with changes is marked so already.
if ! $rkp_dirty; then
  rkp_changes="$(rkp_tree_changes)" \
    || rk_die "git couldn't read the checkout again after the build; nothing was packaged or signed."
  if [[ -n "$rkp_changes" ]] && ! $rkp_local; then
    rk_die "the checkout changed while it was being built, so what was built isn't commit $rkp_commit; nothing was packaged or signed. Since it began:"$'\n'"$rkp_changes"$'\n'"  Package again with nothing else writing in the checkout. If nothing else was, the app's own build or checks did: have git ignore a new file they write, and commit a tracked one as they write it."
  elif [[ -n "$rkp_changes" ]]; then
    rkp_dirty=true
    rkp_built_from+=", uncommitted changes"
    rk_say "The checkout changed while it was being built, so this is marked as $rkp_commit with uncommitted changes. Since it began:"$'\n'"$rkp_changes"
  fi
fi

rk_say "Signing $RK_SIGNING_PROGRESS_LABEL ($rkp_sign)"
# Not logged and not piped: op talks to the 1Password app on the user's
# behalf, and signing may need to ask the user to approve it.
# shellcheck disable=SC2034 # what sign.sh tells the key source is being signed
RK_SIGNING_WHAT="$RK_DISPLAY_NAME $rkp_version ($rkp_built_from)"
# shellcheck source=SCRIPTDIR/sign.sh
. "$rkp_dir/sign.sh"
# Called bare, not in an if or a ||, so the signing's own set -e holds.
set +e
rk_sign "$rkp_sign" "${rkp_staged[@]}"
rkp_status=$?
set -e
# The signing's status passes through unchanged, the key source's codes too.
if (( rkp_status != 0 )); then
  printf 'bin/package: signing failed\n' >&2
  exit "$rkp_status"
fi

# A copy carries its source's signature: copied after signing, byte for byte.
for rkp_copy in ${rkp_copies[@]+"${rkp_copies[@]}"}; do
  cp -p "$rkp_stage/bin/${rkp_copy#*=}" "$rkp_stage/bin/${rkp_copy%%=*}"
done

rkp_how=identity
[[ "$rkp_sign" == op ]] || rkp_how=adhoc
rkp_sums=()
rkp_versions=()
for rkp_binary in "$rkp_stage"/bin/*; do
  [[ -f "$rkp_binary" ]] || continue
  rkp_name="${rkp_binary##*/}"
  rkp_id_name="$rkp_name"
  for rkp_copy in ${rkp_copies[@]+"${rkp_copies[@]}"}; do
    [[ "${rkp_copy%%=*}" != "$rkp_name" ]] || rkp_id_name="${rkp_copy#*=}"
  done
  rk_check_signed "$rkp_how" "$rkp_binary" binary "$RK_BINARY_ID_PREFIX.$rkp_id_name" "$rkp_name"
  rkp_sums+=("$rkp_name:$(rk_artifact_sha256 "$rkp_binary")")
  # Each binary's version: RK_TOOL's is VERSION's; another's is what the app's
  # rk_binary_version prints, in a subshell under set -e; a helper has none.
  rkp_binary_version=""
  if [[ "$rkp_name" == "$RK_TOOL" ]]; then
    rkp_binary_version="$rkp_version"
  elif [[ " ${rkp_helpers[*]-} " != *" $rkp_name "* ]] && declare -F rk_binary_version >/dev/null; then
    set +e
    rkp_binary_version="$(set -e; rk_binary_version "$rkp_name")"
    rkp_status=$?
    set -e
    (( rkp_status == 0 )) || rk_die "the app's version for bin/$rkp_name couldn't be read; nothing was packaged."
    [[ -z "$rkp_binary_version" || "$rkp_binary_version" =~ ^[0-9]+\.[0-9]+\.[0-9]+([-+][0-9A-Za-z.-]+)?$ ]] \
      || rk_die "the app's version for bin/$rkp_name is '$rkp_binary_version', not a version like 1.2.3."
  fi
  [[ -z "$rkp_binary_version" ]] || rkp_versions+=("\"$rkp_name\": \"$rkp_binary_version\"")
done
rkp_bundle_lines=()
for rkp_bundle in ${rkp_bundles[@]+"${rkp_bundles[@]}"}; do
  rkp_name="${rkp_bundle##*/}"
  rkp_bundle_id="$(rk_plist_value "$rkp_stage/$rkp_name/Contents/Info.plist" CFBundleIdentifier)"
  rk_check_bundle_signed "$rkp_how" "$rkp_stage/$rkp_name" "$rkp_bundle_id"
  rk_check_bundle_stamp "$rkp_stage/$rkp_name" "$rkp_version" "$rkp_commit"
  rkp_bundle_lines+=("$(printf '{"name": "%s", "identifier": "%s", "version": "%s", "sha256": "%s"}' \
    "$rkp_name" "$rkp_bundle_id" "$rkp_version" "$(rk_artifact_sha256 "$rkp_stage/$rkp_name")")")
done

# The app's own fields: one a line, each "key": <one line of JSON>.
rkp_fields=()
if declare -F rk_manifest_fields >/dev/null; then
  set +e
  rkp_field_text="$(set -e; rk_manifest_fields "$rkp_version")"
  rkp_status=$?
  set -e
  (( rkp_status == 0 )) || rk_die "the app's own manifest fields failed; nothing was packaged."
  while IFS= read -r rkp_line; do
    [[ -n "$rkp_line" ]] || continue
    [[ "$rkp_line" =~ ^\"([A-Za-z0-9_.-]+)\":\ .+$ ]] \
      || rk_die "the app's manifest fields hold '$rkp_line', not \"key\": <one line of JSON>"
    case "${BASH_REMATCH[1]}" in
      version|commit|dirty|built_at|signing|certificate_sha1|binary_sha256|binaries_sha256|archs|min_macos|binary_versions|privacy_grants|launch_services|bundles|update)
        rk_die "the app's manifest fields hold \"${BASH_REMATCH[1]}\", which is the manifest's own field" ;;
    esac
    rkp_fields+=("${rkp_line%,}")
  done <<<"$rkp_field_text"
fi

printf '%s\n' "$rkp_version" > "$rkp_stage/VERSION"
# One field a line, two spaces in: install-core.sh's rki_manifest_field reads
# it so. One binary's checksum is binary_sha256; several are name:sha256
# pairs. Each bundle is a line of the bundles list.
rkp_manifest_lines=(
  "\"version\": \"$rkp_version\""
  "\"commit\": \"$rkp_commit\""
  "\"dirty\": $rkp_dirty"
  "\"built_at\": \"$rkp_built_at\""
  "\"signing\": \"$rkp_sign\""
)
# The release certificate's pin, which signing held the identity to, so an
# install's doctor holds each signer to it; an ad hoc build records none.
# shellcheck disable=SC2031 # set in this shell too, by rk_require_pin above
[[ "$rkp_sign" != op ]] || rkp_manifest_lines+=("\"certificate_sha1\": \"$RK_RELEASE_SHA1\"")
if (( ${#rkp_sums[@]} == 1 )); then
  rkp_manifest_lines+=("\"binary_sha256\": \"${rkp_sums[0]#*:}\"")
elif (( ${#rkp_sums[@]} > 1 )); then
  rkp_manifest_lines+=("\"binaries_sha256\": \"${rkp_sums[*]}\"")
fi
# What the archive runs on, as strings of one line, which the installer reads;
# and each binary's version, by name, whenever bin/ holds the main binary.
rkp_manifest_lines+=("\"archs\": \"$rkp_archs\"" "\"min_macos\": \"$RK_MIN_MACOS\"")
if [[ -f "$rkp_stage/bin/$RK_TOOL" ]]; then
  rkp_joined=""
  for rkp_entry in ${rkp_versions[@]+"${rkp_versions[@]}"}; do rkp_joined+="${rkp_joined:+, }$rkp_entry"; done
  rkp_manifest_lines+=("\"binary_versions\": {$rkp_joined}")
fi
# The privacy grants the bundles hold, words in one string, when there are any.
(( ${#rkp_grant_words[@]} == 0 )) || rkp_manifest_lines+=("\"privacy_grants\": \"${rkp_grant_words[*]}\"")
# Whether the installer registers the bundles, when that is known.
[[ -z "$rkp_launch_services" ]] || rkp_manifest_lines+=("\"launch_services\": $rkp_launch_services")
# releasekit-update's settings, read back from the install record, which is
# this manifest's copy; checked as one line above, but for installs' newlines.
if $rkp_update_helper; then
  # Usage: rkp_json TEXT, as a JSON string
  # A character at a time: MEASURED, bash 3.2 keeps the quotes of a quoted
  # ${s//…/…} replacement where bash 5.3 drops them.
  rkp_json() {
    local s="$1" out="" c i
    for (( i = 0; i < ${#s}; i++ )); do
      c="${s:i:1}"
      case "$c" in
        \\) out+="\\\\" ;;
        \") out+='\"' ;;
        $'\n') out+='\n' ;;
        *) out+="$c" ;;
      esac
    done
    printf '"%s"' "$out"
  }
  # Usage: rkp_json_list [WORD]..., as a JSON list of strings
  rkp_json_list() {
    local w sep=""
    printf '['
    for w in "$@"; do printf '%s%s' "$sep" "$(rkp_json "$w")"; sep=", "; done
    printf ']'
  }
  # shellcheck disable=SC2086 # the markers are a list of words
  rkp_manifest_lines+=("\"update\": {\"command\": $(rkp_json "$rkp_update_command"), \"repository\": $(rkp_json "$RK_REPO"), \"asset\": $(rkp_json "$RK_ASSET"), \"checkout_markers\": $(rkp_json_list $rkp_update_markers), \"installs\": $(rkp_json "$RK_UPDATE_INSTALLS"), \"fetch\": $(rkp_json "$(rk_setting fetch "$RK_ROOT")"), \"display_name\": $(rkp_json "$RK_DISPLAY_NAME")}")
fi
rkp_manifest_lines+=(${rkp_fields[@]+"${rkp_fields[@]}"})
{
  printf '{\n'
  rkp_last=$(( ${#rkp_manifest_lines[@]} - 1 ))
  for rkp_i in "${!rkp_manifest_lines[@]}"; do
    rkp_sep=","
    (( rkp_i < rkp_last || ${#rkp_bundle_lines[@]} > 0 )) || rkp_sep=""
    printf '  %s%s\n' "${rkp_manifest_lines[$rkp_i]}" "$rkp_sep"
  done
  if (( ${#rkp_bundle_lines[@]} > 0 )); then
    printf '  "bundles": [\n'
    rkp_last=$(( ${#rkp_bundle_lines[@]} - 1 ))
    for rkp_i in "${!rkp_bundle_lines[@]}"; do
      rkp_sep=","
      (( rkp_i < rkp_last )) || rkp_sep=""
      printf '    %s%s\n' "${rkp_bundle_lines[$rkp_i]}" "$rkp_sep"
    done
    printf '  ]\n'
  fi
  printf '}\n'
} > "$rkp_stage/manifest.json"
# A field of the app's that isn't JSON would reach every install record.
plutil -convert xml1 -o /dev/null -- "$rkp_stage/manifest.json" >/dev/null 2>&1 \
  || rk_die "manifest.json is not JSON a property list can hold; check the app's manifest fields:"$'\n'"$(cat "$rkp_stage/manifest.json")"

# --- Archive -----------------------------------------------------------------

mkdir -p "$rkp_out"
# tar records this account's name and number, and each file's attributes and flags
# as ._ entries or extra records, unless told not to. macOS's own by its path:
# another on PATH may not take these options.
COPYFILE_DISABLE=1 /usr/bin/tar --uid 0 --gid 0 --uname root --gname wheel --no-xattrs --no-fflags \
  -czf "$rkp_out/$RK_ASSET" -C "$rkp_work" "$RK_TOOL"
(cd "$rkp_out" && shasum -a 256 "$RK_ASSET" > "$RK_ASSET.sha256")

rkp_packaged=true
rk_say "Wrote $rkp_out/$RK_ASSET ($(du -h "$rkp_out/$RK_ASSET" | cut -f1 | tr -d ' '))"
echo "$rkp_out/$RK_ASSET"
exit 0
