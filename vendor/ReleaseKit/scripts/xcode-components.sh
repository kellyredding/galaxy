# shellcheck shell=bash
# Xcode's components an app's build needs (RK_XCODE_COMPONENTS), each asked of
# xcodebuild -showComponent and refused unless it says "Status: installed".
# Sourced by package-core.sh: its preflight asks every time, and its
# --xcode-components, which releasekit.mk's releasekit-xcode-components runs
# for a build target that depends on it, trusts a pass already stamped for this
# Xcode, so a build pays for xcodebuild's start-up once an Xcode, not once a
# build. Every name here starts with rk_xcode_ or rkx_, its locals' too.
#
# A pass is stamped, one file a component, in a folder for the Xcode it passed
# on:
#
#   ~/Library/Caches/ReleaseKit/xcode-components/XCODE/COMPONENT
#
# XCODE a checksum of that Xcode's folder (DEVELOPER_DIR, else xcode-select -p)
# and of its version.plist, both of which the file holds too, so another Xcode,
# or this one updated, asks again. Only a check that found the component
# installed writes one, and a stamp, its folders and the store are trusted and
# written only when they are this user's alone and no link. An Xcode with no
# version.plist beside its folder is asked every time. Under RK_SANDBOX, the
# marker every test harness sets, nothing is stamped or trusted unless HOME is
# a sandbox, not this account's own home (RK_REAL_HOME stands in for that in
# ReleaseKit's own tests), so no test reads or writes the real one.

# The store, under HOME: per user, outside every checkout.
rk_xcode_store() { printf '%s\n' "$HOME/Library/Caches/ReleaseKit/xcode-components"; }

# Usage: rk_xcode_components_named WHO: 0 when RK_XCODE_COMPONENTS holds only
# components' names; 1, saying so on stderr as "WHO: ...", otherwise.
rk_xcode_components_named() {
  local rkx_words=() rkx_word
  read -r -a rkx_words <<<"${RK_XCODE_COMPONENTS:-}"
  for rkx_word in ${rkx_words[@]+"${rkx_words[@]}"}; do
    [[ "$rkx_word" =~ ^[A-Za-z0-9._-]+$ ]] \
      || { echo "$1: RK_XCODE_COMPONENTS takes the names of Xcode's components, not '$rkx_word'" >&2; return 1; }
  done
}

