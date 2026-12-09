#!/bin/bash
# Runs the Makefile's metal-toolchain check against a stand-in xcodebuild: what
# it refuses and what it lets through. Run by make check.
set -euo pipefail
cd "$(dirname "$0")/.."

tmp="$(mktemp -d)"
tm_cleanup() { rm -rf "${tmp:?}"; }
trap tm_cleanup EXIT

passed=0
failed=0

# Runs the check with xcodebuild answering <output> and exiting <status>, and
# expects <want> (refuses or passes).
tm_case() {
  local want="$1" name="$2" output="$3" xstatus="$4" status=0 ok=1
  printf '#!/bin/sh\nprintf "%%s\\n" "%s"\nexit %s\n' "$output" "$xstatus" >"$tmp/xcodebuild"
  chmod +x "$tmp/xcodebuild"
  PATH="$tmp:$PATH" make --no-print-directory -s metal-toolchain >"$tmp/out" 2>&1 || status=$?
  case "$want:$status" in
    refuses:0) ;;
    refuses:*) grep -qF "xcodebuild -downloadComponent MetalToolchain" "$tmp/out" && ok=0 ;;
    passes:0) ok=0 ;;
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

echo "metal-toolchain"
tm_case passes "an installed toolchain" "Status: installed" 0
tm_case refuses "a toolchain not installed" "Status: not installed" 0
tm_case refuses "an xcodebuild that can't say" "" 1

echo "metal-toolchain: $passed passed, $failed failed"
[ "$failed" = 0 ]
