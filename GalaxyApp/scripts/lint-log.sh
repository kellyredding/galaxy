#!/bin/bash
# Refuses NSLog(, print( and GalaxyLog.dbg( in the app's own sources. NSLog
# and print reach no file an agent can read back: the app's lines never surface
# in the unified log, and stdout goes nowhere. A dbg call is for one
# investigation. Comment lines are skipped.
#
# The smoke targets and the canary are command-line tools whose output is
# stdout, so they are not linted.
#
#   scripts/lint-log.sh [DIR]    (default GalaxyApp, from GalaxyApp/)
set -euo pipefail
cd "$(dirname "$0")/.."

dir="${1:-GalaxyApp}"
[ -d "$dir" ] || { echo "lint-log: no such folder: $dir" >&2; exit 2; }

hits="$(
  grep -rnE --include='*.swift' \
    '(^|[^A-Za-z0-9_.])(NSLog|print)\(|GalaxyLog\.dbg\(' "$dir" |
    grep -vE '^[^:]+:[0-9]+:[[:space:]]*(//|\*|/\*)' || true
)"

if [ -n "$hits" ]; then
  printf '%s\n' "$hits" >&2
  {
    echo "lint-log: log through a named GalaxyLog channel (Models/GalaxyLog.swift),"
    echo "  never NSLog or print. GalaxyLog.dbg is for one investigation: remove"
    echo "  it before committing, or make what it logs a channel."
  } >&2
  exit 1
fi
echo "lint-log: no NSLog, print or GalaxyLog.dbg in $dir"
