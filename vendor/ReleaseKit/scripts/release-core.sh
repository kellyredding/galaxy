# shellcheck shell=bash
# shellcheck disable=SC2154 # the app's settings, set before this is sourced
# Releases the version in the app's VERSION: runs its checks, packages a signed
# archive, verifies it, installs it in a throwaway home with the app's make
# install-test, then tags vX.Y.Z and publishes a GitHub release marked latest
# with the archive and the notes in release-notes/vX.Y.Z.md, which must already
# be committed. Sourced, with the script's own arguments, by the app's
# bin/release:
#
#   . "$root/vendor/ReleaseKit/scripts/release-core.sh" "$@"
#
# The app sets first, with an assembled installer each of the names
# install.app.sh shares (RK_TOOL, RK_DISPLAY_NAME, RK_REPO, RK_ASSET,
# RK_IDENTITY, RK_MIN_MACOS, RK_ARCHS, RK_BINARIES, RK_HELPERS,
# RK_PRIVACY_GRANTS and RK_LAUNCH_SERVICES) once, there, where this reads them
# first (settings.sh, rk_settings_shared):
#
#   RK_TOOL              its name: the archive's folder, and its main binary,
#                        which must answer --version with "RK_TOOL X.Y.Z"
#   RK_DISPLAY_NAME      its name in the release's title, the tag's message
#                        and the messages (optional; default RK_TOOL)
#   RK_DESCRIPTION_NOUN  what the release's description calls it, as in "NOUN
#                        is self-signed" (optional; default RK_DISPLAY_NAME)
#   RK_REPO              owner/name on GitHub
#   RK_ASSET             the archive's name, as bin/package writes it
#   RK_IDENTITY          the signing identity's common name, its pin
#                        RK_RELEASE_SHA1 or the certificate RK_CERTIFICATE
#                        (signing-env.sh), which an assembled install.sh must
#                        pin too, if it pins
#   RK_BINARY_ID_PREFIX  each binary is signed as RK_BINARY_ID_PREFIX.<its name>
#   RK_MIN_MACOS         the oldest macOS release it runs on, for the notes
#   RK_ARCHS             the architectures it runs on, for the notes: arm64,
#                        x86_64 or both (optional; default arm64)
#                        Both, with an assembled installer, are read from
#                        install.app.sh, where they are set once.
#   RK_VERSION_CHECK     a file whose version must match VERSION: its top-level
#                        version: key's, quoted or not, or without one its
#                        first "X.Y.Z" (optional)
#   RK_RELEASE_BRANCH    the branch releases are made from (default main)
#   RK_RECORD_LINE       a line that ends the description and the tag's
#                        message (optional; rk_approve may set it)
#   RK_APPROVAL_NAMES    the names words approving a release must use, comma-
#                        separated (optional; default RK_DISPLAY_NAME and
#                        RK_TOOL; approval.sh)
#   RK_APPROVAL_OTHER_APPS  other apps' names those names could be taken for a
#                        word of, which such words name instead (optional;
#                        approval.sh)
#   RK_APPROVAL_SOURCE_PATH  where an installed approval source lives, whose
#                        file defines rk_app_option and rk_approve
#                        (optional; approval-source-load.sh)
#   RK_BINARY_COPIES, RK_STAGED_PATHS, RK_ALLOWED_LIBRARY_ROOTS, RK_ENTITLEMENTS
#                        as bin/package takes them (package-core.sh)
#   RK_RELEASE_GATES     every check the release runs before packaging, make
#                        targets, side by side; one a gate's record says passed
#                        on this very tree isn't run again (gates.sh)
#
# with the signing settings signing-env.sh lists, and, optionally, defines:
#
#   rk_app_option OPTION [VALUE]
#       Takes an option the core doesn't know: returns 0 having set
#       RK_OPTION_TAKES to 1 (the option alone) or 2 (and its value), or
#       non-zero when it doesn't know it either.
#   rk_approve DRY_RUN TOOL VERSION
#       Runs before anything else can refuse the release, DRY_RUN being true
#       or false. A non-zero return refuses it; a line it leaves in
#       RK_RECORD_LINE ends the description and the tag's message. The whole
#       message it takes as approval and the words quoted from it are held to
#       naming the app together with rk_refuse_unless_named (approval.sh, over
#       RK_APPROVAL_NAMES). Without it, or an approval source's, a real
#       release goes on only on yes typed at the terminal, never in an
#       agent's shell (rk_confirm_at_terminal).
#   rk_verify PKG VERSION
#       Runs once ReleaseKit's own verification of the archive passes, before
#       anything is tagged, with PKG the unpacked archive folder. Exit 0 to go
#       on; anything else stops the release, its own output saying why.
#   rk_description_preamble VERSION
#       Prints Markdown that goes after the install steps and before the
#       release notes in the release's description. Never how to update: the
#       description says that itself, after this, for an app that ships
#       releasekit-update.
#
# RK_HELP, when set, is printed after the core's own help. rk_say prints a
# step's line to file descriptor 3, which reaches the terminal from every hook;
# a command may write there itself (>&3). Each gate's output is kept in a log
# of its own, shown only when it fails.

