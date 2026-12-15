#!/usr/bin/env bash
# Installs or updates Galaxy: the CLI tools and Galaxy.app.
#
#   curl -fsSL https://raw.githubusercontent.com/kellyredding/galaxy/main/install.sh | bash
#
# `galaxy update` runs this same script. Options (after `bash -s --` when piped):
#
#   --version X.Y.Z   Install that release instead of the latest
#   --from ARCHIVE    Install a local archive written by bin/package
#   --preview         Show what would change, change nothing
#   --force           Reinstall even when already up to date
#   --no-register     Skip Launch Services registration (sandboxed tests)
#
# Never launches, quits or restarts Galaxy.

# One compound command, so bash reads all of it before running any: piped in,
# a truncated download or a command that reads stdin would otherwise cut the
# script short partway through an install.
{
set -euo pipefail

REPO="kellyredding/galaxy"
ASSET="galaxy-darwin.tar.gz"
# Releases from before Intel Macs and macOS 15 were supported publish only this.
OLD_ASSET="galaxy-darwin-arm64.tar.gz"
MIN_MACOS=15
IDENTITY="Galaxy Release Signing"
# Its certificate's SHA-1. This script runs on its own when downloaded, so it
# keeps a copy of bin/lib/signing-env.sh's GX_MAC_RELEASE_SHA1
# (scripts/test-signing checks the two match).
IDENTITY_SHA1="71C7DBBBF17C1A4AE4D2973A4864334691DB172A"
GALAXY_HOME="$HOME/.claude/galaxy"
BIN_DIR="$GALAXY_HOME/bin"
LOCAL_BIN="$HOME/.local/bin"
APP_DIR="$HOME/Applications"
APP="$APP_DIR/Galaxy.app"
INSTALLED_MANIFEST="$GALAXY_HOME/installed-manifest.json"
# Tools whose `install` subcommand sets up skills or hooks after a copy.
SETUP_TOOLS=(ledger artifacts diff files)
# Run only by `galaxy update`, which finds it beside itself, so never linked
# onto PATH (ReleaseKit's RULES.md, rule 12).
HELPERS=(releasekit-update)
LSREGISTER=/System/Library/Frameworks/CoreServices.framework/Versions/Current/Frameworks/LaunchServices.framework/Versions/Current/Support/lsregister

version=""
from=""
preview=false
force=false
register=true
while [[ $# -gt 0 ]]; do
  case "$1" in
    --version) version="${2:?--version needs X.Y.Z}"; version="${version#v}"; shift ;;
    --from) from="${2:?--from needs an archive path}"; shift ;;
    --preview|preview) preview=true ;;
    --force|force) force=true ;;
    --no-register) register=false ;;
    -h|--help|help) sed -n '2,14p' "$0" 2>/dev/null | sed 's/^# \{0,1\}//' \
                      || echo "See https://github.com/$REPO/blob/main/install.sh"; exit 0 ;;
    *) echo "install.sh: unknown option '$1'" >&2; exit 2 ;;
  esac
  shift
done

if [[ -t 1 ]]; then BOLD=$'\033[1m'; RED=$'\033[31m'; GREEN=$'\033[32m'; NC=$'\033[0m'
else BOLD=""; RED=""; GREEN=""; NC=""; fi
say() { printf '%s\n' "$*"; }
step() { printf '  %s\n' "$*"; }
die() { printf '%sinstall.sh: %s%s\n' "$RED" "$*" "$NC" >&2; exit 1; }

# --- This Mac ----------------------------------------------------------------

[[ "$(uname -s)" == "Darwin" ]] || die "Galaxy runs on macOS only."
machine="$(uname -m)"
[[ "$machine" == "arm64" || "$machine" == "x86_64" ]] \
  || die "Galaxy releases are built for Apple Silicon (arm64) or Intel (x86_64) only."
macos="$(sw_vers -productVersion)"
(( ${macos%%.*} >= MIN_MACOS )) || die "Galaxy needs macOS $MIN_MACOS or later; this machine runs $macos."

work="$(mktemp -d "${TMPDIR:-/tmp}/galaxy-install.XXXXXX")"
installed_ok=false
# shellcheck disable=SC2329 # run by the trap below
gx_cleanup() {
  if $installed_ok || $preview; then rm -rf "${work:?}"
  else printf 'Working files kept for inspection: %s\n' "$work" >&2; fi
}
trap gx_cleanup EXIT

# --- Fetch -------------------------------------------------------------------

if [[ -n "$from" ]]; then
  [[ -f "$from" ]] || die "no archive at $from"
  cp "$from" "$work/$ASSET"
  # Renamed to the fixed name, so an archive saved under another name still
  # checks against its own checksum file.
  if [[ -f "$from.sha256" ]]; then
    sed "s/[^ ]*$/$ASSET/" "$from.sha256" > "$work/$ASSET.sha256"
  fi
  source_label="$from"
