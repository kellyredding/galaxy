#!/bin/bash
# Runs the Makefile's metal-toolchain check against a stand-in xcodebuild and
# xcode-select: what it refuses, what it lets through, and that a pass stamped
# for this Xcode skips the ask while another Xcode asks again. Run by make check.
set -euo pipefail
cd "$(dirname "$0")/.."

tmp="$(mktemp -d)"
tm_cleanup() { rm -rf "${tmp:?}"; }
trap tm_cleanup EXIT

passed=0
failed=0

# The Xcode the stand-in xcode-select names, and its version.plist.
mkdir -p "$tmp/Xcode.app/Contents/Developer"
echo "version 1" >"$tmp/Xcode.app/Contents/version.plist"
printf '#!/bin/sh\necho "%s"\n' "$tmp/Xcode.app/Contents/Developer" >"$tmp/xcode-select"
chmod +x "$tmp/xcode-select"

# Runs the check with xcodebuild answering <output> and exiting <status>, and
# expects <want> (refuses, passes, or skips: passes without asking xcodebuild).
# The stamp is left as the case before left it.
tm_case() {
  local want="$1" name="$2" output="$3" xstatus="$4" status=0 ok=1
  printf '#!/bin/sh\necho asked >>"%s"\nprintf "%%s\\n" "%s"\nexit %s\n' "$tmp/asked" "$output" "$xstatus" >"$tmp/xcodebuild"
  chmod +x "$tmp/xcodebuild"
  rm -f "$tmp/asked"
  PATH="$tmp:$PATH" make --no-print-directory -s metal-toolchain METAL_STAMP="$tmp/stamp" >"$tmp/out" 2>&1 || status=$?
  case "$want:$status" in
    refuses:0) ;;
    refuses:*) grep -qF "xcodebuild -downloadComponent MetalToolchain" "$tmp/out" && ok=0 ;;
    passes:0) [ -e "$tmp/asked" ] && [ -s "$tmp/stamp" ] && ok=0 ;;
    skips:0) [ ! -e "$tmp/asked" ] && ok=0 ;;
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
tm_case refuses "a toolchain not installed" "Status: not installed" 0
tm_case refuses "an xcodebuild that can't say" "" 1
tm_case passes "an installed toolchain, stamping it" "Status: installed" 0
tm_case skips "a toolchain stamped for this Xcode" "Status: not installed" 0
echo "version 2" >"$tmp/Xcode.app/Contents/version.plist"
tm_case refuses "a toolchain stamped for another Xcode, asked again" "Status: not installed" 0

echo "metal-toolchain: $passed passed, $failed failed"
[ "$failed" = 0 ]
