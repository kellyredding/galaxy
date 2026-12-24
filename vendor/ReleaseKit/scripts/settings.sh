# shellcheck shell=bash
# The app's choices: releasekit.conf at its root, optional, one KEY=VALUE a
# line, with # comments and blank lines. Each is one of a few values ReleaseKit
# knows; an app's names, paths and lists are RK_ variables its scripts set
# instead. Sourced by every core and by vendor-check.sh. README.md, "Settings
# and hooks", lists each.
#
#   installer=assembled|own            default assembled
#   wrapped=true|false                 default true
#   hardened_runtime=none|bundles|all  default none
#   fetch=gh|curl                      default gh
#   local_sign=op|auto                 default op

# The app's name in words, the same in every core and every file another app
# installs (an approval source's lines): RK_DISPLAY_NAME, else RK_TOOL, else
# "this app". Usage: rk_app_name
rk_app_name() { printf '%s' "${RK_DISPLAY_NAME:-${RK_TOOL:-this app}}"; }

# Each setting, then every value it takes, its default first.
rk_settings_known() {
  printf '%s\n' \
    'installer assembled own' \
    'wrapped true false' \
    'hardened_runtime none bundles all' \
    'fetch gh curl' \
    'local_sign op auto'
}

# The architectures RK_ARCHS lists (default arm64) as people know them, joined
# with "or": "Apple Silicon or Intel". Returns 2, saying so, for a word that
# isn't arm64 or x86_64. Usage: rk_archs_named WHO
rk_archs_named() {
  local who="$1" arch named=""
  for arch in ${RK_ARCHS:-arm64}; do
    case "$arch" in
      arm64) named+="${named:+ or }Apple Silicon" ;;
      x86_64) named+="${named:+ or }Intel" ;;
      *) printf '%s: RK_ARCHS takes arm64 and x86_64, not %s\n' "$who" "$arch" >&2; return 2 ;;
    esac
  done
  [[ -n "$named" ]] || { printf '%s: RK_ARCHS names no architecture\n' "$who" >&2; return 2; }
  printf '%s' "$named"
}

# The SHA-1 of the DER certificate FILE, upper case without colons: what the
# installer and verification hash a signature's extracted certificate to.
# Returns 1, printing nothing, when FILE isn't one.
# Usage: rk_certificate_sha1 FILE
rk_certificate_sha1() {
  [[ -f "$1" ]] || return 1
  /usr/bin/openssl x509 -inform DER -noout -in "$1" >/dev/null 2>&1 || return 1
  shasum -a 1 "$1" | cut -d' ' -f1 | tr '[:lower:]' '[:upper:]'
}

# NAME's value as the install.app.sh of the app at ROOT sets it, read by
# sourcing that file alone in a shell of nothing else, its output discarded;
# nothing without the file or the name. So install.app.sh sets names and
# defines hooks, and runs nothing else at its top level.
# Usage: rk_install_app_value ROOT NAME
rk_install_app_value() {
  [[ -f "$1/install.app.sh" ]] || return 0
  # shellcheck disable=SC2016 # expanded by the shell it starts
  env -i HOME="${HOME:-}" PATH=/usr/bin:/bin bash -c 'set +eu; . "$1" >/dev/null 2>&1; printf "%s" "${!2-}"' \
    _ "$1/install.app.sh" "$2"
}

# Each NAME's value as rk_install_app_value reads it, all from one shell, in
# order, each ended by a NUL byte; nothing without the file.
# Usage: rk_install_app_values ROOT NAME...
rk_install_app_values() {
  local root="$1"
  shift
  [[ -f "$root/install.app.sh" ]] || return 0
  # shellcheck disable=SC2016 # expanded by the shell it starts
  env -i HOME="${HOME:-}" PATH=/usr/bin:/bin bash -c \
    'set +eu; . "$1" >/dev/null 2>&1; shift; for rkv_name in "$@"; do printf "%s\0" "${!rkv_name-}"; done' \
    _ "$root/install.app.sh" "$@"
}