# Usage: rk_xcode_components_check WHO NAME [--stamped]
# 0 when each of RK_XCODE_COMPONENTS is installed in this machine's Xcode,
# each pass stamped; at the first that isn't, 1, saying so on stderr as "WHO:
# this machine can't build NAME: ..." with how to get it. With --stamped, a
# component stamped for this Xcode isn't asked again. The caller has held the
# words to rk_xcode_components_named.
rk_xcode_components_check() {
  local rkx_who="$1" rkx_name="$2" rkx_trust=false rkx_xcode="" rkx_dir="" rkx_words=() rkx_component rkx_shown
  [[ "${3:-}" != --stamped ]] || rkx_trust=true
  read -r -a rkx_words <<<"${RK_XCODE_COMPONENTS:-}"
  (( ${#rkx_words[@]} > 0 )) || return 0
  if rkx_home_stamps && rkx_xcode="$(rkx_xcode)"; then
    rkx_dir="$(rk_xcode_store)/$(printf '%s\n' "$rkx_xcode" | shasum -a 256 | cut -c 1-16)"
  fi
  for rkx_component in "${rkx_words[@]}"; do
    if $rkx_trust && [[ -n "$rkx_dir" ]] && rkx_stamped "$rkx_dir" "$rkx_component" "$rkx_xcode"; then
      continue
    fi
    # Each answer captured before it is matched: under pipefail, `| grep -q`
    # exits on its match, and xcodebuild dies of SIGPIPE writing the lines after.
    rkx_shown="$(xcodebuild -showComponent "$rkx_component" </dev/null 2>&1)" || rkx_shown=""
    if [[ "$rkx_shown" != *$'\n'"Status: installed"* && "$rkx_shown" != "Status: installed"* ]]; then
      echo "$rkx_who: this machine can't build $rkx_name: Xcode's $rkx_component component isn't installed. Run: xcodebuild -downloadComponent $rkx_component." >&2
      return 1
    fi
    [[ -z "$rkx_dir" ]] || rkx_stamp "$rkx_dir" "$rkx_component" "$rkx_xcode"
  done
}

# Usage: rkx_home_stamps: 0 unless RK_SANDBOX is set and HOME is this
# account's own home, or can't be told from it. This account's home comes
# from the password database through bash's ~name for the name id -un gives,
# never from HOME; only a name of these characters is expanded, so eval runs
# nothing else, and never one that starts with - or is all digits (~- is
# OLDPWD, ~0 PWD).
rkx_home_stamps() {
  local rkx_real="${RK_REAL_HOME:-}" rkx_user
  [[ -n "${RK_SANDBOX:-}" ]] || return 0
  if [[ -z "$rkx_real" ]]; then
    rkx_user="$(id -un 2>/dev/null)" || rkx_user=""
    case "$rkx_user" in
      '' | -* | *[!A-Za-z0-9._-]*) ;;
      *[!0-9]*) eval "rkx_real=~$rkx_user" ;;
    esac
  fi
  [[ "$rkx_real" == /* && -d "$rkx_real" && -d "$HOME" ]] \
    && [[ "$(cd -P "$HOME" && pwd -P)" != "$(cd -P "$rkx_real" && pwd -P)" ]]
}

# Usage: rkx_xcode: this Xcode's folder and its version.plist's checksum, a
# line each; 1, printing nothing, when either can't be read.
rkx_xcode() {
  local rkx_developer rkx_sum
  rkx_developer="${DEVELOPER_DIR:-$(xcode-select -p 2>/dev/null || true)}"
  [[ "$rkx_developer" == /* && -f "$rkx_developer/../version.plist" ]] || return 1
  rkx_sum="$(shasum -a 256 <"$rkx_developer/../version.plist" 2>/dev/null)" || return 1
  printf 'xcode %s\nversion.plist %s\n' "$rkx_developer" "${rkx_sum%% *}"
}

# Usage: rkx_private PATH: PATH is there, no link, this user's, and neither
# its group nor anyone else may write it.
rkx_private() {
  local rkx_mode
  [[ -e "$1" && ! -L "$1" && -O "$1" ]] || return 1
  rkx_mode="$(stat -f %Lp "$1" 2>/dev/null)" || return 1
  (( (8#$rkx_mode & 8#022) == 0 ))
}

# Usage: rkx_stamped FOLDER COMPONENT XCODE: FOLDER/COMPONENT holds XCODE, and
# it, FOLDER, the store and the folder above it are this user's alone.
rkx_stamped() {
  local rkx_store="${1%/*}"
  rkx_private "${rkx_store%/*}" && rkx_private "$rkx_store" && rkx_private "$1" \
    && [[ -f "$1/$2" ]] && rkx_private "$1/$2" && [[ "$(<"$1/$2")" == "$3" ]]
}

# Usage: rkx_stamp FOLDER COMPONENT XCODE: writes XCODE to FOLDER/COMPONENT,
# by rename, in folders made this user's alone; where it can't, it writes
# nothing and says nothing, and the next check asks again.
rkx_stamp() {
  local rkx_store="${1%/*}" rkx_folder rkx_tmp
  mkdir -p "${rkx_store%/*/*}" 2>/dev/null || true
  for rkx_folder in "${rkx_store%/*}" "$rkx_store" "$1"; do
    [[ -d "$rkx_folder" ]] || mkdir -m 700 "$rkx_folder" 2>/dev/null || true
    rkx_private "$rkx_folder" || return 0
  done
  rkx_tmp="$(mktemp "$1/.$2.XXXXXX" 2>/dev/null)" || return 0
  if printf '%s\n' "$3" >"$rkx_tmp" && chmod 600 "$rkx_tmp" && mv -f "$rkx_tmp" "$1/$2"; then
    return 0
  fi
  rm -f "${rkx_tmp:?}"
}
