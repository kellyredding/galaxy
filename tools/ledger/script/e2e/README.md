# Ledger end-to-end harness

`turn-tracking.py` drives a real Claude Code session through a
pseudo-terminal, with every ledger hook pointed at a throwaway sandbox, and
checks turn tracking where the timing belongs to Claude Code.

It exists alongside the Crystal specs rather than inside them. The specs
fabricate transcripts and hook payloads; whether a queued message becomes its
own turn, is folded into the running one, or arrives together with another is
Claude Code's decision, and only a live session shows what it actually does.
It is also the canary for Claude Code changing the transcript's
`queue-operation` records, which turn tracking reads and which are not
documented.

## Running

```bash
make e2e                                   # the installed ledger
make e2e LEDGER=build/galaxy-ledger        # a dev build, before `make install`
python3 script/e2e/turn-tracking.py --only batched,idle-backstop
python3 script/e2e/turn-tracking.py --help
```

Needs python3 and a logged-in `claude` on PATH. Costs a few turns on haiku
(`--model` to change it) and a few minutes, most of it waiting out Claude
Code's one-minute idle threshold — which is why it is on neither `check` nor
`check-all`.

The session starts in the repo root, and Claude Code must already trust that
folder: an untrusted one holds the session at the trust dialog before any hook
runs, and setup fails naming it. Accept the dialog once in an interactive
`claude` there, or start the session in a folder Claude Code does trust with
`--cwd` (`make e2e CWD=DIR`). Observed on Claude Code 2.1.269: the dialog
appeared for the repo root although a folder above it was trusted.

Run it after changing turn tracking — `on_user_prompt_submit`, `on_stop`,
`on_message_display`, `on_idle`, `TurnState`, `TranscriptScanner` — and after
upgrading Claude Code.

## Scenarios

- `queued-at-stop` — a message typed during a pure-text turn. If Claude Code
  holds it for a turn of its own, that turn must open when the Stop hook runs,
  recorded after the previous turn's end; if Claude Code folds it into the
  running turn, nothing may open
- `taken-mid-turn` — a message typed while a tool call is held open. Taken into
  that turn, it must be in the `follow_up_messages` of the turn's end, once and
  in its own words, and open no turn. A turn that ends as `turn:continued` is
  not covered: on Claude Code 2.1.358 the turn a background task's notice starts
  is opened like any prompt's, and ends as `turn:completed`
- `queued-interrupt` — a message queued before an Escape must open its own
  turn after the interrupt, carrying its text, using the same sequence as
  `SessionManager.recordEscapeInterrupt`. A late display hook of the
  interrupted reply can take the message before Galaxy's command does, and its
  turn is as right as Galaxy's. Reports who opened the turn, and how far ahead
  of Claude Code's pickup the keystroke time was taken
- `batched` — two background tasks released to finish on the same instant, whose
  notifications Claude Code delivers as one turn; the second must not open a
  turn of its own
- `idle-backstop` — runs a short turn, plants a stale one behind it in the
  sandbox, and expects it closed as `turn:abandoned` when the idle notification
  that follows the short turn runs its hook
- `nested-oneshot` — the session runs `claude -p` through its Bash tool, the
  shape a plugin hook's one-shot has. Nothing of the child may reach the
  session: no `session:started` or `session:ended`, no `turn:abandoned` of the
  turn that ran it, and no identifier or pid joining it. The command passes the
  session's own `CLAUDE_CLI_SESSION_ID` explicitly, since the harness strips it
  and a real session's children inherit it — without it the case never arises

## Timing

A busy machine makes a run longer and should not change its result. The script
waits on what happened: a prompt counts as taken when the transcript or the
ledger's own hook shows it, a tool call lasts until the script releases it, and
a turn is over when its end is recorded. Claude Code has been seen to take a
prompt and write nothing about it for 14 seconds, and to queue one without its
text.

The limit on each wait, `GIVE_UP`, is for something that never comes. Raising
it can't fix a slow run; one that reaches it has something to explain.

A scenario starts only once the session is at rest, so one that goes wrong
can't become the next one's failure: the last turn over, nothing queued, no
background task running, every prompt's own hook heard from, and no turn state
left behind.

`queued-at-stop` can still fail now and then, because the hooks themselves
race: display hooks from the reply that just ended can open the waiting
message's turn before Stop does. The FAIL then names
`galaxy-ledger/message-display`.

## Isolation

Each run gets a fresh sandbox under the system temp directory. `GALAXY_DIR`,
both database paths and the ledger config point into it. Every inherited
`CLAUDE*` variable is removed: a child of a Galaxy session would otherwise inherit `CLAUDE_CLI_SESSION_ID`, and the ledger
would attribute the child's hooks to the parent session.

The session also gets two hooks of the script's own, which only add a line to a
file in the sandbox: one for each idle notification, which the transcript never
shows, and one when reply text is displayed, since a reply's records can reach
the transcript only once the reply is over.

With `LEDGER` set, the session loads the installed hooks rewritten to that
binary and skips user settings, so the installed hooks do not run as well. Setup
fails if no installed hook runs the ledger, and the run fails if the transcript
shows any other binary ran the Stop hook.

The ledger's databases, config and turn state all live in the sandbox. Outside
it, Claude Code keeps its usual per-session files under `~/.claude`, and in the
default run any other hooks in your user settings run as usual. A clean run
deletes the sandbox and the session's transcript.

## Reading the result

Each scenario prints PASS, FAIL, INCONCLUSIVE or NOT RUN. INCONCLUSIVE means
Claude Code took the other branch — delivered the notifications separately, or
finished before the interrupt landed — so the case under test never happened;
rerun it.

NOT RUN means the session never came to rest, so the scenario wasn't started,
and says what was still going on. Look at the scenario before it. It isn't
counted as a failure, but the run still exits 1, because something went
unchecked.

A FAIL or a NOT RUN keeps the sandbox and the transcript and prints both paths. The
transcript's `queue-operation` records and the sandbox timeline together show
what happened:

```bash
sqlite3 <sandbox>/galaxy/data/timeline.db \
  "SELECT id, occurred_at, event_type, source, duration_identifier
     FROM events WHERE event_type LIKE 'turn:%' ORDER BY id;"
```

## Not covered

Galaxy's own Escape handler and the app's idle backstop both live in the app,
so no harness outside it reaches them. Check them by hand: queue a message
mid-turn, press Escape, and look for a `turn:initiated` after the interrupt,
carrying the queued text, from `galaxy-app/interrupt` or
`galaxy-ledger/message-display`. A `message-display` start counts only if it
comes at once, not when the new reply begins.

## Writing a scenario of your own

The script's header lists the traps a pty harness has to handle. Each fails
silently — a prompt that is typed but never submitted, hooks attributed to the
wrong session — so build on `Session` rather than a fresh pty.
