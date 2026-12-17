# shellcheck shell=bash
# A gate's record (README.md, "A gate's record"): what scripts/gate-record
# writes when a gate passes on a clean tree, and what bin/package and
# bin/release read to trust it for that exact commit rather than run the gate
# again. Sourced by package-core.sh, release-core.sh and gate-record. Every
# name here starts with rk_gate_ or rkg_, its locals' too.
#
# A record is one file, ~/Library/Caches/ReleaseKit/gate-records/COMMIT/GATE,
# this user's alone, holding:
#
#   ReleaseKit gate record 1
#   gate GATE
#   commit COMMIT            the full commit the gate ran on
#   tree clean
#   kit TAG COMMIT           vendor/ReleaseKit/VERSION's two lines
#   covers TARGET...         the targets the gate ran, which it vouches for too
#   passed SECONDS           when it passed, seconds since the epoch
#   toolchain
#   LINE...                  bin/package --toolchain's lines (rk_gate_toolchain)
#
# It is trusted only when its commit is the tree's, its kit and toolchain this
# machine's now, and it and every folder of the store are this user's alone.

# The store, under HOME: per user, outside every checkout.
rk_gate_store() { printf '%s\n' "$HOME/Library/Caches/ReleaseKit/gate-records"; }

# Usage: rk_gate_kit SCRIPTS: the kit SCRIPTS belongs to, as its VERSION names
# it (tag and commit), or "unvendored" outside an app.
rk_gate_kit() {
  local rkg_tag="" rkg_commit=""
  if [[ -f "$1/../VERSION" ]]; then
    { read -r rkg_tag || true; read -r rkg_commit || true; } <"$1/../VERSION"
  fi
  printf '%s %s\n' "${rkg_tag:-unvendored}" "${rkg_commit:--}"
}

