#!/bin/bash
# Holds every smoke to one count and one ending: each tool target in project.yml
# takes SmokeSupport/SmokeChecks.swift and neither counts nor ends on its own,
# and that file prints and exits as it should. Run by make check.
set -euo pipefail
# Every bash started from here would read the file it names.
unset BASH_ENV
[[ "$0" != */* ]] || cd "${0%/*}"
cd ..

tmp="$(mktemp -d)"
ts_cleanup() { rm -rf "${tmp:?}"; }
trap ts_cleanup EXIT

passed=0
failed=0

ts_result() {
  if [ "$1" = 0 ]; then
    passed=$((passed + 1))
    echo "  ok    $2"
  else
    failed=$((failed + 1))
    echo "  FAIL  $2" >&2
  fi
}

# One "TARGET: why" line for each way a smoke in <dir> breaks the rule, all from
# one awk: macOS checks each program a script starts.
ts_refusals() (
  cd "$1"
  awk '
    FILENAME == "project.yml" {
      if (/^[^ #]/) { on = /^targets:/; name = "" }
      else if (on && /^  [A-Za-z0-9_-]+:/) { name = $1; sub(/:$/, "", name) }
      else if (on && /^    type: tool$/) targets[++n] = name
      else if (on && /^      - SmokeSupport\/SmokeChecks\.swift$/) takes[name] = 1
      next
    }
    FNR == 1 {
      folder = FILENAME
      sub(/\/.*/, "", folder)
      main = FILENAME == folder "/main.swift"
      if (main) { mains[++m] = folder; has[folder] = 1 }
    }
    main && !/^[[:space:]]*(\/\/.*)?$/ { last[folder] = $0 }
    /^([a-z()]+ )*var [A-Za-z]*([Ff]ail|[Pp]ass)/ { counts[folder] = 1 }
    /func (check|checkOnMain|finishSmoke)\(|print\("(PASS|FAIL) / { runs[folder] = 1 }
    /^[^\/]*exit\((0|EXIT_SUCCESS)\)/ { early[folder] = 1 }
    function refuse(who, why) { print who ": " why }
    END {
      for (i = 1; i <= n; i++) {
        t = targets[i]
        tool[t] = 1
        if (!(t in takes)) refuse(t, "doesn\047t take SmokeSupport/SmokeChecks.swift")
        if (!(t in has)) { refuse(t, "has no main.swift"); continue }
        if (last[t] != "finishSmoke()") refuse(t, "main.swift doesn\047t end in finishSmoke()")
        if (t in counts) refuse(t, "has a counter of its own")
        if (t in runs) refuse(t, "runs or reports checks of its own")
        if (t in early) refuse(t, "can pass without its last line")
      }
      for (i = 1; i <= m; i++)
        if (mains[i] ~ /Smoke$/ && !(mains[i] in tool))
          refuse(mains[i], "is no tool target in project.yml")
    }
  ' project.yml */*.swift
)

echo "smokes"

refusals="$(ts_refusals .)"
status=0
[ -z "$refusals" ] || { status=1; echo "$refusals" >&2; }
ts_result "$status" "every smoke counts and ends through the shared file alone"

# A stand-in project whose smokes each break one part of the rule, but the first.
# ts_target <name> [<source>]
ts_target() {
  printf '  %s:\n    type: tool\n    sources:\n      - %s\n      - %s\n' \
    "$1" "${2:-SmokeSupport/SmokeChecks.swift}" "$1" >>"$tmp/tree/project.yml"
}
# ts_smoke <name> <main.swift> [<source>]
ts_smoke() {
  ts_target "$1" "${3:-}"
  printf '%b\n' "$2" >"$tmp/tree/$1/main.swift"
}
mkdir -p "$tmp/tree/"{Good,Alone,Open,Count,Runs,Says,Early,Stray}Smoke
echo 'targets:' >"$tmp/tree/project.yml"
echo 'finishSmoke()' >"$tmp/tree/StraySmoke/main.swift"
ts_smoke GoodSmoke '// var failures\ncheck("x") { true }\nfinishSmoke()\n\n// end'
ts_smoke AloneSmoke 'finishSmoke()' Other.swift
ts_target BareSmoke
ts_smoke OpenSmoke 'check("x") { true }'
# Its counter is in a second file, which counts as much as main.swift.
ts_smoke CountSmoke 'finishSmoke()'
echo 'var failures = 0' >"$tmp/tree/CountSmoke/Tally.swift"
ts_smoke RunsSmoke 'func check(_ n: String) {}\nfinishSmoke()'
ts_smoke SaysSmoke '    print("FAIL  x")\nfinishSmoke()'
ts_smoke EarlySmoke 'if done { exit(0) }\nfinishSmoke()'

want="AloneSmoke: doesn't take SmokeSupport/SmokeChecks.swift
BareSmoke: has no main.swift
OpenSmoke: main.swift doesn't end in finishSmoke()
CountSmoke: has a counter of its own
RunsSmoke: runs or reports checks of its own
SaysSmoke: runs or reports checks of its own
EarlySmoke: can pass without its last line
StraySmoke: is no tool target in project.yml"
got="$(ts_refusals "$tmp/tree")"
status=0
[ "$got" = "$want" ] || { status=1; echo "$got" >&2; }
ts_result "$status" "names each smoke that breaks the rule, and no other"

# The shared file itself, in a program that runs what its argument says.
printf '%s\n' 'import Foundation

switch CommandLine.arguments.dropFirst().first {
case "passes":
    check("one") { true }
case "breaks":
    check("one") { true }
    check("two") { false }
    checkOnMain("three") { false }
case "throws":
    check("one") { throw CocoaError(.fileNoSuchFile) }
default:
    break
}
finishSmoke()' >"$tmp/main.swift"
xcrun swiftc -swift-version 5 -module-name Probe -o "$tmp/Probe-Smoke_2" \
  SmokeSupport/SmokeChecks.swift "$tmp/main.swift"

# ts_ends <case> <status> <standard output, as a pattern> <name>
ts_ends() {
  local out status=0 ok=1
  out="$("$tmp/Probe-Smoke_2" "$1")" || status=$?
  # shellcheck disable=SC2053 # The want is a pattern.
  [[ "$status" = "$2" && "$out" == $3 ]] && ok=0
  ts_result "$ok" "$4"
  [ "$ok" = 0 ] || printf 'exit %s:\n%s\n' "$status" "$out" >&2
}
ts_ends nothing 1 $'\nProbe-Smoke_2: 0 passed, 0 failed' "a program that ran nothing fails"
ts_ends passes 0 $'PASS  one\n\nProbe-Smoke_2: 1 passed, 0 failed' "a program whose checks pass ends well"
ts_ends breaks 1 $'PASS  one\nFAIL  two\nFAIL  three\n\nProbe-Smoke_2: 1 passed, 2 failed' \
  "a failed check is named, counted and fails the program"
ts_ends throws 1 $'FAIL  one — threw: *\n\nProbe-Smoke_2: 0 passed, 1 failed' "a check that throws says what"

echo "smokes: $passed passed, $failed failed"
[ "$failed" = 0 ]
