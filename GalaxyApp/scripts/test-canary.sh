#!/bin/bash
# Runs scripts/canary.sh against a stand-in swiftc whose builds print what each
# case says: what it calls affected, fixed or broken. Run by make check.
set -euo pipefail
cd "$(dirname "$0")/.."

tmp="$(mktemp -d)"
tc_cleanup() { rm -rf "${tmp:?}"; }
trap tc_cleanup EXIT

# The stand-in "compiles" by writing a program that prints $tmp/<level>.out and
# exits with $tmp/<level>.status, or fails to compile when that file is absent.
cat >"$tmp/swiftc" <<'STUB'
#!/bin/bash
[ "$1" = "--version" ] && { echo "Apple Swift version 9.9 (stand-in)"; exit 0; }
level="$1"; bin="$3"; dir="$(dirname "$0")"
[ -f "$dir/$level.out" ] || { echo "error: stand-in compile failure"; exit 1; }
printf '#!/bin/sh\ncat "%s"\nexit %s\n' "$dir/$level.out" "$(cat "$dir/$level.status")" >"$bin"
chmod +x "$bin"
STUB
chmod +x "$tmp/swiftc"

passed=0
failed=0

# tc_case <want> <name> <-O output, or - for none to compile> [<-O status> [<-Onone output>]]
# <want> is "fails", or the lines the canary must print, joined by "|".
tc_case() {
  local want="$1" name="$2" status=0 ok=1
  printf '%b\n' "$3" >"$tmp/-O.out"; echo "${4:-0}" >"$tmp/-O.status"
  [ "$3" = - ] && rm -f "$tmp/-O.out"
  printf '%b\n' "${5:-tuple 42\nvar 0}" >"$tmp/-Onone.out"; echo 0 >"$tmp/-Onone.status"
  PATH="$tmp:$PATH" scripts/canary.sh "$tmp/build" >"$tmp/out" 2>&1 || status=$?
  if [ "$want" = fails ]; then
    [ "$status" != 0 ] && grep -q "canary: BROKEN" "$tmp/out" && ok=0
  elif [ "$status" = 0 ]; then
    ok=0
    local IFS='|' line
    for line in $want; do grep -qF -- "$line" "$tmp/out" || ok=1; done
  fi
  if [ "$ok" = 0 ]; then
    passed=$((passed + 1))
    echo "  ok    $name"
  else
    failed=$((failed + 1))
    echo "  FAIL  $name" >&2
    sed 's/^/        /' "$tmp/out" >&2
  fi
}

echo "canary"
tc_case "tuple shape: fixed|var shape: fixed|Swift version 9.9" "a toolchain with both fixed" 'tuple 42\nvar 0'
tc_case "tuple shape: affected|var shape: affected (crashed)" "both affected, the var probe crashing" 'tuple 0\nvar crashed'
tc_case "tuple shape: fixed|var shape: affected (200)" "the var probe losing values" 'tuple 42\nvar 200'
tc_case "tuple shape: affected|var shape: fixed" "only the tuple shape affected" 'tuple 7\nvar 0'
tc_case fails "a canary that crashes uncaught" 'tuple 0' 139
tc_case fails "a canary missing a line" 'tuple 42'
tc_case fails "a -Onone build that answers wrong" 'tuple 42\nvar 0' 0 'tuple 0\nvar 0'
tc_case fails "a canary that doesn't compile" -

echo "canary: $passed passed, $failed failed"
[ "$failed" = 0 ]
