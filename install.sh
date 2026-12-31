#!/usr/bin/env bash
# Assembled from install.app.sh and ReleaseKit v0.11.0's install-core.sh
# (vendor/ReleaseKit/scripts). Edit install.app.sh, then run
# vendor/ReleaseKit/bin/assemble; vendor/ReleaseKit/bin/check refuses any
# other edit.
{
rki_fetch=curl   # releasekit.conf's fetch
RK_RELEASE_SHA1=71C7DBBBF17C1A4AE4D2973A4864334691DB172A   # the SHA-1 of install.app.sh's RK_CERTIFICATE, certificates/release.der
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
# shellcheck disable=SC2154,SC2034,SC2153 # the app's settings, and what its hook reads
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
#                  nothing is installed (default: unset, the pin the archive's
#                  manifest records, certificate_sha1, when it records one)
#   RK_IDENTITY    with RK_RELEASE_SHA1, the name each must be signed by too
#   RK_CERTIFICATE the pinned certificate, a DER file under the app's root, in
#                  place of RK_RELEASE_SHA1: bin/assemble writes its SHA-1 in
#                  as RK_RELEASE_SHA1, and the installer never reads the file
#   RK_INSTALLED_PATHS  paths in the archive folder, as RK_STAGED_PATHS staged
#                  them, installed at the same path under RK_ROOT_DIR, never
#                  writable by group or others (default: none)
#   RK_RETIRED_PATHS  paths under RK_ROOT_DIR an older install left and this
#                  one no longer installs (a script under lib/, a binary of
#                  bin/ the app dropped): each removed before rk_before_record,
#                  a link as a link, never reached through a linked folder,
#                  and never a path this installer installs (default: none)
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
#   RK_LAUNCH_AGENT  the label of the launch agent that runs the app's bundle,
#                  or the binary RK_LAUNCH_AGENT_BINARY names: a copy still
#                  running the build from before the install is restarted
#                  through it (launchctl kickstart -k), unless --no-register,
#                  and said restarted once its old processes have ended
#                  (default: none, and the closing line says to restart it now)
#   RK_LAUNCH_AGENT_BINARY  the binary of RK_BINARIES or RK_HELPERS the launch
#                  agent runs, in place of a bundle: a copy launchd started
#                  still running it from before the install is restarted, or
#                  said to need it, as a bundle's is (default: none, the
#                  agent runs the bundle)
#   RK_RESTART_COMMAND  what restarts the app, for a closing "Restart APP
#                  with: …" line after one saying it must be restarted now
#                  (default: none, and no such line)
#   RK_EXTRA_LAUNCH_AGENTS  other launch agents, each running a binary of
#                  RK_BINARIES or RK_HELPERS no other agent runs: a bash array,
#                  an element each, BINARY|LABEL|NAME|COMMAND. A copy launchd
#                  started still running BINARY from before the install is
#                  restarted through LABEL, or said to need it, as the app's
#                  is, by NAME, then "Restart NAME with: COMMAND" when one is
#                  given (default: none)
#   RK_ROOT_VAR    the name of the variable the app's own commands read its
#                  root from (A_TOOL_ROOT, say): set to anything but
#                  RK_ROOT_DIR (a trailing / aside), as a test sandboxing the
#                  root sets it, the install is refused (default: none)
#
# bin/assemble writes rki_fetch first, from the app's fetch setting: gh (a
# release fetched through gh) or curl (a public repository's release, through
# curl).
#
# and may define three hooks, each run in a subshell under set -e, reading
# RK_REGISTER (false under --no-register, the sandbox flag), RK_FIRST_INSTALL
# (true when nothing of the app's was there before) and RK_PREVIOUS_VERSION
# (the record's version, or empty), and printing with rk_say and rk_step:
#
#   rk_before_record  once everything is in place, before the record is
#                     written: a failure fails the install, and nothing new
#                     is recorded
#   rk_after_install  once the record is written: its status is ignored, so
#                     it never fails an install that is done
#   rk_next_step      last of all, after the kit's closing lines (restarted,
#                     restart now, open with): the app's own last line, what
#                     to do next, reading RK_RESTART_NEEDED too (true once a
#                     closing line said the app, or another of its launch
#                     agents, must be restarted now); its status is ignored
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
#   RK_SANDBOX        set by every spec and test harness, test/installer
#                     among them: the install is refused unless HOME is a
#                     sandbox, never this account's own home
#   RK_REAL_HOME      stands in for this account's own home, for
#                     ReleaseKit's own tests alone
#
# and sets for its hooks alone RK_INSTALL_OWNS_PRIVACY=true: a doctor a hook
# runs leaves the privacy grants to this install, which checks them after.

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
# A retired path lies under RK_ROOT_DIR, and is never one this installer
# installs: bin/ itself, a binary's or a helper's place, the record, or an
# installed path, inside one or holding one.
read -r -a rki_retired <<<"${RK_RETIRED_PATHS:-}"
for rki_p in ${rki_retired[@]+"${rki_retired[@]}"}; do
  rki_ok=true
  [[ "$rki_p" != /* && "/$rki_p/" != *//* && "/$rki_p/" != */../* && "/$rki_p/" != */./* \
     && "$rki_p" != bin && "$rki_p" != installed-manifest.json ]] || rki_ok=false
  for rki_b in "${rki_binaries[@]}" ${rki_helpers[@]+"${rki_helpers[@]}"}; do
    [[ "$rki_p" != "bin/$rki_b" ]] || rki_ok=false
  done
  for rki_i in ${rki_paths[@]+"${rki_paths[@]}"}; do
    [[ "$rki_p" != "$rki_i" && "$rki_p" != "$rki_i"/* && "$rki_i" != "$rki_p"/* ]] || rki_ok=false
  done
  $rki_ok || rk_die "RK_RETIRED_PATHS takes paths under RK_ROOT_DIR that this installer doesn't install (bin/ itself, a binary's or helper's, the record or an installed path), not $rki_p"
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
[[ -z "${RK_LAUNCH_AGENT:-}" || "$RK_LAUNCH_AGENT" =~ ^[A-Za-z0-9._-]+$ ]] \
  || rk_die "RK_LAUNCH_AGENT takes a launch agent's label, not $RK_LAUNCH_AGENT"
if [[ -n "${RK_LAUNCH_AGENT_BINARY:-}" ]]; then
  [[ -n "${RK_LAUNCH_AGENT:-}" ]] \
    || rk_die "RK_LAUNCH_AGENT_BINARY names the binary RK_LAUNCH_AGENT's launch agent runs; set RK_LAUNCH_AGENT too"
  [[ "$RK_LAUNCH_AGENT_BINARY" =~ ^[A-Za-z0-9._+-]+$ \
     && " $RK_BINARIES ${RK_HELPERS:-} " == *" $RK_LAUNCH_AGENT_BINARY "* ]] \
    || rk_die "RK_LAUNCH_AGENT_BINARY takes a binary RK_BINARIES or RK_HELPERS names, not $RK_LAUNCH_AGENT_BINARY"
fi
rki_agent_binaries=" ${RK_LAUNCH_AGENT_BINARY:-} "
for rki_x in ${RK_EXTRA_LAUNCH_AGENTS[@]+"${RK_EXTRA_LAUNCH_AGENTS[@]}"}; do
  IFS='|' read -r rki_xb rki_xl rki_xn rki_xc <<<"$rki_x"
  [[ "$rki_x" != *[[:cntrl:]]* && "$rki_xb" =~ ^[A-Za-z0-9._+-]+$ && " $RK_BINARIES ${RK_HELPERS:-} " == *" $rki_xb "* \
     && "$rki_agent_binaries" != *" $rki_xb "* && "$rki_xl" =~ ^[A-Za-z0-9._-]+$ && -n "$rki_xn" ]] \
    || rk_die "RK_EXTRA_LAUNCH_AGENTS takes BINARY|LABEL|NAME|COMMAND for each launch agent: a binary RK_BINARIES or RK_HELPERS names that no other agent runs, the agent's label, its name in messages and what restarts it (or nothing), not $rki_x"
  rki_agent_binaries+="$rki_xb "
done

# --- A test's install, never into this account's own home ---------------------

# A spec or harness runs the installer with RK_SANDBOX set, or with the app's
# root variable (the one RK_ROOT_VAR names) pointed away from RK_ROOT_DIR: an
# install then belongs in a sandboxed HOME alone, never this account's own,
# where it would replace the live app with whatever the test built. This
# account's home comes from the password database through bash's ~name for
# the name id -un gives, never from HOME; only a name of these characters is
# expanded, so eval runs nothing else. RK_REAL_HOME stands in for it in
# ReleaseKit's own tests alone.
rki_real_home="${RK_REAL_HOME:-}"
if [[ -z "$rki_real_home" ]]; then
  rki_user="$(id -un 2>/dev/null)" || rki_user=""
  case "$rki_user" in
    '' | -* | *[!A-Za-z0-9._-]*) ;;
    *[!0-9]*) eval "rki_real_home=~$rki_user" ;;
  esac
fi
rki_sandboxed=false
if [[ "$rki_real_home" == /* && -d "$rki_real_home" && -d "$HOME" ]] \
   && [[ "$(cd -P "$HOME" && pwd -P)" != "$(cd -P "$rki_real_home" && pwd -P)" ]]; then
  rki_sandboxed=true
fi
if [[ -n "${RK_SANDBOX:-}" ]] && ! $rki_sandboxed; then
  rk_die "RK_SANDBOX is set, so this is a test's install, but HOME ($HOME) is this account's own home, or it can't tell; nothing was installed. A test installs only into a sandboxed HOME."
fi
# PATH without its trailing slashes, / itself kept, so /x/ is /x.
# Usage: rki_unslashed PATH
rki_unslashed() {
  local rki_p="$1"
  while [[ "$rki_p" == ?*/ ]]; do rki_p="${rki_p%/}"; done
  printf '%s' "$rki_p"
}
if [[ -n "${RK_ROOT_VAR:-}" ]]; then
  [[ "$RK_ROOT_VAR" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || rk_die "RK_ROOT_VAR takes the name of the app's root variable, not $RK_ROOT_VAR"
  rki_root_set="${!RK_ROOT_VAR:-}"
  if [[ -n "$rki_root_set" && "$(rki_unslashed "$rki_root_set")" != "$(rki_unslashed "$RK_ROOT_DIR")" ]]; then
    rk_die "$RK_ROOT_VAR is set to $rki_root_set, not $RK_ROOT_DIR, where this installer installs $RK_DISPLAY_NAME, as a test that sandboxes the app's root and not HOME sets it; nothing was installed. A test's install sets RK_SANDBOX and a sandboxed HOME, with $RK_ROOT_VAR unset or $RK_ROOT_DIR; anything else, unset $RK_ROOT_VAR."
  fi
fi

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
# Every binary and helper the installer names must be in the archive, a
# release from before the app shipped a helper included.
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
# to its signature. The pin is this installer's, else the one the archive's
# manifest records (bin/package writes it when it signs with the release
# identity), which the install record keeps: an install is held to it here,
# as the doctor holds one later, so no app runs its doctor after an install.
rki_recorded_pin="$(rki_manifest_field certificate_sha1 "$rki_pkg/manifest.json")"
if [[ -n "${RK_RELEASE_SHA1:-}" && -n "$rki_recorded_pin" && "$rki_recorded_pin" != "$RK_RELEASE_SHA1" ]]; then
  rk_die "$RK_ASSET's manifest records the certificate $rki_recorded_pin, not the pinned $RK_RELEASE_SHA1; nothing was installed"
fi
rki_pin="${RK_RELEASE_SHA1:-$rki_recorded_pin}"
rki_pin_said="the pinned $rki_pin"
[[ -n "${RK_RELEASE_SHA1:-}" ]] || rki_pin_said="the one its manifest records, $rki_pin"
if [[ -n "$rki_pin" ]]; then
  rki_n=0
  rki_signed=("${rki_binaries[@]/#/bin/}")
  for rki_h in ${rki_helpers[@]+"${rki_helpers[@]}"}; do rki_signed+=("bin/$rki_h"); done
  for rki_code in "${rki_signed[@]}" ${rki_bundles[@]+"${rki_bundles[@]}"}; do
    rki_n=$((rki_n + 1))
    rki_deep=()
    [[ "$rki_code" == bin/* ]] || rki_deep=(--deep)
    codesign --verify ${rki_deep[@]+"${rki_deep[@]}"} --strict "$rki_pkg/$rki_code" </dev/null >/dev/null 2>&1 \
      || rk_die "$rki_code in $RK_ASSET does not verify; nothing was installed"
    if [[ -n "${RK_IDENTITY:-}" && -n "${RK_RELEASE_SHA1:-}" ]]; then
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
    [[ "$rki_sha1" == "$rki_pin" ]] \
      || rk_die "$rki_code in $RK_ASSET is signed by a certificate whose SHA-1 is $rki_sha1, not $rki_pin_said; nothing was installed"
  done
fi

rki_new_version="$(rki_manifest_field version "$rki_pkg/manifest.json")"
rki_new_commit="$(rki_manifest_field commit "$rki_pkg/manifest.json")"
rki_new_dirty="$(rki_manifest_field dirty "$rki_pkg/manifest.json")"
# Whether FILE is an install record, as the doctor judges one (Doctor.swift):
# JSON with a version and a commit, both text. plutil takes looser JSON and
# property lists too, so nothing outside the strings may be what JSON hasn't.
# Usage: rki_is_record FILE
rki_is_record() {
  local rki_f
  for rki_f in version commit; do
    plutil -extract "$rki_f" raw -expect string -o - -- "$1" </dev/null >/dev/null 2>&1 || return 1
  done
  [[ -z "$(LC_ALL=C sed -E 's/"([^"\[:cntrl:]]|\\["\/bfnrtu])*"//g; s/true|false|null//g' "$1" \
             | LC_ALL=C tr -d '][{}:,0-9.eE+ \t\r\n-')" ]]
}
# Says how what is in the record's place isn't a record; nothing when it is one
# or nothing is there. Judged only where the archive's own manifest, which an
# install puts there, passes, so no repair is ever repeated.
rki_record_damage() {
  if [[ -L "$rki_record" && ! -e "$rki_record" ]]; then printf '%s (missing)' "$rki_record"
  elif [[ ! -e "$rki_record" ]]; then return 0
  elif [[ ! -f "$rki_record" ]]; then printf '%s (something else is there)' "$rki_record"
  elif [[ ! -r "$rki_record" ]]; then printf "%s (can't be read)" "$rki_record"
  elif rki_is_record "$rki_pkg/manifest.json" && ! rki_is_record "$rki_record"; then printf '%s (damaged)' "$rki_record"
  fi
}
# A field of the record, however it is laid out, or as far as a damaged one
# still shows it. Usage: rki_record_field NAME
rki_record_field() {
  local rki_v
  rki_v="$(plutil -extract "$1" raw -o - -- "$rki_record" </dev/null 2>/dev/null)" \
    || rki_v="$(LC_ALL=C rki_manifest_field "$1" "$rki_record" 2>/dev/null)" || rki_v=""
  printf '%s' "$rki_v"
}
rki_damage="$(rki_record_damage)"
if [[ -f "$rki_record" ]]; then
  rki_cur_version="$(rki_record_field version)"
  rki_cur_commit="$(rki_record_field commit)"
  rki_cur_dirty="$(rki_record_field dirty)"
elif [[ -n "$rki_damage" ]]; then
  rki_cur_version=""; rki_cur_commit=""; rki_cur_dirty=""
elif [[ -f "$RK_BIN_DIR/$rki_main" && -x "$RK_BIN_DIR/$rki_main" ]]; then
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

# Usage: rki_unusable PATH [-d]: whether PATH, links followed, isn't a file (with
# -d, a folder) that can be run, saying how. A folder passes -x, so -x alone won't do.
rki_unusable() {
  if test "${2:--f}" "$1" && [[ -x "$1" ]]; then return 1; fi
  if test "${2:--f}" "$1"; then printf "%s (can't be run)" "$1"
  elif [[ -e "$1" ]]; then printf '%s (something else is there)' "$1"
  else printf '%s (missing)' "$1"; fi
}
# Says the first file missing or not runnable of just what installing this
# archive puts in place, so an install mends it and the next run is up to date.
rki_needs_repair() {
  local rki_b rki_a rki_p rki_f rki_to
  for rki_b in "${rki_binaries[@]}" ${rki_helpers[@]+"${rki_helpers[@]}"}; do
    rki_to="$RK_BIN_DIR/$rki_b"
    # A program looks for its helper, and the helper for the record, beside
    # what a link reaches, so a link here breaks the app's update.
    if [[ -L "$rki_to" && -e "$rki_to" ]]; then printf '%s (something else is there)' "$rki_to"; return 0; fi
    if rki_unusable "$rki_to"; then return 0; fi
  done
  # A link of the person's own to something that runs is left as it is.
  for rki_b in "${rki_binaries[@]}"; do
    if rki_unusable "$RK_LOCAL_BIN/$rki_b"; then return 0; fi
  done
  for rki_a in ${rki_bundles[@]+"${rki_bundles[@]}"}; do
    if rki_unusable "$RK_APPS_DIR/$rki_a" -d; then return 0; fi
    rki_f="$rki_a/Contents/MacOS/$(plutil -extract CFBundleExecutable raw -o - "$rki_pkg/$rki_a/Contents/Info.plist" </dev/null 2>/dev/null || true)"
    if [[ -f "$rki_pkg/$rki_f" && -x "$rki_pkg/$rki_f" ]] && rki_unusable "$RK_APPS_DIR/$rki_f"; then return 0; fi
  done
  for rki_p in ${rki_paths[@]+"${rki_paths[@]}"}; do
    [[ -e "$rki_pkg/$rki_p" ]] || continue
    while IFS= read -r -d '' rki_f; do
      rki_to="$RK_ROOT_DIR/${rki_f#"$rki_pkg/"}"
      # One the archive holds as a link need only be there, and one not to be
      # run need only be a file.
      if [[ -L "$rki_f" ]]; then
        if [[ -e "$rki_to" || -L "$rki_to" ]]; then continue; fi
      elif [[ ! -x "$rki_f" && -f "$rki_to" ]]; then continue; fi
      if rki_unusable "$rki_to"; then return 0; fi
    done < <(find "$rki_pkg/$rki_p" ! -type d -print0)
  done
}

# A release is up to date when the record is one, naming the same commit with
# no local edits, and all it installs is in place and can be run.
# --from always installs, because a local archive is installed on purpose.
rki_repairs=""
if [[ -z "$rki_from" ]] && ! $rki_force; then rki_repairs="$rki_damage"; fi
if [[ -z "$rki_from" && -z "$rki_repairs" ]] && ! $rki_force \
   && [[ "$rki_cur_commit" == "$rki_new_commit" && "$rki_cur_dirty" != "true" ]]; then
  rki_repairs="$(rki_needs_repair)"
  if [[ -z "$rki_repairs" ]] && ! $rki_preview; then
    rk_say "${rki_green}$RK_DISPLAY_NAME is up to date: $(rki_describe "$rki_cur_version" "$rki_cur_commit" "$rki_cur_dirty")${rki_nc}"
    rki_installed=true
    exit 0
  fi
fi

# A folder where a file or a link goes may be the person's, and mv and ln would
# put the new one inside it, so it is refused before anything changes.
# Usage: rki_refuse_folder PATH NAME
rki_refuse_folder() {
  rk_die "$1 is a folder where $2 belongs. It may be yours, so it was left as it is and nothing was installed: move it away, then run the install again."
}
# Empty, or holding only what an older installer left in it, it is the app's
# own to replace; one find can't read isn't known to be.
# Usage: rki_refuse_held PATH NAME LEFT OTHER-LEFT
rki_refuse_held() {
  local rki_held
  if [[ ! -d "$1" || -L "$1" ]]; then return 0; fi
  rki_held="$(find "$1" -mindepth 1 ! \( ! -type d \( -name "$3" -o -name "$4" \) \) 2>&1 || true)"
  [[ -z "$rki_held" ]] || rki_refuse_folder "$1" "$2"
}
for rki_b in "${rki_binaries[@]}" ${rki_helpers[@]+"${rki_helpers[@]}"}; do
  rki_refuse_held "$RK_BIN_DIR/$rki_b" "$rki_b" "$rki_b" ".$rki_b.new"
done
rki_refuse_held "$rki_record" "the install record" manifest.json "${rki_record##*/}.new"
for rki_b in "${rki_binaries[@]}"; do
  rki_dest="$RK_LOCAL_BIN/$rki_b"
  [[ ! -d "$rki_dest" || -L "$rki_dest" ]] || rki_refuse_folder "$rki_dest" "$rki_b"
done

rk_say "${rki_bold}$([[ "$rki_cur_version" == "not installed" ]] && echo Installing || echo Updating) $RK_DISPLAY_NAME${rki_nc}"
rk_step "From:      $rki_source"
rk_step "Installed: $(rki_describe "${rki_cur_version:-unknown}" "$rki_cur_commit" "$rki_cur_dirty")"
rk_step "New:       $(rki_describe "$rki_new_version" "$rki_new_commit" "$rki_new_dirty")"
[[ -z "$rki_repairs" ]] || rk_step "Repairs:   $rki_repairs"
# Several binaries in one line, as they differ only in their last word.
if (( ${#rki_binaries[@]} > 1 )); then
  rk_step "Binaries:  ${#rki_binaries[@]} in $RK_BIN_DIR (linked into $RK_LOCAL_BIN)"
else
  rk_step "Binary:    $RK_BIN_DIR/$rki_main (linked into $RK_LOCAL_BIN)"
fi
for rki_h in ${rki_helpers[@]+"${rki_helpers[@]}"}; do
  rk_step "Helper:    $RK_BIN_DIR/$rki_h (not linked)"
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
if [[ -n "${RK_RELEASE_SHA1:-}" ]]; then rki_signer+=", the pinned certificate"
elif [[ -n "$rki_pin" ]]; then rki_signer+=", the certificate its manifest records"; fi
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
# Each binary a launch agent runs, as a copy launchd started (its parent pid
# 1) runs it from before the install: those pids, for the closing lines. A
# copy a person or a command started, this install's own caller among them,
# has another parent, and is never restarted or waited for.
# Usage: rki_launchd_pids BINARY
rki_launchd_pids() {
  ps -axo pid=,ppid=,command= 2>/dev/null \
    | awk -v p="$RK_BIN_DIR/$1" '{ pid = $1; ppid = $2; sub(/^ *[0-9]+ +[0-9]+ /, "") }
        ppid == 1 && ($0 == p || index($0, p " ") == 1) { printf "%s ", pid }' || true
}
rki_agent_pids=""
if [[ -n "${RK_LAUNCH_AGENT_BINARY:-}" ]]; then
  rki_agent_pids="$(rki_launchd_pids "$RK_LAUNCH_AGENT_BINARY")"
fi
rki_extra_pids=()
for rki_x in ${RK_EXTRA_LAUNCH_AGENTS[@]+"${RK_EXTRA_LAUNCH_AGENTS[@]}"}; do
  rki_extra_pids+=("$(rki_launchd_pids "${rki_x%%|*}")")
done
# Clears PATH of a folder, or of a link to one, which mv would move the new file
# into; rmdir takes only one empty but for what an older installer left.
# Usage: rki_make_way PATH LEFT OTHER-LEFT
rki_make_way() {
  local rki_to="${1:?}"
  if [[ ! -d "$rki_to" ]]; then return 0; fi
  if [[ -L "$rki_to" ]]; then rm -f "${rki_to:?}"; return 0; fi
  rm -f "${rki_to:?}/${2:?}" "${rki_to:?}/${3:?}"
  rmdir "${rki_to:?}"
}
# A new file moved over the old one, rather than copied onto it, so a running
# copy keeps its pages and macOS sees a fresh signature.
for rki_b in "${rki_binaries[@]}"; do
  rm -rf "${RK_BIN_DIR:?}/.${rki_b:?}.new"
  install -m 755 "$rki_pkg/bin/$rki_b" "$RK_BIN_DIR/.$rki_b.new"
  rki_make_way "$RK_BIN_DIR/$rki_b" "$rki_b" ".$rki_b.new"
  mv -f "$RK_BIN_DIR/.$rki_b.new" "$RK_BIN_DIR/$rki_b"
  ln -sfn "$RK_BIN_DIR/$rki_b" "$RK_LOCAL_BIN/$rki_b"
  (( ${#rki_binaries[@]} > 1 )) || rk_step "Installed $rki_b"
done
(( ${#rki_binaries[@]} == 1 )) || rk_step "Installed ${#rki_binaries[@]} binaries"
# A helper is run by the app's own commands alone, so it stays off PATH: a link
# an older install made to it goes.
for rki_h in ${rki_helpers[@]+"${rki_helpers[@]}"}; do
  rm -rf "${RK_BIN_DIR:?}/.${rki_h:?}.new"
  install -m 755 "$rki_pkg/bin/$rki_h" "$RK_BIN_DIR/.$rki_h.new"
  rki_make_way "$RK_BIN_DIR/$rki_h" "$rki_h" ".$rki_h.new"
  mv -f "$RK_BIN_DIR/.$rki_h.new" "$RK_BIN_DIR/$rki_h"
  if [[ -L "$RK_LOCAL_BIN/$rki_h" && "$(readlink "$RK_LOCAL_BIN/$rki_h")" == "$RK_BIN_DIR/$rki_h" ]]; then
    rm -f "${RK_LOCAL_BIN:?}/${rki_h:?}"
  fi
  rk_step "Installed $rki_h"
done
# A bundle a copy of which is running from before the install, for the
# closing lines: one whose executable a process runs from its Contents/MacOS,
# with those processes' pids, so the closing lines can tell whether they
# still run.
rki_running=()
rki_running_pids=()
for rki_a in ${rki_bundles[@]+"${rki_bundles[@]}"}; do
  [[ -d "$RK_APPS_DIR/$rki_a" ]] || continue
  rki_pids="$(ps -axo pid=,command= 2>/dev/null \
    | awk -v p="$RK_APPS_DIR/$rki_a/Contents/MacOS/" '{ pid = $1; sub(/^ *[0-9]+ /, "") } index($0, p) == 1 { printf "%s ", pid }' || true)"
  if [[ -n "$rki_pids" ]]; then
    rki_running+=("$rki_a")
    rki_running_pids+=("$rki_pids")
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
  # mv renames a file over a file, but never a folder over one, nor over a folder
  # or a link to one, which it moves into.
  if [[ -d "$rki_dest" || -d "$rki_dest.new" ]] && [[ -e "$rki_dest" || -L "$rki_dest" ]]; then
    mv "$rki_dest" "$rki_dest.old"
  fi
  mv -f "$rki_dest.new" "$rki_dest"
  rm -rf "${rki_dest:?}.old"
  rk_step "Installed $rki_p"
done
# Each path the app no longer installs, as an older install left it, removed,
# a link as a link and a folder whole, before the app's last step. Never
# through a folder below RK_ROOT_DIR that is a link, which would remove what
# lies outside it: such a path is left, and said so.
for rki_p in ${rki_retired[@]+"${rki_retired[@]}"}; do
  rki_dest="$RK_ROOT_DIR/$rki_p"
  [[ -e "$rki_dest" || -L "$rki_dest" ]] || continue
  rki_linked=false
  rki_up="$(dirname "$rki_dest")"
  while [[ "$rki_up" == "$RK_ROOT_DIR"/* ]]; do
    [[ ! -L "$rki_up" ]] || rki_linked=true
    rki_up="$(dirname "$rki_up")"
  done
  if $rki_linked; then
    rk_step "Left $rki_p, which $RK_DISPLAY_NAME no longer installs: a folder above it is a link"
    continue
  fi
  rm -rf "${rki_dest:?}"
  rk_step "Removed $rki_p, which $RK_DISPLAY_NAME no longer installs"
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
    # Any other copy Launch Services knows by the bundle's name, still on
    # disk, can open in its place: said, as the doctor would, and left alone.
    while IFS= read -r rki_other; do
      [[ "$rki_other" != "$RK_APPS_DIR/$rki_a" && -e "$rki_other" ]] || continue
      rk_step "Another $rki_a is registered at $rki_other and may open in its place; remove it, or run lsregister -u on it"
    done < <("$rki_lsregister" -dump </dev/null 2>/dev/null \
               | sed -n "s/^path: *\(.*\/$(sed 's/[][\.*^$/]/\\&/g' <<<"$rki_a")\) (0x[0-9a-f]*)\$/\1/p" \
               | grep -v -e '/Build/Products/' -e '/DerivedData/' | sort -u)
  done
fi

# The app's last step before the record, in a subshell under set -e, never in
# a ||, so a failing command ends the hook there and fails the install.
# While the hooks run, RK_INSTALL_OWNS_PRIVACY tells the app's doctor, if a
# hook runs it, that this install says any stale privacy grant itself, after
# them: the doctor leaves the grants to it, so the line is said once and the
# privacy log read once.
if declare -F rk_before_record >/dev/null; then
  set +e
  # shellcheck disable=SC2030 # the hook's alone, never the installer's own
  (set -e; export RK_INSTALL_OWNS_PRIVACY=true; rk_before_record)
  rki_status=$?
  set -e
  if (( rki_status != 0 )); then
    rk_die "the install's last step failed (above), so it wasn't recorded; run the install again, with --force if it says it's up to date."
  fi
fi

# When the install before this one was recorded, local time as digits to the
# second (the last millisecond of it), for the privacy check below; 0 without
# one.
rki_before=0
if [[ -f "$rki_record" ]]; then
  rki_before="$(date -r "$(stat -f %m "$rki_record")" +%Y%m%d%H%M%S 2>/dev/null)999" || rki_before=0
  [[ "$rki_before" =~ ^[0-9]{17}$ ]] || rki_before=0
fi
# Last, so the record never names a half-installed build, and by rename, so one
# cut short is never left as the record.
rm -rf "${rki_record:?}.new"
cp "$rki_pkg/manifest.json" "$rki_record.new"
rki_make_way "$rki_record" manifest.json "${rki_record##*/}.new"
mv -f "$rki_record.new" "$rki_record"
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
  # shellcheck disable=SC2030,SC2031 # the hook's alone, never the installer's own
  (set -e; export RK_INSTALL_OWNS_PRIVACY=true; rk_after_install)
  set -e
fi

# The last lines, the same in every app: each bundle a copy of which from
# before the install still runs is restarted, or said to need it now (below);
# otherwise the app is opened with RK_OPEN_COMMAND, or each bundle with open
# and its path. A bundle is the app's name when it is the only one, else its
# own.
# Usage: rki_shown_path PATH: PATH to type, one shell word: as it is, ~ for
# HOME, when it needs no quotes, else quoted whole, "$HOME/…", with what double
# quotes would read escaped, so it pastes as one piece.
rki_shown_path() {
  local p="$1" lead=""
  if [[ "$p" =~ ^[A-Za-z0-9._/+-]+$ ]]; then
    # shellcheck disable=SC2088 # the ~ the user types, not one to expand
    if [[ "$p" == "$HOME"/* ]]; then p="~/${p#"$HOME"/}"; fi
    printf '%s' "$p"
    return 0
  fi
  # shellcheck disable=SC2016 # the $HOME the user's shell expands
  if [[ "$p" == "$HOME"/* ]]; then lead='$HOME/'; p="${p#"$HOME"/}"; fi
  p="${p//\\/\\\\}"
  p="${p//\"/\\\"}"
  p="${p//\$/\\\$}"
  p="${p//\`/\\\`}"
  printf '"%s%s"' "$lead" "$p"
}
# Usage: rki_said_path PATH: PATH as a person reads it, ~ for HOME, unquoted,
# for a line about System Settings rather than a shell.
rki_said_path() {
  # shellcheck disable=SC2088 # the ~ the user reads, not one to expand
  if [[ "$1" == "$HOME"/* ]]; then printf '~/%s' "${1#"$HOME"/}"; else printf '%s' "$1"; fi
}
# A privacy grant a bundle holds is tied to the signature it was given for:
# once that changes, macOS stops matching it without a word, and its privacy
# service, tccd, logs each failed match, in a log read without any prompt. One
# line for each grant stale in the last half hour, saying where to renew it;
# the grant itself is never touched. The log is read once for every bundle and
# grant, whatever their number: each read costs seconds. Only a failure newer
# than the install before this one counts: an older one was about another
# signature. Nothing under --no-register, a sandbox's.
if [[ -n "${RK_PRIVACY_GRANTS:-}" ]] && $RK_REGISTER; then
  # Each bundle and grant to look for: its bundle, its pane and its failure.
  rki_asked=()
  rki_wanted=""
  for rki_a in ${rki_bundles[@]+"${rki_bundles[@]}"}; do
    rki_id="$(plutil -extract CFBundleIdentifier raw -o - "$RK_APPS_DIR/$rki_a/Contents/Info.plist" </dev/null 2>/dev/null)" \
      || rki_id=""
    [[ "$rki_id" =~ ^[A-Za-z0-9.-]+$ ]] || continue
    for rki_g in $RK_PRIVACY_GRANTS; do
      case "$rki_g" in
        full-disk-access) rki_service=kTCCServiceSystemPolicyAllFiles rki_pane="Full Disk Access" ;;
      esac
      rki_failed="Failed to match existing code requirement for subject $rki_id and service $rki_service"
      rki_asked+=("$rki_a"$'\t'"$rki_pane"$'\t'"$rki_failed")
      [[ $'\n'"$rki_wanted"$'\n' == *$'\n'"eventMessage CONTAINS \"$rki_failed\""$'\n'* ]] \
        || rki_wanted+="${rki_wanted:+$'\n'}eventMessage CONTAINS \"$rki_failed\""
    done
  done
  if (( ${#rki_asked[@]} > 0 )) \
     && rki_log="$("${RK_PRIVACY_LOG:-/usr/bin/log}" show --last 30m --style compact \
          --predicate "process == \"tccd\" AND (${rki_wanted//$'\n'/ OR })" </dev/null 2>/dev/null)"; then
    for rki_ask in "${rki_asked[@]}"; do
      IFS=$'\t' read -r rki_a rki_pane rki_failed <<<"$rki_ask"
      # Each line's time as digits (2026-12-15 10:00:00.000, local, as the
      # install's), compared as numbers: a line without one counts as newest.
      rki_last_failed=0
      while IFS= read -r rki_line; do
        [[ "$rki_line" == *"$rki_failed"* ]] || continue
        rki_at="${rki_line:0:23}"
        rki_at="${rki_at//[^0-9]/}"
        (( ${#rki_at} == 17 )) || rki_at=99999999999999999
        (( 10#$rki_at <= 10#$rki_last_failed )) || rki_last_failed="$rki_at"
      done <<<"$rki_log"
      (( 10#$rki_last_failed > 10#$rki_before )) || continue
      rki_name="$RK_DISPLAY_NAME"
      (( ${#rki_bundles[@]} == 1 )) || rki_name="${rki_a%.app}"
      rk_say "$rki_pane for $rki_name is stale: macOS no longer matches it to $rki_name's signature. Renew it in System Settings › Privacy & Security › $rki_pane: remove $rki_name, add $(rki_said_path "$RK_APPS_DIR/$rki_a") back, and switch it on."
    done
  fi
fi
# A copy still running the build from before the install, beside the command
# just installed, would call that command as it no longer is: it is restarted
# through the app's launch agent (RK_LAUNCH_AGENT) when the app has one and
# registration is allowed, and said restarted only once its old processes
# have ended. Otherwise, when launchctl fails, or when they still run after
# the wait (the agent runs something else, or the person opened the app
# themselves), the line says plainly that it must be restarted now, followed,
# when the app names one, by the command that restarts it (RK_RESTART_COMMAND).
# One whose old processes have all ended (a hook restarted it, or it quit) is
# opened as any other. A launch agent that runs a binary (RK_LAUNCH_AGENT_BINARY)
# is restarted the same way, after the bundles, and then each of the app's
# other launch agents (RK_EXTRA_LAUNCH_AGENTS), by its own name and command.
# Usage: rki_any_runs PIDS: whether any of PIDS still runs.
rki_any_runs() {
  local rki_p
  for rki_p in $1; do
    if kill -0 "$rki_p" 2>/dev/null; then return 0; fi
  done
  return 1
}
# Usage: rki_now: the clock's seconds, or nothing when it can't be read. Read
# with date, found on PATH at every call, never SECONDS, so a test's made-up
# clock moves it.
rki_now() {
  local rki_t
  rki_t="$(date +%s 2>/dev/null)" || rki_t=""
  if [[ "$rki_t" =~ ^[0-9]+$ ]]; then printf '%s' "$rki_t"; fi
}
# Usage: rki_ends_within SECONDS PIDS: 0 once none of PIDS runs, waiting up to
# SECONDS by the clock, never by a count of looks; 1 when one still does then,
# or at once when the clock can't be read.
rki_ends_within() {
  local rki_by rki_t
  rki_t="$(rki_now)"
  if [[ -z "$rki_t" ]]; then
    if rki_any_runs "$2"; then return 1; fi
    return 0
  fi
  rki_by=$(( rki_t + $1 ))
  while rki_any_runs "$2"; do
    rki_t="$(rki_now)"
    if [[ -z "$rki_t" ]] || (( rki_t >= rki_by )); then return 1; fi
    sleep 0.2
  done
  return 0
}
# Usage: rki_restart NAME PIDS AGENT: restarts NAME, whose old processes are
# PIDS, through the launch agent AGENT (none when empty), and says how it went;
# rki_mismatched is true once a line has said one must be restarted now, and
# rki_restart_needed stays so.
rki_mismatched=false
rki_restart_needed=false
rki_restart() {
  local rki_kicked=no
  if [[ -n "$3" ]] && $RK_REGISTER; then
    rki_kicked=failed
    if launchctl kickstart -k "gui/$(id -u)/$3" </dev/null >/dev/null 2>&1; then
      rki_kicked=kept
      if rki_ends_within 10 "$2"; then rki_kicked=yes; fi
    fi
  fi
  if [[ "$rki_kicked" != yes ]]; then rki_mismatched=true; rki_restart_needed=true; fi
  case "$rki_kicked" in
    yes) rk_say "Restarted $1, so it runs the version just installed." ;;
    failed) rk_say "$1 is still running the build from before this install, while its command is the one just installed, and launchctl couldn't restart it: restart $1 now, or the two stay mismatched." ;;
    *) rk_say "$1 is still running the build from before this install, while its command is the one just installed: restart $1 now, or the two stay mismatched." ;;
  esac
}
# The launch agent runs the bundle unless it runs a binary.
rki_bundle_agent="${RK_LAUNCH_AGENT:-}"
[[ -z "${RK_LAUNCH_AGENT_BINARY:-}" ]] || rki_bundle_agent=""
rki_opened=false
for rki_a in ${rki_bundles[@]+"${rki_bundles[@]}"}; do
  rki_name="$RK_DISPLAY_NAME"
  (( ${#rki_bundles[@]} == 1 )) || rki_name="${rki_a%.app}"
  rki_old_pids=""
  for rki_i in ${rki_running[@]+"${!rki_running[@]}"}; do
    [[ "${rki_running[$rki_i]}" != "$rki_a" ]] || rki_old_pids="${rki_running_pids[$rki_i]}"
  done
  if rki_any_runs "$rki_old_pids"; then
    rki_restart "$rki_name" "$rki_old_pids" "$rki_bundle_agent"
  elif [[ -n "${RK_OPEN_COMMAND:-}" ]]; then
    $rki_opened || rk_say "Open $RK_DISPLAY_NAME with: $RK_OPEN_COMMAND"
    rki_opened=true
  else
    rk_say "Open $rki_name with: open $(rki_shown_path "$RK_APPS_DIR/$rki_a")"
  fi
done
# The binary the launch agent runs, by the app's name: a copy of it whose old
# processes have all ended (a hook restarted it) says nothing, as there is
# nothing to open.
if rki_any_runs "$rki_agent_pids"; then
  rki_restart "$RK_DISPLAY_NAME" "$rki_agent_pids" "${RK_LAUNCH_AGENT:-}"
fi
if $rki_mismatched && [[ -n "${RK_RESTART_COMMAND:-}" ]]; then
  rk_say "Restart $RK_DISPLAY_NAME with: $RK_RESTART_COMMAND"
fi
rki_i=0
for rki_x in ${RK_EXTRA_LAUNCH_AGENTS[@]+"${RK_EXTRA_LAUNCH_AGENTS[@]}"}; do
  IFS='|' read -r rki_xb rki_xl rki_xn rki_xc <<<"$rki_x"
  rki_mismatched=false
  if rki_any_runs "${rki_extra_pids[$rki_i]}"; then rki_restart "$rki_xn" "${rki_extra_pids[$rki_i]}" "$rki_xl"; fi
  if $rki_mismatched && [[ -n "$rki_xc" ]]; then rk_say "Restart $rki_xn with: $rki_xc"; fi
  rki_i=$((rki_i + 1))
done
# The app's own next step, last of all, after the kit's closing lines, so it
# never reads before a line saying the app must be restarted now; it reads
# RK_RESTART_NEEDED (true once one has) to agree with them. In a subshell
# under set -e, never in a ||; its status is ignored, as the install is done.
if declare -F rk_next_step >/dev/null; then
  set +e
  # shellcheck disable=SC2031 # the hook's alone, never the installer's own
  (set -e; export RK_INSTALL_OWNS_PRIVACY=true RK_RESTART_NEEDED="$rki_restart_needed"; rk_next_step)
  set -e
fi
exit 0
}