# Each NAME the app sets once, in an assembled installer's install.app.sh,
# where the installer needs it, for the script that sources this too: unset
# or empty where the script sees it, it takes install.app.sh's value. Set in
# both, the two must be the same words, or it returns 2, saying so as WHO, so
# the build and the installer never disagree. Nothing with installer=own, no
# install.app.sh or no ROOT: the app sets each where its scripts see it. The
# file is read once, in one shell, for every NAME.
# Usage: rk_settings_from_installer WHO ROOT NAME...
rk_settings_from_installer() {
  local who="$1" root="$2" name here there here_words there_words rksf_values=() rksf_i=0
  shift 2
  [[ -n "$root" && "$(rk_setting installer "$root")" == assembled && -f "$root/install.app.sh" ]] || return 0
  while IFS= read -r -d '' there; do rksf_values+=("$there"); done < <(rk_install_app_values "$root" "$@")
  for name in "$@"; do
    there="${rksf_values[rksf_i]-}"
    rksf_i=$((rksf_i + 1))
    [[ -n "${there//[[:space:]]/}" ]] || continue
    here="${!name-}"
    read -r -a here_words <<<"$here"
    read -r -a there_words <<<"$there"
    if [[ -z "${here//[[:space:]]/}" ]]; then
      printf -v "$name" '%s' "$there"
    elif [[ "${here_words[*]}" != "${there_words[*]}" ]]; then
      printf "%s: %s is '%s' in the app's settings but '%s' in install.app.sh: set it once, in install.app.sh, which %s reads it from.\n" \
        "$who" "$name" "$here" "$there" "$who" >&2
      return 2
    fi
  done
}

# The names an assembled installer's install.app.sh shares with the app's
# scripts, which the app sets once, there: the app's names, where it runs,
# what it installs, the identity its installer may pin by name and whether it
# registers its bundles with Launch Services. The pin itself is not among
# them: RK_CERTIFICATE is read where signing reads it (signing-env.sh), from
# the same app's install.app.sh, and RK_RELEASE_SHA1, which bin/assemble
# writes, never.
rk_settings_shared_names() {
  printf '%s\n' RK_TOOL RK_DISPLAY_NAME RK_REPO RK_ASSET RK_IDENTITY RK_MIN_MACOS RK_ARCHS \
    RK_BINARIES RK_HELPERS RK_PRIVACY_GRANTS RK_LAUNCH_SERVICES
}

# The shared names (rk_settings_shared_names) from the install.app.sh of the
# app at ROOT, as rk_settings_from_installer takes them, read in one shell:
# first thing in bin/package, bin/release and bin/signing-identity, and in
# signing-env.sh for sign.sh and an app's own signing script. Once a run: again
# for the same ROOT, it reads nothing. Returns 2, saying so as WHO, for a name
# set to other words in the app's settings. Usage: rk_settings_shared WHO ROOT
rk_settings_shared() {
  [[ -z "$2" || "${rk_settings_shared_root-}" != "$2" ]] || return 0
  local rkss_names=() rkss_name
  while IFS= read -r rkss_name; do rkss_names+=("$rkss_name"); done < <(rk_settings_shared_names)
  rk_settings_from_installer "$1" "$2" "${rkss_names[@]}" || return 2
  rk_settings_shared_root="$2"
}

# The root of the app whose install.app.sh a script of the app's own reads
# the shared names and signing's pin from, through a core it sources
# (signing-env.sh, device-push.sh), whose releasekit.conf sign.sh reads, and
# that a path of the app's is under (rk_settings_app_path): RK_ROOT when set;
# else the app these scripts are vendored into, found from where
# this file is (APP/vendor/ReleaseKit/scripts), never from the working
# directory. Nothing in ReleaseKit's own checkout, which is no app's.
# Usage: rk_settings_app_root
rk_settings_app_root() {
  local rksa_dir
  if [[ -n "${RK_ROOT:-}" ]]; then printf '%s' "$RK_ROOT"; return 0; fi
  rksa_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
  [[ "$rksa_dir" == */vendor/ReleaseKit/scripts ]] || return 0
  printf '%s' "${rksa_dir%/vendor/ReleaseKit/scripts}"
}

