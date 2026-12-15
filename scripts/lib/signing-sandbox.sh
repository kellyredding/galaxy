# shellcheck shell=bash
# What the tests that run signing code share: a sandbox HOME, where security
# keeps the user keychain search list, so a security reached by mistake changes
# the sandbox's list and never this machine's; and a guard, last in each test's
# EXIT trap, that fails the test when this machine's list changed while it ran
# or lost its login keychain. This machine's list is only ever read.
#
#   trap 'rm -rf "${tmp:?}"; gx_exit_guard' EXIT
#   gx_sandbox_home "$tmp/sandbox-home"      before anything that signs

# A home with a real login keychain file, as ReleaseKit's signing wants the
# list to name one that exists. Usage: gx_make_home DIR
gx_make_home() {
  mkdir -p "$1/Library/Preferences" "$1/Library/Keychains"
  : >"$1/Library/Keychains/login.keychain-db"
}

# Reads this machine's list, then exports HOME as DIR. Usage: gx_sandbox_home DIR
gx_sandbox_home() {
  gx_real_home="$HOME"
  gx_real_list_before="$(gx_real_list)"
  gx_make_home "$1"
  export HOME="$1"
}

gx_real_list() { HOME="$gx_real_home" /usr/bin/security list-keychains -d user; }

gx_exit_guard() {
  [ -n "${gx_real_home:-}" ] || return 0
  local after
  after="$(gx_real_list)"
  if [ "$after" = "$gx_real_list_before" ] \
     && grep -qF "\"$gx_real_home/Library/Keychains/login.keychain-db\"" <<<"$after"; then
    return 0
  fi
  echo "  FAIL  this machine's keychain search list changed while the test ran, or lost its login keychain" >&2
  exit 1
}
