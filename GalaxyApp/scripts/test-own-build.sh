#!/bin/bash
# Runs the Makefile's own-build step in a stand-in checkout: a build folder
# recorded for another checkout, or for none, is cleared; this checkout's own
# is kept. Also holds every build line of the repository's Makefiles to starting
# behind $(RK_CLEAN_ENV). Run by make check.
set -euo pipefail
cd "$(dirname "$0")/.."

tmp="$(mktemp -d)"
ob_cleanup() { rm -rf "${tmp:?}"; }
trap ob_cleanup EXIT

# The Makefile includes ../vendor/ReleaseKit/releasekit.mk, so each stand-in
# checkout below has the kit beside it, as GalaxyApp/ does.
mkdir -p "$tmp/vendor"
cp -R ../vendor/ReleaseKit "$tmp/vendor/ReleaseKit"

passed=0
failed=0

ob_result() {
  if [ "$1" = 0 ]; then
    passed=$((passed + 1))
    echo "  ok    $2"
  else
    failed=$((failed + 1))
    echo "  FAIL  $2" >&2
  fi
}

# A checkout of its own with a build folder holding a marker, recorded for
# <owner> (a path, "none" for no record, "self" for this checkout).
ob_checkout() {
  local name="$1" owner="$2"
  mkdir -p "$tmp/$name/build"
  cp Makefile "$tmp/$name/Makefile"
  echo kept >"$tmp/$name/build/marker"
  case "$owner" in
    none) ;;
    self) echo "$(cd "$tmp/$name" && pwd -P)" >"$tmp/$name/build/.checkout" ;;
    *) echo "$owner" >"$tmp/$name/build/.checkout" ;;
  esac
  make --no-print-directory -s -C "$tmp/$name" own-build
}

echo "own-build"

ob_checkout other /somewhere/else/GalaxyApp
status=0
[ ! -e "$tmp/other/build/marker" ] || status=1
[ "$(cat "$tmp/other/build/.checkout")" = "$(cd "$tmp/other" && pwd -P)" ] || status=1
ob_result "$status" "clears a build folder recorded for another checkout"

ob_checkout unrecorded none
status=0
[ ! -e "$tmp/unrecorded/build/marker" ] || status=1
ob_result "$status" "clears a build folder recorded for no checkout"

ob_checkout own self
status=0
[ -e "$tmp/own/build/marker" ] || status=1
ob_result "$status" "keeps this checkout's own build folder"

mkdir -p "$tmp/fresh"
cp Makefile "$tmp/fresh/Makefile"
make --no-print-directory -s -C "$tmp/fresh" own-build
status=0
[ -f "$tmp/fresh/build/.checkout" ] || status=1
ob_result "$status" "records a build folder that did not exist"

# Each FILE:LINE that starts a build tool without $(RK_CLEAN_ENV). Read as text,
# since app-check runs no Release build, single smoke or clean.
ob_unwrapped() {
  awk '/^[ \t]*#/ { next }
    { line = $0
      gsub(/\$\(RK_CLEAN_ENV\) ([A-Za-z_][A-Za-z0-9_]*=[^ ]* )*(xcodebuild|swift) /, "", line)
      gsub(/xcodebuild -(show|download)Component/, "", line) }
    line ~ /xcodebuild|swift (build|test|run)/ { print FILENAME ":" FNR }' "$@"
}

unwrapped="$(ob_unwrapped Makefile ../Makefile ../tools/build.mk ../tools/*/Makefile)"
status=0
[ -z "$unwrapped" ] || { status=1; echo "$unwrapped" >&2; }
ob_result "$status" "starts every build in the Makefiles behind RK_CLEAN_ENV"

sed 's/\$(RK_CLEAN_ENV) //' Makefile >"$tmp/bare.mk"
wrapped="$(grep -c '^[^#]*\$(RK_CLEAN_ENV) xcodebuild' Makefile || true)"
status=0
[ "$wrapped" -gt 0 ] && [ "$(ob_unwrapped "$tmp/bare.mk" | wc -l)" -eq "$wrapped" ] || status=1
ob_result "$status" "finds each build line with RK_CLEAN_ENV taken away"

echo "own-build: $passed passed, $failed failed"
[ "$failed" = 0 ]
