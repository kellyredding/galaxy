# shellcheck shell=bash
# Whether the words approving a release name the app, for the app's
# rk_approve: the hook decides where the words come from, and this decides
# whether they name it, the same in every app. Sourced by release-core.sh
# before rk_approve runs; an app's own specs may source it alone. Needs jq.
#
#   RK_APPROVAL_NAMES   the app's names, comma-separated ("Q+, Example
#                       Tool"), never their spoken forms, which the match
#                       derives; the first is the one messages give
#                       (optional; default RK_TOOL)
#
#   rk_refuse_unless_named MESSAGE QUOTED [WHAT]
#       Returns 0 when the whole message approving the release and the words
#       quoted from it both name the app as a word of their own. Otherwise it
#       refuses the release, exiting with one line on stderr:
#       - the message doesn't name it: exit 1, "bin/release: WHAT doesn't name
#         APP as a word of its own, so it approves no release of APP: ask
#         again for approval in words that name APP.";
#       - the message does, the quoted words don't: exit 1, "bin/release: the
#         quoted words don't name APP as a word of its own, though WHAT does:
#         quote the words that name APP, e.g. "…", with no need to ask
#         again.", the example the message's own words around its name;
#       - it can't tell (no names, no jq): exit 2, "bin/release: couldn't tell
#         whether WHAT and the quoted words name APP: REASON.";
#       - fewer than two texts: exit 2, saying the check takes both.
#       WHAT names the message in those lines (default "the approving
#       message"): "message m-1a2b3c", say. An approval with nothing quoted
#       from it, a question answered, passes its whole text as both.
#
#   rk_refuse_unrelayed DRY_RUN APP FORMS
#       For rk_approve when none of its approval's options were given. In an
#       agent's shell (CLAUDECODE set, as Claude Code sets it in each shell it
#       runs), a real release is refused, exit 1, in ReleaseKit's words: APP
#       the app's name, FORMS how the app's check takes a relayed word (its
#       options, "--relayed-by LEAD --message m-… --words …", say), then the
#       key source's own help line, when it has one (rk_key_source_help). A
#       dry run, or a person's own terminal, returns 0.
#   rk_relay_help APP FORMS
#       Prints what bin/release --help says of who releases, in ReleaseKit's
#       words, FORMS after "bin/release" wrapped between words within 80
#       columns, then the key source's own help line, when it has one. The
#       approval check's rk_approval_help calls it, and may add lines of its
#       own after: what each of FORMS reads.
#
# A name counts however speech-to-text spells it, every form derived from the
# name itself, so no app lists its spoken forms:
# - in any case: "SAMPLE-tool", "sAmPlE-ToOl";
# - with any run of whitespace, a "-" or a "_" (spaces around either too), or
#   nothing, wherever the name has a space, a "-", a "_" or a boundary between
#   two of its characters: "sample tool", "sample_tool", "sampletool",
#   "sample - tool";
# - with a symbol's spoken word in its place, from the one table below
#   (rka_symbol_words): "Q plus", "Q +" and "Q+" each name Q+.
# It must still name the app as a whole, beside neither a letter, a digit,
# "_" or "-", nor any other character one of the names holds: "Sample-Tool's"
# names sample-tool, "sample-tool-x", "mysample-tool" and "sample" don't, and
# with "Q+" among the names, "Q++" and "Q+1" don't name Q+.
#
# rk_words_name_app and rk_refuse_unnamed, which held one text at a time and
# left which texts to the app, refuse whenever they are called.
#
# It gives an approval source rk_app_name too (settings.sh): the app's name
# in words, RK_DISPLAY_NAME, else RK_TOOL, for its own lines and those it
# passes rk_refuse_unrelayed and rk_relay_help, so no source keeps its own.

