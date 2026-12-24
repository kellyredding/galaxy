#!/usr/bin/env bash
# shellcheck disable=SC2154 # the app's settings, set before this is sourced
# Signs an app's artifacts. Sourced by package-core.sh, which calls rk_sign; or
# run directly, with the app's settings in the environment, a key source only
# through RK_KEY_SOURCE_PATH.
#
# Usage: rk_sign op|adhoc <artifact>...     (sign.sh op|adhoc <artifact>...)
#
# An artifact is a bare binary, signed as RK_BINARY_ID_PREFIX.<its name>, or a
# .app bundle, signed inside-out: each piece of its nested code first, deepest
# first (each loose Mach-O file as RK_BINARY_ID_PREFIX.<its name>), then the
# bundle, as its Info.plist's CFBundleIdentifier. The hardened runtime goes on
# what the app's hardened_runtime setting says (default: nothing), read from
# the releasekit.conf at the app's root, as RK_CERTIFICATE is found: RK_ROOT,
# else the app this copy is vendored into, never the working directory; none
# in ReleaseKit's own checkout without RK_ROOT. Code signed with it carries
# the entitlements RK_ENTITLEMENTS gives its identifier: IDENTIFIER=PLIST words,
# a relative PLIST under the same root.
#
# op:    signs with the release identity, fetched into a throwaway keychain
#        that is deleted on exit: from 1Password at this machine, or from
#        wherever the app's key source hook gets it (signing-env.sh). Either
#        way the identity must be the one RK_RELEASE_SHA1 pins, which is
#        checked before anything is signed. The login keychain is never used:
#        a key there needs the user's login password, which surfaces as a
#        dialog mid-build.
# adhoc: signs with no identity. Works anywhere, but macOS treats each ad-hoc
#        build as a new program, announcing a launch agent that runs it as a
#        new background item.
#
# What is signed is named, to whoever approves it, by RK_SIGNING_LABEL
# (default RK_DISPLAY_NAME, default RK_TOOL) and RK_SIGNING_WHAT. A key from
# the key source hook's remote answer is named in messages by
# RK_KEY_SOURCE_NAME (default "the key source"), which an installed key
# source's file sets itself.

