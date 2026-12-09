#!/usr/bin/env bash
#
# check-install-guard.sh: every tool's `make install` refuses an agent session
# aimed at the live install, and installs anywhere else (scripts/install-guard.sh).
#
# Every install here runs with HOME and the destinations in a scratch directory,
# so a broken guard puts nothing where it matters. A stand-in `crystal` and
# `shards` first on PATH fail any build; the allowed installs skip the tools'
# check and build (make -o) and copy a stub binary instead.

set -euo pipefail

cd "$(dirname "$0")/.."
unset MAKEFLAGS MFLAGS MAKELEVEL

sandbox="$(mktemp -d)"
trap 'rm -rf "${sandbox:?}"' EXIT
mkdir -p "$sandbox/stubs" "$sandbox/home/.claude"
for cig_cmd in crystal shards; do
  # shellcheck disable=SC2016 # the stub's own $0 and $*
  printf '#!/bin/sh\necho "$0 $*" >> "%s/built"\nexit 1\n' "$sandbox" > "$sandbox/stubs/$cig_cmd"
  chmod +x "$sandbox/stubs/$cig_cmd"
done

failures=0
cig_ok() { echo "  ok: $*"; }
cig_fail() { echo "  FAIL: $*"; failures=$((failures + 1)); }

# make with the sandbox's HOME and stubs, as an agent session when
# cig_agent=1 and with CLAUDECODE unset otherwise.
cig_agent=1
cig_make() {
  local claudecode=(-u CLAUDECODE)
  [ "$cig_agent" = 1 ] && claudecode=(CLAUDECODE=1)
  env "${claudecode[@]}" HOME="$sandbox/home" PATH="$sandbox/stubs:$PATH" \
    make --no-print-directory "$@" > "$sandbox/out" 2>&1
}

cig_binary() { if [ "$1" = galaxy ]; then echo galaxy; else echo "galaxy-$1"; fi; }

echo "install guard"

