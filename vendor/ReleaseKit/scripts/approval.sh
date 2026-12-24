# shellcheck shell=bash
# Whether the words approving a release name the app, for the app's
# rk_approve: the hook decides where the words come from, and this decides
# whether they name it, the same in every app. Sourced by release-core.sh
# before rk_approve runs; an app's own specs may source it alone. Needs jq.
#
#   RK_APPROVAL_NAMES   the app's names, comma-separated ("Q+, Example
#                       Tool"), never their spoken forms, which the match
#                       derives; the first is the one messages give
#                       (optional; default RK_DISPLAY_NAME and RK_TOOL, in
#                       that order, a name the two share counted once)
#   RK_APPROVAL_OTHER_APPS  other apps' names, comma-separated, that one of
#                       the app's names could be taken for a word of ("ab-cd"
#                       for an app named "ab"): where the app's name stands
#                       only inside one of them, however spelled ("ab cd",
#                       "AB-CD"), it doesn't name the app (optional; none)
#
#   rk_refuse_unless_named MESSAGE QUOTED [WHAT]
#       Returns 0 when the whole message approving the release and the words
#       quoted from it both name the app as a word of their own. Otherwise it
#       refuses the release, exiting with one line on stderr:
#       - the message doesn't name it: exit 1, "bin/release: WHAT doesn't name
#         APP as a word of its own, so it approves no release of APP: ask
#         again for approval in words that name APP.";
#       - the message names another app of RK_APPROVAL_OTHER_APPS, and the
#         app only inside it: exit 1, "bin/release: WHAT names OTHER, another
#         app, not APP, so it approves no release of APP: ask again for
#         approval in words that name APP.";
#       - the message does, the quoted words don't: exit 1, "bin/release: the
#         quoted words don't name APP as a word of its own, though WHAT does:
#         quote the words that name APP, e.g. "…", with no need to ask
#         again.", the example the message's own words around its name, never
#         ending inside another app's name of RK_APPROVAL_OTHER_APPS, or,
#         when they name it only inside another app's name, "bin/release: the
#         quoted words name OTHER, another app, not APP, though WHAT names
#         APP: quote the words that name APP, e.g. "…", with no need to ask
#         again.";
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
#   rk_confirm_at_terminal DRY_RUN APP VERSION
#       For bin/release when nothing else approves a release: no approval
#       check of the app's own and no approval source. A dry run returns 0. A
#       real release returns 0 only on yes typed at the terminal it runs in,
#       asked on stderr, and any other answer refuses it, exit 1. In an
#       agent's shell, or with no terminal to type at (its input isn't one),
#       it is refused without asking, exit 1.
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
# "_" or "-", nor any other character one of the names holds: "sample-tool-x",
# "mysample-tool" and "sample" don't name sample-tool, and with "Q+" among the
# names, "Q++" and "Q+1" don't name Q+. Nor does it name the app as an owner,
# with a straight or a curly apostrophe: "Sample-Tool's fix", or "Sample
# Tools' fix" for Sample Tools, is about something of the app's. The name in
# single quotation marks, "'Sample Tools'", still names it.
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

# The app's names, one a line, trimmed, each once: RK_APPROVAL_NAMES's, or
# without it RK_DISPLAY_NAME's and RK_TOOL's, in that order. A name of
# nothing but spaces, "-" and "_" names nothing, so it is left out.
rka_names() {
  local names=()
  if [[ -n "${RK_APPROVAL_NAMES:-}" ]]; then
    IFS=, read -r -a names <<<"$RK_APPROVAL_NAMES"
  else
    names=("${RK_DISPLAY_NAME:-}" "${RK_TOOL:-}")
  fi
  rka_name_lines ${names[@]+"${names[@]}"}
}

# Other apps' names, from RK_APPROVAL_OTHER_APPS, one a line, the same way.
rka_other_apps() {
  local names=()
  [[ -z "${RK_APPROVAL_OTHER_APPS:-}" ]] || IFS=, read -r -a names <<<"$RK_APPROVAL_OTHER_APPS"
  rka_name_lines ${names[@]+"${names[@]}"}
}

