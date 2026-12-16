# shellcheck shell=bash
# Sourced by bin/package and bin/release: the check that a staged or unpacked
# galaxy/ folder holds Galaxy.app linked statically, as its packages are.

# Prints the problem and returns 1, or returns 0. A framework or a Mach-O
# beside the app's executable means a package went dynamic.
gx_check_static_linking() {
  local app="$1/Galaxy.app" f
  if [[ -e "$app/Contents/Frameworks" ]]; then
    echo "Galaxy.app has a Contents/Frameworks folder"
    return 1
  fi
  while IFS= read -r f; do
    [[ "$f" == "$app/Contents/MacOS/Galaxy" ]] && continue
    if [[ "$(file -b "$f")" == Mach-O* ]]; then
      echo "Galaxy.app holds an unchecked Mach-O: ${f#"$app"/}"
      return 1
    fi
  done < <(find "$app" -type f)
}