else
  if [[ -n "$version" ]]; then
    base="https://github.com/$REPO/releases/download/v$version"
  else
    base="https://github.com/$REPO/releases/latest/download"
  fi
  # curl rather than a browser download: curl sets no quarantine flag, which
  # is what lets a self-signed Galaxy.app open without a Gatekeeper prompt.
  # Saved under $ASSET whatever its published name. Returns 1 when the release
  # has no such file (curl -f exits 22 on an HTTP error).
  gx_fetch() {
    local rc=0
    curl -fsSL "$base/$1" -o "$work/$ASSET" 2>/dev/null || rc=$?
    if (( rc == 22 )); then return 1; fi
    (( rc == 0 )) || die "could not download $base/$1 (curl exit $rc)"
    curl -fsSL "$base/$1.sha256" -o "$work/checksum" \
      || die "could not download the checksum for $1"
    sed "s/[^ ]*$/$ASSET/" "$work/checksum" > "$work/$ASSET.sha256"
  }
  if ! gx_fetch "$ASSET"; then
    # Also the latest release's state for the few minutes a release takes to
    # publish, since main, and so this script, is pushed first.
    if [[ "$machine" != "arm64" ]] || (( ${macos%%.*} < 26 )); then
      [[ -z "$version" ]] \
        || die "Galaxy $version predates Intel and macOS 15 support: it needs Apple Silicon and macOS 26 or later."
      die "the latest Galaxy release has no $ASSET yet. If one is being published, try again in a few minutes."
    fi
    gx_fetch "$OLD_ASSET" \
      || die "could not download $base/$ASSET${version:+ (is v$version a Galaxy release?)}"
  fi
  source_label="$base"
fi

if [[ -f "$work/$ASSET.sha256" ]]; then
  (cd "$work" && shasum -a 256 -c "$ASSET.sha256" >/dev/null) \
    || die "checksum mismatch for $ASSET; nothing was installed"
elif [[ -z "$from" ]]; then
  die "no checksum for $ASSET; nothing was installed"
fi

tar -xzf "$work/$ASSET" -C "$work" || die "could not unpack $ASSET"
pkg="$work/galaxy"
[[ -f "$pkg/manifest.json" && -d "$pkg/bin" && -d "$pkg/Galaxy.app" ]] \
  || die "$ASSET is not a Galaxy release archive"

manifest_field() { sed -n "s/^  \"$1\": \"\{0,1\}\([^\",]*\)\"\{0,1\},\{0,1\}$/\1/p" "$2" | head -1; }

# An archive that does not say what it runs on predates universal builds.
runs_on="$(manifest_field archs "$pkg/manifest.json")"; runs_on="${runs_on:-arm64}"
needs_macos="$(manifest_field min_macos "$pkg/manifest.json")"; needs_macos="${needs_macos:-26}"
[[ " $runs_on " == *" $machine "* ]] \
  || die "this archive runs on $runs_on only; this machine is $machine. Nothing was installed."
(( ${macos%%.*} >= ${needs_macos%%.*} )) \
  || die "this archive needs macOS $needs_macos or later; this machine runs $macos. Nothing was installed."

# macOS ties Galaxy's Full Disk Access and notification permission to the
# app's signature, so an app signed any other way would silently lose them.
codesign --verify --strict "$pkg/Galaxy.app" 2>/dev/null \
  || die "Galaxy.app in $ASSET does not verify; nothing was installed"
signature="$(codesign -dv --verbose=2 "$pkg/Galaxy.app" 2>&1)"
[[ "$signature" == *$'\n'"Authority=$IDENTITY"$'\n'* ]] \
  || die "Galaxy.app in $ASSET is not signed by $IDENTITY, so Galaxy would lose its Full Disk Access and notification permissions. Package it with bin/package (--sign op); nothing was installed"
# Another certificate of that name would lose them too: the app's designated
# requirement names its certificate by hash.
mkdir "$work/certificate"
cert_sha1=""
if codesign -d --extract-certificates="$work/certificate/cert" "$pkg/Galaxy.app" >/dev/null 2>&1 \
   && [[ -s "$work/certificate/cert0" ]]; then
  cert_sha1="$(shasum -a 1 "$work/certificate/cert0" | cut -d' ' -f1 | tr a-f A-F)"
fi
[[ "$cert_sha1" == "$IDENTITY_SHA1" ]] \
  || die "Galaxy.app in $ASSET is signed by a certificate named $IDENTITY whose SHA-1 is ${cert_sha1:-unreadable}, not $IDENTITY_SHA1, so Galaxy would lose its Full Disk Access and notification permissions; nothing was installed"

new_version="$(manifest_field version "$pkg/manifest.json")"
new_commit="$(manifest_field commit "$pkg/manifest.json")"
new_dirty="$(manifest_field dirty "$pkg/manifest.json")"
if [[ -f "$INSTALLED_MANIFEST" ]]; then
  cur_version="$(manifest_field version "$INSTALLED_MANIFEST")"
  cur_commit="$(manifest_field commit "$INSTALLED_MANIFEST")"
  cur_dirty="$(manifest_field dirty "$INSTALLED_MANIFEST")"
