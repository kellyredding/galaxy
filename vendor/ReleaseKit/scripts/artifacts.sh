# shellcheck shell=bash
# shellcheck disable=SC2154 # the app's settings, set before this is sourced
# What packaging, signing and verifying share about an app's artifacts. An
# artifact is a bare binary, staged in the archive folder's bin/, or a .app
# bundle, staged at the archive folder's top. Sourced by package-core.sh,
# release-core.sh and sign.sh, after settings.sh; rk_check_signed calls the
# sourcing core's rk_die.

rk_is_bundle() { [[ -d "$1" && ! -L "$1" && "$1" == *.app ]]; }

# Whether FILE is Mach-O, thin or universal, by its first four bytes in the
# file's order, the six update-forward.sh's rk_update_forward_runnable takes
# (which says why): thin cffaedfe, cefaedfe, feedfacf and feedface; universal
# cafebabe and cafebabf, always big-endian on disk. Read in bash, with no
# process: in the C locale -n counts bytes, and -d '' stops at a NUL, which
# bash 5 would otherwise drop, so a short file or one with a NUL in its first
# four bytes never matches, as with od.
rk_is_macho() {
  local LC_ALL=C magic=
  [[ -f "$1" && ! -L "$1" ]] || return 1
  IFS= read -r -n 4 -d '' magic 2>/dev/null <"$1" || true
  case "$magic" in
    $'\xcf\xfa\xed\xfe'|$'\xce\xfa\xed\xfe'|$'\xfe\xed\xfa\xcf'|$'\xfe\xed\xfa\xce') return 0 ;;
    $'\xca\xfe\xba\xbe'|$'\xca\xfe\xba\xbf') return 0 ;;
  esac
  return 1
}

# A key's value in a property list, or nothing. Usage: rk_plist_value PLIST KEY
rk_plist_value() { /usr/libexec/PlistBuddy -c "Print :$2" "$1" 2>/dev/null || true; }

# The key of a bundle's Info.plist that holds the commit it was built from.
RK_BUILD_COMMIT_KEY=RKBuildCommit

# Writes the build's stamp into BUNDLE's Info.plist, before it is signed:
# CFBundleShortVersionString and CFBundleVersion VERSION, RKBuildCommit COMMIT.
# Usage: rk_stamp_bundle BUNDLE VERSION COMMIT
rk_stamp_bundle() {
  local plist="$1/Contents/Info.plist" key value
  # A build's usual Info.plist, both versions and no commit, in one
  # PlistBuddy: it fails if any command does, and then each key is stamped
  # again, Set then Add, as before.
  /usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $2" -c "Set :CFBundleVersion $2" \
    -c "Add :$RK_BUILD_COMMIT_KEY string $3" "$plist" >/dev/null 2>&1 && return 0
  for key in CFBundleShortVersionString CFBundleVersion "$RK_BUILD_COMMIT_KEY"; do
    value="$2"
    [[ "$key" != "$RK_BUILD_COMMIT_KEY" ]] || value="$3"
    /usr/libexec/PlistBuddy -c "Set :$key $value" "$plist" >/dev/null 2>&1 \
      || /usr/libexec/PlistBuddy -c "Add :$key string $value" "$plist" >/dev/null \
      || rk_die "${1##*/}'s Info.plist couldn't be stamped with $key"
  done
}

