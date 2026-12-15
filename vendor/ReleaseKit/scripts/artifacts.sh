# shellcheck shell=bash
# shellcheck disable=SC2154 # the app's settings, set before this is sourced
# What packaging, signing and verifying share about an app's artifacts. An
# artifact is a bare binary, staged in the archive folder's bin/, or a .app
# bundle, staged at the archive folder's top. Sourced by package-core.sh,
# release-core.sh and sign.sh, after settings.sh; rk_check_signed calls the
# sourcing core's rk_die.

rk_is_bundle() { [[ -d "$1" && ! -L "$1" && "$1" == *.app ]]; }

# Whether FILE is Mach-O, thin or universal, by its first four bytes.
rk_is_macho() {
  local magic
  [[ -f "$1" && ! -L "$1" ]] || return 1
  magic="$(od -An -tx1 -N4 "$1" 2>/dev/null | tr -d ' \n')"
  case "$magic" in
    cffaedfe|cefaedfe|feedfacf|feedface|cafebabe|bebafeca) return 0 ;;
  esac
  return 1
}

# A key's value in a property list, or nothing. Usage: rk_plist_value PLIST KEY
rk_plist_value() { /usr/libexec/PlistBuddy -c "Print :$2" "$1" 2>/dev/null || true; }

# Every Mach-O file inside BUNDLE, its main executable too, one a line.
rk_bundle_macho() {
  local path
  [[ -d "$1/Contents" ]] || return 0
  while IFS= read -r -d '' path; do
    if rk_is_macho "$path"; then printf '%s\n' "$path"; fi
  done < <(find "$1/Contents" -type f -print0)
}

# The code nested in BUNDLE, deepest first, so each piece is signed before
# whatever holds it: every Mach-O file but the bundle's own main executable,
# and every nested bundle that holds code. Usage: rk_bundle_code BUNDLE
rk_bundle_code() {
  local bundle="$1" main="" exe path
  [[ -d "$bundle/Contents" ]] || return 0
  exe="$(rk_plist_value "$bundle/Contents/Info.plist" CFBundleExecutable)"
  [[ -z "$exe" ]] || main="$bundle/Contents/MacOS/$exe"
  {
    while IFS= read -r path; do
      if [[ "$path" != "$main" ]]; then printf '%s\n' "$path"; fi
    done < <(rk_bundle_macho "$bundle")
    while IFS= read -r -d '' path; do
      if [[ -n "$(rk_bundle_macho_any "$path")" ]]; then printf '%s\n' "$path"; fi
    done < <(find "$bundle/Contents" -mindepth 1 -type d \( -name '*.app' -o -name '*.framework' \
               -o -name '*.xpc' -o -name '*.appex' -o -name '*.bundle' -o -name '*.plugin' \
               -o -name '*.systemextension' \) -print0)
  } | awk -F/ '{ print NF "\t" $0 }' | LC_ALL=C sort -t "$(printf '\t')" -k1,1nr -k2 | cut -f2-
}

# The first Mach-O file under DIR, or nothing. Usage: rk_bundle_macho_any DIR
rk_bundle_macho_any() {
  local path
  while IFS= read -r -d '' path; do
    if rk_is_macho "$path"; then printf '%s\n' "$path"; return 0; fi
  done < <(find "$1" -type f -print0)
}

# The checksum of a folder: SHA-256 over one line for each file and link in it,
# sorted by path, "<file's SHA-256> ./<path>" or "link ./<path> -> <target>".
# Usage: rk_tree_sha256 DIR
rk_tree_sha256() (
  cd "$1" || exit 1
  find . \( -type f -o -type l \) -print0 | LC_ALL=C sort -z | while IFS= read -r -d '' p; do
    if [[ -L "$p" ]]; then
      printf 'link %s -> %s\n' "$p" "$(readlink "$p")"
    else
      printf '%s %s\n' "$(shasum -a 256 < "$p" | cut -d' ' -f1)" "$p"
    fi
  done | shasum -a 256 | cut -d' ' -f1
)

# An artifact's checksum: a binary's own SHA-256, a bundle's rk_tree_sha256.
rk_artifact_sha256() {
  if [[ -d "$1" ]]; then rk_tree_sha256 "$1"; else shasum -a 256 "$1" | cut -d' ' -f1; fi
}

