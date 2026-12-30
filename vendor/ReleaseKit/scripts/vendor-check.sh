#!/usr/bin/env bash
# An app's vendored copy of ReleaseKit, in APP/vendor/ReleaseKit, and its
# install.sh. Run through the wrappers bin/vendor writes there:
#
#   vendor/ReleaseKit/bin/check      fails unless every vendored file is the
#                                    tag's (SHA256SUMS) and, for an assembled
#                                    installer, install.sh is the assembly of
#                                    install.app.sh and install-core.sh, and
#                                    the same for scripts/check-disclosure.sh
#                                    when the app has its half;
#                                    names each file that isn't, and each
#                                    line of the app's own that starts a
#                                    build without clean-env (build-lines)
#   vendor/ReleaseKit/bin/assemble   writes install.sh again, after an edit to
#                                    install.app.sh (an assembled installer
#                                    only), and scripts/check-disclosure.sh,
#                                    after one to check-disclosure.app.sh
#
# The app's own releasekit.conf, when it has one, holds its choices
# (settings.sh lists them). settings prints each, its value or its default.
#
# paths prints, one a line, every path of ReleaseKit's tree this release
# vendors: bin/vendor takes these, and check fails on a copy missing one, so a
# copy written by another release's bin/vendor is caught by this one's check.
#
# copy is check without the app's own lines: bin/vendor's look at what it wrote.
#
# Usage: vendor-check.sh check|copy|assemble|settings APP
#        vendor-check.sh paths
set -euo pipefail

