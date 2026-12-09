#!/bin/bash
# Builds Canary/main.swift with -O and says, for each shape it holds, whether
# this Swift toolchain is "affected" or "fixed". Either answer passes: what
# fails an install is the optimized smoke run. Only a canary that no longer
# answers fails here, since then it can't tell us anything.
#
# A -Onone build of the same file must answer right first: it is what tells a
# miscompile from a canary that is broken.
set -u
cd "$(dirname "$0")/.." || exit 1

out="${1:?usage: scripts/canary.sh BUILD_DIR}"
mkdir -p "$out"
version="$(swiftc --version 2>&1 | grep -oE 'Swift version [0-9.]+[^)]*\)?' | head -1)"
version="${version:-this Swift}"

cn_broken() {
  echo "canary: BROKEN with $version: $*" >&2
  exit 1
}

# Builds at <level> and prints what the canary printed, then its exit status.
cn_run() {
  local level="$1" bin="$out/canary$1"
  if ! swiftc "$level" -o "$bin" Canary/main.swift > "$out/canary$level.log" 2>&1; then
    tail -20 "$out/canary$level.log" >&2
    cn_broken "it failed to compile at $level"
  fi
  "$bin" 2>&1
  echo "exit $?"
}

control="$(cn_run -Onone)" || exit 1
[ "$control" = $'tuple 42\nvar 0\nexit 0' ] \
  || cn_broken "built -Onone it printed '$(echo "$control" | tr '\n' ' ')' (expected tuple 42, var 0, exit 0)"

got="$(cn_run -O)" || exit 1
tuple="$(echo "$got" | sed -n 's/^tuple //p')"
var="$(echo "$got" | sed -n 's/^var //p')"
status="$(echo "$got" | sed -n 's/^exit //p')"
[ "$status" = 0 ] || cn_broken "built -O it exited $status, printing '$(echo "$got" | tr '\n' ' ')'"

echo "canary: $version"
case "$tuple" in
  42) echo "canary: tuple shape: fixed" ;;
  -[0-9]*|[0-9]*)
    echo "canary: tuple shape: affected. At -O a task closure returning (value, try await …)"
    echo "  inside do/catch loses the first value. Await into a let first."
    ;;
  *) cn_broken "built -O it printed tuple '$tuple'" ;;
esac
case "$var" in
  0) echo "canary: var shape: fixed" ;;
  crashed|[1-9]*)
    echo "canary: var shape: affected ($var). At -O a var reassigned on one path and then"
    echo "  returned from a task closure loses its value. Return a let."
    ;;
  *) cn_broken "built -O it printed var '$var'" ;;
esac
