#!/usr/bin/env bash
# Assembled from install.app.sh and ReleaseKit v0.5.0's install-core.sh
# (vendor/ReleaseKit/scripts). Edit install.app.sh, then run
# vendor/ReleaseKit/bin/assemble; vendor/ReleaseKit/bin/check refuses any
# other edit.
{
rki_fetch=curl   # releasekit.conf's fetch
RK_RELEASE_SHA1=71C7DBBBF17C1A4AE4D2973A4864334691DB172A   # the SHA-1 of install.app.sh's RK_CERTIFICATE, certificates/galaxy-release.der
# shellcheck shell=bash
# shellcheck disable=SC2034 # read by ReleaseKit's install-core.sh and cores
# Galaxy's names and hooks for ReleaseKit's installer: vendor/ReleaseKit/bin/assemble
# writes install.sh from this file and install-core.sh. bin/lib/app.sh sources
# it too, so the packaging and the release read the same names.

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
RK_CERTIFICATE="certificates/galaxy-release.der"
RK_IDENTITY="Galaxy Release Signing"

# The tools that keep skills and hooks of their own under ~/.claude.
# shellcheck disable=SC2329 # ReleaseKit's hook, called by install-core.sh
rk_before_record() {
  local t
  for t in ledger artifacts diff files; do
    "$RK_ROOT_DIR/bin/galaxy-$t" install </dev/null >/dev/null
  done
  rk_step "Set up skills and hooks"
}

# shellcheck disable=SC2329 # ReleaseKit's hook, called by install-core.sh
rk_after_install() {
  $RK_REGISTER || return 0
  "$RK_ROOT_DIR/bin/galaxy" doctor </dev/null
}
# shellcheck disable=SC2154,SC2034 # the app's settings, and what its hook reads
# The installer's core. bin/vendor assembles an app's install.sh from its
# install.app.sh and this file, in that order, inside one { … }, so bash reads
# all of it before running any: piped in, a cut-off download or a command
# reading stdin would otherwise end the script partway through an install.
#
# install.app.sh sets:
#
#   RK_TOOL        the app's name: the archive's folder, and its messages
#   RK_REPO        owner/name on GitHub
#   RK_ASSET       the archive's name, as its releases carry it
#   RK_ROOT_DIR    where it installs, under HOME: RK_ROOT_DIR/bin holds the
#                  binaries, RK_ROOT_DIR/installed-manifest.json the record
#   RK_MIN_MACOS   the oldest macOS release it runs on (a major version)
#   RK_BINARIES    the binaries the archive's bin/ holds, each linked into
#                  ~/.local/bin (default: RK_TOOL)
#   RK_HELPERS     binaries the archive's bin/ holds that are installed into
#                  RK_ROOT_DIR/bin with the rest but never linked into
#                  ~/.local/bin, since only the app's own commands run them
#                  (default: none)
#   RK_DISPLAY_NAME  its name in messages (default: RK_TOOL)
#   RK_APPS_DIR    where each .app bundle at the archive folder's top is
#                  installed (default: ~/Applications)
#   RK_ARCHS       the architectures it runs on: arm64, x86_64 or both
#                  (default: arm64)
#   RK_RELEASE_SHA1  the pinned certificate's SHA-1: when set, every binary
#                  and bundle must verify, signed with that certificate, or
#                  nothing is installed (default: unset, no pin)
#   RK_IDENTITY    with RK_RELEASE_SHA1, the name each must be signed by too
#   RK_CERTIFICATE the pinned certificate, a DER file under the app's root, in
#                  place of RK_RELEASE_SHA1: bin/assemble writes its SHA-1 in
#                  as RK_RELEASE_SHA1, and the installer never reads the file
#   RK_INSTALLED_PATHS  paths in the archive folder, as RK_STAGED_PATHS staged
#                  them, installed at the same path under RK_ROOT_DIR, never
#                  writable by group or others (default: none)
#   RK_LAUNCH_SERVICES  true: each bundle is registered with Launch Services,
#                  and copies of it in an Xcode build folder unregistered,
#                  unless --no-register (default: false)
#   RK_OPEN_COMMAND  what opens the app, for the closing "Open APP with: …"
#                  line when the archive holds a bundle (default: open and
#                  each bundle's path)
#   RK_PRIVACY_GRANTS  the privacy grants its bundles hold, words:
#                  full-disk-access. After an install, one line for each that
#                  macOS no longer matches to the bundle's signature, saying
#                  to renew it in System Settings (default: none)
#
# bin/assemble writes rki_fetch first, from the app's fetch setting: gh (a
# release fetched through gh) or curl (a public repository's release, through
# curl).
#
# and may define two hooks, each run in a subshell under set -e, reading
# RK_REGISTER (false under --no-register, the sandbox flag), RK_FIRST_INSTALL
# (true when nothing of the app's was there before) and RK_PREVIOUS_VERSION
# (the record's version, or empty), and printing with rk_say and rk_step:
#
#   rk_before_record  once everything is in place, before the record is
#                     written: a failure fails the install, and nothing new
#                     is recorded
#   rk_after_install  once the record is written: its status is ignored, so
#                     it never fails an install that is done
#
# Options (after `bash -s --` when piped):
#
#   --version X.Y.Z   Install that release instead of the latest
#   --from ARCHIVE    Install a local archive written by bin/package
#   --preview         Show what would change, change nothing
#   --force           Reinstall even when already up to date
#   --no-register     Leave launchd and every other registration alone
#                     (sandboxed tests); --no-launchd is the same
#
# Read from the environment, set by whatever ran it, never by install.app.sh:
#
#   RK_INSTALL_RERUN  the command that runs this install again without
#                     preview (an app's update command, say), named by the
#                     preview's last line in place of "without --preview";
#                     one holding a control character is ignored
#   RK_PRIVACY_LOG    what reads the privacy log in place of /usr/bin/log,
#                     for ReleaseKit's own tests alone

set -euo pipefail

RK_BINARIES="${RK_BINARIES:-$RK_TOOL}"
RK_DISPLAY_NAME="${RK_DISPLAY_NAME:-$RK_TOOL}"
RK_APPS_DIR="${RK_APPS_DIR:-$HOME/Applications}"
rki_fetch="${rki_fetch:-gh}"
if [[ "$rki_fetch" == curl ]]; then
  rki_how="curl"
  rki_command="curl -fsSL https://raw.githubusercontent.com/$RK_REPO/HEAD/install.sh | bash"
else
  rki_how="gh"
  rki_command="gh api -H 'Accept: application/vnd.github.raw' repos/$RK_REPO/contents/install.sh | bash"
fi
read -r -a rki_binaries <<<"$RK_BINARIES"
read -r -a rki_helpers <<<"${RK_HELPERS:-}"
rki_main="${rki_binaries[0]}"
RK_BIN_DIR="$RK_ROOT_DIR/bin"
RK_LOCAL_BIN="$HOME/.local/bin"
rki_record="$RK_ROOT_DIR/installed-manifest.json"

rki_version=""
rki_from=""
rki_preview=false
rki_force=false
RK_REGISTER=true
while [[ $# -gt 0 ]]; do
  case "$1" in
    --version) rki_version="${2:?--version needs X.Y.Z}"; rki_version="${rki_version#v}"; shift ;;
    --from) rki_from="${2:?--from needs an archive path}"; shift ;;
    --preview|preview) rki_preview=true ;;
    --force|force) rki_force=true ;;
    --no-register|--no-launchd) RK_REGISTER=false ;;
    -h|--help|help)
      printf '%s\n' \
        "Installs or updates $RK_DISPLAY_NAME from its latest release on GitHub, through $rki_how:" \
        "" \
        "  $rki_command" \
        "" \
        "Options (after bash -s -- when piped):" \
        "  --version X.Y.Z   Install that release instead of the latest" \
        "  --from ARCHIVE    Install a local archive written by bin/package" \
        "  --preview         Show what would change, change nothing" \
        "  --force           Reinstall even when already up to date" \
        "  --no-register     Leave launchd and every other registration alone"
      exit 0 ;;
    *) echo "install.sh: unknown option '$1'" >&2; exit 2 ;;
  esac
  shift
