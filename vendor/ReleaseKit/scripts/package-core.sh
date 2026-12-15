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
# The app sets first:
#
#   RK_TOOL              its name: the archive's folder, and its main binary
#   RK_ASSET             the archive's name, as its releases carry it
#   RK_BINARY_ID_PREFIX  each binary is signed as RK_BINARY_ID_PREFIX.<its
#                        name>; each bundle's CFBundleIdentifier is this prefix
#                        or starts with it and a dot
#   RK_MIN_MACOS         the oldest macOS release it runs on (a major version)
#   RK_BUILD_MIN_MACOS   the oldest it builds on (optional; default
#                        RK_MIN_MACOS)
#   RK_TOOLS             the commands its checks and build need, beyond the
#                        core's own (optional)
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
#                        never RK_TOOL (optional). releasekit-update among them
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
#                        Any other helper is a binary the app's rk_build makes.
#
# and defines:
#
#   rk_checks   the app's gates before the build; a failure stops packaging
#   rk_build    builds optimized, printing each artifact's path, one a line,
#               and nothing else on stdout: a binary, or a .app bundle whose
#               CFBundleShortVersionString is VERSION's
#
# and, optionally:
#
#   rk_preflight          more of what this machine needs to build a release,
#                         run with --preflight and before every build; a
#                         non-zero status refuses the build
#   rk_manifest_fields VERSION
#                         prints manifest fields of the app's own, one a line,
#                         each "key": <one line of JSON>
#
# with the signing settings signing-env.sh lists. The checks and the build run
# in this shell, with gh's GitHub sign-in lent to git (git-credentials.sh);
# rk_say prints a step's line, rk_run_logged NAME COMMAND... keeps a step's
# output in a log shown only when it fails, and RK_LOG_DIR holds those logs.
# rk_say writes to file descriptor 3, which reaches the terminal from every
# hook, a logged step's command or a hook whose output is captured too; a
# command may write there itself (>&3). The app's root is RK_ROOT, by default
# the folder above its bin/package; VERSION there holds X.Y.Z, and
# releasekit.conf its choices (settings.sh).

rkp_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
RK_ROOT="${RK_ROOT:-$(cd "$(dirname "$0")/.." && pwd)}"
# shellcheck source=SCRIPTDIR/settings.sh
. "$rkp_dir/settings.sh"
# shellcheck source=SCRIPTDIR/artifacts.sh
. "$rkp_dir/artifacts.sh"
# shellcheck source=SCRIPTDIR/git-credentials.sh
. "$rkp_dir/git-credentials.sh"

# A step's line goes where this script's own output goes, whatever a hook's
# output is logged or captured into. Within rk_build, whose stdout is its list
# of artifacts, the descriptor is stderr instead.
exec 3>&1
rk_say() { printf '==> %s\n' "$*" >&3; }
rk_die() { printf 'bin/package: %s\n' "$*" >&2; exit 1; }
# As rk_die, then the app's tip for the refusal, if it has one (settings.sh).
# Usage: rk_die_tip NAME MESSAGE
rk_die_tip() { local tip="$1"; shift; printf 'bin/package: %s\n' "$*" >&2; rk_tip "$tip"; exit 1; }

rkp_usage() {
  local signs="Signs with the release identity when op is installed or a
               key source could take the signing, ad-hoc otherwise."
  [[ "$rkp_local_sign" != op ]] || signs="Signs with the release identity or fails, never falling back
               to ad hoc (local_sign=op)."
  cat <<USAGE
Builds $RK_DISPLAY_NAME optimized, once its checks pass, signs it, and writes
one archive for install.sh: <out>/$RK_ASSET and its .sha256.

Usage: bin/package [--local] [--sign op|adhoc] [--out DIR]
       bin/package --preflight

  --local      Allow uncommitted changes (for an update from a checkout).
               $signs Pass --sign adhoc to skip 1Password on purpose.
  --sign       Force a signing mode. A release (no --local) always uses op.
  --out        Where to write the archive (default: dist/).
  --preflight  Check only that this machine can build a release (Apple
               Silicon, macOS, the tools), then stop. bin/release runs it first.
USAGE
}

set -euo pipefail

for rkp_setting in RK_TOOL RK_ASSET RK_BINARY_ID_PREFIX RK_MIN_MACOS; do
  [[ -n "${!rkp_setting:-}" ]] || { echo "bin/package: the app sets no $rkp_setting" >&2; exit 2; }
done
for rkp_hook in rk_checks rk_build; do
  declare -F "$rkp_hook" >/dev/null || { echo "bin/package: the app defines no $rkp_hook" >&2; exit 2; }
