#!/bin/bash
# Runs scripts/lint-log.sh against scratch sources: what it refuses and what it
# lets through. Run by make check.
set -euo pipefail
cd "$(dirname "$0")/.."

tmp="$(mktemp -d)"
tl_cleanup() { rm -rf "${tmp:?}"; }
trap tl_cleanup EXIT

passed=0
failed=0
tl_result() {
  if [ "$2" = 0 ]; then
    passed=$((passed + 1))
    echo "  ok    $1"
  else
    failed=$((failed + 1))
    echo "  FAIL  $1" >&2
  fi
}

# Lints a folder holding one file with <line>, and expects <want> (refuses or
# passes).
tl_case() {
  local want="$1" name="$2" line="$3" status=0 ok=1
  local dir="$tmp/case$((passed + failed))"
  mkdir -p "$dir/Models"
  printf 'import Foundation\n\nfunc run() {\n    %s\n}\n' "$line" >"$dir/Models/File.swift"
  scripts/lint-log.sh "$dir" >"$tmp/out" 2>&1 || status=$?
  case "$want:$status" in
    refuses:1) grep -qF "Models/File.swift:4:" "$tmp/out" && ok=0 ;;
    passes:0) ok=0 ;;
  esac
  [ "$ok" = 0 ] || sed 's/^/        /' "$tmp/out" >&2
  tl_result "$want $name" "$ok"
}

echo "lint-log"
tl_case refuses "NSLog" 'NSLog("Session: started %@", ref)'
tl_case refuses "print" 'print("started")'
tl_case refuses "GalaxyLog.dbg" 'GalaxyLog.dbg("resume", "started")'
# shellcheck disable=SC2016 # Swift source, not shell
tl_case refuses "a call inside a closure" 'items.forEach { print($0) }'
tl_case passes "a named channel" 'GalaxyLog.session("started \(ref)")'
tl_case passes "a method named print" 'operation.print(sender)'
tl_case passes "a word ending in print" 'let plan = blueprint(x)'
tl_case passes "a comment" '// NSLog( and print( go nowhere; GalaxyLog.dbg( is temporary'

echo "lint-log: $passed passed, $failed failed"
[ "$failed" = 0 ]
