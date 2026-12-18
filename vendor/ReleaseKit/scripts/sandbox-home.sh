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
# machine's list as rk_sandbox_home read it), and unsets this machine's
# installed key and approval sources (rk_sandbox_machine_settings). Every name
# it defines is RK_SANDBOX or starts rk_sandbox_ or RK_SANDBOX_; it sets no
# shell option and no trap.

# This machine's list, read through the real HOME.
rk_sandbox_real_list() { HOME="$RK_SANDBOX_REAL_HOME" /usr/bin/security list-keychains -d user; }

# The settings a shell profile exports for every app at this machine that
# point outside any sandbox, at another app's installed files, one a line: its
# installed key source, which can send a real signing request, and its
# installed approval source. No test inherits them; an app's own settings,
# the other RK_ names, stay.
rk_sandbox_machine_settings() { printf '%s\n' RK_KEY_SOURCE_PATH RK_APPROVAL_SOURCE_PATH; }

# Unsets each of rk_sandbox_machine_settings. Usage: rk_sandbox_clear_machine
rk_sandbox_clear_machine() {
  local rk_sandbox_name
  for rk_sandbox_name in $(rk_sandbox_machine_settings); do unset "$rk_sandbox_name"; done
}

# Reads this machine's list, makes DIR a home with Library/Preferences and an
# empty Library/Keychains/login.keychain-db (signing wants the list to name a
# keychain that exists), unsets this machine's installed key and approval
# sources (rk_sandbox_clear_machine), so nothing the test runs loads either,
# and exports HOME as DIR, and RK_SANDBOX, the marker every test harness
# sets: an installer run under it installs only into a sandboxed HOME. A test
# that wants a stand-in source sets it after. Usage: rk_sandbox_home DIR
rk_sandbox_home() {
  RK_SANDBOX_REAL_HOME="$HOME"
  RK_SANDBOX_REAL_LIST="$(rk_sandbox_real_list)"
  mkdir -p "$1/Library/Preferences" "$1/Library/Keychains"
  [ -e "$1/Library/Keychains/login.keychain-db" ] || : >"$1/Library/Keychains/login.keychain-db"
  rk_sandbox_clear_machine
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