done
RK_DISPLAY_NAME="${RK_DISPLAY_NAME:-$RK_TOOL}"
RK_SIGNING_LABEL="${RK_SIGNING_LABEL:-$RK_DISPLAY_NAME}"
RK_SIGNING_PROGRESS_LABEL="${RK_SIGNING_PROGRESS_LABEL:-$RK_SIGNING_LABEL}"
rk_settings_check bin/package "$RK_ROOT" || exit 2
rkp_local_sign="$(rk_setting local_sign "$RK_ROOT")"

rkp_local=false
rkp_preflight=false
rkp_sign=""
rkp_out="$RK_ROOT/dist"
while [[ $# -gt 0 ]]; do
  case "$1" in
    --local) rkp_local=true ;;
    --preflight) rkp_preflight=true ;;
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
  [[ "$RK_MIN_MACOS" =~ ^[0-9]+$ ]] \
    || { echo "bin/package: RK_MIN_MACOS is a major version of macOS, such as 15, not '$RK_MIN_MACOS'" >&2; exit 2; }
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

[[ "$(uname -m)" == "arm64" ]] || rk_die_tip CANT_BUILD "$RK_DISPLAY_NAME releases are built on Apple Silicon (arm64) only."
rkp_macos="$(sw_vers -productVersion)"
rkp_build_macos="${RK_BUILD_MIN_MACOS:-$RK_MIN_MACOS}"
(( ${rkp_macos%%.*} >= rkp_build_macos )) || rk_die_tip CANT_BUILD "macOS $rkp_build_macos or later is required (this machine runs $rkp_macos)."
rkp_more_tools=""
! $rkp_update_helper || rkp_more_tools=swift
# shellcheck disable=SC2086 # RK_TOOLS is a list of words
for rkp_cmd in git gh xcrun tar shasum otool lipo codesign ditto $rkp_more_tools ${RK_TOOLS:-}; do
  command -v "$rkp_cmd" >/dev/null || rk_die_tip MISSING_TOOL "'$rkp_cmd' is not installed."
done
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
    rk_die_tip CANT_BUILD "this machine can't build $RK_DISPLAY_NAME${rkp_reason:+: ${rkp_reason%.}}."
  fi
fi
$rkp_preflight && exit 0

cd "$RK_ROOT"
rkp_dirty=false
[[ -n "$(git status --porcelain)" ]] && rkp_dirty=true
if ! $rkp_local && $rkp_dirty; then
  rk_die_tip DIRTY_TREE "the working tree has changes. Commit them, or use --local."
fi

# Local builds sign with the release identity whenever op is installed, and
# fail rather than fall back: an ad-hoc build makes macOS announce a launch
# agent that runs it as new, which is easy to miss in the output. With
# local_sign=op a local build without op is refused instead of signed ad hoc.
# Without op, auto still signs through a key source that could take this
# signing now: one only loaded may still need op, and auto never fails for it.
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
if $rkp_local && [[ "$rkp_local_sign" == op && "$rkp_sign" == op ]] \
   && ! command -v op >/dev/null && ! declare -F rk_key_source >/dev/null; then
  echo "bin/package: local_sign=op signs a local build with the release identity, and the 1Password CLI (op) is not installed." >&2
  echo "To build without it: bin/package --local --sign adhoc" >&2
  rk_tip MISSING_TOOL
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
    $rkp_local && echo "To build without them: bin/package --local --sign adhoc" >&2
    exit 2
  fi
fi

rkp_version="$(tr -d '[:space:]' < VERSION)"
rkp_commit="$(git rev-parse --short=12 HEAD)"
rkp_built_at="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
rkp_built_from="$rkp_commit"
$rkp_dirty && rkp_built_from+=", uncommitted changes"

# Private packages are fetched with gh's sign-in, lent to this build alone.
rk_git_credentials_from_gh bin/package || exit 1

rk_say "Packaging $RK_DISPLAY_NAME $rkp_version ($rkp_built_from), signing: $rkp_sign"

# Build tools are loud on stderr even when they succeed. Keep each step's
# output in a log and show its tail only when the step fails.
RK_LOG_DIR="$(mktemp -d "${TMPDIR:-/tmp}/$RK_TOOL-package.XXXXXX")"
# shellcheck disable=SC2329 # called by the app's rk_checks and rk_build
rk_run_logged() {
  local name="$1"; shift
  local log="$RK_LOG_DIR/$name.log"
  if ! "$@" > "$log" 2>&1; then
    tail -40 "$log" >&2
    rk_die_tip CHECK_FAILED "$name failed; nothing was packaged or signed. Full log: $log"
  fi
}

# --- The app's checks, then its build -----------------------------------------

