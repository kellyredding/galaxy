# shellcheck shell=bash
# shellcheck disable=SC2154 # the app's settings, set before this is sourced
# Puts the app's latest build on a client device over USB in one step: builds
# it only when there is none yet, when it is older than what it is built from,
# or when it isn't signed with the release key; installs it unless the device
# already has that very build; then opens it. Sourced last, with the script's
# own arguments, by the app's push script:
#
#   . "$root/vendor/ReleaseKit/scripts/device-push.sh" "$@"
#
# The app sets:
#
#   RK_DEVICE_PACKAGE      the app's package name on the device (required)
#   RK_DEVICE_ARTIFACT     the build's file, which rk_device_build writes
#                          (required)
#   RK_DEVICE_SOURCES      what the build is made from, files or folders: a
#                          bash array, one path an element, a space in one
#                          allowed, or words; the build is stale when a file
#                          under one is newer than RK_DEVICE_ARTIFACT
#                          (required)
#   RK_DEVICE_LAUNCH       what opens it, PACKAGE/ACTIVITY as the device's
#                          activity manager takes it (default
#                          RK_DEVICE_PACKAGE/.MainActivity)
#   RK_DEVICE_CERT_SHA256  the release key's certificate SHA-256, lower case
#                          without colons (default RK_KEYSTORE_CERT_SHA256), or
#                          none for a build no release key signs, whose
#                          signature is then never read
#   RK_DEVICE_ADB          the device bridge (default: ANDROID_HOME's
#                          platform-tools/adb, else adb on PATH)
#   RK_DEVICE_APKSIGNER    what reads the build's signature (default: the
#                          newest ANDROID_HOME/build-tools/*/apksigner, else
#                          apksigner on PATH)
#   RK_DEVICE_SERIAL       which device, when several are attached and the app
#                          has no rk_device_connect
#   RK_DEVICE_DISPLAY_NAME the build's name in its lines, set in the client's
#                          own settings (default RK_DISPLAY_NAME, else RK_TOOL,
#                          else RK_DEVICE_PACKAGE); a push never sets
#                          RK_DISPLAY_NAME, the app's own name
#
# The names an assembled installer's install.app.sh shares, RK_DISPLAY_NAME
# and RK_TOOL among them, are read there first, as every core reads them
# (rk_settings_shared_app), from the app rk_settings_app_root finds: RK_ROOT
# when set, else the app this copy is vendored into, wherever the script runs
# from.
#
# and defines:
#
#   rk_device_build        builds RK_DEVICE_ARTIFACT, in a subshell under
#                          set -e, its output the terminal's (required)
#   rk_device_connect ARG...  finds the device, connecting to it first if it
#                          must, given the script's arguments, in a subshell
#                          under set -e: prints its serial, then a tab and its
#                          name when it has one, on stdout, and anything else on
#                          stderr. A non-zero status ends the push with that
#                          status, unchanged (optional: without it, the one
#                          device adb lists, or RK_DEVICE_SERIAL, and the script
#                          takes no arguments)
#
# It never stops adb's server or a build tool's daemon: a device attached over
# the network drops with adb's server.
#
# Exits 0 once the app is open; 2 for a setting or an argument it can't take;
# 1 for a refusal; or the status of the hook, or of adb's install, that failed.

set -euo pipefail

rkdp_who="${0##*/}"
rkdp_say() { printf '== %s\n' "$*"; }
rkdp_refuse() { printf '%s: %s\n' "$rkdp_who" "$*" >&2; exit 1; }

# --- The settings ------------------------------------------------------------

# shellcheck source=SCRIPTDIR/settings.sh
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/settings.sh"
rk_settings_shared_app "$rkdp_who" || exit 2

rkdp_bad=()
[[ -n "${RK_DEVICE_PACKAGE:-}" ]] || rkdp_bad+=("RK_DEVICE_PACKAGE is unset: the app's package name on the device")
[[ -z "${RK_DEVICE_PACKAGE:-}" || "$RK_DEVICE_PACKAGE" =~ ^[A-Za-z0-9_.]+$ ]] \
  || rkdp_bad+=("RK_DEVICE_PACKAGE is not a package name: $RK_DEVICE_PACKAGE")