elif [[ -x "$BIN_DIR/galaxy" ]]; then
  cur_version="unknown (installed from source)"; cur_commit=""; cur_dirty=""
else
  cur_version="not installed"; cur_commit=""; cur_dirty=""
fi
first_install=false
[[ -e "$APP" || -L "$APP" ]] || first_install=true

describe() { printf '%s' "$1"; [[ -n "$2" ]] && printf ' (%s%s)' "$2" "$([[ "$3" == true ]] && echo ', uncommitted changes')"; }

# A release is up to date when it is the same commit with no local edits.
# --from always installs, because a local archive is installed on purpose.
if [[ -z "$from" ]] && ! $force && ! $preview \
   && [[ "$cur_commit" == "$new_commit" && "$cur_dirty" != "true" ]]; then
  say "${GREEN}Galaxy is up to date: $(describe "$cur_version" "$cur_commit" "$cur_dirty")${NC}"
  installed_ok=true
  exit 0
fi

say "${BOLD}$([[ "$cur_version" == "not installed" ]] && echo Installing || echo Updating) Galaxy${NC}"
step "From:      $source_label"
step "Installed: $(describe "$cur_version" "$cur_commit" "$cur_dirty")"
step "New:       $(describe "$new_version" "$new_commit" "$new_dirty")"
step "Tools:     $BIN_DIR (linked into $LOCAL_BIN)"
step "App:       $APP"
step "Signed by: $IDENTITY"

if $preview; then
  say ""
  # What ran this (galaxy update's helper) may name the command that installs
  # what the preview showed; one holding a control character is ignored.
  if [[ -n "${RK_INSTALL_RERUN:-}" && "$RK_INSTALL_RERUN" != *[[:cntrl:]]* ]]; then
    say "Preview only: nothing was changed. Run $RK_INSTALL_RERUN to install."
  else
    say "Preview only: nothing was changed. Run without --preview to install."
  fi
  exit 0
fi
say ""

# --- Install -----------------------------------------------------------------

mkdir -p "$BIN_DIR" "$LOCAL_BIN" "$APP_DIR"

tools=0
for src in "$pkg"/bin/*; do
  name="$(basename "$src")"
  # A new file moved over the old one, rather than copied onto it, so a
  # binary that is running keeps its pages and macOS sees a fresh signature.
  install -m 755 "$src" "$BIN_DIR/.$name.new"
  mv -f "$BIN_DIR/.$name.new" "$BIN_DIR/$name"
  if [[ " ${HELPERS[*]} " == *" $name "* ]]; then continue; fi
  ln -sfn "$BIN_DIR/$name" "$LOCAL_BIN/$name"
  tools=$((tools + 1))
done
step "Installed $tools tools"

# Swapped by rename: a running Galaxy keeps running from its old bundle, and
# the next launch opens the new one.
rm -rf "${APP:?}.new" "${APP:?}.old"
ditto "$pkg/Galaxy.app" "$APP.new"
if [[ -L "$APP" ]]; then
  rm "$APP"
elif [[ -e "$APP" ]]; then
  mv "$APP" "$APP.old"
fi
mv "$APP.new" "$APP"
rm -rf "${APP:?}.old"
step "Installed Galaxy.app"

if $register; then
  "$LSREGISTER" -f "$APP"
  # Copies left in an Xcode build folder share the bundle id, and Launch
  # Services can hand galaxy:// links to whichever copy it prefers.
  while IFS= read -r stale; do
    "$LSREGISTER" -u "$stale" 2>/dev/null || true
    step "Unregistered $stale"
  done < <("$LSREGISTER" -dump 2>/dev/null \
             | sed -n 's/^path: *\(.*\/Build\/Products\/[^/]*\/Galaxy\.app\) (0x[0-9a-f]*)$/\1/p' \
             | sort -u)
fi

for t in "${SETUP_TOOLS[@]}"; do
  bin="$BIN_DIR/galaxy-$t"
  [[ -x "$bin" ]] || continue
  "$bin" install >/dev/null || die "galaxy-$t install failed; run it by hand to see why"
done
step "Set up skills and hooks"

cp "$pkg/manifest.json" "$INSTALLED_MANIFEST"
installed_ok=true

# --- Next steps --------------------------------------------------------------

say ""
say "${GREEN}Galaxy $(describe "$new_version" "$new_commit" "$new_dirty") is installed.${NC}"
case ":$PATH:" in
  *":$LOCAL_BIN:"*) ;;
  *) say "Add $LOCAL_BIN to your PATH to use the galaxy commands." ;;
esac
if $first_install; then
  say "Open Galaxy with: open \"$APP\""
else
  say "Restart Galaxy when you're ready to switch to the new version."
fi

# What the new build says of itself and this Mac. A problem it finds is for
# reading, and never fails an install that's done.
say ""
say "${BOLD}galaxy doctor${NC}"
"$BIN_DIR/galaxy" doctor || true
exit 0
}