rk_checks
rkp_built="$RK_LOG_DIR/built"
rkp_build_prints="  (rk_build prints each artifact's path, one a line, and nothing else on stdout.)"
rk_build 3>&2 > "$rkp_built"
rkp_binaries=()
rkp_bundles=()
while IFS= read -r rkp_line; do
  [[ -n "$rkp_line" ]] || continue
  if rk_is_bundle "$rkp_line"; then
    rkp_bundles+=("$rkp_line")
  elif [[ -x "$rkp_line" && -f "$rkp_line" ]]; then
    rkp_binaries+=("$rkp_line")
  else
    rk_die "the app's build named $rkp_line, which is no built binary or .app bundle."$'\n'"$rkp_build_prints"
  fi
done < "$rkp_built"
(( ${#rkp_binaries[@]} + ${#rkp_bundles[@]} > 0 )) || rk_die "the app's build named no binary or .app bundle."$'\n'"$rkp_build_prints"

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
# Builds and checks each slice under FOLDER, into rkp_update_slices; 1 at the
# first that fails, saying why in rkp_update_why (empty when swift's build
# failed, its output in rkp_update_log). Usage: rkp_update_build FOLDER
rkp_update_build() {
  local arch slice swift
  rkp_update_slices=()
  rkp_update_why=""
  for arch in "${rkp_update_archs[@]}"; do
    swift=(swift build -c release --product releasekit-update --package-path "$rkp_update_pkg"
      --scratch-path "$1/$arch" --triple "$arch-apple-macosx$RK_MIN_MACOS.0")
    "${swift[@]}" >"$rkp_update_log" 2>&1 || return 1
    slice="$("${swift[@]}" --show-bin-path 2>/dev/null)" \
      || { rkp_update_why="swift couldn't say where it built releasekit-update for $arch"; return 1; }
    slice+=/releasekit-update
    rkp_update_slice_ok "$slice" "$arch" \
      || { rkp_update_why="swift built no releasekit-update for $arch and macOS $RK_MIN_MACOS at $slice"; return 1; }
    rkp_update_slices+=("$slice")
  done
}
# Usage: rkp_update_folder FOLDER: FOLDER, made if need be, when it is private;
# otherwise the run's own, where the build starts cold.
rkp_update_folder() {
  mkdir -m 700 "$1" 2>/dev/null || true
  if rkp_update_private "$1"; then echo "$1"; else echo "$RK_LOG_DIR/releasekit-update"; fi
}
if $rkp_update_helper; then
  for rkp_binary in ${rkp_binaries[@]+"${rkp_binaries[@]}"}; do
    [[ "$(basename "$rkp_binary")" != releasekit-update ]] \
      || rk_die "the app's build made a releasekit-update, which bin/package builds itself from ReleaseKit's source"
  done
  rk_say "Building ReleaseKit's releasekit-update"
  rkp_update_pkg="$(cd "$rkp_dir/.." && pwd)"
  rkp_update_log="$RK_LOG_DIR/releasekit-update.log"
  rkp_update_sum="$(rkp_update_key "$rkp_update_pkg")" \
    || rk_die "couldn't read what releasekit-update's build depends on in $rkp_update_pkg"
  rkp_update_dir="$(rkp_update_folder "${TMPDIR:-/tmp}/releasekit-update-build.$rkp_update_sum")"
  rkp_update_built=true
  rkp_update_build "$rkp_update_dir" || rkp_update_built=false
  # Anything in a kept folder may be what failed, so it goes, and the build
  # starts again cold.
  if ! $rkp_update_built && [[ "$rkp_update_dir" != "$RK_LOG_DIR/releasekit-update" ]]; then
    rm -rf "${rkp_update_dir:?}"
    rkp_update_dir="$(rkp_update_folder "$rkp_update_dir")"
    rkp_update_built=true
    rkp_update_build "$rkp_update_dir" || rkp_update_built=false
  fi
  if ! $rkp_update_built; then
    [[ -z "$rkp_update_why" ]] || rk_die "$rkp_update_why"
    tail -40 "$rkp_update_log" >&2
    rk_die_tip CHECK_FAILED "releasekit-update failed; nothing was packaged or signed. Full log: $rkp_update_log"
  fi
  rkp_update_bin="$RK_LOG_DIR/helper/releasekit-update"
  mkdir -p "$RK_LOG_DIR/helper"
  # One slice as it is: lipo would wrap it in a universal header.
  if (( ${#rkp_update_slices[@]} == 1 )); then
    cp "${rkp_update_slices[0]}" "$rkp_update_bin"
  else
    lipo -create -output "$rkp_update_bin" "${rkp_update_slices[@]}" \
      || rk_die "lipo couldn't join releasekit-update's slices into one binary"
  fi
  rkp_binaries+=("$rkp_update_bin")
fi

# A bundle's name, version and identifier, refused before anything is staged.
for rkp_bundle in ${rkp_bundles[@]+"${rkp_bundles[@]}"}; do
  rkp_name="$(basename "$rkp_bundle")"
  [[ "$rkp_name" != *[\"\\]* ]] || rk_die "the bundle $rkp_name has a quote or a backslash in its name"
  rkp_plist="$rkp_bundle/Contents/Info.plist"
  [[ -f "$rkp_plist" ]] || rk_die "$rkp_name has no Contents/Info.plist"
  rkp_exe="$(rk_plist_value "$rkp_plist" CFBundleExecutable)"
  rk_is_macho "$rkp_bundle/Contents/MacOS/$rkp_exe" \
    || rk_die "$rkp_name's CFBundleExecutable, '$rkp_exe', is no Mach-O file in Contents/MacOS"
  rkp_bundle_version="$(rk_plist_value "$rkp_plist" CFBundleShortVersionString)"
  [[ "$rkp_bundle_version" == "$rkp_version" ]] \
    || rk_die "$rkp_name's CFBundleShortVersionString is '$rkp_bundle_version', but VERSION says $rkp_version. Bump both."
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
  rkp_name="$(basename "$rkp_binary")"
  [[ ! -e "$rkp_stage/bin/$rkp_name" ]] || rk_die "the app's build made two binaries named $rkp_name"
  cp "$rkp_binary" "$rkp_stage/bin/$rkp_name"
  rkp_staged+=("$rkp_stage/bin/$rkp_name")
done
for rkp_bundle in ${rkp_bundles[@]+"${rkp_bundles[@]}"}; do
  rkp_name="$(basename "$rkp_bundle")"
  [[ ! -e "$rkp_stage/$rkp_name" ]] || rk_die "the app's build made two bundles named $rkp_name"
  ditto "$rkp_bundle" "$rkp_stage/$rkp_name"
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

for rkp_artifact in "${rkp_staged[@]}"; do
  rk_check_libraries "$rkp_artifact"
  rk_check_archs "$rkp_artifact"
done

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
  rk_tip SIGNING_FAILED
  exit "$rkp_status"
fi

# A copy carries its source's signature: copied after signing, byte for byte.
for rkp_copy in ${rkp_copies[@]+"${rkp_copies[@]}"}; do
  cp -p "$rkp_stage/bin/${rkp_copy#*=}" "$rkp_stage/bin/${rkp_copy%%=*}"
done

rkp_how=identity
[[ "$rkp_sign" == op ]] || rkp_how=adhoc
rkp_sums=()
for rkp_binary in "$rkp_stage"/bin/*; do
  [[ -f "$rkp_binary" ]] || continue
  rkp_name="$(basename "$rkp_binary")"
  rkp_id_name="$rkp_name"
  for rkp_copy in ${rkp_copies[@]+"${rkp_copies[@]}"}; do
    [[ "${rkp_copy%%=*}" != "$rkp_name" ]] || rkp_id_name="${rkp_copy#*=}"
  done
  rk_check_signed "$rkp_how" "$rkp_binary" binary "$RK_BINARY_ID_PREFIX.$rkp_id_name" "$rkp_name"
  rkp_sums+=("$rkp_name:$(rk_artifact_sha256 "$rkp_binary")")
done
rkp_bundle_lines=()
for rkp_bundle in ${rkp_bundles[@]+"${rkp_bundles[@]}"}; do
  rkp_name="$(basename "$rkp_bundle")"
  rkp_bundle_id="$(rk_plist_value "$rkp_stage/$rkp_name/Contents/Info.plist" CFBundleIdentifier)"
  rk_check_bundle_signed "$rkp_how" "$rkp_stage/$rkp_name" "$rkp_bundle_id"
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
      version|commit|dirty|built_at|signing|binary_sha256|binaries_sha256|bundles|update)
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
if (( ${#rkp_sums[@]} == 1 )); then
  rkp_manifest_lines+=("\"binary_sha256\": \"${rkp_sums[0]#*:}\"")
elif (( ${#rkp_sums[@]} > 1 )); then
  rkp_manifest_lines+=("\"binaries_sha256\": \"${rkp_sums[*]}\"")
fi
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
# No AppleDouble (._) entries for the artifacts' extended attributes.
COPYFILE_DISABLE=1 tar -czf "$rkp_out/$RK_ASSET" -C "$rkp_work" "$RK_TOOL"
(cd "$rkp_out" && shasum -a 256 "$RK_ASSET" > "$RK_ASSET.sha256")

rkp_packaged=true
rk_say "Wrote $rkp_out/$RK_ASSET ($(du -h "$rkp_out/$RK_ASSET" | cut -f1 | tr -d ' '))"
echo "$rkp_out/$RK_ASSET"
exit 0