# What the app's checks and build depend on beyond the commit, one fact a line:
# macOS, Xcode's folder, TOOLCHAINS, the SDK, swift, and each of RK_TOOLS, then
# each tool the kit itself runs a gate with (rk_gate_kit_tools) that RK_TOOLS
# leaves out, where it resolves, links followed, with that file's size and
# time; a tool named twice, once. A tool that isn't there is "none".
# Usage: rk_gate_toolchain
rk_gate_kit_tools="make"
rk_gate_toolchain() {
  local rkg_tool rkg_path rkg_real rkg_said rkg_seen=" "
  printf 'macos %s %s\n' "$(sw_vers -productVersion 2>/dev/null || true)" "$(sw_vers -buildVersion 2>/dev/null || true)"
  printf 'developer-dir %s\n' "${DEVELOPER_DIR:-$(xcode-select -p 2>/dev/null || true)}"
  printf 'toolchains %s\n' "${TOOLCHAINS:--}"
  printf 'sdk %s %s\n' "$(xcrun --show-sdk-path 2>/dev/null || true)" "$(xcrun --show-sdk-build-version 2>/dev/null || true)"
  # Captured whole: piped to head, swift could die of SIGPIPE under pipefail.
  rkg_said="$(swift --version 2>/dev/null || true)"
  printf 'swift %s\n' "${rkg_said%%$'\n'*}"
  for rkg_tool in ${RK_TOOLS:-} $rk_gate_kit_tools; do
    [[ "$rkg_seen" != *" $rkg_tool "* ]] || continue
    rkg_seen+="$rkg_tool "
    rkg_path="$(command -v "$rkg_tool" 2>/dev/null || true)"
    if [[ "$rkg_path" != /* ]]; then
      printf 'tool %s none\n' "$rkg_tool"
      continue
    fi
    rkg_real="$(realpath "$rkg_path" 2>/dev/null || echo "$rkg_path")"
    printf 'tool %s %s %s\n' "$rkg_tool" "$rkg_real" "$(stat -f '%z %m' "$rkg_real" 2>/dev/null || echo none)"
  done
}

# Usage: rk_gate_why: why a gate make ran here and now, in the app's root,
# wouldn't run as the Makefile says, and what to change, as "WHY. CHANGE", or
# nothing when it would. Asks make itself, through releasekit.mk's
# releasekit-gate-why, which reads make's options and RK_GATE_VARIABLES as a
# gate's last line does. A Makefile without that target says nothing.
rk_gate_why() {
  local rkg_file rkg_why="" rkg_change=""
  rkg_file="$(mktemp "${TMPDIR:-/tmp}/releasekit-gate-why.XXXXXX")" || return 0
  RK_GATE_WHY="$rkg_file" make --no-print-directory -s releasekit-gate-why </dev/null >/dev/null 2>&1 || : >"$rkg_file"
  { IFS= read -r rkg_why || true; IFS= read -r rkg_change || true; } <"$rkg_file"
  rm -f "${rkg_file:?}"
  [[ -z "$rkg_why" ]] || printf '%s. %s\n' "$rkg_why" "$rkg_change"
}

# Usage: rk_gate_name WORD: WORD can name a gate or a target it covers.
rk_gate_name() { [[ "$1" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]]; }

# Usage: rk_gate_private PATH: PATH is there, no link, this user's, and
# neither its group nor anyone else may write it.
rk_gate_private() {
  local rkg_mode
  [[ -e "$1" && ! -L "$1" && -O "$1" ]] || return 1
  rkg_mode="$(stat -f %Lp "$1" 2>/dev/null)" || return 1
  (( (8#$rkg_mode & 8#022) == 0 ))
}

# Usage: rk_gate_trusted TARGET COMMIT KIT TOOLCHAIN [SINCE]
# 0 when a record for COMMIT, written by this KIT with this TOOLCHAIN, no
# earlier than SINCE (seconds since the epoch, 0 by default), is of TARGET or
# covers it; 1 otherwise, saying nothing.
rk_gate_trusted() {
  local rkg_target="$1" rkg_commit="$2" rkg_kit="$3" rkg_toolchain="$4" rkg_since="${5:-0}"
  local rkg_store rkg_file
  [[ "$rkg_commit" =~ ^[0-9a-f]{40}$ ]] || return 1
  rkg_store="$(rk_gate_store)"
  rk_gate_private "${rkg_store%/*}" || return 1
  rk_gate_private "$rkg_store" || return 1
  rk_gate_private "$rkg_store/$rkg_commit" || return 1
  for rkg_file in "$rkg_store/$rkg_commit"/*; do
    if [[ -f "$rkg_file" ]] && rk_gate_private "$rkg_file" \
       && rkg_holds "$rkg_file" "$rkg_target" "$rkg_commit" "$rkg_kit" "$rkg_toolchain" "$rkg_since"; then
      return 0
    fi
  done
  return 1
}

# Usage: rkg_holds FILE TARGET COMMIT KIT TOOLCHAIN SINCE
rkg_holds() {
  local rkg_gate="${1##*/}" rkg_lines=() rkg_line rkg_covers rkg_passed
  rk_gate_name "$rkg_gate" || return 1
  while IFS= read -r rkg_line || [[ -n "$rkg_line" ]]; do rkg_lines+=("$rkg_line"); done <"$1" || return 1
  (( ${#rkg_lines[@]} >= 8 )) || return 1
  [[ "${rkg_lines[0]}" == "ReleaseKit gate record 1" && "${rkg_lines[1]}" == "gate $rkg_gate" \
     && "${rkg_lines[2]}" == "commit $3" && "${rkg_lines[3]}" == "tree clean" && "${rkg_lines[4]}" == "kit $4" \
     && "${rkg_lines[5]}" == "covers"* && "${rkg_lines[7]}" == toolchain ]] || return 1
  [[ "${rkg_lines[6]}" =~ ^passed\ ([0-9]+)$ ]] || return 1
  rkg_passed="${BASH_REMATCH[1]}"
  (( 10#$rkg_passed >= 10#$6 )) || return 1
  [[ "$(printf '%s\n' "${rkg_lines[@]:8}")" == "$5" ]] || return 1
  rkg_covers=" ${rkg_lines[5]#covers} "
  [[ "$2" == "$rkg_gate" || "$rkg_covers" == *" $2 "* ]]
}

# Usage: rk_gate_write GATE COMMIT KIT TOOLCHAIN [COVERED]...
# Writes GATE's record for COMMIT, by rename, in folders made this user's
# alone; folders of commits untouched for 30 days go. 1, saying why on
# stderr, when the store isn't this user's alone or can't be written.
rk_gate_write() {
  local rkg_gate="$1" rkg_commit="$2" rkg_kit="$3" rkg_toolchain="$4" rkg_store rkg_dir rkg_tmp rkg_word
  shift 4
  rkg_store="$(rk_gate_store)"
  rkg_dir="$rkg_store/$rkg_commit"
  mkdir -p "${rkg_store%/*/*}" 2>/dev/null || true
  for rkg_word in "${rkg_store%/*}" "$rkg_store" "$rkg_dir"; do
    [[ -d "$rkg_word" ]] || mkdir -m 700 "$rkg_word" 2>/dev/null || true
    rk_gate_private "$rkg_word" || { echo "$rkg_word isn't this user's alone" >&2; return 1; }
  done
  rkg_tmp="$(mktemp "$rkg_dir/.$rkg_gate.XXXXXX")" || { echo "couldn't write in $rkg_dir" >&2; return 1; }
  if ! {
    printf '%s\n' "ReleaseKit gate record 1" "gate $rkg_gate" "commit $rkg_commit" "tree clean" "kit $rkg_kit"
    printf 'covers %s\n' "$*"
    printf 'passed %s\n' "$(date +%s)"
    printf 'toolchain\n%s\n' "$rkg_toolchain"
  } >"$rkg_tmp" || ! chmod 600 "$rkg_tmp" || ! mv -f "$rkg_tmp" "$rkg_dir/$rkg_gate"; then
    rm -f "${rkg_tmp:?}"
    echo "couldn't write $rkg_dir/$rkg_gate" >&2
    return 1
  fi
  touch "$rkg_dir"
  find "$rkg_store" -mindepth 1 -maxdepth 1 -type d -mtime +30 -exec rm -rf {} + 2>/dev/null || true
}