# PATH, a file of the app's that its settings name (RK_CERTIFICATE,
# RK_ENTITLEMENTS' plists): as it is when absolute; else under the root
# rk_settings_app_root finds, never the working directory, wherever the
# script runs from. Under the working directory only in ReleaseKit's own
# checkout without RK_ROOT, as before. Usage: rk_settings_app_path PATH
rk_settings_app_path() {
  local rksp_root
  if [[ "$1" == /* ]]; then printf '%s' "$1"; return 0; fi
  rksp_root="$(rk_settings_app_root)"
  printf '%s/%s' "${rksp_root:-$PWD}" "$1"
}

# The shared names (rk_settings_shared) from the install.app.sh of the app
# rk_settings_app_root finds, first thing in a core that names the app;
# nothing when it finds none. Returns 2, saying so as WHO, as
# rk_settings_shared does. Usage: rk_settings_shared_app WHO
rk_settings_shared_app() {
  local rkss_root
  rkss_root="$(rk_settings_app_root)"
  [[ -z "$rkss_root" ]] || rk_settings_shared "$1" "$rkss_root"
}

# The pin the installer of the app at ROOT holds: the SHA-1 of the certificate
# its install.app.sh names in RK_CERTIFICATE, under ROOT, or its
# RK_RELEASE_SHA1; nothing when it pins nothing. Returns 2, saying why on
# stderr as WHO, when it names both, a path outside ROOT, a file that isn't
# there or one that isn't a DER certificate. Usage: rk_install_app_pin WHO ROOT
rk_install_app_pin() {
  local who="$1" root="$2" certificate sha1
  certificate="$(rk_install_app_value "$root" RK_CERTIFICATE)"
  sha1="$(rk_install_app_value "$root" RK_RELEASE_SHA1)"
  if [[ -z "$certificate" ]]; then printf '%s' "$sha1"; return 0; fi
  if [[ -n "$sha1" ]]; then
    echo "$who: install.app.sh sets both RK_CERTIFICATE and RK_RELEASE_SHA1: keep RK_CERTIFICATE alone, and bin/assemble writes its SHA-1." >&2
    return 2
  fi
  if [[ "$certificate" == /* || "/$certificate/" == */../* ]]; then
    echo "$who: install.app.sh's RK_CERTIFICATE is $certificate: it takes a path under the app's root." >&2
    return 2
  fi
  if [[ ! -f "$root/$certificate" ]]; then
    echo "$who: install.app.sh's RK_CERTIFICATE names $certificate, which isn't there." >&2
    return 2
  fi
  rk_certificate_sha1 "$root/$certificate" || { echo "$who: $certificate isn't a DER certificate." >&2; return 2; }
}

# The conf file of the app at ROOT, or nothing without a ROOT.
# Usage: rk_settings_file ROOT
rk_settings_file() { [[ -z "$1" ]] || printf '%s/releasekit.conf' "$1"; }

# Prints the setting's value from ROOT's releasekit.conf, or its default.
# Usage: rk_setting KEY ROOT
rk_setting() {
  local key="$1" conf value="" line default="" rks_known=()
  conf="$(rk_settings_file "$2")"
  if [[ -f "$conf" ]]; then
    while IFS= read -r line || [[ -n "$line" ]]; do
      [[ "$line" == "$key="* ]] && value="${line#*=}"
    done < "$conf"
  fi
  while IFS=$' \t\n' read -r -a rks_known; do
    if [[ "${rks_known[0]-}" == "$key" ]]; then default="${rks_known[1]-}"; fi
  done < <(rk_settings_known)
  printf '%s' "${value:-$default}"
}

# Returns 2, naming each line of ROOT's releasekit.conf that isn't a setting
# and a value it takes. Usage: rk_settings_check WHO ROOT
rk_settings_check() {
  local who="$1" conf line key value bad=() known rksc_known=() rksc_i rksc_hit rksc_takes=""
  conf="$(rk_settings_file "$2")"
  [[ -f "$conf" ]] || return 0
  known="$(rk_settings_known)"
  while IFS= read -r line || [[ -n "$line" ]]; do
    case "$line" in ''|'#'*) continue ;; esac
    key="${line%%=*}"
    value="${line#*=}"
    rksc_hit=false
    if [[ "$line" == *=* ]]; then
      while IFS=$' \t\n' read -r -a rksc_known; do
        [[ "${rksc_known[0]-}" == "$key" ]] || continue
        for ((rksc_i = 1; rksc_i < ${#rksc_known[@]}; rksc_i++)); do
          if [[ "${rksc_known[rksc_i]}" == "$value" ]]; then rksc_hit=true; fi
        done
      done <<<"$known"
    fi
    $rksc_hit || bad+=("$line")
  done < "$conf"
  (( ${#bad[@]} == 0 )) && return 0
  printf '%s: releasekit.conf: not a setting: %s\n' "$who" "${bad[@]}" >&2
  while IFS=$' \t\n' read -r -a rksc_known; do
    rksc_takes+="${rksc_takes:+, }${rksc_known[0]}="
    for ((rksc_i = 1; rksc_i < ${#rksc_known[@]}; rksc_i++)); do
      rksc_takes+="${rksc_known[rksc_i]}${rksc_known[rksc_i + 1]+|}"
    done
  done <<<"$known"
  printf '%s: it takes %s\n' "$who" "$rksc_takes" >&2
  return 2
}