[[ -n "${RK_DEVICE_ARTIFACT:-}" ]] || rkdp_bad+=("RK_DEVICE_ARTIFACT is unset: the build's file")
# A bash array, one path an element, so a path may hold a space; or words.
if [[ "$(declare -p RK_DEVICE_SOURCES 2>/dev/null)" == "declare -a"* ]]; then
  rkdp_sources=(${RK_DEVICE_SOURCES[@]+"${RK_DEVICE_SOURCES[@]}"})
else
  read -r -a rkdp_sources <<<"${RK_DEVICE_SOURCES:-}"
fi
(( ${#rkdp_sources[@]} > 0 )) || rkdp_bad+=("RK_DEVICE_SOURCES is unset: what the build is made from")
for rkdp_source in ${rkdp_sources[@]+"${rkdp_sources[@]}"}; do
  [[ -e "$rkdp_source" ]] || rkdp_bad+=("RK_DEVICE_SOURCES names $rkdp_source, which isn't there")
done
rkdp_cert="${RK_DEVICE_CERT_SHA256:-${RK_KEYSTORE_CERT_SHA256:-}}"
if [[ -z "$rkdp_cert" ]]; then
  rkdp_bad+=("no release key is pinned: set RK_DEVICE_CERT_SHA256 (or RK_KEYSTORE_CERT_SHA256), or none for a build no release key signs")
elif [[ "$rkdp_cert" != none && ! "$rkdp_cert" =~ ^[0-9a-f]{64}$ ]]; then
  rkdp_bad+=("RK_DEVICE_CERT_SHA256 is not a SHA-256 in lower case without colons, nor none")
fi
rkdp_launch="${RK_DEVICE_LAUNCH:-${RK_DEVICE_PACKAGE:-}/.MainActivity}"
[[ -z "${RK_DEVICE_PACKAGE:-}${RK_DEVICE_LAUNCH:-}" || "$rkdp_launch" =~ ^[A-Za-z0-9_.]+/[A-Za-z0-9_.]+$ ]] \
  || rkdp_bad+=("RK_DEVICE_LAUNCH is not PACKAGE/ACTIVITY: $rkdp_launch")
declare -F rk_device_build >/dev/null || rkdp_bad+=("the app defines no rk_device_build, which builds RK_DEVICE_ARTIFACT")
if ! declare -F rk_device_connect >/dev/null && [[ $# -gt 0 ]]; then
  rkdp_bad+=("takes no arguments without rk_device_connect, not: $*")
fi
if (( ${#rkdp_bad[@]} > 0 )); then
  for rkdp_line in "${rkdp_bad[@]}"; do printf '%s: %s\n' "$rkdp_who" "$rkdp_line" >&2; done
  exit 2
fi
rkdp_artifact="$RK_DEVICE_ARTIFACT"
rkdp_name="${RK_DEVICE_DISPLAY_NAME:-${RK_DISPLAY_NAME:-${RK_TOOL:-$RK_DEVICE_PACKAGE}}}"
# The SDK's own NAME under ANDROID_HOME, when it has one: adb in its platform
# tools, apksigner in its newest build tools. Usage: rkdp_sdk_tool NAME
rkdp_sdk_tool() {
  local rkdp_sdk="${ANDROID_HOME:-}" rkdp_found="" rkdp_version
  [[ -n "$rkdp_sdk" ]] || return 0
  case "$1" in
    adb) if [[ -x "$rkdp_sdk/platform-tools/adb" ]]; then rkdp_found="$rkdp_sdk/platform-tools/adb"; fi ;;
    apksigner)
      while IFS= read -r rkdp_version; do
        if [[ -x "$rkdp_sdk/build-tools/$rkdp_version/apksigner" ]]; then
          rkdp_found="$rkdp_sdk/build-tools/$rkdp_version/apksigner"
        fi
      done < <(for rkdp_version in "$rkdp_sdk"/build-tools/*/apksigner; do
                 rkdp_version="${rkdp_version%/apksigner}"
                 printf '%s\n' "${rkdp_version##*/}"
               done | sort -t. -k1,1n -k2,2n -k3,3n)
      ;;
  esac
  printf '%s' "$rkdp_found"
}
# Each tool: the app's setting, else the SDK's under ANDROID_HOME, else PATH's.
rkdp_adb="${RK_DEVICE_ADB:-$(rkdp_sdk_tool adb)}"
rkdp_adb="${rkdp_adb:-adb}"
rkdp_apksigner="${RK_DEVICE_APKSIGNER:-$(rkdp_sdk_tool apksigner)}"
rkdp_apksigner="${rkdp_apksigner:-apksigner}"

command -v "$rkdp_adb" >/dev/null \
  || rkdp_refuse "can't find adb, the device bridge, at $rkdp_adb; install the platform tools, or set ANDROID_HOME to the SDK holding them, or RK_DEVICE_ADB to it."
if [[ "$rkdp_cert" != none ]]; then
  command -v "$rkdp_apksigner" >/dev/null \
    || rkdp_refuse "can't find apksigner, which reads the build's signature, at $rkdp_apksigner; install the build tools, or set ANDROID_HOME to the SDK holding them, or RK_DEVICE_APKSIGNER to it."
fi

# --- The device --------------------------------------------------------------

rkdp_serial=""
rkdp_device=""
if declare -F rk_device_connect >/dev/null; then
  # In a subshell under set -e, never in a ||, so a failing command ends the
  # hook there; its status ends the push as it is.
  set +e
  rkdp_attached="$(set -e; rk_device_connect "$@")"
  rkdp_status=$?
  set -e
  (( rkdp_status == 0 )) || exit "$rkdp_status"
  rkdp_attached="${rkdp_attached%%$'\n'*}"
  rkdp_serial="${rkdp_attached%%$'\t'*}"
  [[ "$rkdp_attached" != *$'\t'* ]] || rkdp_device="${rkdp_attached#*$'\t'}"
  [[ -n "$rkdp_serial" ]] || rkdp_refuse "no device was found to install on."
else
  rkdp_ready=()
  rkdp_unready=()
  while IFS=$'\t' read -r rkdp_s rkdp_state; do
    case "$rkdp_state" in
      device) rkdp_ready+=("$rkdp_s") ;;
      unauthorized) rkdp_unready+=("$rkdp_s") ;;
    esac
  done < <("$rkdp_adb" devices </dev/null 2>/dev/null | tr -d '\r')
  if [[ -n "${RK_DEVICE_SERIAL:-}" ]]; then
    for rkdp_s in ${rkdp_unready[@]+"${rkdp_unready[@]}"}; do
      [[ "$rkdp_s" != "$RK_DEVICE_SERIAL" ]] \
        || rkdp_refuse "the device $rkdp_s hasn't allowed USB debugging from this computer; unlock it, allow it, and run this again."
    done
    for rkdp_s in ${rkdp_ready[@]+"${rkdp_ready[@]}"}; do
      [[ "$rkdp_s" != "$RK_DEVICE_SERIAL" ]] || rkdp_serial="$rkdp_s"
    done
    [[ -n "$rkdp_serial" ]] || rkdp_refuse "the device RK_DEVICE_SERIAL names, $RK_DEVICE_SERIAL, isn't attached."
  elif (( ${#rkdp_ready[@]} == 1 )); then
    rkdp_serial="${rkdp_ready[0]}"
  elif (( ${#rkdp_ready[@]} > 1 )); then
    rkdp_refuse "${#rkdp_ready[@]} devices are attached (${rkdp_ready[*]}); set RK_DEVICE_SERIAL to the one to install on."
  elif (( ${#rkdp_unready[@]} > 0 )); then
    rkdp_refuse "the device ${rkdp_unready[0]} hasn't allowed USB debugging from this computer; unlock it, allow it, and run this again."
  else
    rkdp_refuse "no device is attached; connect one over USB with USB debugging on, and run this again."
  fi
  rkdp_device="$("$rkdp_adb" -s "$rkdp_serial" shell getprop ro.product.model </dev/null 2>/dev/null | tr -d '\r')" || rkdp_device=""
fi
rkdp_device="${rkdp_device:-$rkdp_serial}"
rkdp_say "$rkdp_device ($rkdp_serial)"

# --- The build ---------------------------------------------------------------

# The build's signature names the release key's certificate.
rkdp_signed() {
  local shown
  [[ "$rkdp_cert" != none ]] || return 0
  shown="$("$rkdp_apksigner" verify --print-certs "$rkdp_artifact" </dev/null 2>/dev/null)" || return 1
  [[ $'\n'"$shown"$'\n' == *" certificate SHA-256 digest: $rkdp_cert"$'\n'* ]]
}

rkdp_why=""
if [[ ! -f "$rkdp_artifact" ]]; then
  rkdp_why="there is none yet"
elif [[ -n "$(find "${rkdp_sources[@]}" -type f -newer "$rkdp_artifact" -print -quit 2>/dev/null)" ]]; then
  rkdp_why="it is older than its sources"
elif ! rkdp_signed; then
  rkdp_why="it isn't signed with the release key"
fi
if [[ -n "$rkdp_why" ]]; then
  rkdp_say "building $rkdp_name: $rkdp_why"
  # In a subshell under set -e, never in a ||, so a failing command ends the
  # hook there.
  set +e
  (set -e; rk_device_build)
  rkdp_status=$?
  set -e
  if (( rkdp_status != 0 )); then
    printf '%s: the build failed (above); nothing was installed.\n' "$rkdp_who" >&2
    exit "$rkdp_status"
  fi
  [[ -f "$rkdp_artifact" ]] || rkdp_refuse "the build wrote nothing at $rkdp_artifact; nothing was installed."
  rkdp_signed || rkdp_refuse "the new build isn't signed with the release key, whose certificate is $rkdp_cert; nothing was installed."
else
  rkdp_say "the build is current"
fi

# --- The install -------------------------------------------------------------

# The device's copy, by its checksum. A package that isn't installed answers
# with a failure, read here as no copy.
rkdp_path="$("$rkdp_adb" -s "$rkdp_serial" shell pm path "$RK_DEVICE_PACKAGE" </dev/null 2>/dev/null \
  | tr -d '\r' | awk 'sub(/^package:/, "") { print; exit }')" || rkdp_path=""
rkdp_theirs=""
if [[ -n "$rkdp_path" ]]; then
  rkdp_theirs="$("$rkdp_adb" -s "$rkdp_serial" shell sha256sum "$rkdp_path" </dev/null 2>/dev/null \
    | tr -d '\r' | awk '{ print $1; exit }')" || rkdp_theirs=""
fi
rkdp_ours="$(shasum -a 256 "$rkdp_artifact" | cut -d' ' -f1)"
if [[ "$rkdp_ours" == "$rkdp_theirs" ]]; then
  rkdp_say "$rkdp_device already has this build"
else
  set +e
  "$rkdp_adb" -s "$rkdp_serial" install -r "$rkdp_artifact" </dev/null
  rkdp_status=$?
  set -e
  if (( rkdp_status != 0 )); then
    printf "%s: the device didn't take the build (adb said why, above).\n" "$rkdp_who" >&2
    exit "$rkdp_status"
  fi
fi

# --- Open it -----------------------------------------------------------------

rkdp_started="$("$rkdp_adb" -s "$rkdp_serial" shell am start -n "$rkdp_launch" </dev/null 2>&1 | tr -d '\r')" || true
if [[ "$rkdp_started" == *Error* ]]; then
  rkdp_refuse "the device couldn't open $rkdp_launch: $(grep -m1 Error <<<"$rkdp_started")"
fi
rkdp_say "opened $rkdp_name on $rkdp_device"
case "$rkdp_serial" in
  *:* | *._adb-tls-connect._tcp) echo "Turn wireless debugging off on the device when you're done with it." ;;
esac