# Each folder as dirname finds it, in bash: "." for a bare name.
rkr_bin="${0%/*}"
[[ "$0" == */* ]] || rkr_bin=.
RK_ROOT="${RK_ROOT:-$(cd "$rkr_bin/.." && pwd)}"
rkr_dir="${BASH_SOURCE[0]%/*}"
[[ "${BASH_SOURCE[0]}" == */* ]] || rkr_dir=.
rkr_dir="$(cd "${rkr_dir:-/}" && pwd)"
rkr_began="$(date +%s)"
# shellcheck source=SCRIPTDIR/settings.sh
. "$rkr_dir/settings.sh"
# shellcheck source=SCRIPTDIR/artifacts.sh
. "$rkr_dir/artifacts.sh"
# shellcheck source=SCRIPTDIR/gates.sh
. "$rkr_dir/gates.sh"
# shellcheck source=SCRIPTDIR/side-by-side.sh
. "$rkr_dir/side-by-side.sh"
# shellcheck source=SCRIPTDIR/approval.sh
. "$rkr_dir/approval.sh"
# shellcheck source=SCRIPTDIR/approval-source-load.sh
. "$rkr_dir/approval-source-load.sh"

# A step's line goes where this script's own output goes, whatever a hook's
# output is logged or captured into.
exec 3>&1
rk_say() { printf '==> %s\n' "$*" >&3; }
rk_die() { printf 'bin/release: %s\n' "$*" >&2; exit 1; }
rk_usage_die() { echo "bin/release: $*" >&2; exit 2; }

rkr_usage() {
  cat <<USAGE
Releases the version in VERSION: checks, packages a signed archive, verifies
it, then tags vX.Y.Z and publishes a GitHub release marked latest with the
archive and the notes in release-notes/vX.Y.Z.md, which must already be
committed.

Usage: bin/release [--dry-run] [--fresh]

  --dry-run   Do everything up to the tag, and stop. Nothing is pushed or
              published; the verified archive is left in dist/.
  --fresh     Rerun the checks and rebuild, even when dist/ already holds an
              archive checked and verified for this commit, or a gate's
              record says a check passed on it.

A release right after a dry run of the same commit reuses that run's archive
instead of rerunning every check and rebuilding; it is verified again first.
A check whose gate passed on this very commit, recorded by its make target,
isn't run again.

A failing check stops the release. Fix it and release again: a check is never
rerun until it passes.

Safe to run again. After a failure it finishes what the earlier run left
undone (the tag, its push, the GitHub release); once the release is complete
it says so and exits.

Run it from a real terminal: signing reads the release identity from
1Password, whose approval does not reach a shell without one.
USAGE
  if [[ -n "${RK_HELP:-}" ]]; then
    echo
    printf '%s\n' "$RK_HELP"
  fi
  # An approval source's own help, in a subshell under set -e, never in a ||.
  if declare -F rk_approval_help >/dev/null; then
    echo
    set +e
    (set -e; rk_approval_help)
    set -e
  fi
}

# Prints the version FILE holds. A top-level version: key, as a shard.yml or
# another YAML file writes it, quoted or not, is the version alone, an indented
# one (a dependency's) never; a file without one, a source file, gives its first
# "X.Y.Z". Prints nothing when it finds none.
rkr_version_in() {
  local line v='[0-9]+\.[0-9]+\.[0-9]+' q="'" key
  key="^version:[[:space:]]*(\"($v)\"|$q($v)$q|($v))([[:space:]]+#.*)?[[:space:]]*\$"
  [[ -r "$1" ]] || return 0
  while IFS= read -r line || [[ -n "$line" ]]; do
    [[ "$line" == version:* ]] || continue
    if [[ "$line" =~ $key ]]; then
      printf '%s\n' "${BASH_REMATCH[2]}${BASH_REMATCH[3]}${BASH_REMATCH[4]}"
    fi
    return 0
  done <"$1"
  grep -Eo "\"$v\"" "$1" 2>/dev/null | head -1 | tr -d '"' || true
}

set -euo pipefail

# The names an assembled installer's install.app.sh shares, set once, there
# (settings.sh, rk_settings_shared_names), read before anything else, under
# RK_ROOT, as every core reads them.
rk_settings_shared_app bin/release || exit 2
for rkr_setting in RK_TOOL RK_REPO RK_ASSET RK_IDENTITY RK_BINARY_ID_PREFIX RK_MIN_MACOS; do
  [[ -n "${!rkr_setting:-}" ]] || rk_usage_die "the app sets no $rkr_setting"
done
# Forward only: every check the release runs is a make target now, trusted
# from a gate's record.
if declare -F rk_release_checks >/dev/null; then
  echo "bin/release: the release's checks are make targets now, which bin/release runs side by side." >&2
  echo "    name them in RK_RELEASE_GATES and remove rk_release_checks (README.md, \"A gate's record\")" >&2
  exit 2