# The folder as dirname finds it, in bash: "." for a bare name.
rks_dir="${BASH_SOURCE[0]%/*}"
[[ "${BASH_SOURCE[0]}" == */* ]] || rks_dir=.
rks_dir="$(cd "${rks_dir:-/}" && pwd)"
# shellcheck source=SCRIPTDIR/settings.sh
. "$rks_dir/settings.sh"
# shellcheck source=SCRIPTDIR/artifacts.sh
. "$rks_dir/artifacts.sh"

# A subshell, so its trap and its exits end the signing, not the caller.
rk_sign() (
  set -euo pipefail
  rks_usage() { echo "usage: sign.sh op|adhoc <artifact>..." >&2; exit 2; }
  local mode="${1:-}" path
  [[ "$mode" == op || "$mode" == adhoc ]] || rks_usage
  shift
  (( $# > 0 )) || rks_usage
  rks_paths=("$@")
  for path in "${rks_paths[@]}"; do
    [[ ( -f "$path" && ! -L "$path" ) ]] || rk_is_bundle "$path" \
      || { echo "sign.sh: not a binary or a .app bundle: $path" >&2; exit 2; }
  done
  [[ -n "${RK_BINARY_ID_PREFIX:-}" ]] || { echo "sign.sh: RK_BINARY_ID_PREFIX is not set" >&2; exit 2; }
  # The app's releasekit.conf, at the root rk_settings_app_root finds, refused
  # for a line it doesn't know as bin/package refuses it.
  rk_settings_check sign.sh "$(rk_settings_app_root)" || exit 2

  rk_entitlements_check sign.sh || exit 2
  # Every RK_ENTITLEMENTS identifier must be code signed here with the
  # hardened runtime, the only signature that carries them.
  if [[ -n "${RK_ENTITLEMENTS:-}" ]]; then
    local hardened=" " word nested
    for path in "${rks_paths[@]}"; do
      if rk_is_bundle "$path"; then
        if rk_runtime_wanted bundle; then
          hardened+="$(rk_code_identifier "$path") "
          while IFS= read -r nested; do hardened+="$(rk_code_identifier "$nested") "; done < <(rk_bundle_code "$path")
        fi
      elif rk_runtime_wanted binary; then
        hardened+="$(rk_code_identifier "$path") "
      fi
    done
    for word in $RK_ENTITLEMENTS; do
      [[ "$hardened" == *" ${word%%=*} "* ]] || {
        echo "sign.sh: RK_ENTITLEMENTS gives entitlements to ${word%%=*}, but nothing signed here is that, with the hardened runtime (hardened_runtime=$(rk_setting hardened_runtime "$(rk_settings_app_root)"))" >&2
        exit 2
      }
    done
  fi

  # Usage: rks_sign_one IDENTITY PATH KIND IDENTIFIER <codesign options>...
  rks_sign_one() {
    local identity="$1" path="$2" kind="$3" id="$4" opts=() entitlements
    shift 4
    if rk_runtime_wanted "$kind"; then
      opts+=(--options runtime)
      entitlements="$(rk_entitlements_for "${id:-$(rk_code_identifier "$path")}")"
      [[ -z "$entitlements" ]] || opts+=(--entitlements "$entitlements")
    fi
    [[ -z "$id" ]] || opts+=(--identifier "$id")
    codesign --force "$@" ${opts[@]+"${opts[@]}"} --sign "$identity" --timestamp=none "$path" 2>&1 \
      | { grep -v "replacing existing signature" || true; }
  }
  # Usage: rks_sign_all IDENTITY <codesign options>...
  rks_sign_all() {
    local identity="$1" path nested id
    shift
    for path in "${rks_paths[@]}"; do
      if rk_is_bundle "$path"; then
        while IFS= read -r nested; do
          id=""
          [[ -d "$nested" ]] || id="$RK_BINARY_ID_PREFIX.${nested##*/}"
          rks_sign_one "$identity" "$nested" bundle "$id" "$@"
        done < <(rk_bundle_code "$path")
        rks_sign_one "$identity" "$path" bundle "" "$@"
      else
        rks_sign_one "$identity" "$path" binary "$RK_BINARY_ID_PREFIX.${path##*/}" "$@"
      fi
    done
  }

  if [[ "$mode" == "adhoc" ]]; then
    rks_sign_all -
    exit 0
  fi

  # shellcheck source=SCRIPTDIR/signing-env.sh
  source "$rks_dir/signing-env.sh"
  rk_require_pin sign.sh
  rk_require_signing_env sign.sh
  rks_account="$(rk_signing_account)"
  rks_item="${!RK_SIGNING_OP_ITEM_VAR}"
  rks_label="${RK_SIGNING_LABEL:-${RK_DISPLAY_NAME:-${RK_TOOL:-the release}}}"

  # Every security call goes through this one path, found once: found again by
  # name, a later call could reach another security than the one that read.
  rks_security="$(type -P security)" || { echo "Nothing was signed: there's no security command on PATH." >&2; exit 1; }
  [[ "$rks_security" == /* ]] || rks_security="$PWD/$rks_security"

  rks_work="$(mktemp -d "${TMPDIR:-/tmp}/releasekit-sign.XXXXXX")"
  rks_kc="$rks_work/release-signing.keychain-db"
  # The list may name it by its physical path: TMPDIR is under /var, a link.
  rks_kc_physical="$(cd "$rks_work" && pwd -P)/release-signing.keychain-db"
  # To the signing's end, the hooks it runs included; the caller's stays.
  rk_no_trace
  rks_kcpass="$(/usr/bin/openssl rand -hex 24)"

  # A password reaches security on its standard input, never as an argument,
  # which every program on the machine can read in the process list meanwhile.
  # One command's words, into rks_line, quoted as `security -i` reads them; 1
  # for what one line can't carry. MEASURED (macOS 26.6): a line holds 4094
  # bytes, and what comes after them, or after a line break, is taken for
  # another command: printed as unknown, or run, since a name may be shortened.
  rks_quote() {
    local LC_ALL=C word
    rks_line=""
    for word in "$@"; do
      word="${word//\\/\\\\}"
      rks_line+="\"${word//\"/\\\"}\" "
    done
    [[ "$rks_line" != *$'\n'* ]] && (( ${#rks_line} <= 4094 ))
  }
  # Runs one security command so, its output and status as they are with its
  # words as arguments: the line `security -i` adds to a failure, "COMMAND:
  # returned N", is left out. printf is bash's own, no process of its own name.
  # Usage: rks_security_stdin COMMAND ARG...
  rks_security_stdin() {
    local status=0
    rks_quote "$@" || { rks_line=""; echo "security's $1 can't be given what one line can't hold" >&2; return 1; }
    { printf '%s\n' "$rks_line" | "$rks_security" -i 2>&1 >&3 \
      | LC_ALL=C sed "/^$1: returned -\{0,1\}[0-9][0-9]*\$/d" >&2; } 3>&1 || status=$?
    rks_line=""
    return "$status"
  }

  # The user keychain search list as it is now, one path a line, into rks_list.
  rks_read_list() {
    local out line
    out="$("$rks_security" list-keychains -d user)" || return
    rks_list=()
    while IFS= read -r line; do
      line="${line#"${line%%[![:space:]]*}"}"; line="${line%\"}"; line="${line#\"}"
      [[ -z "$line" ]] || rks_list+=("$line")
    done <<<"$out"
  }
  # Takes this signing's keychain off the list as it is now, so a signing
  # running beside this one keeps its own. Never sets an empty list, or a path
  # that doesn't exist.
  # shellcheck disable=SC2329 # run by the trap below
  rks_restore() {
    [[ -x "$rks_security" ]] || return 0
    rks_read_list 2>/dev/null || return 0
    local path on=false kept=() gone=() joined
    for path in ${rks_list[@]+"${rks_list[@]}"}; do
      if [[ "$path" == "$rks_kc" || "$path" == "$rks_kc_physical" ]]; then on=true
      elif [[ -e "$path" ]]; then kept+=("$path")
      else gone+=("$path")
      fi
    done
    $on || return 0
    if (( ${#kept[@]} == 0 )); then
      rks_tell "The keychain search list wasn't put back: no keychain on it but the signing's own exists."
      return 0
    fi
    if (( ${#gone[@]} == 1 )); then
      rks_tell "The keychain search list was put back without ${gone[0]}, which doesn't exist."
    elif (( ${#gone[@]} > 1 )); then
      printf -v joined '%s, ' "${gone[@]}"
      rks_tell "The keychain search list was put back without ${joined%, }, which don't exist."
    fi
    "$rks_security" list-keychains -d user -s "${kept[@]}" 2>/dev/null || true
  }

  # A signing whose key came from the hook tells it how it ended, once, however
  # the signing ends, last of all in the cleanup, once its keychain is gone:
  # this is what it will say, a failure no one foresaw unless something says
  # otherwise.
  rks_outcome=(failed "signing $rks_label failed at this machine")
  rks_fail() {
    rks_outcome=(failed "$1")
    echo "Nothing was signed: $2" >&2
    exit 1
  }

  # codesign --keychain only searches keychains already on the search list. One
  # that names no keychain that exists, an empty one above all, is left alone:
  # adding to it would drop the login keychain for good. Checked before the key
  # is asked for, so no one approves a signing that can't happen, and again on
  # the list as it is when the keychain is added. Leaves the list in rks_list.
  rks_check_list() {
    local path
    rks_read_list
    for path in ${rks_list[@]+"${rks_list[@]}"}; do [[ ! -e "$path" ]] || return 0; done
    rks_fail "the keychain search list names no keychain that exists" \
      "the keychain search list names no keychain that exists, so it was left as it is."
  }

  rks_obtaining=false
  # The trap writes to stderr as the signing began with it: a Ctrl-C during an
  # ask of op's runs the trap while stderr is op's error file.
  exec 4>&2
  # Writes one line there for the cleanup, from a subshell: a write that fails
  # (a closed terminal, or a tee Ctrl-C has killed) then leaves this shell's own
  # output untouched. MEASURED (bash 3.2 and 5.3): after one failed in this
  # shell, its unwritten bytes came out of a later subshell, which SIGPIPE then
  # ended, the key source's report among them.
  # shellcheck disable=SC2329 # run by the trap below
  rks_tell() { (printf '%s\n' "$1" >&4) 2>/dev/null; }
  # shellcheck disable=SC2329 # run by the trap below
  rks_cleanup() {
    # Nothing stops the cleanup until the keychain is gone: a second Ctrl-C
    # could leave the unlocked keychain that holds the release identity on disk
    # and on the list, or cut the list's write short. The key source's report
    # comes after, with Ctrl-C back, so a hook that hangs can still be stopped
    # and nothing it does can keep the keychain alive. No failing command ends
    # it either (under set -e, one ends an EXIT trap on both bashes), nor a
    # line it can't write: a closed terminal, or a tee Ctrl-C has killed, would
    # otherwise end it at its first line to fd 4, before the list is put back.
    set +e
    trap '' INT TERM HUP PIPE
    if $rks_obtaining; then rks_tell "To build without it: bin/package --local --sign adhoc"; fi
    rks_restore
    "$rks_security" delete-keychain "$rks_kc" 2>/dev/null || true
    rm -rf "${rks_work:?}"
    # A key source that failed while getting the key ends the signing with
    # TMPDIR still the folder just removed.
    rks_tmpdir_back
    trap - INT TERM HUP PIPE
    [[ "${RK_KEY_VIA:-}" != remote ]] || rk_signing_done "$RK_SIGNING_NAME" "${rks_outcome[@]}"
  }
  # The caller's TMPDIR, put back once the key is got, and by the cleanup.
  rks_tmpdir="${TMPDIR-}" rks_tmpdir_set="${TMPDIR+set}"
  rks_tmpdir_back() { if [[ -n "$rks_tmpdir_set" ]]; then TMPDIR="$rks_tmpdir"; else unset TMPDIR; fi; }
  # No key has come from anywhere yet: a RK_KEY_VIA the caller left set must not
  # make a refusal, or a signal, report to a key source that was never asked.
  RK_KEY_VIA=""
  trap rks_cleanup EXIT

  # signing-identity stores the file as field `p12` in section `signing`.
  # shellcheck disable=SC2329 # called by rk_signing_obtain
  rks_fetch() {
    op read --account "$rks_account" --out-file "$rks_work/signing.p12" --force "$rks_item/signing/p12" || return
    rks_p12pass="$(op read --account "$rks_account" "$rks_item/password")" || return
  }
  rks_check_list
  rks_quote create-keychain -p "$rks_kcpass" "$rks_kc" \
    || rks_fail "the temporary folder's path can't be handed to security" \
      "the path of the folder for temporary files, TMPDIR, holds a line break or is too long, so macOS's security command can't be given it."
  # Called bare, so set -e holds inside the key source hook, and a status it
  # returns ends the signing unchanged: an app's own codes reach whoever runs
  # bin/package or bin/release.
  rks_p12pass=""
  rks_obtaining=true
  # TMPDIR is the work folder meanwhile, so what getting the key leaves there,
  # op's errors included, goes with it however the signing ends, Ctrl-C too.
  export TMPDIR="$rks_work"
  rk_signing_obtain "$RK_SIGNING_NAME" "$rks_label" "${RK_SIGNING_WHAT:-$rks_label}" rks_fetch "$rks_work/signing.p12"
  rks_tmpdir_back
  rks_obtaining=false
  # Whatever the hook gave is used as given: 1Password is never read again.
  rks_source="${RK_KEY_SOURCE_NAME:-the key source}"
  rks_from="1Password's"
  if [[ "$RK_KEY_VIA" == remote ]]; then
    rks_from="$(printf '%s' "${rks_source:0:1}" | tr '[:lower:]' '[:upper:]')${rks_source:1}'s"
  fi
  [[ -z "${RK_KEY_PASSWORD:-}" ]] || rks_p12pass="$RK_KEY_PASSWORD"
  RK_KEY_PASSWORD=""
  rks_returned="the key source"
  [[ "$RK_KEY_VIA" != remote ]] || rks_returned="$rks_source"
  [[ -f "$rks_work/signing.p12" && -n "$rks_p12pass" ]] \
    || rks_fail "no identity came back" "$rks_returned returned no identity file or no password."
  rks_identity="$RK_RELEASE_SHA1"
  rks_import=(import "$rks_work/signing.p12" -k "$rks_kc" -P "$rks_p12pass" -T /usr/bin/codesign)
  rks_quote "${rks_import[@]}" \
    || rks_fail "the password can't be handed to security" \
      "$rks_from password holds a line break or is too long, so macOS's security command can't be given it safely."

  rks_security_stdin create-keychain -p "$rks_kcpass" "$rks_kc"
  # No auto-lock and no lock on sleep: a keychain that locks mid-run raises a
  # password dialog for a password no one knows.
  "$rks_security" set-keychain-settings "$rks_kc"
  rks_security_stdin unlock-keychain -p "$rks_kcpass" "$rks_kc"
  if ! rks_security_stdin "${rks_import[@]}" >/dev/null; then
    [[ "$RK_KEY_VIA" == remote ]] || exit 1
    rks_fail "the password didn't open the identity" "the password from $rks_source didn't open its identity file."
  fi
  rks_p12pass="" rks_import=()
  rks_security_stdin set-key-partition-list -S apple-tool:,apple:,codesign: -s -k "$rks_kcpass" "$rks_kc" >/dev/null

  # The identity in the file must be the pinned one, wherever it came from. Not
  # `find-identity -v`: MEASURED on macOS 26, it lists no self-signed identity.
  rks_found="$("$rks_security" find-identity -p codesigning "$rks_kc")"
  awk -v pin="$rks_identity" \
    '$1 ~ /^[0-9]+\)$/ && toupper($2) == pin { hit = 1 } END { exit !hit }' <<<"$rks_found" \
    || rks_fail "the identity isn't the pinned one" "$rks_from identity isn't the pinned $rks_identity ($RK_PIN_WHERE)."

  rks_check_list
  "$rks_security" list-keychains -d user -s "${rks_list[@]}" "$rks_kc"

  rks_sign_all "$rks_identity" --keychain "$rks_kc"
  rks_outcome=(signed)
)

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  rk_sign "$@"
fi