# Refuses BUNDLE unless its Info.plist holds the stamp rk_stamp_bundle writes
# for VERSION and COMMIT. Usage: rk_check_bundle_stamp BUNDLE VERSION COMMIT
rk_check_bundle_stamp() {
  local plist="$1/Contents/Info.plist" have
  # The stamp read in one PlistBuddy: it fails if any Print does, and each
  # Print ends in a newline, so with none in VERSION or COMMIT these lines
  # are the stamp. Anything else is read a key at a time, as before.
  if [[ "$2$3" != *$'\n'* ]]; then
    have="$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" -c "Print :CFBundleVersion" \
      -c "Print :$RK_BUILD_COMMIT_KEY" "$plist" 2>/dev/null && printf x)" || true
    [[ "$have" != "$2"$'\n'"$2"$'\n'"$3"$'\nx' ]] || return 0
  fi
  have="$(rk_plist_value "$plist" CFBundleShortVersionString) $(rk_plist_value "$plist" CFBundleVersion) $(rk_plist_value "$plist" "$RK_BUILD_COMMIT_KEY")"
  [[ "$have" == "$2 $2 $3" ]] \
    || rk_die "${1##*/} is stamped '$have' (CFBundleShortVersionString, CFBundleVersion, $RK_BUILD_COMMIT_KEY), not '$2 $2 $3'"
}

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
# Each sum is the first word shasum printed, with its status, as cut gave it:
# printed even when shasum or a stage before it failed.
rk_tree_sha256() (
  local sum status=0
  cd "$1" || exit 1
  sum="$(find . \( -type f -o -type l \) -print0 | LC_ALL=C sort -z | while IFS= read -r -d '' p; do
    if [[ -L "$p" ]]; then
      printf 'link %s -> %s\n' "$p" "$(readlink "$p")"
    else
      file_sum="$(shasum -a 256 < "$p")" || true
      printf '%s %s\n' "${file_sum%% *}" "$p"
    fi
  done | shasum -a 256)" || status=$?
  [[ -z "$sum" ]] || printf '%s\n' "${sum%% *}"
  exit "$status"
)

# An artifact's checksum: a binary's own SHA-256, a bundle's rk_tree_sha256.
rk_artifact_sha256() {
  local sum status=0
  if [[ -d "$1" ]]; then rk_tree_sha256 "$1"; return; fi
  sum="$(shasum -a 256 "$1")" || status=$?
  [[ -z "$sum" ]] || printf '%s\n' "${sum%% *}"
  return "$status"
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

# This account's home folder, from the password database and never from HOME,
# which a test sandboxes, or nothing. git-credentials.sh says why only such a name
# is expanded, and what RK_REAL_HOME is. Usage: rk_account_home
rk_account_home() {
  local name home="${RK_REAL_HOME:-}"
  if [[ -z "$home" ]]; then
    name="$(id -un 2>/dev/null)" || name=
    case "$name" in
      '' | -* | *[!A-Za-z0-9._-]*) ;;
      *[!0-9]*) eval "home=~$name" ;;
    esac
  fi
  if [[ "$home" == /* && -d "$home" ]]; then printf '%s\n' "$home"; fi
}

# Takes the app's root and this account's home out of ARTIFACT's programs, before
# they are signed: the linker's debug entries whole, and a path a compiler wrote in
# at its own length, or all after it would move. Usage: rk_remove_build_paths ARTIFACT
rk_remove_build_paths() {
  local file from said home folders
  home="$(rk_account_home)"
  # Each as it is named and as it is on disk.
  folders="$(for folder in "${RK_ROOT:-}" "$home" "${HOME:-}"; do
    [[ "$folder" == /?*/?* && -d "$folder" ]] || continue
    printf '%s\n' "${folder%/}"
    (cd -P "$folder" && pwd -P)
  done)"
  while IFS= read -r file; do
    from="$file"
    # MEASURED (Xcode 27.3): strip changes a file with no such entry too, and
    # refuses to write over a read-only one, which a library often is.
    if rk_is_macho "$file" \
       && ! xcrun nm -ap -arch all "$file" </dev/null 2>/dev/null | awk '$2 == "-" && $5 ~ /^O?SOL?$/ { n = 1 } END { exit n }'; then
      from="$file.stripped"
      said="$(xcrun strip -S -o "$from" "$file" </dev/null 2>&1)" \
        || rk_die "${file##*/}'s debug entries, which name the folders it was built in, couldn't be removed:"$'\n'"$said"
    fi
    LC_ALL=C RK_BUILD_FOLDERS="$folders" /usr/bin/perl -e '
      use strict;
      my ($file, $from) = @ARGV;
      # The longest first: the root is usually in the home folder.
      my @folders = sort { length $b <=> length $a } split /\n/, $ENV{RK_BUILD_FOLDERS};
      my $any = join "|", map { quotemeta } @folders;
      open my $in, "<:raw", $from or exit 1;
      my $data = do { local $/; <$in> } // "";
      my $found = @folders && $data =~ s{($any)(?![A-Za-z0-9._-])}{"/" . "_" x (length($1) - 1)}ge;
      exit 0 unless $found || $from ne $file;
      my $mode = (stat $file)[2] & 07777;
      open my $out, ">:raw", "$file.clean" or exit 1;
      print $out $data or exit 1;
      close $out or exit 1;
      chmod $mode, "$file.clean" and rename "$file.clean", $file or exit 1;' "$file" "$from" </dev/null 2>/dev/null \
      || rk_die "the folders ${file##*/} was built in couldn't be taken out of it"
    [[ "$from" == "$file" ]] || rm -f "${from:?}"
  done < <(if [[ -d "$1" ]]; then rk_bundle_macho "$1"; else printf '%s\n' "$1"; fi)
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

