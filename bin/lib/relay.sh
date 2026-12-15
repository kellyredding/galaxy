#!/usr/bin/env bash
# shellcheck shell=bash
# shellcheck disable=SC2154,SC2034 # the caller's variables, and the ones it reads
# kx-hub's bin/lib/relay.sh, as it is, so every app reads Kelly's word one way:
# a release on his word, relayed by a project's lead and checked against A+'s
# records through the installed CLI's read-only views before anything is
# tagged, pushed or published. Sourced by bin/release, it is Galaxy's approval
# for ReleaseKit's release-core.sh: the
# hooks rk_app_option (the options below) and rk_approve, which leaves the
# record in RK_RECORD_LINE. Nothing here names the app: bin/release sets
# RK_APPROVAL_NAMES, which ReleaseKit's rk_words_name_app holds each text to.
# The core supplies version, rk_say, rk_die and the approval functions.
#
# The word is one of:
#
#   --relayed-by LEAD --message m-… --words "…"
#       Kelly's message in LEAD's project chat, from the last 30 minutes,
#       holding the words (case, spacing and quote style aside). The message
#       and the words both name the tool.
#   --relayed-by LEAD --decision d-…
#       Kelly's own answer, approve or edit, from the last 24 hours, to the
#       release-notes approval for this version in LEAD's project: a decision
#       tagged release, whose question asks to approve the release notes for
#       the tool and names the version.
#
# Every lead shares one persona name, so the project says only whose lead
# relays the word, not what it releases: the tool's name is what keeps his
# approval of one tool from releasing another.

# APP: what the usage line shows for a relayed release.
RELAYED_FORMS="--relayed-by LEAD --message m-… --words \"his words\", or --relayed-by LEAD --decision d-…"

relayed_by=""
message=""
words=""
decision=""
relay_line=""
relay_leads=""

# ReleaseKit's hook for an option its core doesn't know: the relay options.
rk_app_option() {
  case "$1" in
    --relayed-by|--message|--words|--decision) ;;
    *) return 1 ;;
  esac
  (( $# >= 2 )) || rk_usage_die "$1 needs a value"
  case "$1" in
    --relayed-by) relayed_by="$2" ;;
    --message) message="$2" ;;
    --words) words="$2" ;;
    --decision) decision="$2" ;;
  esac
  RK_OPTION_TAKES=2
}

# ReleaseKit's approval hook, before anything else can refuse a release.
# Usage: rk_approve DRY_RUN TOOL VERSION
rk_approve() {
  local relayed=false
  relay_tool="$2"
  if relay_asked; then
    relayed=true
    relay_usage
  fi
  # Claude Code marks every shell it runs; Kelly's own terminal has no mark.
  if ! $relayed && [[ "$1" != true && -n "${CLAUDECODE:-}" ]]; then
    rk_die "a release is Kelly's: no agent runs bin/release without his word. Run bin/release --dry-run, which needs none, and show him what it prints."$'\n'"On his word to a project's lead, its worker runs it relayed: bin/release $RELAYED_FORMS (bin/release --help)."
  fi
  if $relayed; then
    relay_check
    RK_RECORD_LINE="$relay_line"
  fi
}

# True when any relay option was given.
relay_asked() { [[ -n "$relayed_by$message$words$decision" ]]; }

# Exits 2 unless the relay options make one whole form.
relay_usage() {
  if [[ -z "$relayed_by" ]] \
     || { [[ -z "$decision" ]] && [[ -z "$message" || -z "${words//[[:space:]]/}" ]]; } \
     || { [[ -n "$decision" ]] && [[ -n "$message$words" ]]; }; then
    echo "bin/release: a relayed release takes $RELAYED_FORMS" >&2
    exit 2
  fi
}