done

if [[ -t 1 ]]; then rki_bold=$'\033[1m'; rki_red=$'\033[31m'; rki_green=$'\033[32m'; rki_nc=$'\033[0m'
else rki_bold=""; rki_red=""; rki_green=""; rki_nc=""; fi
rk_say() { printf '%s\n' "$*"; }
rk_step() { printf '  %s\n' "$*"; }
rk_die() { printf '%sinstall.sh: %s%s\n' "$rki_red" "$*" "$rki_nc" >&2; exit 1; }
for rki_h in ${rki_helpers[@]+"${rki_helpers[@]}"}; do
  [[ " $RK_BINARIES " != *" $rki_h "* ]] \
    || rk_die "RK_HELPERS and RK_BINARIES both name $rki_h: a helper is never linked into ~/.local/bin, a binary always is"
done
read -r -a rki_paths <<<"${RK_INSTALLED_PATHS:-}"
for rki_p in ${rki_paths[@]+"${rki_paths[@]}"}; do
  [[ "$rki_p" != /* && "/$rki_p/" != */../* && "/$rki_p/" != */./* && "$rki_p" != bin && "$rki_p" != bin/* \
     && "$rki_p" != installed-manifest.json && "${rki_p%%/*}" != *.app ]] \
    || rk_die "RK_INSTALLED_PATHS takes paths under RK_ROOT_DIR other than bin/, the record or a bundle, not $rki_p"
done
# bin/assemble writes the certificate's SHA-1 in; the file itself is never
# read here, where it would be whatever sits in the folder this runs from.
[[ -z "${RK_CERTIFICATE:-}" || -n "${RK_RELEASE_SHA1:-}" ]] \
  || rk_die "this installer names a pinned certificate but holds no pin; nothing was installed."
case "${RK_LAUNCH_SERVICES:-false}" in
  true|false) ;;
  *) rk_die "RK_LAUNCH_SERVICES takes true or false, not ${RK_LAUNCH_SERVICES}" ;;
esac
for rki_g in ${RK_PRIVACY_GRANTS:-}; do
  [[ "$rki_g" == full-disk-access ]] || rk_die "RK_PRIVACY_GRANTS takes full-disk-access, not $rki_g"
done

# --- This machine ------------------------------------------------------------

[[ "$(uname -s)" == "Darwin" ]] || rk_die "$RK_DISPLAY_NAME runs on macOS only."
rki_archs=""
for rki_arch in ${RK_ARCHS:-arm64}; do
  case "$rki_arch" in
    arm64) rki_archs+="${rki_archs:+ or }Apple Silicon (arm64)" ;;
    x86_64) rki_archs+="${rki_archs:+ or }Intel (x86_64)" ;;
    *) rk_die "RK_ARCHS takes arm64 and x86_64, not $rki_arch" ;;
  esac
done
[[ " ${RK_ARCHS:-arm64} " == *" $(uname -m) "* ]] || rk_die "$RK_DISPLAY_NAME releases are built for $rki_archs only."
rki_macos="$(sw_vers -productVersion)"
(( ${rki_macos%%.*} >= RK_MIN_MACOS )) || rk_die "$RK_DISPLAY_NAME needs macOS $RK_MIN_MACOS or later; this machine runs $rki_macos."

rki_work="$(mktemp -d "${TMPDIR:-/tmp}/$RK_TOOL-install.XXXXXX")"
rki_installed=false
# shellcheck disable=SC2329 # run by the trap below
rki_cleanup() {
  if $rki_installed || $rki_preview; then rm -rf "${rki_work:?}"
  else printf 'Working files kept for inspection: %s\n' "$rki_work" >&2; fi
}
trap rki_cleanup EXIT

# --- Fetch -------------------------------------------------------------------

if [[ -n "$rki_from" ]]; then
  [[ -f "$rki_from" ]] || rk_die "no archive at $rki_from"
  cp "$rki_from" "$rki_work/$RK_ASSET"
  if [[ -f "$rki_from.sha256" ]]; then
    sed "s/[^ ]*$/$RK_ASSET/" "$rki_from.sha256" > "$rki_work/$RK_ASSET.sha256"
  fi
  rki_source="$rki_from"
elif [[ "$rki_fetch" == curl ]]; then
  # Through curl, from a public repository's release, by its download URL:
  # curl, like gh, sets no quarantine flag. Each call reads /dev/null, so none
  # can take the rest of a piped script as its input.
  if [[ -n "$rki_version" ]]; then
    rki_base="https://github.com/$RK_REPO/releases/download/v$rki_version"
  else
    rki_base="https://github.com/$RK_REPO/releases/latest/download"
  fi
  for rki_f in "$RK_ASSET" "$RK_ASSET.sha256"; do
    rki_status=0
    curl -fsSL "$rki_base/$rki_f" -o "$rki_work/$rki_f" </dev/null 2>/dev/null || rki_status=$?
    # curl -f exits 22 on an HTTP error: the latest release has no such file,
    # as while one is still being published.
    if (( rki_status == 22 )) && [[ -z "$rki_version" && "$rki_f" == "$RK_ASSET" ]]; then
      rk_die "the latest $RK_DISPLAY_NAME release has no $RK_ASSET; if one is being published, try again in a few minutes"
    fi
    (( rki_status == 0 )) \
      || rk_die "could not download $rki_base/$rki_f${rki_version:+ (is v$rki_version a release of $RK_DISPLAY_NAME?)}"
  done
  rki_source="$rki_base"
else
  # Through gh: a private repository's release assets are not served at a
  # plain download URL. gh, like curl, sets no quarantine flag, which is what
  # lets a self-signed binary run without a Gatekeeper prompt. Each gh call
  # reads /dev/null, so none can take the rest of a piped script as its input.
  command -v gh >/dev/null || rk_die "the GitHub CLI (gh) is required: $RK_DISPLAY_NAME's releases install through it."
  gh auth status </dev/null >/dev/null 2>&1 || rk_die "gh is not signed in. Run: gh auth login"
  rki_tag="${rki_version:+v$rki_version}"
  if [[ -z "$rki_tag" ]]; then
    rki_tag="$(gh release view --repo "$RK_REPO" --json tagName --jq .tagName </dev/null 2>/dev/null)" \
      || rk_die "could not find the latest $RK_DISPLAY_NAME release (does gh have access to $RK_REPO?)"
  fi
  if ! gh release download "$rki_tag" --repo "$RK_REPO" --dir "$rki_work" \
       --pattern "$RK_ASSET" --pattern "$RK_ASSET.sha256" </dev/null 2>/dev/null; then
    # The latest release without the archive, as while one is still being
    # published, rather than one gh couldn't reach.
    if [[ -z "$rki_version" ]] \
       && rki_assets="$(gh release view "$rki_tag" --repo "$RK_REPO" --json assets --jq '.assets[].name' </dev/null 2>/dev/null)" \
       && [[ $'\n'"$rki_assets"$'\n' != *$'\n'"$RK_ASSET"$'\n'* ]]; then
      rk_die "the latest $RK_DISPLAY_NAME release has no $RK_ASSET; if one is being published, try again in a few minutes"
    fi
    rk_die "could not download $RK_ASSET from $rki_tag${rki_version:+ (is v$rki_version a release of $RK_DISPLAY_NAME?)}"
  fi
  rki_source="$RK_REPO@$rki_tag"
fi

if [[ -f "$rki_work/$RK_ASSET.sha256" ]]; then
  (cd "$rki_work" && shasum -a 256 -c "$RK_ASSET.sha256" >/dev/null) \
    || rk_die "checksum mismatch for $RK_ASSET; nothing was installed"
elif [[ -z "$rki_from" ]]; then
  rk_die "no checksum for $RK_ASSET; nothing was installed"
fi

tar -xzf "$rki_work/$RK_ASSET" -C "$rki_work" || rk_die "could not unpack $RK_ASSET"
rki_pkg="$rki_work/$RK_TOOL"
[[ -f "$rki_pkg/manifest.json" ]] || rk_die "$RK_ASSET is not a release archive of $RK_DISPLAY_NAME"
# A release from before the app shipped releasekit-update has neither the
# helper nor its settings, the manifest's update field: it installs without
# the helper, and any installed copy goes, since it would read settings the
# new record no longer holds. With the field, the helper must be there.
rki_dropped=()
rki_shipped=()
for rki_h in ${rki_helpers[@]+"${rki_helpers[@]}"}; do
  if [[ "$rki_h" == releasekit-update && ! -e "$rki_pkg/bin/$rki_h" ]] \
     && ! grep -q '^  "update": ' "$rki_pkg/manifest.json"; then
    rki_dropped+=("$rki_h")
  else
    rki_shipped+=("$rki_h")
  fi
done
rki_helpers=(${rki_shipped[@]+"${rki_shipped[@]}"})
for rki_b in "${rki_binaries[@]}" ${rki_helpers[@]+"${rki_helpers[@]}"}; do
  [[ -x "$rki_pkg/bin/$rki_b" ]] || rk_die "$RK_ASSET is not a release archive of $RK_DISPLAY_NAME (no bin/$rki_b)"
done
rki_bundles=()
for rki_a in "$rki_pkg"/*.app; do
  if [[ -d "$rki_a" ]]; then rki_bundles+=("$(basename "$rki_a")"); fi
done
# Each bundle the manifest lists must be in the archive: one without it would
# install the binaries and leave the app's bundle as it was.
while IFS= read -r rki_a; do
  [[ -d "$rki_pkg/$rki_a" ]] || rk_die "$RK_ASSET is not a release archive of $RK_DISPLAY_NAME (no $rki_a, which its manifest lists)"
done < <(sed -n 's/^    {"name": "\([^"]*\)".*/\1/p' "$rki_pkg/manifest.json")

rki_manifest_field() { sed -n "s/^  \"$1\": \"\{0,1\}\([^\",]*\)\"\{0,1\},\{0,1\}$/\1/p" "$2" | head -1; }
# What the archive itself says it runs on, where it says: an archive may run on
# less than this installer's own RK_ARCHS and RK_MIN_MACOS, checked above.
rki_runs_on="$(rki_manifest_field archs "$rki_pkg/manifest.json")"
if [[ -n "$rki_runs_on" && " $rki_runs_on " != *" $(uname -m) "* ]]; then
  rk_die "this archive runs on ${rki_runs_on// / and } only; this machine is $(uname -m). Nothing was installed."
fi
rki_needs="$(rki_manifest_field min_macos "$rki_pkg/manifest.json")"
if [[ "$rki_needs" =~ ^[0-9]+$ ]] && (( ${rki_macos%%.*} < 10#$rki_needs )); then
  rk_die "this archive needs macOS $rki_needs or later; this machine runs $rki_macos. Nothing was installed."
fi

# With a pin, each binary and bundle must verify, signed with the pinned
# certificate: a name alone can be forged, and macOS ties what it grants an app
# to its signature.
if [[ -n "${RK_RELEASE_SHA1:-}" ]]; then
  rki_n=0
  rki_signed=("${rki_binaries[@]/#/bin/}")
  for rki_h in ${rki_helpers[@]+"${rki_helpers[@]}"}; do rki_signed+=("bin/$rki_h"); done
  for rki_code in "${rki_signed[@]}" ${rki_bundles[@]+"${rki_bundles[@]}"}; do
    rki_n=$((rki_n + 1))
    rki_deep=()
    [[ "$rki_code" == bin/* ]] || rki_deep=(--deep)
    codesign --verify ${rki_deep[@]+"${rki_deep[@]}"} --strict "$rki_pkg/$rki_code" </dev/null >/dev/null 2>&1 \
      || rk_die "$rki_code in $RK_ASSET does not verify; nothing was installed"
    if [[ -n "${RK_IDENTITY:-}" ]]; then
      rki_shown="$(codesign -dv --verbose=2 "$rki_pkg/$rki_code" </dev/null 2>&1 || true)"
      [[ "$rki_shown" == *$'\n'"Authority=$RK_IDENTITY"$'\n'* ]] \
        || rk_die "$rki_code in $RK_ASSET is not signed by $RK_IDENTITY; nothing was installed"
    fi
    mkdir -p "$rki_work/certificates/$rki_n"
    codesign -d --extract-certificates="$rki_work/certificates/$rki_n/cert" "$rki_pkg/$rki_code" </dev/null >/dev/null 2>&1 || true
    rki_sha1="unreadable (signed ad hoc?)"
    if [[ -s "$rki_work/certificates/$rki_n/cert0" ]]; then
      rki_sha1="$(shasum -a 1 "$rki_work/certificates/$rki_n/cert0" | cut -d' ' -f1 | tr '[:lower:]' '[:upper:]')"
    fi
    [[ "$rki_sha1" == "$RK_RELEASE_SHA1" ]] \
      || rk_die "$rki_code in $RK_ASSET is signed by a certificate whose SHA-1 is $rki_sha1, not the pinned $RK_RELEASE_SHA1; nothing was installed"
  done
fi

rki_new_version="$(rki_manifest_field version "$rki_pkg/manifest.json")"
rki_new_commit="$(rki_manifest_field commit "$rki_pkg/manifest.json")"
rki_new_dirty="$(rki_manifest_field dirty "$rki_pkg/manifest.json")"
if [[ -f "$rki_record" ]]; then
  rki_cur_version="$(rki_manifest_field version "$rki_record")"
  rki_cur_commit="$(rki_manifest_field commit "$rki_record")"
  rki_cur_dirty="$(rki_manifest_field dirty "$rki_record")"
elif [[ -x "$RK_BIN_DIR/$rki_main" ]]; then
  rki_cur_version="unknown (installed from source)"; rki_cur_commit=""; rki_cur_dirty=""
else
  rki_cur_version="not installed"; rki_cur_commit=""; rki_cur_dirty=""
fi
# What the hooks read: whether anything of the app's was there before.
rki_previous=""
[[ ! -f "$rki_record" ]] || rki_previous="$rki_cur_version"
rki_first=true
[[ ! -f "$rki_record" ]] || rki_first=false
for rki_b in "${rki_binaries[@]}" ${rki_helpers[@]+"${rki_helpers[@]}"}; do
  [[ ! -e "$RK_BIN_DIR/$rki_b" ]] || rki_first=false
done
for rki_a in ${rki_bundles[@]+"${rki_bundles[@]}"}; do
  [[ ! -e "$RK_APPS_DIR/$rki_a" ]] || rki_first=false
done
# shellcheck disable=SC2034 # read by the app's hooks
RK_PREVIOUS_VERSION="$rki_previous" RK_FIRST_INSTALL="$rki_first"

rki_describe() { printf '%s' "$1"; [[ -n "$2" ]] && printf ' (%s%s)' "$2" "$([[ "$3" == true ]] && echo ', uncommitted changes')"; }

# A release is up to date when it is the same commit with no local edits.
# --from always installs, because a local archive is installed on purpose.
if [[ -z "$rki_from" ]] && ! $rki_force && ! $rki_preview \
   && [[ "$rki_cur_commit" == "$rki_new_commit" && "$rki_cur_dirty" != "true" ]]; then
  rk_say "${rki_green}$RK_DISPLAY_NAME is up to date: $(rki_describe "$rki_cur_version" "$rki_cur_commit" "$rki_cur_dirty")${rki_nc}"
  rki_installed=true
  exit 0
fi

rk_say "${rki_bold}$([[ "$rki_cur_version" == "not installed" ]] && echo Installing || echo Updating) $RK_DISPLAY_NAME${rki_nc}"
rk_step "From:      $rki_source"
rk_step "Installed: $(rki_describe "$rki_cur_version" "$rki_cur_commit" "$rki_cur_dirty")"
rk_step "New:       $(rki_describe "$rki_new_version" "$rki_new_commit" "$rki_new_dirty")"
# Several binaries in one line, as they differ only in their last word.
if (( ${#rki_binaries[@]} > 1 )); then
  rk_step "Binaries:  ${#rki_binaries[@]} in $RK_BIN_DIR (linked into $RK_LOCAL_BIN)"
else
  rk_step "Binary:    $RK_BIN_DIR/$rki_main (linked into $RK_LOCAL_BIN)"
fi
for rki_h in ${rki_helpers[@]+"${rki_helpers[@]}"}; do
  rk_step "Helper:    $RK_BIN_DIR/$rki_h (not linked)"
done
for rki_h in ${rki_dropped[@]+"${rki_dropped[@]}"}; do
  rk_step "Helper:    no $rki_h: this release came before it, and any installed copy is removed"
done
for rki_a in ${rki_bundles[@]+"${rki_bundles[@]}"}; do
  rk_step "App:       $RK_APPS_DIR/$rki_a"
done
# macOS tells a program's background items apart by its signature, and
# announces one whose signature it hasn't seen.
rki_signer_of() { codesign -dv --verbose=2 "$1" 2>&1 | sed -n 's/^Authority=//p' | head -1; }
rki_signer="$(rki_signer_of "$rki_pkg/bin/$rki_main")"
# Each artifact's signer, named with it, when they aren't all one.
rki_signers=()
rki_signed_by=()
for rki_code in "${rki_binaries[@]/#/bin/}" ${rki_helpers[@]+"${rki_helpers[@]/#/bin/}"} ${rki_bundles[@]+"${rki_bundles[@]}"}; do
  rki_s="$(rki_signer_of "$rki_pkg/$rki_code")"
  rki_s="${rki_s:-ad-hoc}"
  rki_i=0
  while (( rki_i < ${#rki_signers[@]} )) && [[ "${rki_signers[$rki_i]}" != "$rki_s" ]]; do rki_i=$((rki_i + 1)); done
  if (( rki_i == ${#rki_signers[@]} )); then rki_signers+=("$rki_s"); rki_signed_by+=("$rki_code")
  else rki_signed_by[rki_i]+=", $rki_code"; fi
done
if (( ${#rki_signers[@]} > 1 )); then
  rki_signer=""
  for rki_i in "${!rki_signers[@]}"; do
    rki_signer+="${rki_signer:+; }${rki_signers[$rki_i]} (${rki_signed_by[$rki_i]})"
  done
elif [[ -z "$rki_signer" ]]; then
  rki_signer="ad-hoc (macOS will announce its background items as new)"
fi
[[ -z "${RK_RELEASE_SHA1:-}" ]] || rki_signer+=", the pinned certificate"
rk_step "Signed by: $rki_signer"

if $rki_preview; then
  rk_say ""
  if [[ -n "${RK_INSTALL_RERUN:-}" && "$RK_INSTALL_RERUN" != *[[:cntrl:]]* ]]; then
    rk_say "Preview only: nothing was changed. Run $RK_INSTALL_RERUN to install."
  else
    rk_say "Preview only: nothing was changed. Run without --preview to install."
  fi
  exit 0
fi
rk_say ""

# --- Install -----------------------------------------------------------------

mkdir -p "$RK_BIN_DIR" "$RK_LOCAL_BIN"
# A new file moved over the old one, rather than copied onto it, so a running
# copy keeps its pages and macOS sees a fresh signature.
for rki_b in "${rki_binaries[@]}"; do
  install -m 755 "$rki_pkg/bin/$rki_b" "$RK_BIN_DIR/.$rki_b.new"
  mv -f "$RK_BIN_DIR/.$rki_b.new" "$RK_BIN_DIR/$rki_b"
  ln -sfn "$RK_BIN_DIR/$rki_b" "$RK_LOCAL_BIN/$rki_b"
  (( ${#rki_binaries[@]} > 1 )) || rk_step "Installed $rki_b"
done
(( ${#rki_binaries[@]} == 1 )) || rk_step "Installed ${#rki_binaries[@]} binaries"
# A helper is run by the app's own commands alone, so it stays off PATH: a link
# an older install made to it goes.
for rki_h in ${rki_helpers[@]+"${rki_helpers[@]}"}; do
  install -m 755 "$rki_pkg/bin/$rki_h" "$RK_BIN_DIR/.$rki_h.new"
  mv -f "$RK_BIN_DIR/.$rki_h.new" "$RK_BIN_DIR/$rki_h"
  if [[ -L "$RK_LOCAL_BIN/$rki_h" && "$(readlink "$RK_LOCAL_BIN/$rki_h")" == "$RK_BIN_DIR/$rki_h" ]]; then
    rm -f "${RK_LOCAL_BIN:?}/${rki_h:?}"
  fi
  rk_step "Installed $rki_h"
done
for rki_h in ${rki_dropped[@]+"${rki_dropped[@]}"}; do
  if [[ -L "$RK_LOCAL_BIN/$rki_h" && "$(readlink "$RK_LOCAL_BIN/$rki_h")" == "$RK_BIN_DIR/$rki_h" ]]; then
    rm -f "${RK_LOCAL_BIN:?}/${rki_h:?}"
  fi
  if [[ -e "$RK_BIN_DIR/$rki_h" || -L "$RK_BIN_DIR/$rki_h" ]]; then
    rm -f "${RK_BIN_DIR:?}/${rki_h:?}"
    rk_step "Removed $rki_h, which this release came before"
  fi
done
# A bundle an older copy of which is running, for the closing lines: one
# whose executable a process runs from its Contents/MacOS.
rki_running=()
for rki_a in ${rki_bundles[@]+"${rki_bundles[@]}"}; do
  if [[ -d "$RK_APPS_DIR/$rki_a" ]] && ps -axo command= 2>/dev/null \
       | awk -v p="$RK_APPS_DIR/$rki_a/Contents/MacOS/" 'index($0, p) == 1 { found = 1 } END { exit !found }'; then
    rki_running+=("$rki_a")
  fi
done
# A bundle is a folder: the new one is renamed into place, and the old one
# moved aside first, so a running copy keeps running from it.
if (( ${#rki_bundles[@]} > 0 )); then mkdir -p "$RK_APPS_DIR"; fi
for rki_a in ${rki_bundles[@]+"${rki_bundles[@]}"}; do
  rki_dest="$RK_APPS_DIR/$rki_a"
  rm -rf "${rki_dest:?}.new" "${rki_dest:?}.old"
  ditto "$rki_pkg/$rki_a" "$rki_dest.new"
  if [[ -L "$rki_dest" ]]; then
    rm -f "${rki_dest:?}"
  elif [[ -e "$rki_dest" ]]; then
    mv "$rki_dest" "$rki_dest.old"
  fi
  mv "$rki_dest.new" "$rki_dest"
  rm -rf "${rki_dest:?}.old"
  rk_step "Installed $rki_a"
done
# Each path renamed into place as a bundle is, never writable by group or
# others, nor the app's own folders holding it, up to RK_ROOT_DIR: a file
# another app sources is refused when they may write it or a folder above it.
# HOME, a folder holding ~/.local/bin and one not this user's are left as
# they are: the loader names them. An archive without one leaves the
# installed copy as it is.
for rki_p in ${rki_paths[@]+"${rki_paths[@]}"}; do
  [[ -e "$rki_pkg/$rki_p" ]] || continue
  rki_dest="$RK_ROOT_DIR/$rki_p"
  mkdir -p "$(dirname "$rki_dest")"
  rki_up="$(dirname "$rki_dest")"
  while [[ "$rki_up" == "$RK_ROOT_DIR" || "$rki_up" == "$RK_ROOT_DIR"/* ]]; do
    if [[ -O "$rki_up" && "$rki_up" != "$HOME" && "$RK_LOCAL_BIN" != "$rki_up"/* ]]; then
      chmod go-w "$rki_up"
    fi
    rki_up="$(dirname "$rki_up")"
  done
  rm -rf "${rki_dest:?}.new" "${rki_dest:?}.old"
  ditto "$rki_pkg/$rki_p" "$rki_dest.new"
  chmod -R go-w "$rki_dest.new"
  if [[ -d "$rki_dest" && ! -L "$rki_dest" ]]; then mv "$rki_dest" "$rki_dest.old"; fi
  mv -f "$rki_dest.new" "$rki_dest"
  rm -rf "${rki_dest:?}.old"
  rk_step "Installed $rki_p"
done
if [[ "${RK_LAUNCH_SERVICES:-false}" == true ]] && $RK_REGISTER && (( ${#rki_bundles[@]} > 0 )); then
  # Not on PATH but in a test's sandbox, whose fake stands in for it.
  rki_lsregister="$(command -v lsregister || true)"
  rki_lsregister="${rki_lsregister:-/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister}"
  for rki_a in "${rki_bundles[@]}"; do
    "$rki_lsregister" -f "$RK_APPS_DIR/$rki_a" </dev/null >/dev/null 2>&1 \
      || rk_step "Launch Services didn't take $RK_APPS_DIR/$rki_a; it registers it when it opens"
    # Copies left in an Xcode build folder share the bundle's identifier, and
    # Spotlight and open -a can pick whichever Launch Services prefers.
    while IFS= read -r rki_stale; do
      "$rki_lsregister" -u "$rki_stale" </dev/null >/dev/null 2>&1 || true
      rk_step "Unregistered $rki_stale"
    done < <("$rki_lsregister" -dump </dev/null 2>/dev/null \
               | sed -n "s/^path: *\(.*\/Build\/Products\/[^/]*\/$(sed 's/[][\.*^$/]/\\&/g' <<<"$rki_a")\) (0x[0-9a-f]*)\$/\1/p" \
               | sort -u)
  done
fi

# The app's last step before the record, in a subshell under set -e, never in
# a ||, so a failing command ends the hook there and fails the install.
if declare -F rk_before_record >/dev/null; then
  set +e
  (set -e; rk_before_record)
  rki_status=$?
  set -e
  if (( rki_status != 0 )); then
    rk_die "the install's last step failed (above), so it wasn't recorded; run the install again, with --force if it says it's up to date."
  fi
fi

# Last, so the record never names a half-installed build.
cp "$rki_pkg/manifest.json" "$rki_record"
rki_installed=true

# --- Next steps --------------------------------------------------------------

rk_say ""
rk_say "${rki_green}$RK_DISPLAY_NAME $(rki_describe "$rki_new_version" "$rki_new_commit" "$rki_new_dirty") is installed.${rki_nc}"
case ":$PATH:" in
  *":$RK_LOCAL_BIN:"*) ;;
  *) rk_say "Add $RK_LOCAL_BIN to your PATH to use the $rki_main command." ;;
esac
# In a subshell under set -e, never in a ||, so a failing command ends the
# hook there; its status is then ignored.
if declare -F rk_after_install >/dev/null; then
  set +e
  (set -e; rk_after_install)
  set -e
fi

# The last lines, the same in every app: each bundle an older copy of which
# was running is restarted when the user is ready; otherwise the app is
# opened with RK_OPEN_COMMAND, or each bundle with open and its path. A bundle
# is the app's name when it is the only one, else its own.
# Usage: rki_shown_path PATH: PATH to type, ~ for HOME, quoted when it must be.
rki_shown_path() {
  local p="$1" lead=""
  # shellcheck disable=SC2088 # the ~ the user types, not one to expand
  if [[ "$p" == "$HOME"/* ]]; then lead="~/"; p="${p#"$HOME"/}"; fi
  if [[ "$p" =~ ^[A-Za-z0-9._/+-]+$ ]]; then printf '%s%s' "$lead" "$p"; return 0; fi
  local q="'\\''"
  printf "%s'%s'" "$lead" "${p//\'/$q}"
}
# A privacy grant a bundle holds is tied to the signature it was given for:
# once that changes, macOS stops matching it without a word, and its privacy
# service, tccd, logs each failed match, in a log read without any prompt. One
# line for each grant stale in the last half hour, saying where to renew it;
# the grant itself is never touched. Nothing under --no-register, a sandbox's.
if [[ -n "${RK_PRIVACY_GRANTS:-}" ]] && $RK_REGISTER; then
  for rki_a in ${rki_bundles[@]+"${rki_bundles[@]}"}; do
    rki_id="$(plutil -extract CFBundleIdentifier raw -o - "$RK_APPS_DIR/$rki_a/Contents/Info.plist" </dev/null 2>/dev/null)" \
      || rki_id=""
    [[ "$rki_id" =~ ^[A-Za-z0-9.-]+$ ]] || continue
    rki_name="$RK_DISPLAY_NAME"
    (( ${#rki_bundles[@]} == 1 )) || rki_name="${rki_a%.app}"
    for rki_g in $RK_PRIVACY_GRANTS; do
      case "$rki_g" in
        full-disk-access) rki_service=kTCCServiceSystemPolicyAllFiles rki_pane="Full Disk Access" ;;
      esac
      rki_failed="Failed to match existing code requirement for subject $rki_id and service $rki_service"
      rki_log="$("${RK_PRIVACY_LOG:-/usr/bin/log}" show --last 30m --style compact \
        --predicate "process == \"tccd\" AND eventMessage CONTAINS \"$rki_failed\"" </dev/null 2>/dev/null)" || continue
      [[ "$rki_log" == *"$rki_failed"* ]] || continue
      rk_say "$rki_pane for $rki_name is stale: macOS no longer matches it to $rki_name's signature. Renew it in System Settings › Privacy & Security › $rki_pane: remove $rki_name, add $(rki_shown_path "$RK_APPS_DIR/$rki_a") back, and switch it on."
    done
  done
fi
rki_opened=false
for rki_a in ${rki_bundles[@]+"${rki_bundles[@]}"}; do
  rki_name="$RK_DISPLAY_NAME"
  (( ${#rki_bundles[@]} == 1 )) || rki_name="${rki_a%.app}"
  rki_was_running=false
  for rki_r in ${rki_running[@]+"${rki_running[@]}"}; do [[ "$rki_r" != "$rki_a" ]] || rki_was_running=true; done
  if $rki_was_running; then
    rk_say "Restart $rki_name when you're ready to use the new version."
  elif [[ -n "${RK_OPEN_COMMAND:-}" ]]; then
    $rki_opened || rk_say "Open $RK_DISPLAY_NAME with: $RK_OPEN_COMMAND"
    rki_opened=true
  else
    rk_say "Open $rki_name with: open $(rki_shown_path "$RK_APPS_DIR/$rki_a")"
  fi
done
exit 0
}
