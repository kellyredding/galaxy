#!/bin/bash
# Runs scripts/lint-log.sh against scratch sources: what it refuses and what it
# lets through. Run by make check.
set -euo pipefail
# Every bash started from here would read the file it names.
unset BASH_ENV
[[ "$0" != */* ]] || cd "${0%/*}"
cd ..

tmp="$(mktemp -d)"
tl_cleanup() { rm -rf "${tmp:?}"; }
trap tl_cleanup EXIT
mkdir -p "$tmp/refuses/Models" "$tmp/passes/Models"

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

# Writes <line> as line 4 of <name>.swift in the folder linted for <want>
# (refuses or passes).
refused=()
tl_file() {
  local want="$1" name="$2" line="$3"
  printf 'import Foundation\n\nfunc run() {\n    %s\n}\n' "$line" >"$tmp/$want/Models/$name.swift"
  [ "$want" != refuses ] || refused+=("$name")
}

# Lints the <want> folder, into $out and $status.
tl_lint() {
  status=0
  out="$(scripts/lint-log.sh "$tmp/$1" 2>&1)" || status=$?
}

tl_show() {
  local line
  while IFS= read -r line; do
    printf '        %s\n' "$line"
  done <<<"$out" >&2
}

tl_file refuses "NSLog" 'NSLog("Session: started %@", ref)'
tl_file refuses "print" 'print("started")'
tl_file refuses "GalaxyLog.dbg" 'GalaxyLog.dbg("resume", "started")'
# shellcheck disable=SC2016 # Swift source, not shell
tl_file refuses "a call inside a closure" 'items.forEach { print($0) }'
tl_file passes "a named channel" 'GalaxyLog.session("started \(ref)")'
tl_file passes "a method named print" 'operation.print(sender)'
tl_file passes "a word ending in print" 'let plan = blueprint(x)'
tl_file passes "a comment" '// NSLog( and print( go nowhere; GalaxyLog.dbg( is temporary'

echo "lint-log"
tl_lint refuses
# One run refuses them all, so each must be named: the status alone is met by any.
for name in "${refused[@]}"; do
  ok=1
  [ "$status" = 1 ] && [[ "$out" == *"/Models/$name.swift:4:"* ]] && ok=0
  tl_result "refuses $name" "$ok"
done
hits=0
while IFS= read -r line; do
  [[ "$line" != *.swift:* ]] || hits=$((hits + 1))
done <<<"$out"
ok=1
[ "$hits" = "${#refused[@]}" ] && ok=0
tl_result "names no other line" "$ok"
[ "$failed" = 0 ] || tl_show

tl_lint passes
tl_result "passes a channel, a method or word ending in print, and a comment" "$status"
[ "$status" = 0 ] || tl_show

echo "lint-log: $passed passed, $failed failed"
[ "$failed" = 0 ]