# The libraries FILE loads from Homebrew or /usr/local, one a line, but those
# under a root RK_ALLOWED_LIBRARY_ROOTS lists, from every slice of a universal
# file. A release binary that loads one starts only on machines that happen to
# have it where this one does.
# Usage: rk_foreign_libraries FILE
rk_foreign_libraries() {
  local line lib root allowed
  while IFS= read -r line; do
    [[ "$line" == $'\t'* ]] || continue
    lib="${line#$'\t'}"
    lib="${lib% (*}"
    case "$lib" in /opt/homebrew/*|/usr/local/*) ;; *) continue ;; esac
    allowed=false
    for root in ${RK_ALLOWED_LIBRARY_ROOTS:-}; do
      if [[ "$lib" == "$root"* ]]; then allowed=true; fi
    done
    if ! $allowed; then printf '%s\n' "$lib"; fi
  done < <(otool -arch all -L "$1" 2>/dev/null)
}

# Refuses, naming it, a library ARTIFACT's Mach-O files load from outside the
# system. Usage: rk_check_libraries ARTIFACT
rk_check_libraries() {
  local file foreign
  while IFS= read -r file; do
    foreign="$(rk_foreign_libraries "$file")"
    [[ -z "$foreign" ]] \
      || rk_die "${file##*/} links a library outside the system (RK_ALLOWED_LIBRARY_ROOTS allows none of these):"$'\n'"$foreign"
  done < <(if [[ -d "$1" ]]; then rk_bundle_macho "$1"; else printf '%s\n' "$1"; fi)
}

# Refuses, naming it, a Mach-O file of ARTIFACT without a slice for each
# architecture RK_ARCHS lists, when the app sets it; other slices are allowed.
# Unset, nothing is checked. Usage: rk_check_archs ARTIFACT
rk_check_archs() {
  [[ -n "${RK_ARCHS:-}" ]] || return 0
  local file arch
  for arch in $RK_ARCHS; do
    case "$arch" in
      arm64|x86_64) ;;
      *) rk_die "RK_ARCHS takes arm64 and x86_64, not $arch" ;;
    esac
  done
  while IFS= read -r file; do
    for arch in $RK_ARCHS; do
      lipo "$file" -verify_arch "$arch" 2>/dev/null \
        || rk_die "${file##*/} has no $arch slice, though RK_ARCHS says it runs on $arch (it holds: $(lipo -archs "$file" 2>/dev/null || echo none))"
    done
  done < <(if [[ -d "$1" ]]; then rk_bundle_macho "$1"; else printf '%s\n' "$1"; fi)
}

# Whether the app's hardened_runtime setting asks for it on KIND, binary or
# bundle (a bundle's nested code goes with its bundle).
rk_runtime_wanted() {
  case "$(rk_setting hardened_runtime "${RK_ROOT:-}")" in
    all) return 0 ;;
    bundles) [[ "$1" == bundle ]] ;;
    *) return 1 ;;
  esac
}

# The identifier PATH is signed as: a bundle's own CFBundleIdentifier (a
# framework's is under Resources), a file's RK_BINARY_ID_PREFIX.<its name>.
# Usage: rk_code_identifier PATH
rk_code_identifier() {
  local plist
  if [[ -d "$1" ]]; then
    for plist in "$1/Contents/Info.plist" "$1/Resources/Info.plist"; do
      if [[ -f "$plist" ]]; then rk_plist_value "$plist" CFBundleIdentifier; return 0; fi
    done
  else
    printf '%s.%s' "$RK_BINARY_ID_PREFIX" "${1##*/}"
  fi
}

