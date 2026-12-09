#!/bin/bash
# Builds Canary/main.swift with -O and says whether this Swift toolchain still
# miscompiles its shape. Either answer passes: what fails an install is the
# optimized smoke run. Only a canary that no longer answers fails here, since
# then it can't tell us anything.
set -u
cd "$(dirname "$0")/.." || exit 1

out="${1:?usage: scripts/canary.sh BUILD_DIR}"
mkdir -p "$out"
version="$(swiftc --version 2>&1 | grep -oE 'Swift version [0-9.]+' | head -1)"
version="${version:-this Swift}"

if ! swiftc -O -o "$out/canary" Canary/main.swift > "$out/canary.log" 2>&1; then
  tail -20 "$out/canary.log" >&2
  echo "canary: FAILED to compile with $version" >&2
  exit 1
fi

got="$("$out/canary" 2>&1)"
status=$?
case "$status:$got" in
  0:0)
    echo "canary: WARNING, $version still miscompiles it at -O: a task closure"
    echo "  returning a tuple whose later element is a throwing await, inside"
    echo "  do/catch, loses the first element. Await into a let first."
    ;;
  0:42)
    echo "canary: $version no longer miscompiles the shape it tracks (Canary/main.swift)."
    ;;
  *)
    echo "canary: BROKEN with $version: exit $status, printed '$got' (expected 0 or 42)" >&2
    exit 1
    ;;
esac
