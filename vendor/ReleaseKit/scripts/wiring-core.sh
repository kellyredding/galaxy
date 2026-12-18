# shellcheck shell=bash
# What wiring-check sources into the shell it runs an app's bin/package or
# bin/release in, before the app's script: when that script sources a core,
# this runs in the core's place and ends the shell, so the app's names and
# hooks are read as the core would read them, and nothing builds, signs,
# tags or publishes. Each fact goes to RKW_REPORT as a NAME<TAB>VALUE line,
# for wiring-check to hold to what the app expects; RKW_DIR is the folder of
# the scripts, RKW_TMP a folder of the run's own, and RKW_MESSAGES the
# messages to hold to naming the app, each ended by a NUL byte.
#
# The app's own settings files are sourced through a function here, so a
# declare or local at their top level would make a variable of that
# function's: like an installed source, they use none.

# Usage: rkw_report NAME [VALUE]
rkw_report() { printf '%s\t%s\n' "$1" "${2-}" >>"$RKW_REPORT"; }

# The first line FILE holds, every tab a space. Usage: rkw_first_line FILE
rkw_first_line() {
  local rkw_line=""
  [[ ! -s "$1" ]] || IFS= read -r rkw_line <"$1" || true
  printf '%s' "${rkw_line//$'\t'/ }"
}

# Nothing read while settings load may reach 1Password or a keychain.
op() { rkw_report called op; echo "wiring-check: op was called" >&2; exit 97; }
security() { rkw_report called security; echo "wiring-check: security was called" >&2; exit 97; }

# The app's script sources its own files as it would; a core it sources runs
# rkw_core instead, and the shell ends there.
.() {
  case "${1-}" in
    release-core.sh|*/release-core.sh|package-core.sh|*/package-core.sh) rkw_core "$1"; exit 0 ;;
  esac
  builtin . "$@"
}
# shellcheck source=/dev/null # the app's own files
source() { . "$@"; }

# Usage: rkw_core CORE, the core's path as the app's script names it.
rkw_core() {
  local rkw_core="$1" rkw_folder
  rkw_folder="$(cd "$(dirname "$rkw_core")" 2>/dev/null && pwd -P)" || rkw_folder=""
  rkw_report core "${rkw_core##*/}"
  rkw_report core-folder "$rkw_folder"
  set +e
  RK_ROOT="${RK_ROOT:-$(cd "$(dirname "$0")/.." && pwd)}"
  case "${rkw_core##*/}" in
    package-core.sh) rkw_package ;;
    release-core.sh) rkw_release ;;
  esac
}

# The names install.app.sh shares and releasekit.conf, as the core WHO reads
# them first; a refusal is reported, and ends the run. Usage: rkw_settings WHO
rkw_settings() {
  local rkw_status=0
  rk_settings_shared_app "$1" 2>"$RKW_TMP/settings.err" || rkw_status=$?
  if (( rkw_status == 0 )); then
    RK_DISPLAY_NAME="${RK_DISPLAY_NAME:-${RK_TOOL:-}}"
    rk_settings_check "$1" "$RK_ROOT" 2>"$RKW_TMP/settings.err" || rkw_status=$?
  fi
  if (( rkw_status != 0 )); then
    rkw_report settings-refused "$(rkw_first_line "$RKW_TMP/settings.err")"
    exit 0
  fi
  rkw_report settings ok
}

# bin/package's part: its settings, its signing settings (signing-env.sh, as
# a signing with op sources it) and the key source, loaded as it is before
# the checks and the build.
rkw_package() {
  # shellcheck source=SCRIPTDIR/settings.sh
  builtin . "$RKW_DIR/settings.sh"
  # shellcheck disable=SC2329 # the core's own, for what a key source calls
  {
    rk_say() { printf '==> %s\n' "$*" >&2; }
    rk_die() { printf 'bin/package: %s\n' "$*" >&2; exit 1; }
  }
  rkw_settings bin/package
  rkw_report begin signing
  # shellcheck source=SCRIPTDIR/signing-env.sh
  builtin . "$RKW_DIR/signing-env.sh" 2>"$RKW_TMP/signing.err"
  rkw_report signing ok
  rk_key_source_load 2>"$RKW_TMP/key-source.err" || true
  rkw_report key-source "${RK_KEY_SOURCE_STATE:-}"
  rkw_report key-source-said "$(rkw_first_line "$RKW_TMP/key-source.err")"
}

# bin/release's part: its settings, the approval source, loaded as it is
# before the options, the names words approving a release must hold, and
# each message held to them as an answered question is, as both texts.
rkw_release() {
  local rkw_name rkw_message rkw_status rkw_i=0
  # shellcheck source=SCRIPTDIR/approval.sh
  builtin . "$RKW_DIR/approval.sh"
  # shellcheck source=SCRIPTDIR/approval-source-load.sh
  builtin . "$RKW_DIR/approval-source-load.sh"
  # shellcheck disable=SC2329 # the core's own, which an approval source's guard wants
  {
    rk_say() { printf '==> %s\n' "$*" >&2; }
    rk_die() { printf 'bin/release: %s\n' "$*" >&2; exit 1; }
    rk_usage_die() { echo "bin/release: $*" >&2; exit 2; }
  }
  rkw_settings bin/release
  rk_approval_source_load 2>"$RKW_TMP/approval-source.err" || true
  rkw_report approval-source "${RK_APPROVAL_SOURCE_STATE:-}"
  rkw_report approval-source-said "$(rkw_first_line "$RKW_TMP/approval-source.err")"
  while IFS= read -r rkw_name; do rkw_report name "$rkw_name"; done < <(rka_names)
  while IFS= read -r rkw_name; do rkw_report other-app "$rkw_name"; done < <(rka_other_apps)
  [[ -s "${RKW_MESSAGES:-}" ]] || return 0
  while IFS= read -r -d '' rkw_message; do
    rkw_i=$((rkw_i + 1))
    rkw_status=0
    (rk_refuse_unless_named "$rkw_message" "$rkw_message") 2>"$RKW_TMP/message.err" || rkw_status=$?
    rkw_report "message-$rkw_i" "$rkw_status"$'\t'"$(rkw_first_line "$RKW_TMP/message.err")"
  done <"$RKW_MESSAGES"
}