# Returns 2, saying why, unless every RK_ENTITLEMENTS word is IDENTIFIER=PLIST,
# the plist a property list. A relative PLIST is under RK_ROOT (else here).
# Usage: rk_entitlements_check WHO
rk_entitlements_check() {
  local who="$1" word file
  for word in ${RK_ENTITLEMENTS:-}; do
    if [[ ! "$word" =~ ^[^=/]+=.+$ ]]; then
      echo "$who: RK_ENTITLEMENTS takes IDENTIFIER=PLIST words, not '$word'" >&2
      return 2
    fi
    file="$(rk_entitlements_path "${word#*=}")"
    plutil -lint -s "$file" >/dev/null 2>&1 \
      || { echo "$who: RK_ENTITLEMENTS gives ${word%%=*} $file, which is no property list" >&2; return 2; }
  done
}
rk_entitlements_path() { if [[ "$1" == /* ]]; then printf '%s' "$1"; else printf '%s/%s' "${RK_ROOT:-$PWD}" "$1"; fi; }

# The entitlements file RK_ENTITLEMENTS gives IDENTIFIER, or nothing.
# Usage: rk_entitlements_for IDENTIFIER
rk_entitlements_for() {
  local word
  for word in ${RK_ENTITLEMENTS:-}; do
    if [[ "${word%%=*}" == "$1" ]]; then rk_entitlements_path "${word#*=}"; return 0; fi
  done
}

# Refuses PATH unless it is signed as HOW says: adhoc (any signature),
# identity (by some identity) or pinned (by RK_IDENTITY, whose certificate is
# RK_RELEASE_SHA1); as ID, unless ID is empty; and with the hardened runtime
# exactly when the setting asks for it on KIND (binary or bundle). A bundle is
# verified with its nested code. PATH is absolute; LABEL names it in messages.
# Usage: rk_check_signed HOW PATH KIND ID LABEL
rk_check_signed() {
  local how="$1" path="$2" kind="$3" id="$4" label="$5" sig flags has=false certs sha1
  if [[ "$kind" == bundle && -d "$path" ]]; then
    codesign --verify --deep --strict "$path" >/dev/null 2>&1 || rk_die "$label does not verify"
  else
    codesign --verify --strict "$path" >/dev/null 2>&1 || rk_die "$label does not verify"
  fi
  # Captured before matching: under pipefail, `| grep -q` exits on its match,
  # codesign dies of SIGPIPE writing the lines after it, and the check fails.
  sig="$(codesign -dv --verbose=2 "$path" 2>&1)"
  case "$how" in
    identity) [[ "$sig" == *$'\nAuthority='* ]] || rk_die "$label is not signed by an identity" ;;
    pinned) [[ "$sig" == *$'\n'"Authority=$RK_IDENTITY"$'\n'* ]] || rk_die "$label is not signed by $RK_IDENTITY" ;;
  esac
  [[ -z "$id" || "$sig" == *$'\n'"Identifier=$id"$'\n'* ]] || rk_die "$label is not signed as $id"
  flags="$(sed -n 's/^CodeDirectory .*flags=0x[0-9a-f]*(\([^)]*\)).*/\1/p' <<<"$sig")"
  [[ ",$flags," == *",runtime,"* ]] && has=true
  if rk_runtime_wanted "$kind"; then
    $has || rk_die "$label is signed without the hardened runtime, which hardened_runtime=$(rk_setting hardened_runtime "${RK_ROOT:-}") asks for"
  else
    ! $has || rk_die "$label is signed with the hardened runtime, which hardened_runtime=$(rk_setting hardened_runtime "${RK_ROOT:-}") leaves off"
  fi
  # Entitlements RK_ENTITLEMENTS gives it, as they were signed in.
  if [[ -n "${RK_ENTITLEMENTS:-}" ]] && $has; then
    local file signed wanted
    file="$(rk_entitlements_for "${id:-$(rk_code_identifier "$path")}")"
    if [[ -n "$file" ]]; then
      signed="$(codesign -d --entitlements - --xml "$path" 2>/dev/null | plutil -convert xml1 -o - - 2>/dev/null || true)"
      wanted="$(plutil -convert xml1 -o - "$file" 2>/dev/null || true)"
      [[ -n "$wanted" && "$signed" == "$wanted" ]] || rk_die "$label is not signed with the entitlements in $file"
    fi
  fi
  [[ "$how" == pinned ]] || return 0
  # The name alone can be forged by any identity; the pin can't.
  certs="$(mktemp -d "${TMPDIR:-/tmp}/releasekit-certs.XXXXXX")"
  (cd "$certs" && codesign -d --extract-certificates=cert "$path" >/dev/null 2>&1) || true
  if [[ ! -f "$certs/cert0" ]]; then
    rm -rf "${certs:?}"
    rk_die "no certificate could be read from $label's signature"
  fi
  sha1="$(shasum -a 1 "$certs/cert0" | cut -d' ' -f1 | tr '[:lower:]' '[:upper:]')"
  rm -rf "${certs:?}"
  [[ "$sha1" == "$RK_RELEASE_SHA1" ]] || rk_die "$label is signed by certificate $sha1, not the pinned $RK_RELEASE_SHA1"
}

# Refuses a bundle's whole signature as rk_check_signed does each piece: the
# bundle as ID, and each piece of its nested code. Usage: rk_check_bundle_signed HOW BUNDLE ID
rk_check_bundle_signed() {
  local how="$1" bundle="$2" id="$3" name nested
  name="${bundle##*/}"
  rk_check_signed "$how" "$bundle" bundle "$id" "$name"
  while IFS= read -r nested; do
    rk_check_signed "$how" "$nested" bundle "" "$name/${nested#"$bundle"/}"
  done < <(rk_bundle_code "$bundle")
}