# Refuses unless PROJECT's lead is the one --relayed-by names, and a lead's own
# session relays only its own project. Usage: relay_scope PROJECT WHAT
relay_scope() {
  local project="$1" what="$2" lead
  lead="$(jq -r --arg p "$project" 'first(.[] | select(.project.slug == $p) | .persona // empty) // ""' <<<"$relay_leads")"
  [[ -n "$project" && "$lead" == "$relayed_by" ]] \
    || rk_die "$what, whose lead is ${lead:-no one}, not $relayed_by: --relayed-by names the lead Kelly gave his word to."
  if [[ -n "${A_PLUS_LEAD_PROJECT:-}" && "$A_PLUS_LEAD_PROJECT" != "$project" ]]; then
    rk_die "you lead $A_PLUS_LEAD_PROJECT, and $what: a lead relays only Kelly's word in its own project."
  fi
}

# Kelly's message in a lead's chat: the projects' leads are few, so each chat
# is read until the one holding it.
relay_message() {
  local tail slug chat hits="" m count project ref now at age
  tail="$(tr '[:upper:]' '[:lower:]' <<<"$message")"
  tail="${tail#m-}"
  [[ "$tail" =~ ^[0-9a-f-]{6,36}$ ]] || rk_die "--message takes Kelly's message in the lead's chat, m-… (not '$message')."
  while IFS= read -r slug; do
    chat="$(a-plus leads chat "$slug" --json --limit 1000 2>&1)" || rk_die "could not read $slug's chat: $chat"
    hits+="$(jq -c --arg tail "$tail" '.project as $p | .messages[] | select(.id | ascii_downcase | endswith($tail)) | . + {project: $p}' <<<"$chat")"$'\n'
  done < <(jq -r '.[].project.slug' <<<"$relay_leads")
  count="$(jq -s 'length' <<<"$hits")"
  (( count > 0 )) || rk_die "no lead's chat holds message $message: name Kelly's message as the lead's chat does, m-…"
  (( count == 1 )) || rk_die "'$message' matches $count messages; give more of its id."
  m="$(jq -s '.[0]' <<<"$hits")"
  project="$(jq -r '.project' <<<"$m")"
  ref="m-$(jq -r '.short' <<<"$m")"
  relay_scope "$project" "message $ref is in $project's chat"
  [[ "$(jq -r '"\(.author) \(.kind)"' <<<"$m")" == "operator message" ]] \
    || rk_die "message $ref isn't Kelly's: a release is relayed only on his own message."
  now="$(date +%s)"
  at="$(jq -r '.created_at | sub("\\.[0-9]+"; "") | fromdateiso8601' <<<"$m")"
  age=$(( (now - at) / 60 ))
  (( now - at <= 30 * 60 )) \
    || rk_die "message $ref is $age minutes old: a release is relayed only on Kelly's word from the last 30 minutes; ask him again."
  rk_words_name_app "$(jq -r '[.parts[] | .text // empty] | join(" ")' <<<"$m")" \
    || rk_refuse_unnamed "message $ref" "a release goes only on Kelly's word about $relay_tool, not another tool's; ask him again"
  rk_words_name_app "$words" || rk_refuse_unnamed "--words" "quote the words in which Kelly names $relay_tool"
  # Case, spacing and curly quotes aside, as A+'s finish check matches.
  # shellcheck disable=SC1112 # the curly quotes it ignores
  jq -e --arg words "$words" --arg apostrophe "'" '
    def plain: ascii_downcase | gsub("[‘’]"; $apostrophe) | gsub("[“”]"; "\"") | gsub("\\s+"; " ") | ltrimstr(" ") | rtrimstr(" ");
    [.parts[] | .text // empty] | join(" ") | plain | contains($words | plain)' <<<"$m" >/dev/null \
    || rk_die "--words aren't in message $ref: quote his own words from it."
  local shown
  shown="$(tr -s '[:space:]' ' ' <<<"$words")"
  shown="${shown# }"
  shown="${shown% }"
  # shellcheck disable=SC1111 # the description's own curly quotes
  relay_line="Released by $relayed_by on Kelly's word: “${shown}” (message $ref)."
  rk_say "Relayed by $relayed_by on Kelly's word in $project's chat (message $ref, $age minutes old)"
}

# Kelly's own approving answer to the release-notes decision for this version,
# in the lead's project. A day, not half an hour: the notes are approved, then main moves.
relay_decision() {
  local d ref project status by option now at hours
  d="$(a-plus decisions show "$decision" --json 2>&1)" || rk_die "could not read decision $decision: $d"
  ref="$(jq -r '.prefixed' <<<"$d")"
  project="$(jq -r '.project.slug // ""' <<<"$d")"
  if [[ -n "$project" ]]; then
    relay_scope "$project" "decision $ref is $project's"
  else
    relay_scope "" "decision $ref is in no project"
  fi
  status="$(jq -r 'if .superseded_by then "superseded" else .status end' <<<"$d")"
  [[ "$status" == answered ]] || rk_die "decision $ref is $status, not answered: a release waits on Kelly's answer."
  by="$(jq -r '.answered.by // ""' <<<"$d")"
  [[ "$by" == operator && "$(jq -r '.answered.by_lead // false' <<<"$d")" == false ]] \
    || rk_die "decision $ref was answered by $by as its own call, not by Kelly: a release goes only on his own answer."
  [[ "$(jq -r '.answer.needs_info // false' <<<"$d")" == false ]] \
    || rk_die "Kelly asked for more on decision $ref: that is no approval."
  option="$(jq -r '.answer.option // ""' <<<"$d")"
  [[ "$option" == approve || "$option" == edit ]] \
    || rk_die "Kelly's answer to decision $ref is '$option', not approve or edit: nothing is released."
  # Only the release-notes approval: a decision tagged release, whose question
  # asks to approve the release notes. Another of his answers that names this
  # version (a signing choice, say) approves nothing here.
  jq -e '((.tags // []) | index("release")) != null and ((.question // "") | test("release notes"; "i"))' <<<"$d" >/dev/null \
    || rk_die "decision $ref isn't the release-notes approval: a release goes only on Kelly's answer to the decision tagged release whose question asks to approve the release notes."
  rk_words_name_app "$(jq -r '.question // ""' <<<"$d")" \
    || rk_refuse_unnamed "decision $ref's question" "it approves another tool's release"
  # A summary names the version bumped from too, so it counts only when the
  # question names no version at all.
  jq -e --arg v "$version" '
    def names($x): test("(^|[^0-9.])" + ($x | gsub("\\."; "\\.")) + "($|[^0-9.]|\\.($|[^0-9]))");
    (.question // "") as $q
    | if $q | test("[0-9]+\\.[0-9]+\\.[0-9]+") then $q | names($v) else (.summary // "") | names($v) end' <<<"$d" >/dev/null \
    || rk_die "decision $ref doesn't name $version in its question, or its summary when the question names none: it approves another release."
  now="$(date +%s)"
  at="$(jq -r '.answered.at | sub("\\.[0-9]+"; "") | fromdateiso8601' <<<"$d")"
  hours=$(( (now - at) / 3600 ))
  (( now - at <= 24 * 3600 )) \
    || rk_die "Kelly answered decision $ref $hours hours ago: a release goes on his approval from the last 24 hours; ask him again."
  relay_line="Released by $relayed_by on Kelly's approval (decision $ref)."
  rk_say "Relayed by $relayed_by on Kelly's approval in $project (decision $ref, answered $hours hours ago)"
}

# Checks the word the options give, or dies. Sets relay_line.
relay_check() {
  command -v a-plus >/dev/null || rk_die "a relayed release reads Kelly's word through the a-plus CLI, which is not installed."
  command -v jq >/dev/null || rk_die "a relayed release reads Kelly's word with jq, which is not installed."
  relay_leads="$(a-plus leads status --json 2>&1)" || rk_die "could not list the projects' leads: $relay_leads"
  jq -e --arg who "$relayed_by" 'any(.[]; .persona == $who)' <<<"$relay_leads" >/dev/null \
    || rk_die "$relayed_by leads no project: --relayed-by names the lead Kelly gave his word to."
  if [[ -n "$decision" ]]; then relay_decision; else relay_message; fi
}