fi
read -r -a rkr_gates <<<"${RK_RELEASE_GATES:-}"
(( ${#rkr_gates[@]} > 0 )) || rk_usage_die "the app sets no RK_RELEASE_GATES, the make targets every release runs"
rkr_seen=" "
for rkr_word in "${rkr_gates[@]}"; do
  rk_gate_name "$rkr_word" || rk_usage_die "RK_RELEASE_GATES takes make targets, not '$rkr_word'"
  [[ "$rkr_seen" != *" $rkr_word "* ]] || rk_usage_die "RK_RELEASE_GATES names $rkr_word twice"
  rkr_seen+="$rkr_word "
done
RK_DISPLAY_NAME="${RK_DISPLAY_NAME:-$RK_TOOL}"
RK_DESCRIPTION_NOUN="${RK_DESCRIPTION_NOUN:-$RK_DISPLAY_NAME}"
rk_settings_check bin/release "$RK_ROOT" || exit 2
rkr_archs="$(rk_archs_named bin/release)" || exit 2
rkr_fetch="$(rk_setting fetch "$RK_ROOT")"
# An installed approval source, once what its guard asks for is defined and
# before the options, so its rk_app_option takes them.
rk_approval_source_load || true

dry_run=false
rkr_fresh=false
while (( $# )); do
  case "$1" in
    --dry-run) dry_run=true ;;
    --fresh) rkr_fresh=true ;;
    -h|--help) rkr_usage; exit 0 ;;
    *)
      RK_OPTION_TAKES=1
      # The one hook called in an if: its non-zero status is its answer, "not
      # mine", rather than a failure.
      if declare -F rk_app_option >/dev/null && rk_app_option "$@"; then
        (( RK_OPTION_TAKES == 2 )) && shift
      else
        rk_usage_die "unknown option '$1'"
      fi
      ;;
  esac
  shift
done

cd "$RK_ROOT"
version="$(tr -d '[:space:]' < VERSION)"
tag="v$version"
release_notes="release-notes/$tag.md"
RK_RECORD_LINE="${RK_RECORD_LINE:-}"

# --- The app's approval, before anything else ---------------------------------

# An app that names an approval source has said its releases need one: none
# loaded refuses a real release, and a dry run, needing none, goes on.
case "${RK_APPROVAL_SOURCE_STATE:-}" in
  missing|writable|old)
    if ! $dry_run; then
      echo "bin/release: no approval source could be loaded, so nothing can approve this release; a dry run needs none." >&2
      exit 1
    fi ;;
esac
# Called bare, not in an if or a ||, so set -e holds inside the hook too; the
# trap says why the run ended however the hook ends it.
if declare -F rk_approve >/dev/null; then
  rkr_approving=true
  trap '$rkr_approving && { echo "bin/release: not approved; nothing was tagged or published." >&2; }' EXIT
  rk_approve "$dry_run" "$RK_TOOL" "$version"
  rkr_approving=false
  trap - EXIT
else
  # Nothing else approves it: a person's yes at the terminal, never an agent.
  rk_confirm_at_terminal "$dry_run" "$(rk_app_name)" "$version"
fi

# --- Everything that can refuse a release, before the slow parts -----------

