# shellcheck shell=bash
# How a build fetches a private package: it borrows gh's GitHub sign-in for
# that build alone, through the environment of the calling process, and writes
# nothing to git's global, system or repository config, which is why it is not
# `gh auth setup-git`. Sourced by package-core.sh, which calls
# rk_git_credentials_from_gh before the app's checks and build; an app's own
# scripts and Makefile may source it too. It needs bash (macOS's /bin/sh, which
# make runs recipes with, is bash).
#
# It exports into the caller, so call it in the process that builds, or in a
# subshell around the build. In a Makefile, one prefix for each build command:
#
#   GH_GIT = . vendor/ReleaseKit/scripts/git-credentials.sh && rk_git_credentials_from_gh make &&
#   build:
#   	$(GH_GIT) $(RK_CLEAN_ENV) swift build -c release

# Once gh says it is signed in, exports after any entries GIT_CONFIG_COUNT
# already holds, which stay, its own two, in this order:
#
#   GIT_CONFIG_KEY_n=credential.https://github.com.helper
#   GIT_CONFIG_VALUE_n=                      (empties github.com's helper
#                                            list, so the keychain isn't asked)
#   GIT_CONFIG_KEY_n+1=credential.https://github.com.helper
#   GIT_CONFIG_VALUE_n+1=!HOME='<the real home>' gh auth git-credential
#
# and GIT_CONFIG_COUNT=n+2 and GIT_TERMINAL_PROMPT=0 (a missing sign-in fails
# rather than prompts). When its two are already the last entries, as under a
# build that called it before, it adds nothing. Signed out, or with no gh, it
# says in one line to sign gh in and returns 1; a GIT_CONFIG_COUNT that isn't a
# count, or a home it can't find, returns 1 too. It never asks gh for a token.
#
# gh runs, for its sign-in check and for git alike, with HOME the user's real
# home, whatever HOME the build has: a build under a sandboxed HOME (a signing
# spec's, say) still reaches gh's own sign-in, which a sandboxed HOME's
# keychain search list can't. The real home comes from the password database,
# through bash's ~name expansion for the name `id -un` gives, never from HOME;
# it is single-quoted in the helper, so a path with spaces or quotes holds.
# The rest of gh's environment is the caller's. RK_REAL_HOME, when set, is
# taken as the real home instead; it is for ReleaseKit's tests alone, which
# give a stand-in, and no app sets it.
# Usage: rk_git_credentials_from_gh <the caller's name>
rk_git_credentials_from_gh() {
  local key=credential.https://github.com.helper helper real="${RK_REAL_HOME:-}" name
  local n="${GIT_CONFIG_COUNT:-0}" k0 v0 k1 v1 q="'\\''"
  case "$n" in
    *[!0-9]*)
      echo "$1: GIT_CONFIG_COUNT is '$n', not a count of git config entries" >&2
      return 1
      ;;
  esac
  if [ -z "$real" ]; then
    name="$(id -un 2>/dev/null)" || name=
    # Only a name of these characters is expanded, so eval runs nothing else,
    # and never one that starts with - or is all digits: MEASURED (bash 3.2 and
    # 5.3), ~- is OLDPWD and ~0, ~00 and ~-0 are PWD, folders that exist.
    case "$name" in
      '' | -* | *[!A-Za-z0-9._-]*) ;;
      *[!0-9]*) eval "real=~$name" ;;
    esac
  fi
  case "$real" in
    /*) [ -d "$real" ] || real= ;;
    *) real= ;;
  esac
  if [ -z "$real" ]; then
    echo "$1: couldn't find this user's home folder, where gh keeps its GitHub sign-in" >&2
    return 1
  fi
  helper="!HOME='${real//\'/$q}' gh auth git-credential"
  if ! HOME="$real" gh auth status >/dev/null 2>&1; then
    echo "$1: gh is not signed in; the build borrows gh's GitHub sign-in to fetch packages. Run: gh auth login" >&2
    return 1
  fi
  n=$((10#$n))
  # Lent already, by the build that called this one.
  if [ "$n" -ge 2 ]; then
    k0="GIT_CONFIG_KEY_$((n - 2))" v0="GIT_CONFIG_VALUE_$((n - 2))"
    k1="GIT_CONFIG_KEY_$((n - 1))" v1="GIT_CONFIG_VALUE_$((n - 1))"
    # Untraced: a helper of the caller's own may hold a token.
    if (set +x; [ "${!k0-}" = "$key" ] && [ "${!v0-x}" = "" ] && [ "${!k1-}" = "$key" ] && [ "${!v1-}" = "$helper" ]); then
      export GIT_TERMINAL_PROMPT=0
      return 0
    fi
  fi
  export GIT_CONFIG_COUNT=$((n + 2))
  export "GIT_CONFIG_KEY_$n=$key"
  export "GIT_CONFIG_VALUE_$n="
  export "GIT_CONFIG_KEY_$((n + 1))=$key"
  export "GIT_CONFIG_VALUE_$((n + 1))=$helper"
  export GIT_TERMINAL_PROMPT=0
}