# Found beside this file by bash alone, with nothing on PATH: an app's spec
# may source this with no more than jq there.
if [[ "${BASH_SOURCE[0]}" == */* ]]; then
  # shellcheck source=SCRIPTDIR/settings.sh
  . "${BASH_SOURCE[0]%/*}/settings.sh"
else
  # shellcheck source=SCRIPTDIR/settings.sh
  . ./settings.sh
fi

# The app's names, one a line, trimmed; a name of nothing but spaces, "-" and
# "_" names nothing, so it is left out.
rka_names() {
  local name names=()
  IFS=, read -r -a names <<<"${RK_APPROVAL_NAMES:-${RK_TOOL:-}}"
  for name in ${names[@]+"${names[@]}"}; do
    name="${name#"${name%%[![:space:]]*}"}"
    name="${name%"${name##*[![:space:]]}"}"
    [[ -z "${name//[[:space:]_-]/}" ]] || printf '%s\n' "$name"
  done
}

# The one table of the words said for a symbol, as JSON: a name holding the
# symbol counts with the symbol or any of its words in its place. Every app's
# names take it alike; an app adds no words of its own.
rka_symbol_words() {
  printf '%s' '{"+": ["plus"], "&": ["and"], "@": ["at"], "#": ["sharp", "hash"], ".": ["dot"], "/": ["slash"]}'
}

# The first of the app's names, for the refusals. Not through head: under
# pipefail, a list longer than a pipe holds would end a refusal with SIGPIPE
# before it says anything.
rka_first_name() {
  local app
  app="$(rka_names)"
  app="${app%%$'\n'*}"
  printf '%s' "${app:-the app}"
}

# Whether TEXT names the app as a word of its own: 0 when it does, 1 when it
# doesn't, 2 when it can't tell, leaving why in rka_why. With "example", it
# prints instead the first place it names the app, with up to two words on
# each side and every run of whitespace one space. Usage: rka_names_app TEXT [example]
rka_names_app() {
  local names status=0 out
  rka_why=""
  names="$(rka_names)"
  if [[ -z "$names" ]]; then
    rka_why="RK_APPROVAL_NAMES, or RK_TOOL without it, names nothing for words to name"
    return 2
  fi
  if ! command -v jq >/dev/null; then
    rka_why="matching words against the app's names needs jq, which is not installed: brew install jq"
    return 2
  fi
  out="$(jq -e -n -r --arg text "${1-}" --arg names "$names" --arg want "${2:-}" --argjson words "$(rka_symbol_words)" '
    def esc: gsub("(?<c>[^[:alnum:][:space:]])"; "\\\(.c)");
    # A name as a pattern: its characters but spaces, "-" and "_", each a
    # symbol or one of its words where the table has it, with any spacing
    # between each two. Escaped whole and cut once, as a name list may be
    # long.
    def spoken: [esc | match("\\\\.|."; "g").string
                 | select({" ": 1, "\t": 1, "\r": 1, "\\-": 1, "\\_": 1}[.] | not)
                 | ltrimstr("\\") as $c
                 | if $words[$c] then "(?:" + ([., ($words[$c][] | esc)] | join("|")) + ")" else . end]
                | join("\\s*[-_]?\\s*");
    [$names | splits("\n") | select(length > 0)] as $n
    | ([$n[] | scan("[^[:alnum:][:space:]_-]")] | unique | join("") | esc) as $more
    | ("[^[:alnum:]_\\-" + $more + "]") as $edge
    | ("[[:alnum:]_\\-" + $more + "]") as $inner
    | ("(?:" + ([$n[] | spoken] | join("|")) + ")") as $name
    | if $want == "example" then
        # Oniguruma refuses a character class in a look-behind under case
        # folding, so the edge before the name is matched, as a word start.
        ("[^[:alnum:][:space:]_\\-" + $more + "]") as $mark
        | $text
        | [match("(?:^|\\s)(?:\\S+\\s+){0,2}(?:\\S*" + $mark + ")?" + $name + "(?!" + $inner + ")\\S*(?:\\s+\\S+){0,2}"; "i")]
        | if length > 0 then .[0].string | gsub("\\s+"; " ") | ltrimstr(" ") else empty end
      else
        $text | test("(^|" + $edge + ")" + $name + "($|" + $edge + ")"; "i")
      end')" || status=$?
  case "$status" in
    0) [[ "${2:-}" != example ]] || printf '%s' "$out"; return 0 ;;
    1) return 1 ;;
    *) rka_why="jq failed matching words against the app's names"; return 2 ;;
  esac
}

rk_refuse_unless_named() {
  local app what="${3:-the approving message}" status=0 example
  app="$(rka_first_name)"
  if (( $# < 2 )); then
    printf 'bin/release: the approval check gave one text to hold to naming %s, where it takes two: the whole message and the words quoted from it.\n' "$app" >&2
    printf '  rk_approve: call rk_refuse_unless_named MESSAGE QUOTED [WHAT], with an answered question as both.\n' >&2
    exit 2
  fi
  rka_names_app "$1" || status=$?
  if (( status == 0 )); then rka_names_app "$2" || status=$?; status=$(( status == 1 ? 3 : status )); fi
  case "$status" in
    0) return 0 ;;
    1)
      printf "bin/release: %s doesn't name %s as a word of its own, so it approves no release of %s: ask again for approval in words that name %s.\n" \
        "$what" "$app" "$app" "$app" >&2
      exit 1 ;;
    3)
      example="$(rka_names_app "$1" example)" || example=""
      [[ -z "$example" ]] || example=", e.g. \"$example\""
      printf "bin/release: the quoted words don't name %s as a word of its own, though %s does: quote the words that name %s%s, with no need to ask again.\n" \
        "$app" "$what" "$app" "$example" >&2
      exit 1 ;;
    *)
      printf "bin/release: couldn't tell whether %s and the quoted words name %s: %s.\n" "$what" "$app" "${rka_why%.}" >&2
      exit 2 ;;
  esac
}

# The key source's own help line, as it words it, or nothing: the key source
# is loaded for it first, saying nothing, when signing hasn't loaded it yet,
# in a subshell of its own, so nothing of the load reaches the caller's. Never
# in an if or a ||, where bash would drop set -e inside the key source's slot;
# the caller's errexit is given back as found.
rka_key_source_line() {
  local rka_errexit=false rka_line rka_dir
  rka_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
  [[ $- != *e* ]] || rka_errexit=true
  set +e
  rka_line="$(
    if ! declare -F rk_key_source_help_line >/dev/null; then
      # shellcheck source=SCRIPTDIR/signing-env.sh
      . "$rka_dir/signing-env.sh" 2>/dev/null
    fi
    rk_key_source_help_line
  )"
  if $rka_errexit; then set -e; fi
  [[ -z "$rka_line" ]] || printf '%s\n' "$rka_line"
}

rk_refuse_unrelayed() {
  local dry_run="${1:-}" app="${2:-the app}" forms="${3:-}" line
  [[ "$dry_run" != true && -n "${CLAUDECODE:-}" ]] || return 0
  printf "bin/release: a release of %s goes only on its approver's word, and no agent runs it without that word. Run bin/release --dry-run, which needs none, and show what it prints.\n" "$app" >&2
  printf 'On that word, an agent runs it relayed: bin/release %s (bin/release --help).\n' "$forms" >&2
  line="$(rka_key_source_line)"
  [[ -z "$line" ]] || printf '%s\n' "$line" >&2
  exit 1
}

# "  bin/release FORMS", wrapped between words within 80 columns, each further
# line lined up under FORMS's first word. Counted in bytes, the same in every
# locale, in a subshell of its own so the caller's locale stays as it was; a
# character of several bytes only wraps a line sooner. Usage: rka_forms_lines FORMS
rka_forms_lines() (
  LC_ALL=C
  local lead="  bin/release" pad="             " line word words=()
  IFS=$' \t\n' read -r -d '' -a words <<<"${1-}" || true
  line="$lead"
  for word in ${words[@]+"${words[@]}"}; do
    if [[ "$line" != "$lead" && "$line" != "$pad" ]] && (( ${#line} + 1 + ${#word} > 80 )); then
      printf '%s\n' "$line"
      line="$pad"
    fi
    line+=" $word"
  done
  printf '%s\n' "$line"
)

rk_relay_help() {
  local app="${1:-the app}" forms="${2:-}" line
  printf '%s\n' \
    "A release of $app goes only on its approver's word, which must name $app:" \
    "the whole message and the words quoted from it. An agent runs bin/release" \
    "only relayed, saying how that word reached it:" \
    ""
  rka_forms_lines "$forms"
  printf '%s\n' \
    "" \
    "bin/release can't tell who runs it, so that word, as the approval check" \
    "reads it, is the gate. A dry run needs no word."
  line="$(rka_key_source_line)"
  [[ -z "$line" ]] || printf '%s\n' "" "$line"
}

# The one-text form, which left which texts to check to the app: it refuses,
# saying what the app's check is to call instead. Usage: rka_one_text
rka_one_text() {
  printf "bin/release: the approval check holds a single text to naming %s, which this ReleaseKit refuses: the whole message and the words quoted from it must both name it.\n" \
    "$(rka_first_name)" >&2
  printf '  rk_approve: call rk_refuse_unless_named MESSAGE QUOTED [WHAT] in place of rk_words_name_app and rk_refuse_unnamed.\n' >&2
  exit 2
}
rk_words_name_app() { rka_one_text; }
rk_refuse_unnamed() { rka_one_text; }