[[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || rk_die "VERSION holds '$version', not a version like 1.2.3."
if [[ -n "${RK_VERSION_CHECK:-}" ]]; then
  rkr_source_version="$(rkr_version_in "$RK_VERSION_CHECK")"
  [[ "$rkr_source_version" == "$version" ]] \
    || rk_die "$RK_VERSION_CHECK says ${rkr_source_version:-nothing} but VERSION says $version. Bump both."
fi
rkr_main="${RK_RELEASE_BRANCH:-main}"
rkr_branch="$(git rev-parse --abbrev-ref HEAD)"
[[ "$rkr_branch" == "$rkr_main" ]] \
  || rk_die "releases are made from $rkr_main (currently on $rkr_branch). Merge into $rkr_main, then release from it."
[[ -z "$(git status --porcelain)" ]] || rk_die "the working tree has changes. Commit them, then release again."
git fetch -q origin "$rkr_main" --tags
[[ "$(git rev-parse HEAD)" == "$(git rev-parse "origin/$rkr_main")" ]] \
  || rk_die "$rkr_main is not origin/$rkr_main. Pull, or push what is unpushed, and release again."
[[ -s "$release_notes" ]] \
  || rk_die "$release_notes is missing. Write the notes with the version bump, and release once they are on $rkr_main."
gh auth status >/dev/null 2>&1 || rk_die "gh is not signed in. Run: gh auth login"
# Run here by the kit, whatever a gate's record says: a check that passed with
# no list, or with another, still leaves a record. --release heeds neither.
if [[ -f scripts/check-disclosure.app.sh ]]; then
  bash scripts/check-disclosure.sh --release </dev/null >&2 \
    || rk_die "the check for private details didn't pass, so nothing was tagged or published. Put right what it says above, then release again."
fi

# --- What an earlier run of this version already did ------------------------

rkr_head="$(git rev-parse HEAD)"
rkr_tag_commit="$(git rev-parse -q --verify "refs/tags/$tag^{commit}" || true)"
if [[ -n "$rkr_tag_commit" && "$rkr_tag_commit" != "$rkr_head" ]]; then
  rk_die "$tag already exists at ${rkr_tag_commit:0:12}, not this commit (${rkr_head:0:12}). Bump VERSION first."
fi
rkr_tag_pushed=false
if [[ -n "$rkr_tag_commit" ]] && git ls-remote --exit-code -q --tags origin "refs/tags/$tag" >/dev/null; then
  rkr_tag_pushed=true
fi

# Complete means published with both files fully uploaded. Anything less, such
# as the draft gh leaves when an upload fails, is finished rather than recreated.
rkr_release_state=none
if rkr_found="$(gh release view "$tag" --repo "$RK_REPO" --json isDraft,assets \
                  --jq '"\(.isDraft) \([.assets[] | select(.state == "uploaded") | .name] | sort | join(" "))"' 2>&1)"; then
  if [[ "$rkr_found" == "false $RK_ASSET $RK_ASSET.sha256" ]]; then
    rkr_release_state=complete
  else
    rkr_release_state=partial
  fi
elif [[ "$rkr_found" != "release not found" ]]; then
  rk_die "could not look up the $tag release: $rkr_found"
fi

if [[ "$rkr_release_state" == complete && "$rkr_tag_commit" == "$rkr_head" ]]; then
  rk_say "$RK_DISPLAY_NAME $version is already released from ${rkr_head:0:12}: https://github.com/$RK_REPO/releases/tag/$tag"
  exit 0
fi

# The platform, the tools and the signing settings, refused here rather than
# after the checks have run for minutes.
command -v op >/dev/null || rk_die "the 1Password CLI (op) is not installed."
command -v make >/dev/null || rk_die "'make' is not installed."
command -v rg >/dev/null || rk_die "ripgrep (rg) is not installed, and every release checks its archive for private details with it. Run: brew install ripgrep"
# The installer test the release runs on its own archive, once it's signed and
# verified: the Makefile's, from releasekit.mk, asked for here, before anything
# is signed.
make --no-print-directory -n install-test </dev/null >/dev/null 2>&1 \
  || rk_die "the Makefile has no install-test target, which every release runs on its signed archive before the tag. Include vendor/ReleaseKit/releasekit.mk in it (README.md, \"In every app\"), then release again."
"$RK_ROOT/bin/package" --preflight || exit 1
# shellcheck source=SCRIPTDIR/signing-env.sh
. "$rkr_dir/signing-env.sh"
rk_require_signing_env bin/release
rk_require_pin bin/release
# The installer's pin and the release's, named in two places bin/check can't
# both read, held to one certificate before anything slow.
if [[ "$(rk_setting installer "$RK_ROOT")" == assembled ]]; then
  rkr_installer_pin="$(rk_install_app_pin bin/release "$RK_ROOT")" || exit 2
  [[ -z "$rkr_installer_pin" || "$rkr_installer_pin" == "$RK_RELEASE_SHA1" ]] \
    || rk_die "install.sh pins certificate SHA-1 $rkr_installer_pin, but this release is signed and verified against $RK_RELEASE_SHA1 ($RK_PIN_WHERE): point both at one certificate, then run vendor/ReleaseKit/bin/assemble."
fi

rk_say "Releasing $RK_DISPLAY_NAME $version"
if [[ -n "$rkr_tag_commit" ]]; then
  if $rkr_tag_pushed; then rkr_left="tagged and pushed"; else rkr_left="tagged, not pushed"; fi
  if [[ "$rkr_release_state" != none ]]; then rkr_left="$rkr_left, with an incomplete GitHub release"; fi
  rk_say "Finishing an earlier run that left $tag $rkr_left"
elif [[ "$rkr_release_state" != none ]]; then
  rk_say "Finishing an earlier run that left an incomplete $tag GitHub release"
fi

# --- Check and package, unless a dry run already did for this commit -------

# Written only after a run's checks pass and its archive verifies, holding the
# commit it was for. A new commit, a changed archive or --fresh means a full run.
rkr_dist="$RK_ROOT/dist"
rkr_stamp="$rkr_dist/.checked-commit"
rkr_reuse=false
if ! $rkr_fresh && [[ -f "$rkr_stamp" && -f "$rkr_dist/$RK_ASSET" && -f "$rkr_dist/$RK_ASSET.sha256" ]] \
   && [[ "$(cat "$rkr_stamp")" == "$rkr_head" ]]; then
  rkr_reuse=true
fi

if $rkr_reuse; then
  rk_say "Reusing the archive a dry run checked and built for ${rkr_head:0:12} (--fresh to redo)"
else
  # A gate the environment or make's options would narrow is refused before
  # it runs, as its last line would refuse to record it: a release trusts
  # what it runs itself as it trusts a record. Asked every time, a gate to run
  # or none: a variable the Makefile names may be read by the package's build
  # too, which a record trusted for its gate never covers.
  rkr_gate_why="$(rk_gate_why)"
  [[ -z "$rkr_gate_why" ]] || rk_die "the checks wouldn't run as their Makefile says: $rkr_gate_why, then release again."
  # A gate that passed on this very tree (and commit, for one trusted by
  # commit), by its record, isn't run again; --fresh trusts none. bin/package
  # says the toolchain the record must hold.
  rkr_run=()
  rkr_trusted=()
  rkr_toolchain=""
  $rkr_fresh || rkr_toolchain="$("$RK_ROOT/bin/package" --toolchain 2>/dev/null)" || rkr_toolchain=""
  rkr_kit="$(rk_gate_kit "$rkr_dir")"
  rkr_gate_head="$(rk_gate_head "$RK_ROOT")"
  for rkr_word in "${rkr_gates[@]}"; do
    if [[ -n "$rkr_toolchain" ]] && rk_gate_trusted "$rkr_word" "$rkr_gate_head" "$rkr_kit" "$rkr_toolchain"; then
      rkr_trusted+=("$rk_gate_trusted_commit make $rkr_word")
    else
      rkr_run+=("$rkr_word")
    fi
  done
  # Usage: rkr_join WORD...: the words, comma-separated.
  rkr_join() { local IFS=,; printf '%s\n' "$*" | sed 's/,/, /g'; }
  if (( ${#rkr_trusted[@]} > 0 )); then
    while IFS= read -r rkr_line; do rk_say "$rkr_line"; done <<<"$(rk_gate_said_trusted "${rkr_trusted[@]}")"
  fi
  if (( ${#rkr_run[@]} > 0 )); then
    rkr_named=()
    for rkr_word in "${rkr_run[@]}"; do rkr_named+=("make $rkr_word"); done
    if (( ${#rkr_trusted[@]} == 0 )); then rkr_which="every check"; else rkr_which="every other check"; fi
    rk_say "Running $rkr_which side by side: $(rkr_join "${rkr_named[@]}")"
    # Passing checks can print a great deal to stderr, so each one's output is
    # kept in a log shown only on failure. A failing check is fixed, never
    # rerun past. Called bare, so set -e holds in each; the app's own rk_job,
    # if any, is given back after.
    rkr_logs="$(mktemp -d "${TMPDIR:-/tmp}/$RK_TOOL-release-checks.XXXXXX")"
    rkr_app_job="$(declare -f rk_job || true)"
    rk_job() { make --no-print-directory "$1"; }
    set +e
    rk_side_by_side "$rkr_logs" "${rkr_run[@]}" >&3
    rkr_checked=$?
    set -e
    if [[ -n "$rkr_app_job" ]]; then eval "$rkr_app_job"; else unset -f rk_job; fi
    (( rkr_checked == 0 )) || rk_die "a check failed; nothing was packaged. Fix it, then release again."
    rm -rf "${rkr_logs:?}"
    # A check that writes into the tree would make packaging refuse it, so name
    # the file here rather than leave that refusal to explain itself.
    [[ -z "$(git status --porcelain)" ]] \
      || rk_die "the checks modified the working tree:"$'\n'"$(git status --short)"
  fi

  # The preflight has run: bin/package, this script's own child, skips it, and
  # after --fresh trusts no record from before this run began.
  rkr_since=0
  ! $rkr_fresh || rkr_since="$rkr_began"
  rk_say "Packaging"
  rm -rf "${rkr_dist:?}"
  RK_RELEASE_RUN="$$ $rkr_since" "$RK_ROOT/bin/package" --sign op --out "$rkr_dist"
fi

# --- Verify, always: a reused archive is checked as hard as a new one -------

rk_say "Verifying the archive"
rkr_verify="$(mktemp -d "${TMPDIR:-/tmp}/$RK_TOOL-verify.XXXXXX")"
trap 'rm -rf "${rkr_verify:?}"' EXIT
(cd "$rkr_dist" && shasum -a 256 -c "$RK_ASSET.sha256" >/dev/null) || rk_die "checksum does not match"
# Before it is unpacked, and for a dry run's and a reused archive too: by the
# app's own check, or, for an app with none, the kit's half of it alone.
rkr_disclosure="$rkr_dir/disclosure-core.sh"
[[ ! -f scripts/check-disclosure.app.sh ]] || rkr_disclosure=scripts/check-disclosure.sh
bash "$rkr_disclosure" --archive "$rkr_dist/$RK_ASSET" </dev/null >&2 \
  || rk_die "the check of the archive for private details didn't pass, so nothing was tagged or published. Put right what it says above, then release again."
tar -xzf "$rkr_dist/$RK_ASSET" -C "$rkr_verify"
rkr_pkg="$rkr_verify/$RK_TOOL"
[[ -f "$rkr_pkg/manifest.json" ]] || rk_die "the archive holds no $RK_TOOL/manifest.json"
rkr_manifest="$(cat "$rkr_pkg/manifest.json")"
[[ "$rkr_manifest" == *"\"version\": \"$version\""* ]] || rk_die "manifest is not version $version"
[[ "$rkr_manifest" == *'"dirty": false'* ]] || rk_die "the archive was built from a dirty tree"
[[ "$rkr_manifest" == *"\"commit\": \"${rkr_head:0:12}\""* ]] \
  || rk_die "the archive was not built from ${rkr_head:0:12}; run with --fresh"
[[ -x "$rkr_pkg/bin/$RK_TOOL" ]] || rk_die "the archive holds no bin/$RK_TOOL"
rk_check_program_list bin/release "$rkr_pkg"
rkr_have="$("$rkr_pkg/bin/$RK_TOOL" --version </dev/null)"
[[ "$rkr_have" == "$RK_TOOL $version" ]] || rk_die "$RK_TOOL reports '$rkr_have', not '$RK_TOOL $version'"

# Each binary: its checksum as the manifest records it, its libraries, and its
# signature, by the pinned identity, as RK_BINARY_ID_PREFIX.<its name> (a copy:
# its source's name, and its source's bytes).
rkr_one="$(sed -n 's/^  "binary_sha256": "\([0-9a-f]*\)",\{0,1\}$/\1/p' <<<"$rkr_manifest")"
rkr_many="$(sed -n 's/^  "binaries_sha256": "\([^"]*\)",\{0,1\}$/\1/p' <<<"$rkr_manifest")"
rkr_binaries=()
for rkr_binary in "$rkr_pkg"/bin/*; do
  if [[ -f "$rkr_binary" && ! -L "$rkr_binary" ]]; then rkr_binaries+=("$rkr_binary"); fi
done
rkr_recorded=()
if [[ -n "$rkr_one" ]]; then
  (( ${#rkr_binaries[@]} == 1 )) || rk_die "the manifest records one binary, but the archive's bin/ holds ${#rkr_binaries[@]}"
  rkr_recorded=("$(basename "${rkr_binaries[0]}"):$rkr_one")
else
  read -r -a rkr_recorded <<<"$rkr_many"
fi
for rkr_entry in ${rkr_recorded[@]+"${rkr_recorded[@]}"}; do
  [[ -f "$rkr_pkg/bin/${rkr_entry%%:*}" ]] || rk_die "the manifest records bin/${rkr_entry%%:*}, which the archive doesn't hold"
done
for rkr_binary in "${rkr_binaries[@]}"; do
  rkr_name="$(basename "$rkr_binary")"
  rkr_want=""
  for rkr_entry in ${rkr_recorded[@]+"${rkr_recorded[@]}"}; do
    [[ "${rkr_entry%%:*}" != "$rkr_name" ]] || rkr_want="${rkr_entry#*:}"
  done
  [[ -n "$rkr_want" ]] || rk_die "bin/$rkr_name is in the archive, but not in its manifest"
  [[ "$(rk_artifact_sha256 "$rkr_binary")" == "$rkr_want" ]] || rk_die "bin/$rkr_name's checksum is not the manifest's"
  rkr_id_name="$rkr_name"
  for rkr_copy in ${RK_BINARY_COPIES:-}; do
    [[ "${rkr_copy%%=*}" == "$rkr_name" ]] || continue
    rkr_id_name="${rkr_copy#*=}"
    cmp -s "$rkr_binary" "$rkr_pkg/bin/$rkr_id_name" || rk_die "bin/$rkr_name is not a copy of bin/$rkr_id_name"
  done
  rk_check_libraries "$rkr_binary"
  rk_check_archs "$rkr_binary"
  rk_check_min_macos "$rkr_binary"
  rk_check_signed pinned "$rkr_binary" binary "$RK_BINARY_ID_PREFIX.$rkr_id_name" "$rkr_name"
done

# What the archive runs on, as RK_ARCHS and RK_MIN_MACOS say, and each binary
# its manifest gives a version, asked for it.
read -r -a rkr_arch_words <<<"${RK_ARCHS:-arm64}"
rkr_want_archs="${rkr_arch_words[*]}"
rkr_field() { sed -n "s/^  \"$1\": \"\([^\"]*\)\",\{0,1\}\$/\1/p" <<<"$rkr_manifest"; }
[[ "$(rkr_field archs)" == "$rkr_want_archs" ]] \
  || rk_die "the manifest says the archive runs on '$(rkr_field archs)', but RK_ARCHS says '$rkr_want_archs'"
[[ "$(rkr_field min_macos)" == "$RK_MIN_MACOS" ]] \
  || rk_die "the manifest says the archive needs macOS '$(rkr_field min_macos)', but RK_MIN_MACOS says $RK_MIN_MACOS"
# The pin an install's doctor holds each signer to.
[[ "$(rkr_field certificate_sha1)" == "$RK_RELEASE_SHA1" ]] \
  || rk_die "the manifest records the certificate '$(rkr_field certificate_sha1)', but this release is pinned to $RK_RELEASE_SHA1"
rkr_versions="$(sed -n 's/^  "binary_versions": {\(.*\)},\{0,1\}$/\1/p' <<<"$rkr_manifest")"
[[ -n "$rkr_versions" || "$rkr_manifest" == *$'\n  "binary_versions": {}'* ]] \
  || rk_die "the manifest holds no binary_versions"
while [[ "$rkr_versions" =~ ^\"([^\"]+)\":\ \"([^\"]+)\"(,\ )?(.*)$ ]]; do
  rkr_name="${BASH_REMATCH[1]}"
  rkr_listed="${BASH_REMATCH[2]}"
  rkr_versions="${BASH_REMATCH[4]}"
  [[ -x "$rkr_pkg/bin/$rkr_name" && "$rkr_name" != */* ]] \
    || rk_die "the manifest gives bin/$rkr_name a version, but the archive holds no bin/$rkr_name"
  if [[ "$rkr_name" == "$RK_TOOL" ]]; then
    [[ "$rkr_listed" == "$version" ]] || rk_die "the manifest says $RK_TOOL is $rkr_listed, but VERSION says $version"
    continue
  fi
  rkr_reported="$("$rkr_pkg/bin/$rkr_name" --version </dev/null 2>/dev/null || true)"
  rkr_reported="${rkr_reported%%$'\n'*}"
  rkr_reported="${rkr_reported##* }"
  [[ "$rkr_reported" == "$rkr_listed" ]] || rk_die "bin/$rkr_name reports ${rkr_reported:-nothing}, but the manifest says $rkr_listed"
done
[[ -z "$rkr_versions" ]] || rk_die "the manifest's binary_versions isn't one \"NAME\": \"X.Y.Z\" a binary"

# Each bundle: as the manifest records it (its checksum, version and
# identifier), at VERSION, its libraries, and its whole signature, nested code
# and all, by the pinned identity.
rkr_bundle_names=()
while IFS= read -r rkr_line; do
  [[ "$rkr_line" =~ ^\ \ \ \ \{\"name\":\ \"([^\"]+)\",\ \"identifier\":\ \"([^\"]+)\",\ \"version\":\ \"([^\"]+)\",\ \"sha256\":\ \"([0-9a-f]+)\"\},?$ ]] \
    || continue
  rkr_name="${BASH_REMATCH[1]}"
  rkr_id="${BASH_REMATCH[2]}"
  rkr_bundle_version="${BASH_REMATCH[3]}"
  rkr_sum="${BASH_REMATCH[4]}"
  rkr_bundle="$rkr_pkg/$rkr_name"
  rkr_bundle_names+=("$rkr_name")
  rk_is_bundle "$rkr_bundle" || rk_die "the manifest records $rkr_name, which the archive doesn't hold"
  [[ "$(rk_artifact_sha256 "$rkr_bundle")" == "$rkr_sum" ]] || rk_die "$rkr_name's checksum is not the manifest's"
  rkr_plist="$rkr_bundle/Contents/Info.plist"
  [[ "$rkr_bundle_version" == "$version" ]] || rk_die "$rkr_name is not version $version"
  rk_check_bundle_stamp "$rkr_bundle" "$version" "${rkr_head:0:12}"
  [[ "$(rk_plist_value "$rkr_plist" CFBundleIdentifier)" == "$rkr_id" ]] \
    || rk_die "$rkr_name's CFBundleIdentifier is not the manifest's $rkr_id"
  [[ "$rkr_id" == "$RK_BINARY_ID_PREFIX" || "$rkr_id" == "$RK_BINARY_ID_PREFIX".* ]] \
    || rk_die "$rkr_name's identifier, $rkr_id, is not $RK_BINARY_ID_PREFIX or under it"
  rk_check_libraries "$rkr_bundle"
  rk_check_archs "$rkr_bundle"
  rk_check_min_macos "$rkr_bundle"
  rk_check_bundle_signed pinned "$rkr_bundle" "$rkr_id"
done < <(sed -n '/^  "bundles": \[$/,/^  \]$/p' <<<"$rkr_manifest")
for rkr_bundle in "$rkr_pkg"/*.app; do
  [[ -e "$rkr_bundle" ]] || continue
  rkr_name="$(basename "$rkr_bundle")"
  [[ " ${rkr_bundle_names[*]-} " == *" $rkr_name "* ]] || rk_die "$rkr_name is in the archive, but not in its manifest"
done
for rkr_path in ${RK_STAGED_PATHS:-}; do
  [[ -e "$rkr_pkg/${rkr_path#*=}" ]] || rk_die "the archive holds no ${rkr_path#*=}, which RK_STAGED_PATHS stages"
done
echo "    archive verified: $RK_DISPLAY_NAME $version, signed by $RK_IDENTITY ($RK_RELEASE_SHA1)"

# The app's own verification, once ReleaseKit's passes. Called bare in a
# subshell, so set -e holds inside; its own output says why it stops a release.
if declare -F rk_verify >/dev/null; then
  rk_say "Running the app's own verification"
  set +e
  (set -e; rk_verify "$rkr_pkg" "$version")
  rkr_verified=$?
  set -e
  (( rkr_verified == 0 )) || rk_die "the app's own checks of the archive stopped the release; nothing was tagged or published."
fi

# The app's installer test on the very archive that ships, every release, a dry
# run's and a reused archive's too: make install-test, handed the archive, so
# it builds nothing of its own and races nothing, in a throwaway HOME under the
# keychain guard (bin/install-test). Its output is kept in a log shown only when
# it fails, which stops the release before the stamp and the tag. ReleaseKit's
# own specs skip it with RKT_SKIP_INSTALL_TEST, honoured only under their
# harness's marker, RK_SANDBOX, so a real release always runs it
# (MAINTAINING.md).
if [[ -z "${RKT_SKIP_INSTALL_TEST:-}" || "${RK_SANDBOX:-}" != 1 ]]; then
  rk_say "Installing the archive in a throwaway home: make install-test"
  rkr_install_logs="$(mktemp -d "${TMPDIR:-/tmp}/$RK_TOOL-release-install-test.XXXXXX")"
  rkr_install_log="$rkr_install_logs/install-test.log"
  rkr_install_began="$(date +%s)"
  set +e
  RK_INSTALL_TEST_ARCHIVE="$rkr_dist/$RK_ASSET" make --no-print-directory install-test </dev/null >"$rkr_install_log" 2>&1
  rkr_installed=$?
  set -e
  if (( rkr_installed != 0 )); then
    {
      echo ""
      echo "--- make install-test failed on the signed archive; its log, $rkr_install_log:"
      cat "$rkr_install_log"
    } >&2
    rk_die "the app's installer test failed on the signed archive; nothing was tagged or published. Fix it, then release again."
  fi
  echo "    install-test passed in $(( $(date +%s) - rkr_install_began )) s"
  rm -rf "${rkr_install_logs:?}"
fi
printf '%s\n' "$rkr_head" > "$rkr_stamp"

# --- Release description ---------------------------------------------------

# The summary is written by hand with the version bump, so it is reviewed
# before it is published; this only adds the install steps, the app's
# preamble after them, and how to update. The preamble is called in a subshell
# under set -e, as rk_verify is.
rkr_preamble=""
if declare -F rk_description_preamble >/dev/null; then
  set +e
  rkr_preamble="$(set -e; rk_description_preamble "$version")"
  rkr_status=$?
  set -e
  (( rkr_status == 0 )) || rk_die "the app's part of the release description failed; nothing was tagged or published."
fi
# What the user types to update, as the archive tells its releasekit-update
# (RK_UPDATE_COMMAND, which an app may set where only bin/package sees it). An
# archive without that helper has no update field, and nothing is said.
rkr_update=""
if [[ "$rkr_manifest" == *$'\n  "update": {'* ]]; then
  rkr_update="$(plutil -extract update.command raw -expect string -o - -- "$rkr_pkg/manifest.json" </dev/null 2>/dev/null)" \
    || rk_die "the manifest's update names no command; nothing was tagged or published."
fi
rkr_notes="$rkr_verify/notes.md"
{
  echo "Install or update:"
  echo
  echo '```bash'
  if [[ "$rkr_fetch" == curl ]]; then
    echo "curl -fsSL https://raw.githubusercontent.com/$RK_REPO/HEAD/install.sh | bash"
  else
    echo "gh api -H 'Accept: application/vnd.github.raw' repos/$RK_REPO/contents/install.sh | bash"
  fi
  echo '```'
  echo
  if [[ "$rkr_fetch" == curl ]]; then
    echo "$rkr_archs, macOS $RK_MIN_MACOS or later."
  else
    echo "Needs \`gh\`, signed in with access to $RK_REPO. $rkr_archs, macOS $RK_MIN_MACOS or later."
  fi
  echo "Install with the script, not a browser download: $RK_DESCRIPTION_NOUN is self-signed,"
  echo "and macOS blocks a browser download of it."
  echo
  if [[ -n "$rkr_preamble" ]]; then
    printf '%s\n' "$rkr_preamble"
    echo
  fi
  if [[ -n "$rkr_update" ]]; then
    echo "Later updates: \`$rkr_update\`."
    echo
  fi
  echo "## What's new"
  echo
  cat "$release_notes"
  if [[ -n "$RK_RECORD_LINE" ]]; then
    echo
    echo "$RK_RECORD_LINE"
  fi
} > "$rkr_notes"

if $dry_run; then
  rk_say "Dry run: stopping before the tag. Archive: $rkr_dist/$RK_ASSET"
  rk_say "The release description would be:"
  echo
  cat "$rkr_notes"
  exit 0
fi

# --- Tag and publish -------------------------------------------------------

if [[ -z "$rkr_tag_commit" ]]; then
  rk_say "Tagging $tag"
  rkr_tag_message=(-m "$RK_DISPLAY_NAME $version")
  [[ -z "$RK_RECORD_LINE" ]] || rkr_tag_message+=(-m "$RK_RECORD_LINE")
  git tag -a "$tag" "${rkr_tag_message[@]}"
fi
if ! $rkr_tag_pushed; then
  rk_say "Pushing $tag"
  git push -q origin "$tag"
fi

# Marked latest explicitly, both ways: install.sh installs whatever is latest.
if [[ "$rkr_release_state" == none ]]; then
  rk_say "Publishing the GitHub release"
  gh release create "$tag" --repo "$RK_REPO" --title "$RK_DISPLAY_NAME $version" --notes-file "$rkr_notes" --latest \
    "$rkr_dist/$RK_ASSET" "$rkr_dist/$RK_ASSET.sha256"
else
  rk_say "Finishing the GitHub release"
  gh release upload "$tag" --repo "$RK_REPO" --clobber "$rkr_dist/$RK_ASSET" "$rkr_dist/$RK_ASSET.sha256"
  gh release edit "$tag" --repo "$RK_REPO" --title "$RK_DISPLAY_NAME $version" --notes-file "$rkr_notes" --draft=false --latest
fi

rk_say "Released $tag: https://github.com/$RK_REPO/releases/tag/$tag"
exit 0
