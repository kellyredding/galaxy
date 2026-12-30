# shellcheck shell=bash
# Galaxy's half of scripts/check-disclosure.sh (ReleaseKit's README, "Private
# details"). It may name its author, but never an employer or a real home folder.

# shellcheck disable=SC2034,SC2088 # ReleaseKit's half reads it, and expands the ~ itself
RK_PRIVATE_LISTS=("denylisted term|GALAXY_DENYLIST|~/.claude/galaxy/denylist.txt|patterns|any-case")

# A letter in brackets keeps a pattern from being a find in this file.
rk_disclosure_kinds() {
  # The last is drawing data in ArtifactDiffView.swift, an address by its shape.
  rk_disclosure_addresses "network address literal" \
    '0\.0\.0\.0' '127\.0\.0\.1' '255\.255\.255\.255' '1\.23\.82\.72'
  rk_disclosure_kind "routed range (CIDR)" "" '\b[0-9]{1,3}(\.[0-9]{1,3}){3}/[0-9]{1,2}\b'
  rk_disclosure_emails "email address" \
    '(?i)[^@]*@([a-z0-9-]+\.)*(kellyredding|example)\.com' \
    'git@github\.com' 'git@gitlab\.com' 'test@test\.com' 't@t\.com'

  # Delimited, since the last part of a UUID can be twelve digits.
  rk_disclosure_kind "cloud account identifier" "" "(^|[[:space:]\"'=(,:])[0-9]{12}(\$|[[:space:]\"'),;])"
  rk_disclosure_kind "cloud resource name" "" 'a[r]n:[a-z-]*:'
  rk_disclosure_kind "internal hostname" "" '\.(internal|corp|intranet)\b'
  # Only the made-up names the examples here use, each as written. The check of
  # a release's archive allows these and no others.
  rk_disclosure_homes "home folder" 'foo' 'me' 'someone' 'user' 'you'

  rk_disclosure_kind "private key block" "" 'BEGIN [A-Z ]*PRIVATE KEY'
  rk_disclosure_kind "bearer or api token" "" \
    '\b(sk-[a-zA-Z0-9]{20,}|ghp_[a-zA-Z0-9]{20,}|xox[baprs]-[a-zA-Z0-9-]{10,})'

  # A placeholder is all capitals, <anything>, Example..., the start of a regular
  # expression, or a $variable a script fills from 1Password's own reply.
  rk_disclosure_references "1Password reference to a vault that is not a placeholder" \
    '[A-Z]+' '<[^>]*>' '…' 'Example[^/]*' '[\[(].*' '\$[A-Za-z_][A-Za-z0-9_]*'
  rk_disclosure_kind "1Password account address that is not a placeholder" "" \
    '(<[^>[:space:]]*>|[a-z0-9][a-z0-9_-]*)\.1passw[o]rd\.(com|eu|ca)' \
    '(?i)(example|<[^>]*>)\.1password\.(com|eu|ca)'
}

rk_disclosure_advice() {
  cat <<'EOF'
This repository is public. Example output and spec fixtures use placeholders, not
whatever was on screen when they were written: ~/projects/my-app for a project's
folder, ~/projects/acme/acme-products for an organisation's repository.
A denylisted term is a word from the private list. Take it out of the file, the
message or the commit, and never add it to any file in this repository. If it is
really fine where it stands, only the person who keeps the list can say so,
with an allowed: line in that list, outside the repository.
For a false positive of any other kind, allow the value itself in
scripts/check-disclosure.app.sh, run vendor/ReleaseKit/bin/assemble, and say in
the commit why it is safe.
EOF
}
