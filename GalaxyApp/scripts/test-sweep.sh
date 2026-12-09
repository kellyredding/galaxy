#!/bin/bash
# Runs the Makefile's sweep against a stand-in ast-grep, or none: what it
# refuses and what it lets through. The rules themselves are tested by the
# sweep (Lint/rule-tests). Run by make check.
set -euo pipefail
cd "$(dirname "$0")/.."

tmp="$(mktemp -d)"
sw_cleanup() { rm -rf "${tmp:?}"; }
trap sw_cleanup EXIT

passed=0
failed=0

# Runs the sweep with ast-grep exiting <status>, or missing when <status> is
# "none", and expects <want> (refuses or passes).
sw_case() {
  local want="$1" name="$2" agstatus="$3" status=0 ok=1
  rm -f "$tmp/ast-grep"
  if [ "$agstatus" != none ]; then
    printf '#!/bin/sh\nexit %s\n' "$agstatus" >"$tmp/ast-grep"
    chmod +x "$tmp/ast-grep"
  fi
  PATH="$tmp:/usr/bin:/bin" make --no-print-directory -s sweep >"$tmp/out" 2>&1 || status=$?
  case "$want:$status:$agstatus" in
    refuses:0:*) ;;
    refuses:*:none) grep -qF "brew install ast-grep" "$tmp/out" && ok=0 ;;
    refuses:*) ok=0 ;;
    passes:0:*) ok=0 ;;
  esac
  if [ "$ok" = 0 ]; then
    passed=$((passed + 1))
    echo "  ok    $want $name"
  else
    failed=$((failed + 1))
    echo "  FAIL  $want $name" >&2
    sed 's/^/        /' "$tmp/out" >&2
  fi
}

echo "sweep"
sw_case passes "an ast-grep that finds nothing" 0
sw_case refuses "an ast-grep that finds a shape" 1
sw_case refuses "no ast-grep, saying how to install it" none

echo "sweep: $passed passed, $failed failed"
[ "$failed" = 0 ]
