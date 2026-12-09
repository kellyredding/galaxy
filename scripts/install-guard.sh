#!/usr/bin/env bash
#
# install-guard.sh: refuse a tool's `make install` from an agent session when it
# would replace the live Galaxy tools.
#
# A tool's install copies a dev build into BINDIR, links it from LOCAL_BINDIR,
# and for some tools runs the binary's own install, which rewrites hooks and
# skills under $HOME/.claude. By default all three are the live install, which
# every running Claude Code session's hooks call. Installs go through
# `galaxy update --local`, which never runs these targets. An install aimed at
# scratch directories stays allowed.
#
#   scripts/install-guard.sh <tool> <BINDIR> <LOCAL_BINDIR> [--self-install]
#
# --self-install: the tool's install also runs its binary's own install.
# Exit 0 to go ahead; 1 refused; 2 usage.

set -euo pipefail
set -f

ig_usage() {
  echo "usage: scripts/install-guard.sh <tool> <BINDIR> <LOCAL_BINDIR> [--self-install]" >&2
  exit 2
}

[ $# -ge 3 ] && [ $# -le 4 ] || ig_usage
ig_tool="$1"
ig_bindir="$2"
ig_local_bindir="$3"
ig_self_install=false
if [ $# -eq 4 ]; then
  [ "$4" = --self-install ] || ig_usage
  ig_self_install=true
fi

# Claude Code marks every shell it runs; Kelly's terminals and Galaxy's and
# A+'s own panes don't.
[ -n "${CLAUDECODE:-}" ] || exit 0

# A path as the filesystem sees it: symlinks resolved as far as it exists, and
# the rest (which the install would create) normalized by hand.
ig_resolve() {
  local path="$1" out=/ part next IFS=/
  # shellcheck disable=SC2088 # a literal ~ make passed through
  case "$path" in
    "~") path="$HOME" ;;
    "~/"*) path="$HOME/${path#"~/"}" ;;
    /*) ;;
    *) path="$PWD/$path" ;;
  esac
  for part in $path; do
    case "$part" in
      "" | .) ;;
      ..) out="$(dirname "$out")" ;;
      *)
        out="${out%/}/$part"
        if [ -d "$out" ] && next="$(cd -P "$out" 2>/dev/null && pwd -P)"; then
          out="$next"
        fi
        ;;
    esac
  done
  printf '%s\n' "$out"
}

# The account's own home as well as $HOME, so a sandboxed HOME doesn't hide a
# destination spelled out as the real one.
ig_account_home="$(id -P 2>/dev/null | awk -F: '{ print $9 }')" || ig_account_home=""

ig_bindir_real="$(ig_resolve "$ig_bindir")"
ig_local_bindir_real="$(ig_resolve "$ig_local_bindir")"
ig_live=()
for ig_home in "$HOME" "$ig_account_home"; do
  [ -n "$ig_home" ] || continue
  if [ "$ig_bindir_real" = "$(ig_resolve "$ig_home/.claude/galaxy/bin")" ]; then
    ig_live+=("BINDIR is $ig_bindir, the live tools")
  fi
  if [ "$ig_local_bindir_real" = "$(ig_resolve "$ig_home/.local/bin")" ]; then
    ig_live+=("LOCAL_BINDIR is $ig_local_bindir, where the live tools are linked onto PATH")
  fi
done
if $ig_self_install &&
  { [ -z "$ig_account_home" ] || [ "$(ig_resolve "$HOME")" = "$(ig_resolve "$ig_account_home")" ]; }; then
  ig_live+=("HOME is $HOME, whose hooks and skills its own install rewrites")
fi

[ ${#ig_live[@]} -gt 0 ] || exit 0

{
  echo "install-guard: refusing to install $ig_tool from an agent session into the live Galaxy install:"
  printf '  - %s\n' "${ig_live[@]}" | awk '!seen[$0]++'
  echo "Every running Claude Code session's hooks run those tools; this would swap them for an unsigned dev build."
  echo "Install with \`galaxy update --local\` from the checkout instead. To try the install target itself, point"
  echo "PREFIX and LOCAL_BINDIR (and HOME, for a tool that installs its own hooks and skills) at scratch directories."
} >&2
exit 1
