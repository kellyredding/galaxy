# shellcheck shell=bash
# The app's choices: releasekit.conf at its root, optional, one KEY=VALUE a
# line, with # comments and blank lines. Each is one of a few values ReleaseKit
# knows; an app's names, paths and lists are RK_ variables its scripts set
# instead. Sourced by every core and by vendor-check.sh. README.md, "Settings
# and hooks", lists each.
#
#   installer=assembled|own            default assembled
#   wrapped=true|false                 default true
#   hardened_runtime=none|bundles|all  default none
#   fetch=gh|curl                      default gh
#   local_sign=auto|op                 default auto

# Each setting, then every value it takes, its default first.
rk_settings_known() {
  printf '%s\n' \
    'installer assembled own' \
    'wrapped true false' \
    'hardened_runtime none bundles all' \
    'fetch gh curl' \
    'local_sign auto op'
}

# The architectures RK_ARCHS lists (default arm64) as people know them, joined
# with "or": "Apple Silicon or Intel". Returns 2, saying so, for a word that
# isn't arm64 or x86_64. Usage: rk_archs_named WHO
rk_archs_named() {
  local who="$1" arch named=""
  for arch in ${RK_ARCHS:-arm64}; do
    case "$arch" in
      arm64) named+="${named:+ or }Apple Silicon" ;;
      x86_64) named+="${named:+ or }Intel" ;;
      *) printf '%s: RK_ARCHS takes arm64 and x86_64, not %s\n' "$who" "$arch" >&2; return 2 ;;
    esac
  done
  [[ -n "$named" ]] || { printf '%s: RK_ARCHS names no architecture\n' "$who" >&2; return 2; }
  printf '%s' "$named"
}

# The app's own advice after a refusal: RK_TIP_<NAME>, when the app sets it,
# printed as it is on stderr, after the refusal's lines. README.md, "Tips",
# lists each NAME and the refusals that take it. Usage: rk_tip NAME
rk_tip() {
  local tip="RK_TIP_$1"
  [[ -z "${!tip:-}" ]] || printf '%s\n' "${!tip}" >&2
}

# The conf file of the app at ROOT, or nothing without a ROOT.
# Usage: rk_settings_file ROOT
rk_settings_file() { [[ -z "$1" ]] || printf '%s/releasekit.conf' "$1"; }

# Prints the setting's value from ROOT's releasekit.conf, or its default.
# Usage: rk_setting KEY ROOT
rk_setting() {
  local key="$1" conf value="" line default
  conf="$(rk_settings_file "$2")"
  if [[ -f "$conf" ]]; then
    while IFS= read -r line || [[ -n "$line" ]]; do
      [[ "$line" == "$key="* ]] && value="${line#*=}"
    done < "$conf"
  fi
  default="$(rk_settings_known | awk -v k="$key" '$1 == k { print $2 }')"
  printf '%s' "${value:-$default}"
}

# Returns 2, naming each line of ROOT's releasekit.conf that isn't a setting
# and a value it takes. Usage: rk_settings_check WHO ROOT
rk_settings_check() {
  local who="$1" conf line key value bad=() known
  conf="$(rk_settings_file "$2")"
  [[ -f "$conf" ]] || return 0
  known="$(rk_settings_known)"
  while IFS= read -r line || [[ -n "$line" ]]; do
    case "$line" in ''|'#'*) continue ;; esac
    key="${line%%=*}"
    value="${line#*=}"
    if [[ "$line" != *=* ]] \
       || ! awk -v k="$key" -v v="$value" '$1 == k { for (i = 2; i <= NF; i++) if ($i == v) hit = 1 } END { exit !hit }' <<<"$known"; then
      bad+=("$line")
    fi
  done < "$conf"
  (( ${#bad[@]} == 0 )) && return 0
  printf '%s: releasekit.conf: not a setting: %s\n' "$who" "${bad[@]}" >&2
  printf '%s: it takes %s\n' "$who" \
    "$(awk '{ printf "%s%s=", (NR > 1 ? ", " : ""), $1; for (i = 2; i <= NF; i++) printf "%s%s", (i > 2 ? "|" : ""), $i }' <<<"$known")" >&2
  return 2
}