# Each NAME trimmed, once, one a line. Usage: rka_name_lines [NAME]...
# The names seen are kept in slots numbered from a name's first 20 characters,
# read as base-64 digits, so each is looked for among a few, not in the whole
# list. The digits are spelled out, as a range takes in accented letters in
# some locales, and those end the arithmetic. One or two names share a slot:
# only they (RK_DISPLAY_NAME, RK_TOOL) can hold a line break, and so each other.
rka_name_lines() {
  local name key slot=0 seen=() digits=0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ
  for name in "$@"; do
    name="${name#"${name%%[![:space:]]*}"}"
    name="${name%"${name##*[![:space:]]}"}"
    [[ -n "${name//[[:space:]_-]/}" ]] || continue
    key="${name//[!$digits]/_}"
    (( $# < 3 )) || slot=$(( (64#0${key:0:10} + 64#0${key:10:10}) % 1021 ))
    [[ "${seen[slot]-}" != *$'\n'"$name"$'\n'* ]] || continue
    seen[slot]="${seen[slot]-$'\n'}$name"$'\n'
    printf '%s\n' "$name"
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
# doesn't, 2 when it can't tell, leaving why in rka_why, and 3 when it names
# the app only inside another app's name, leaving that name in rka_other. A
# name standing anywhere inside another app's, however spelled, isn't one
# naming the app. With "example", it prints instead the first place it names
# the app, with up to two words on each side and every run of whitespace one
# space. Usage: rka_names_app TEXT [example]
rka_names_app() {
  local names others status=0 out
  rka_why=""
  rka_other=""
  names="$(rka_names)"
  others="$(rka_other_apps)"
  if [[ -z "$names" ]]; then
    rka_why="RK_APPROVAL_NAMES, or RK_DISPLAY_NAME and RK_TOOL without it, name nothing for words to name"
    return 2
  fi
  if ! command -v jq >/dev/null; then
    rka_why="matching words against the app's names needs jq, which is not installed: brew install jq"
    return 2
  fi
  out="$(jq -n -r --arg text "${1-}" --arg names "$names" --arg others "$others" --arg want "${2:-}" \
    --argjson words "$(rka_symbol_words)" '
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
    | ("(?:" + ([$n[] | spoken] | join("|")) + ")") as $name
    # Where each name of another app stands in the text, however spelled, any
    # that is also one of the names of this app aside.
    | [$others | splits("\n") | select(length > 0)
       | select(ascii_downcase as $o | any($n[]; ascii_downcase == $o) | not)] as $o
    | [$o[] as $other | $text | match($other | spoken; "gi")
       | {s: .offset, e: (.offset + .length), name: $other}] as $taken
    # The name of another app that a span naming this one stands inside, or
    # null.
    | def inside: . as $m | first($taken[] | select(.s <= $m.s and $m.e <= .e)) // null;
    # Whether a span ends inside the name of another app, at either end.
    def cuts: . as $w | any($taken[]; (.s < $w.s and $w.s < .e) or (.s < $w.e and $w.e < .e));
    [$text | match("(?:^|" + $edge + ")(" + $name + ")(?=$|" + $edge + ")"; "gi")
     | .captures[0] | {s: .offset, e: (.offset + .length)}] as $all
    # Where the name stands as an owner: an apostrophe after it, past any
    # closing marks, with an s, or without one where the name ends in s and no
    # single quotation mark opens right before it. A place inside one, where
    # another of the names is part of the owner, names the app no more.
    | "[\"\u201d)*`\\]\u0027\u2019]*[\u0027\u2019]" as $mark
    | [$text | match("(?:^|" + $edge + ")(" + $name + ")(?=" + $mark + "s?(?![[:alnum:]]))"; "gi")
       | .captures[0] | {s: .offset, e: (.offset + .length)}
       | select(($text[.e:] | test("^" + $mark + "s"; "i"))
                or (($text[:.e] | test("s$"; "i")) and ($text[:.s] | test("[\u0027\u2018]$") | not)))] as $owners
    | [$all[] | select(. as $m | any($owners[]; .s <= $m.s and $m.e <= .e) | not)] as $spans
    | if $want == "example" then
        # The first place the name stands of its own, with up to two words on
        # each side, widened to the whole words of any other name of an app
        # those words cut into, so the quote offered is never cut short.
        (first($spans[] | select(inside == null)) // null)
        | if . == null then "" else
            {s: (.s - ($text[:.s] | match("(?:\\S+\\s+){0,2}\\S*$") | .length)),
             e: (.e + ($text[.e:] | match("^\\S*(?:\\s+\\S+){0,2}") | .length))}
            | until(cuts | not;
                reduce $taken[] as $t (.;
                  (if $t.s < .s and .s < $t.e then .s = $t.s else . end)
                  | if $t.s < .e and .e < $t.e then .e = $t.e else . end)
                | .s -= ($text[:.s] | match("\\S*$") | .length)
                | .e += ($text[.e:] | match("^\\S*") | .length))
            | $text[.s:.e] | gsub("\\s+"; " ")
          end
      else
        if any($spans[]; inside == null) then "names"
          elif $spans != [] then "other\t" + ($spans[0] | inside | .name)
          elif $taken != [] then "other\t" + $taken[0].name
          else "no" end
      end')" || status=$?
  if (( status != 0 )); then
    rka_why="jq failed matching words against the app's names"
    return 2
  fi
  if [[ "${2:-}" == example ]]; then
    printf '%s' "$out"
    return 0
  fi
  case "$out" in
    names) return 0 ;;
    no) return 1 ;;
    other$'\t'*) rka_other="${out#*$'\t'}"; return 3 ;;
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
  # The message's answer, then the quote's: 1 and 3 the message's refusals,
  # 4 and 5 the quote's.
  rka_names_app "$1" || status=$?
  if (( status == 0 )); then
    rka_names_app "$2" || status=$?
    case "$status" in 1) status=4 ;; 3) status=5 ;; esac
  fi
  if (( status == 4 || status == 5 )); then
    example="$(rka_names_app "$1" example)" || example=""
    [[ -z "$example" ]] || example=", e.g. \"$example\""
  fi
  case "$status" in
    0) return 0 ;;
    1)
      printf "bin/release: %s doesn't name %s as a word of its own, so it approves no release of %s: ask again for approval in words that name %s.\n" \
        "$what" "$app" "$app" "$app" >&2
      exit 1 ;;
    3)
      printf "bin/release: %s names %s, another app, not %s, so it approves no release of %s: ask again for approval in words that name %s.\n" \
        "$what" "$rka_other" "$app" "$app" "$app" >&2
      exit 1 ;;
    4)
      printf "bin/release: the quoted words don't name %s as a word of its own, though %s does: quote the words that name %s%s, with no need to ask again.\n" \
        "$app" "$what" "$app" "$example" >&2
      exit 1 ;;
    5)
      printf "bin/release: the quoted words name %s, another app, not %s, though %s names %s: quote the words that name %s%s, with no need to ask again.\n" \
        "$rka_other" "$app" "$what" "$app" "$app" "$example" >&2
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

rk_confirm_at_terminal() {
  local dry_run="${1:-}" app="${2:-the app}" version="${3:-}" answer=""
  [[ "$dry_run" != true ]] || return 0
  if [[ -n "${CLAUDECODE:-}" ]]; then
    printf "bin/release: a release of %s goes only on its approver's word, and with no approval source nothing can take that word from an agent. Run bin/release --dry-run, which needs none, and show what it prints.\n" "$app" >&2
    exit 1
  fi
  if [[ ! -t 0 ]]; then
    printf "bin/release: with no approval source, a release of %s goes on only on a yes typed at a terminal, and there's none here. Run it from a terminal, or run bin/release --dry-run, which needs none.\n" "$app" >&2
    exit 1
  fi
  printf 'Release %s %s? With no approval source, it goes on your word alone. Type yes to release it: ' "$app" "$version" >&2
  IFS= read -r answer || answer=""
  answer="${answer#"${answer%%[![:space:]]*}"}"
  answer="${answer%"${answer##*[![:space:]]}"}"
  case "$answer" in
    [Yy][Ee][Ss]) return 0 ;;
  esac
  printf 'bin/release: not approved, as only yes releases %s; nothing was tagged or published.\n' "$app" >&2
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
