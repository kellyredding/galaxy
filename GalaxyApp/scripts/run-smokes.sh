#!/bin/bash
# Runs the smoke tools already built into PRODUCTS side by side, then prints
# each one's output whole, in the order named. Each output is also kept in
# PRODUCTS/smoke-logs/<target>.log. Exit 1 when any of them failed.
#
#   scripts/run-smokes.sh PRODUCTS TARGET...
set -u
here="${0%/*}"
[[ "$0" == */* ]] || here=.
cd "${here:-/}/.." || exit 1

products="${1:?usage: scripts/run-smokes.sh PRODUCTS TARGET...}"
shift
[ $# -gt 0 ] || { echo "usage: scripts/run-smokes.sh PRODUCTS TARGET..." >&2; exit 2; }
logs="$products/smoke-logs"
mkdir -p "$logs"

# Some of them link Galactic, so they need its framework path; the rest ignore it.
pids=()
for target in "$@"; do
  DYLD_FRAMEWORK_PATH="$products/PackageFrameworks" "$products/$target" >"$logs/$target.log" 2>&1 &
  pids+=("$!")
done

# FILE as cat prints it, byte for byte, without starting one: read up to each
# NUL, and what follows the last one stays in the variable.
rs_show() {
  local LC_ALL=C part=""
  while IFS= read -r -d '' part; do printf '%s\0' "$part"; done <"$1"
  printf '%s' "$part"
}

failed=""
i=0
for target in "$@"; do
  status=0
  wait "${pids[$i]}" || status=$?
  i=$((i + 1))
  echo "== $target"
  rs_show "$logs/$target.log"
  [ "$status" = 0 ] || { echo "== $target FAILED (exit $status)"; failed="$failed $target"; }
done

[ -z "$failed" ] || { echo "smoke failed:$failed" >&2; exit 1; }