rkv_paths() {
  printf '%s\n' scripts test/installer test/forwarder test/saved-env bin/side-by-side bin/keychain-list-guard \
    bin/install-test bin/full-check bin/spec-split bin/clean-env releasekit.mk Package.swift Sources
}
if [[ $# -eq 1 && "$1" == paths ]]; then rkv_paths; exit 0; fi

rkv_usage() { echo "usage: vendor-check.sh check|copy|assemble|settings APP, or paths" >&2; exit 2; }
[[ $# -eq 2 ]] || rkv_usage
rkv_mode="$1"
rkv_app="$2"
rkv_vendor="$rkv_app/vendor/ReleaseKit"
# shellcheck source=SCRIPTDIR/settings.sh
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/settings.sh"

rk_settings_check vendor-check "$rkv_app" || exit 2
rkv_installer="$(rk_setting installer "$rkv_app")"

if [[ "$rkv_mode" == settings ]]; then
  while read -r rkv_key _; do
    printf '%s=%s\n' "$rkv_key" "$(rk_setting "$rkv_key" "$rkv_app")"
  done < <(rk_settings_known)
  exit 0
fi
[[ -d "$rkv_vendor" ]] || { echo "vendor-check: no vendor/ReleaseKit in $rkv_app" >&2; exit 2; }

# VERSION's first line is the tag, its second the tag's commit.
rkv_tag() { head -1 "$rkv_vendor/VERSION" 2>/dev/null | tr -d '[:space:]'; }

# The line the assembly holds the pin in, from install.app.sh's
# RK_CERTIFICATE: the downloaded install.sh runs wherever it is piped in, so
# it never reads the file, where a file planted beside it would be the pin.
# Nothing without one; exits 1, saying why, for one the assembly can't take.
# Usage: rkv_pin_line
rkv_pin_line() {
  local certificate sha1
  certificate="$(rk_install_app_value "$rkv_app" RK_CERTIFICATE)"
  sha1="$(rk_install_app_pin vendor-check "$rkv_app")" || exit 1
  [[ -z "$certificate" ]] || printf "RK_RELEASE_SHA1=%s   # the SHA-1 of install.app.sh's RK_CERTIFICATE, %s\n" "$sha1" "$certificate"
}

# The assembly: a header, then the app's fetch setting, its pin when
# install.app.sh names a certificate, install.app.sh and install-core.sh, each
# less its shebang, inside one { … }. Usage: rkv_assemble PIN-LINE > FILE
rkv_assemble() {
  local tag
  tag="$(rkv_tag)"
  printf '%s\n' \
    '#!/usr/bin/env bash' \
    "# Assembled from install.app.sh and ReleaseKit $tag's install-core.sh" \
    '# (vendor/ReleaseKit/scripts). Edit install.app.sh, then run' \
    '# vendor/ReleaseKit/bin/assemble; vendor/ReleaseKit/bin/check refuses any' \
    '# other edit.' \
    '{' \
    "rki_fetch=$(rk_setting fetch "$rkv_app")   # releasekit.conf's fetch"
  [[ -z "$1" ]] || printf '%s\n' "$1"
  sed '1{/^#!/d;}' "$rkv_app/install.app.sh"
  sed '1{/^#!/d;}' "$rkv_vendor/scripts/install-core.sh"
  printf '}\n'
}

# The check for private details, whole in one file, as a landing may run it as
# a lone copy (README.md, "Private details"). Usage: rkv_assemble_disclosure > FILE
rkv_disclosure="scripts/check-disclosure"
rkv_assemble_disclosure() {
  printf '%s\n' \
    '#!/usr/bin/env bash' \
    "# Assembled from $rkv_disclosure.app.sh and ReleaseKit $(rkv_tag)'s" \
    '# disclosure-core.sh (vendor/ReleaseKit/scripts). Edit the first, then run' \
    '# vendor/ReleaseKit/bin/assemble; vendor/ReleaseKit/bin/check refuses any' \
    '# other edit.'
  sed '1{/^#!/d;}' "$rkv_app/$rkv_disclosure.app.sh"
  cat "$rkv_vendor/scripts/disclosure-core.sh"
}

rkv_need_app_half() {
  [[ "$rkv_installer" == assembled ]] \
    || { echo "vendor-check: releasekit.conf says installer=own: the app keeps its own install.sh, and nothing assembles it" >&2; exit 1; }
  [[ -f "$rkv_app/install.app.sh" ]] || { echo "vendor-check: $rkv_app has no install.app.sh" >&2; exit 1; }
}

case "$rkv_mode" in
  assemble)
    if [[ -f "$rkv_app/$rkv_disclosure.app.sh" ]]; then
      rkv_assemble_disclosure > "$rkv_app/$rkv_disclosure.sh.new"
      chmod 755 "$rkv_app/$rkv_disclosure.sh.new"
      mv -f "$rkv_app/$rkv_disclosure.sh.new" "$rkv_app/$rkv_disclosure.sh"
      echo "vendor-check: wrote $rkv_disclosure.sh"
      [[ "$rkv_installer" == assembled ]] || exit 0
    fi
    rkv_need_app_half
    rkv_pin="$(rkv_pin_line)" || exit 1
    rkv_assemble "$rkv_pin" > "$rkv_app/install.sh.new"
    chmod 755 "$rkv_app/install.sh.new"
    mv -f "$rkv_app/install.sh.new" "$rkv_app/install.sh"
    echo "vendor-check: wrote install.sh"
    ;;
  check|copy)
    rkv_failures=()
    rkv_sums="$rkv_vendor/SHA256SUMS"
    [[ -f "$rkv_sums" ]] || { echo "vendor-check: vendor/ReleaseKit/SHA256SUMS is missing; vendor again" >&2; exit 1; }
    rkv_tag="$(rkv_tag || true)"
    rkv_listed="$(mktemp "${TMPDIR:-/tmp}/releasekit-listed.XXXXXX")"
    rkv_found="$(mktemp "${TMPDIR:-/tmp}/releasekit-found.XXXXXX")"
    trap 'rm -f "${rkv_listed:?}" "${rkv_found:?}"' EXIT
    # One shasum over every listed file that is there, its sums in the list's
    # order in $rkv_found; a process per file is the slow way. When it can't
    # read one, each file is summed alone below, so the refusal is the same.
    rkv_present=()
    while read -r _ rkv_file; do
      [[ ! -f "$rkv_vendor/$rkv_file" ]] || rkv_present+=("$rkv_file")
    done < "$rkv_sums"
    rkv_batched=false
    if (( ${#rkv_present[@]} > 0 )) \
      && (cd "$rkv_vendor" && shasum -a 256 -- "${rkv_present[@]}") 2>/dev/null | cut -d' ' -f1 > "$rkv_found"; then
      rkv_batched=true
      exec 3< "$rkv_found"
    fi
    while read -r rkv_sum rkv_file; do
      printf '%s\n' "$rkv_file" >> "$rkv_listed"
      if [[ ! -f "$rkv_vendor/$rkv_file" ]]; then
        rkv_failures+=("vendor/ReleaseKit/$rkv_file is missing")
        continue
      fi
      if [[ "$rkv_batched" == true ]]; then
        read -r rkv_got <&3 || rkv_got=""
      else
        rkv_got="$(shasum -a 256 "$rkv_vendor/$rkv_file" | cut -d' ' -f1)"
      fi
      if [[ "$rkv_got" != "$rkv_sum" ]]; then
        rkv_failures+=("vendor/ReleaseKit/$rkv_file differs from ReleaseKit ${rkv_tag:-?}'s")
      fi
    done < "$rkv_sums"
    if [[ "$rkv_batched" == true ]]; then exec 3<&-; fi
    # Every path this release vendors, whatever bin/vendor wrote the copy: one
    # from a checkout at another tag took that release's paths. A copy of an
    # untagged commit of main names that commit, as bin/vendor does.
    rkv_release="${rkv_tag:-?}" rkv_another="another tag" rkv_at="${rkv_tag:-the tag}"
    if [[ "$rkv_tag" == main ]]; then
      rkv_commit="$(sed -n 2p "$rkv_vendor/VERSION" | tr -d '[:space:]')"
      rkv_release="main at ${rkv_commit:0:12}" rkv_another="another commit" rkv_at="main's ${rkv_commit:0:12}"
    fi
    while IFS= read -r rkv_path; do
      [[ -e "$rkv_vendor/$rkv_path" ]] \
        || rkv_failures+=("vendor/ReleaseKit/$rkv_path is missing, though ReleaseKit $rkv_release vendors it: this copy was vendored from a checkout at $rkv_another; vendor again from a checkout at $rkv_at")
    done < <(rkv_paths)
    (cd "$rkv_vendor" && find . -type f ! -path ./SHA256SUMS | sed 's|^\./||') > "$rkv_found"
    while IFS= read -r rkv_file; do
      rkv_failures+=("vendor/ReleaseKit/$rkv_file is not ReleaseKit ${rkv_tag:-?}'s")
    done < <(LC_ALL=C comm -13 <(LC_ALL=C sort "$rkv_listed") <(LC_ALL=C sort "$rkv_found"))
    rkv_vendored_as="assembled"
    [[ -f "$rkv_vendor/scripts/install-core.sh" ]] || rkv_vendored_as="own"
    if [[ "$rkv_vendored_as" != "$rkv_installer" ]]; then
      rkv_failures+=("vendor/ReleaseKit was vendored for installer=$rkv_vendored_as, but releasekit.conf says installer=$rkv_installer: vendor again")
    elif [[ "$rkv_installer" == assembled ]]; then
      if [[ ! -f "$rkv_app/install.app.sh" ]]; then
        rkv_failures+=("install.app.sh is missing: an assembled install.sh is made from it")
      elif ! rkv_pin="$(rkv_pin_line 2>"$rkv_found")"; then
        rkv_failures+=("$(sed 's/^vendor-check: //' "$rkv_found")")
      elif [[ ! -f "$rkv_app/install.sh" ]] || ! cmp -s <(rkv_assemble "$rkv_pin") "$rkv_app/install.sh"; then
        # The pin named first, when it is what differs.
        rkv_held="$(sed -n '1,8{s/^RK_RELEASE_SHA1=\([^ ]*\) .*/\1/p;}' "$rkv_app/install.sh" 2>/dev/null || true)"
        rkv_want="${rkv_pin#RK_RELEASE_SHA1=}"
        rkv_want="${rkv_want%% *}"
        if [[ "$rkv_held" != "$rkv_want" ]]; then
          rkv_failures+=("install.sh pins certificate SHA-1 ${rkv_held:-none}, but install.app.sh's RK_CERTIFICATE, $(rk_install_app_value "$rkv_app" RK_CERTIFICATE), is ${rkv_want:-none}: run vendor/ReleaseKit/bin/assemble")
        fi
        rkv_failures+=("install.sh differs from its assembly of install.app.sh and install-core.sh: edit install.app.sh, then run vendor/ReleaseKit/bin/assemble")
      fi
    fi
    if [[ -f "$rkv_app/$rkv_disclosure.app.sh" ]] \
      && ! cmp -s <(rkv_assemble_disclosure) "$rkv_app/$rkv_disclosure.sh"; then
      rkv_failures+=("$rkv_disclosure.sh differs from its assembly of check-disclosure.app.sh and disclosure-core.sh: edit check-disclosure.app.sh, then run vendor/ReleaseKit/bin/assemble")
    fi
    rkv_lines_status=0
    if [[ "$rkv_mode" == check && -f "$rkv_vendor/scripts/build-lines" ]]; then
      bash "$rkv_vendor/scripts/build-lines" "$rkv_app" >"$rkv_found" || rkv_lines_status=$?
      while IFS= read -r rkv_line; do rkv_failures+=("$rkv_line"); done < "$rkv_found"
      case "$rkv_lines_status" in
        0|1) ;;
        3) echo "vendor-check: git can't list this app's files, so its build lines weren't looked at" ;;
        *) rkv_failures+=("the app's build lines couldn't be read") ;;
      esac
    fi
    if (( ${#rkv_failures[@]} > 0 )); then
      printf 'vendor-check: %s\n' "${rkv_failures[@]}" >&2
      exit 1
    fi
    if [[ "$rkv_installer" == assembled ]]; then
      echo "vendor-check: vendor/ReleaseKit is ReleaseKit $rkv_tag's, and install.sh is its assembly"
    else
      echo "vendor-check: vendor/ReleaseKit is ReleaseKit $rkv_tag's; install.sh is the app's own"
    fi
    ;;
  *) rkv_usage ;;
esac