# Succeeds when version FIRST is newer than SECOND, compared a part at a time
# as numbers, a missing part 0: 15.0 and 15 are equal, 15.10 is newer than
# 15.9. Usage: rk_version_newer FIRST SECOND
rk_version_newer() {
  local first="$1" second="$2" a b
  while [[ -n "$first" || -n "$second" ]]; do
    a="${first%%.*}" b="${second%%.*}"
    a="${a:-0}" b="${b:-0}"
    if (( 10#$a > 10#$b )); then return 0; fi
    if (( 10#$a < 10#$b )); then return 1; fi
    if [[ "$first" == *.* ]]; then first="${first#*.}"; else first=""; fi
    if [[ "$second" == *.* ]]; then second="${second#*.}"; else second=""; fi
  done
  return 1
}

# Refuses, naming it, a slice of a Mach-O file of ARTIFACT built for a newer
# macOS than RK_MIN_MACOS, and a bundle whose LSMinimumSystemVersion is newer:
# an older floor runs, so it is never an exact match. Checked with RK_ARCHS,
# as rk_check_archs is. Usage: rk_check_min_macos ARTIFACT
rk_check_min_macos() {
  [[ -n "${RK_ARCHS:-}" ]] || return 0
  local file arch built minos floor
  while IFS= read -r file; do
    for arch in $(lipo -archs "$file" 2>/dev/null); do
      built="$(vtool -arch "$arch" -show-build "$file" 2>/dev/null || true)"
      while IFS= read -r minos; do
        [[ -n "$minos" ]] || continue
        if rk_version_newer "$minos" "$RK_MIN_MACOS"; then
          rk_die "${file##*/} ($arch) is built for macOS $minos, newer than RK_MIN_MACOS $RK_MIN_MACOS"
        fi
      done < <(awk '$1 == "cmd" { cmd = $2; platform = "" }
                    $1 == "platform" { platform = $2 }
                    cmd == "LC_BUILD_VERSION" && platform == "MACOS" && $1 == "minos" { print $2 }
                    cmd == "LC_VERSION_MIN_MACOSX" && $1 == "version" { print $2 }' <<<"$built")
    done
  done < <(if [[ -d "$1" ]]; then rk_bundle_macho "$1"; else printf '%s\n' "$1"; fi)
  [[ -d "$1" ]] || return 0
  floor="$(rk_plist_value "$1/Contents/Info.plist" LSMinimumSystemVersion)"
  if [[ -n "$floor" ]] && rk_version_newer "$floor" "$RK_MIN_MACOS"; then
    rk_die "${1##*/}'s LSMinimumSystemVersion is $floor, newer than RK_MIN_MACOS $RK_MIN_MACOS"
  fi
}

# Refuses, as WHO, naming each, a bin/ in DIR whose programs aren't the ones
# an assembled installer installs, RK_BINARIES (RK_TOOL by default) and
# RK_HELPERS, read from RK_ROOT's install.app.sh: one the build made and no
# install would put in place, or one named that the build didn't make. MORE
# are names bin/ will hold beyond DIR's (copies made after signing).
# Usage: rk_check_program_list WHO DIR [MORE]...
rk_check_program_list() {
  local who="$1" dir="$2" tool binaries helpers name made=() bad=false
  shift 2
  [[ "$(rk_setting installer "${RK_ROOT:-}")" == assembled && -f "${RK_ROOT:-}/install.app.sh" ]] || return 0
  tool="$(rk_install_app_value "$RK_ROOT" RK_TOOL)"
  binaries="$(rk_install_app_value "$RK_ROOT" RK_BINARIES)"
  binaries="${binaries:-$tool}"
  helpers="$(rk_install_app_value "$RK_ROOT" RK_HELPERS)"
  for name in "$dir"/bin/*; do
    if [[ -e "$name" ]]; then made+=("${name##*/}"); fi
  done
  made+=("$@")
  for name in ${made[@]+"${made[@]}"}; do
    if [[ " $binaries $helpers " != *" $name "* ]]; then
      echo "$who: the build made bin/$name, which install.app.sh names in neither RK_BINARIES nor RK_HELPERS, so no install would put it in place." >&2
      bad=true
    fi
  done
  for name in $binaries; do
    if [[ " ${made[*]-} " != *" $name "* ]]; then
      echo "$who: install.app.sh names $name in RK_BINARIES, but the build made no bin/$name, so every install would refuse the archive." >&2
      bad=true
    fi
  done
  for name in $helpers; do
    if [[ " ${made[*]-} " != *" $name "* ]]; then
      echo "$who: install.app.sh names $name in RK_HELPERS, but the build made no bin/$name." >&2
      bad=true
    fi
  done
  if $bad; then exit 1; fi
}

# Whether the app's hardened_runtime setting asks for it on KIND, binary or
# bundle (a bundle's nested code goes with its bundle): from the releasekit.conf
# at the root rk_settings_app_root finds, RK_ROOT, else the app this copy is
# vendored into, so a vendored sign.sh run without RK_ROOT signs and verifies
# as bin/package does.
rk_runtime_wanted() {
  case "$(rk_setting hardened_runtime "$(rk_settings_app_root)")" in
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
# the plist a property list. A relative PLIST is under the app's root
# (rk_settings_app_path: RK_ROOT, else the app this copy is vendored into).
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
rk_entitlements_path() { rk_settings_app_path "$1"; }

# The entitlements file RK_ENTITLEMENTS gives IDENTIFIER, or nothing.
# Usage: rk_entitlements_for IDENTIFIER
rk_entitlements_for() {
  local word
  for word in ${RK_ENTITLEMENTS:-}; do
    if [[ "${word%%=*}" == "$1" ]]; then rk_entitlements_path "${word#*=}"; return 0; fi
  done
}

# Whether TEXT is printable ASCII, spaces, tabs and newlines alone, byte by
# byte in the C locale. Usage: rk_plain_ascii TEXT
rk_plain_ascii() {
  local LC_ALL=C
  [[ "$1" != *[![:print:][:space:]]* ]]
}

# Refuses PATH unless it is signed as HOW says: adhoc (any signature),
# identity (by some identity) or pinned (by RK_IDENTITY, whose certificate is
# RK_RELEASE_SHA1); as ID, unless ID is empty; and with the hardened runtime
# exactly when the setting asks for it on KIND (binary or bundle). A bundle is
# verified with its nested code. PATH is absolute; LABEL names it in messages.
# Usage: rk_check_signed HOW PATH KIND ID LABEL
rk_check_signed() {
  local how="$1" path="$2" kind="$3" id="$4" label="$5" sig flags="" has=false certs sha1 line
  local re='^CodeDirectory .*flags=0x[0-9a-f]*\(([^)]*)\).*'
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
  # The names in each CodeDirectory line's flags=0x...(...), one a line:
  # matched in bash, with no process, when codesign said plain ASCII, where
  # this gives sed's answer; anything else goes to sed as before, which may
  # refuse a byte that isn't UTF-8.
  if rk_plain_ascii "$sig"; then
    while IFS= read -r line; do
      if [[ "$line" =~ $re ]]; then flags+="${BASH_REMATCH[1]}"$'\n'; fi
    done <<<"$sig"
    while [[ "$flags" == *$'\n' ]]; do flags="${flags%$'\n'}"; done
  else
    flags="$(sed -n 's/^CodeDirectory .*flags=0x[0-9a-f]*(\([^)]*\)).*/\1/p' <<<"$sig")"
  fi
  [[ ",$flags," == *",runtime,"* ]] && has=true
  if rk_runtime_wanted "$kind"; then
    $has || rk_die "$label is signed without the hardened runtime, which hardened_runtime=$(rk_setting hardened_runtime "$(rk_settings_app_root)") asks for"
  else
    ! $has || rk_die "$label is signed with the hardened runtime, which hardened_runtime=$(rk_setting hardened_runtime "$(rk_settings_app_root)") leaves off"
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
