# shellcheck shell=bash
# A sandbox HOME for a test that runs signing code, an app's own or
# ReleaseKit's: security keeps the user keychain search list under HOME, so a
# security reached by mistake changes the sandbox's list, never this
# machine's. This machine's list is read before the sandbox is made and again
# by the guard; reading it is all the test does to it. Sourced by the test:
#
#   trap 'rm -rf "${tmp:?}"; rk_sandbox_guard' EXIT
#   rk_sandbox_home "$tmp/home"           before anything that signs
#
# Sets RK_SANDBOX_REAL_HOME (HOME as it was) and RK_SANDBOX_REAL_LIST (this
# machine's list as rk_sandbox_home read it). Every name is RK_SANDBOX or
# starts rk_sandbox_ or RK_SANDBOX_; it sets no shell option and no trap.

# This machine's list, read through the real HOME.
rk_sandbox_real_list() { HOME="$RK_SANDBOX_REAL_HOME" /usr/bin/security list-keychains -d user; }

# Reads this machine's list, makes DIR a home with Library/Preferences and an
# empty Library/Keychains/login.keychain-db (signing wants the list to name a
# keychain that exists), and exports HOME as DIR, and RK_SANDBOX, the marker
# every test harness sets: an installer run under it installs only into a
# sandboxed HOME. Usage: rk_sandbox_home DIR
rk_sandbox_home() {
  RK_SANDBOX_REAL_HOME="$HOME"
  RK_SANDBOX_REAL_LIST="$(rk_sandbox_real_list)"
  mkdir -p "$1/Library/Preferences" "$1/Library/Keychains"
  [ -e "$1/Library/Keychains/login.keychain-db" ] || : >"$1/Library/Keychains/login.keychain-db"
  export HOME="$1"
  export RK_SANDBOX=1
}

# 0 when this machine's list is as rk_sandbox_home read it and still names its
# login keychain, or when there is no sandbox; 1 otherwise. Says nothing.
rk_sandbox_list_same() {
  [ -n "${RK_SANDBOX_REAL_HOME:-}" ] || return 0
  local rk_sandbox_now
  rk_sandbox_now="$(rk_sandbox_real_list)"
  [ "$rk_sandbox_now" = "$RK_SANDBOX_REAL_LIST" ] \
    && grep -qF "\"$RK_SANDBOX_REAL_HOME/Library/Keychains/login.keychain-db\"" <<<"$rk_sandbox_now"
}

# Last in the test's EXIT trap, so a test that ends early still checks: exits
# 1, saying so, when rk_sandbox_list_same fails, whatever the test's own
# status; otherwise that status stands.
rk_sandbox_guard() {
  rk_sandbox_list_same && return 0
  echo "  FAIL  this machine's keychain search list changed while the test ran, or lost its login keychain" >&2
  exit 1
}