tools=()
for cig_makefile in tools/*/Makefile; do
  tools+=("$(basename "$(dirname "$cig_makefile")")")
done

live_bin="$sandbox/home/.claude/galaxy/bin"
live_local="$sandbox/home/.local/bin"

# An agent session with the default destination: refused, before any build.
cig_agent=1
for tool in "${tools[@]}"; do
  status=0
  cig_make -C "tools/$tool" install BUILDDIR="$sandbox/build/$tool" || status=$?
  if [ "$status" -eq 0 ]; then
    cig_fail "$tool: install with CLAUDECODE=1 and the default destination succeeded"
  elif ! grep -q 'galaxy update --local' "$sandbox/out"; then
    cig_fail "$tool: the refusal doesn't name galaxy update --local: $(cat "$sandbox/out")"
  elif [ -e "$live_bin" ] || [ -e "$live_local" ] || [ -e "$sandbox/built" ]; then
    cig_fail "$tool: refused, but only after building or copying"
  else
    cig_ok "$tool: refused in an agent session"
  fi
done

# The root target reaches the same refusal.
status=0
cig_make ledger-install || status=$?
if [ "$status" -ne 0 ] && grep -q 'galaxy update --local' "$sandbox/out"; then
  cig_ok "make ledger-install: refused in an agent session"
else
  cig_fail "make ledger-install in an agent session wasn't refused: $(cat "$sandbox/out")"
fi

# Installs one tool's stub binary, checking it landed in PREFIX.
cig_install() {
  local tool="$1" prefix="$2" local_bindir="$3" label="$4" binary status=0
  binary="$(cig_binary "$tool")"
  mkdir -p "$sandbox/build/$tool"
  printf '#!/bin/sh\nexit 0\n' > "$sandbox/build/$tool/$binary"
  chmod +x "$sandbox/build/$tool/$binary"
  cig_make -C "tools/$tool" -o check -o build install \
    BUILDDIR="$sandbox/build/$tool" PREFIX="$prefix" LOCAL_BINDIR="$local_bindir" || status=$?
  if [ "$status" -ne 0 ]; then
    cig_fail "$tool: $label failed: $(cat "$sandbox/out")"
  elif [ ! -x "$prefix/bin/$binary" ] || [ ! -L "$local_bindir/$binary" ]; then
    cig_fail "$tool: $label didn't install into $prefix/bin and link from $local_bindir"
  else
    cig_ok "$tool: $label installed"
  fi
}

# Not an agent session: a scratch PREFIX installs there.
cig_agent=0
for tool in "${tools[@]}"; do
  cig_install "$tool" "$sandbox/scratch/$tool" "$sandbox/local" "without CLAUDECODE, a scratch PREFIX"
done

# An agent session aimed at scratch directories is allowed too; the sandboxed
# HOME is what lets ledger's own install of hooks and skills through.
cig_agent=1
for tool in ledger galaxy; do
  cig_install "$tool" "$sandbox/agent/$tool" "$sandbox/agent-local" \
    "in an agent session, scratch destinations"
done

if [ -e "$live_bin" ] || [ -e "$live_local" ] || [ -e "$sandbox/built" ]; then
  cig_fail "something built, or installed into the sandbox's default destination"
fi

# The guard alone: it only decides and installs nothing, so these may name the
# real HOME.
guard=scripts/install-guard.sh
account_home="$(id -P | awk -F: '{ print $9 }')"
scratch_bin="$sandbox/scratch/bin"
scratch_local="$sandbox/scratch/local"
ln -s "$sandbox/home/.claude" "$sandbox/claude-link"
cig_guard() {
  local want="$1" label="$2" status=0
  shift 2
  "$@" > "$sandbox/out" 2>&1 || status=$?
  if [ "$want" = refuse ] && [ "$status" -eq 1 ]; then
    cig_ok "guard refuses $label"
  elif [ "$want" = allow ] && [ "$status" -eq 0 ]; then
    cig_ok "guard allows $label"
  else
    cig_fail "guard should $want $label (exit $status): $(cat "$sandbox/out")"
  fi
}
cig_guard refuse "the live BINDIR" \
  env CLAUDECODE=1 "$guard" t "$HOME/.claude/galaxy/bin" "$scratch_local"
# shellcheck disable=SC2088 # a literal ~, as make passes it
cig_guard refuse "the live BINDIR spelled with ~, // and a trailing /" \
  env CLAUDECODE=1 "$guard" t "~/.claude/galaxy//bin/" "$scratch_local"
cig_guard refuse "the live BINDIR through .." \
  env CLAUDECODE=1 "$guard" t "$HOME/.claude/galaxy/nope/../bin" "$scratch_local"
cig_guard refuse "the live BINDIR through a symlink" \
  env CLAUDECODE=1 HOME="$sandbox/home" "$guard" t "$sandbox/claude-link/galaxy/bin" "$scratch_local"
cig_guard refuse "the live LOCAL_BINDIR" \
  env CLAUDECODE=1 "$guard" t "$scratch_bin" "$HOME/.local/bin"
cig_guard refuse "the account's own BINDIR under a sandboxed HOME" \
  env CLAUDECODE=1 HOME="$sandbox/home" "$guard" t "$account_home/.claude/galaxy/bin" "$scratch_local"
cig_guard refuse "a tool's own install against the account's HOME" \
  env CLAUDECODE=1 HOME="$account_home" "$guard" t "$scratch_bin" "$scratch_local" --self-install
cig_guard allow "scratch destinations" \
  env CLAUDECODE=1 "$guard" t "$scratch_bin" "$scratch_local"
cig_guard allow "a tool's own install under a sandboxed HOME" \
  env CLAUDECODE=1 HOME="$sandbox/home" "$guard" t "$scratch_bin" "$scratch_local" --self-install
cig_guard allow "the live install outside an agent session" \
  env -u CLAUDECODE "$guard" t "$HOME/.claude/galaxy/bin" "$HOME/.local/bin" --self-install

if [ "$failures" -ne 0 ]; then
  echo "  FAILED: $failures"
  exit 1
fi
echo "  clean"
