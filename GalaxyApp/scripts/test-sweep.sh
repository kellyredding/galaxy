#!/bin/bash
# Runs the Makefile's sweep against a stand-in ast-grep, or none: what it
# refuses and what it lets through. The rules themselves are tested by the
# sweep (Lint/rule-tests). Run by make check.
set -euo pipefail
# Every bash started from here would read the file it names.
unset BASH_ENV
[[ "$0" != */* ]] || cd "${0%/*}"
cd ..

tmp="$(mktemp -d)"
sw_cleanup() { rm -rf "${tmp:?}"; }
trap sw_cleanup EXIT

# shellcheck disable=SC2016 # the stand-in expands it
printf '#!/bin/dash\nexit "$SW_AGSTATUS"\n' >"$tmp/ast-grep"
chmod +x "$tmp/ast-grep"

# A make run by hand first reads git for ReleaseKit's gate record; this says
# the folder was read already, as `make test-scripts` does (releasekit.mk).
RK_GATE_ROOT="$(pwd -P)"
export RK_GATE_ROOT

passed=0
failed=0

# Runs the sweep with ast-grep exiting <status>, or missing when <status> is
# "none", and expects <want> (refuses or passes).
sw_case() {
  local want="$1" name="$2" agstatus="$3" path="$tmp:/usr/bin:/bin" status=0 ok=1 out line
  [ "$agstatus" != none ] || path=/usr/bin:/bin
  out="$(PATH="$path" SW_AGSTATUS="$agstatus" make --no-print-directory -s sweep 2>&1)" || status=$?
  case "$want:$status:$agstatus" in
    refuses:0:*) ;;
    refuses:*:none) [[ "$out" == *"brew install ast-grep"* ]] && ok=0 ;;
    refuses:*) ok=0 ;;
    passes:0:*) ok=0 ;;
  esac
  if [ "$ok" = 0 ]; then
    passed=$((passed + 1))
    echo "  ok    $want $name"
  else
    failed=$((failed + 1))
    echo "  FAIL  $want $name" >&2
    while IFS= read -r line; do
      printf '        %s\n' "$line"
    done <<<"$out" >&2
  fi
}

echo "sweep"
sw_case passes "an ast-grep that finds nothing" 0
sw_case refuses "an ast-grep that finds a shape" 1
sw_case refuses "no ast-grep, saying how to install it" none

echo "sweep: $passed passed, $failed failed"
[ "$failed" = 0 ]
