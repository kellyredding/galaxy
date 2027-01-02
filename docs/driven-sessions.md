# Driven sessions

A program outside Galaxy (a project lead in A Plus, a script, another session)
can create and drive a session with `galaxy session …`. **`galaxy session
--help` is the command reference:** the commands, which need the token and
which the lock, the send file, events, stopping, dismissing, renaming and
links. This page is what a driver needs to know beyond it.

## What a driven session is

- **Only `galaxy session new` makes one,** and it stays driven, with one owner
  and a token. The user's Force release in the Ledger tab is the only way in
  without the token.
- **While it's locked, the user can't put input in:** typing, paste, drops,
  reviews and the inbox's manual controls are refused. Esc (one press) and Stop
  still work. Galaxy's own submissions and the owner's messages go through. The
  shell pane is never locked.
- **It always launches in vibe mode,** with `AskUserQuestion`, `EnterPlanMode`
  and `ExitPlanMode` disallowed and an inline `galaxy-ledger allow-permission`
  hook that Claude Code starts with no shell (`DrivenLaunch`; `args`, 2.1.139 or
  later). `Session.startProcess` applies all of it on every launch, so it
  survives `/clear`, handoff, resume and a restart of Galaxy.
- **It never waits at a permission prompt.** A command Claude Code would still
  ask about, such as a delete it can't rule out as dangerous, is refused and the
  agent told, even while the session is released to a person
  (`permissions.denyInsteadOfPrompting`, Claude Code 2.1.319 or later).
- **It runs with `GALAXY_DRIVEN=1` in its environment,** and the
  `galaxy:artifact`, `galaxy:diff`, `galaxy:files` and `galaxy:timeline-marker`
  skills are turned off for it alone. The hooks skip artifact and snapshot work
  when they see the variable. Other sessions keep all four skills. A running
  driven session picks this up on its next launch or resume.
- **`new --settings JSON` adds Claude Code settings,** a JSON object such as
  `'{"permissions":{"deny":["Artifact"]}}'`. Galaxy stores it with the session
  and merges it with its own into the one `--settings` of every launch:
  objects merge, lists join, and Galaxy's value wins a clash.
- **Galaxy stays quiet about it,** whatever the user's settings say: no
  notification, no sound, no bell flash and no unread dot or dock badge, since
  A Plus is the channel for it (`SessionAlerts`). The settings govern the user's
  own sessions only.
- **`new` and `resume` refuse a start folder Claude Code hasn't trusted,**
  because nobody can answer the trust dialog in a locked session. Trust is
  keyed by the folder's `realpath`. A start folder is trusted by its own entry;
  otherwise inside a git repository by its top level or a trusted folder
  between that and the start folder; outside one by a trusted folder above it
  but below `~`, as long as it holds no `.mcp.json`, `.claude/settings.json` or
  `.claude/settings.local.json`.
- **`new` and `resume` refuse a persona whose extra folders Claude Code
  hasn't trusted,** naming each with "open claude in <folder> once and
  accept". Inside a git repository only its top level and the folders below it
  count; outside one, any trusted ancestor below `~` does (`ClaudeTrust`).
- **The `~` and project-file rules come from Claude Code's docs,** not a
  test: they say trust on `~` is never saved, and that a folder trusted
  through a parent still asks about its own settings and MCP servers.
- **A rename adds a timeline marker named for the new name,** whoever renames
  (`Session.rename`): no marker for the name already shown, for the name a
  session starts with, or for a cleared one.
- **`galaxy://session?id=<id>`** brings Galaxy forward and selects the session.
  An unknown or dismissed id selects nothing and is logged on the `url`
  channel of `~/.claude/galaxy/galaxy.log`.

## Two sockets

Commands are request and reply on `~/.claude/galaxy/galaxy.sock`. Events stream
on `galaxy-watch.sock` beside it, each as `{event_id, type, session_id,
occurred_at}` and nothing else: read the details with `galaxy session read`.
Each subscriber gets a bounded buffer and is dropped, never waited on, when it
falls behind, and Galaxy holds 32 watch subscribers in all (`WatchBackpressure`).

**`status`, `list`, `whoami`, `layout` and a watch's subscribe read a copy**
of the sessions at most a quarter second old (as old as a main-thread stall,
during one), so a stall never holds them up (`DrivenReads`). A request that
changes a session or the sidebar copies again before it replies, so an agent
always reads its own change back. An event reaches subscribers only after
Galaxy has acted on it and the copy agrees on whether a turn is running, so a
status read on hearing a turn end finds that turn over (`WatchRelay`). A newer
turn can still be running: a `turn:abandoned` closing an older one leaves it
so (`RunningTurn`).

**A turn can read as started before `turn:initiated` is heard.** The event
comes from Claude Code's prompt hook, which runs in the background and can be
over a minute late on a busy Mac. So `in_turn` also turns true once the
transcript shows that a message Galaxy typed was taken (`TranscriptTurn`). A
message starting with `/` waits for the hook, as does one a turn has ended
since.

**A request is never run twice by a retry.** The CLI sends each request with
`"ack": true`, a deadline 5 s out (`accept_by_ms`) and a `request_id`. Galaxy
answers `{"ack":true}` the moment it reads one in time, then the reply; one read
after the deadline, or whose acknowledgement goes out more than 500 ms past it,
is refused unrun with `error_type` `expired` and logged on the `socket`
channel (`RequestAdmission`). So the CLI takes no acknowledgement within 750 ms
of the deadline as "not taken" and sends it again, three tries a second apart,
then exits 7; once acknowledged it waits 60 s for the reply, then exits 8. A
Galaxy without this ignores the fields and answers with the reply alone; once
one command has seen that, it resends nothing to it, and a request it then
doesn't answer in 60 s exits 8 saying to restart Galaxy.

A subscriber can follow the whole sidebar instead of one session
(`galaxy session watch sidebar`): every marker change and session move, live
only, each line with `"session_id":"sidebar"` and its facts in `detail`, since
markers have no timeline to read them from.

Or it can follow the layout (`galaxy session watch layout`): a `layout:changed`
line whenever `layout --json` would answer differently, sent once the copy holds
the new answer. The command adds `layout:connected` and `layout:disconnected`
itself. A line carries no state, so read the layout on `layout:connected` and
`layout:changed`; `wait layout` ends on the first change. `wait layout`
sees only changes made while it's connected; to miss none, use `watch layout`.

## Arranging the sidebar

`galaxy session layout`, `galaxy session move` and `galaxy marker` let any
agent read and arrange the sidebar; their help is the reference. An item the
caller made or drives changes with its token. Anything else, another agent's or
the user's, is refused with `error_type` `not_yours` (exit 4) until it is run
again with `--force`, which the refusal says to use only after asking. The
rules are Foundation-only (`Models/Sidebar/`) and checked by `SidebarSmoke`.

`layout --json` also gives what each session's row is drawn from, driven or not:
`running`, `in_turn`, `running_agents`, `waiting_agents`, `locked`, `persona`,
`cwd`, `git_branch`, `ledger_session_id` and `turn_started_at`. `locked` is null
for a session never driven, and `turn_started_at` is null outside a turn.
`persona`, `git_branch` and `ledger_session_id` are null when there is none.
None of it changes with time alone. `git_branch` is the one the session's status
line last reported, so it can trail the row.

## The opening turn holds the inbox

A session's inbox holds everything until its opening turn ends, for every
session, not only driven ones. Claude Code's SessionStart hook, where
`session:ready` comes from, runs before Claude Code submits a launch prompt, so
"ready" arrives before a persona's opening turn starts: MEASURED (Claude Code
2.1.330), 214 to 237 ms before, every time (`OpeningWait`).

So Galaxy decides at launch whether an opening is coming, from `claude-persona
show <persona> --json`, and on a resume it waits for its own `/galaxy:resume`
turn. A driven session records `session:input-ready` when the hold lifts, and
`new` and `resume` wait for it. Mark Session Ready releases an opening that
never comes.

**A resume that starts no turn holds the inbox.** When a locked driven
session's `/galaxy:resume` isn't taken, Claude Code may be showing a prompt
nobody can answer, and draining the queue into it would only press Enter on
that prompt again and again. So Galaxy records `session:input-held`
(`{"reason": "resume_started_no_turn", "submit_outcome": "unconfirmed" |
"abandoned"}`) instead of `session:input-ready`, `new` and `resume` stop waiting
with exit 6, and nothing is typed in. Messages sent meanwhile are accepted and
queue in order. The hold lifts when a turn starts, and that turn's end records
`session:input-ready` naming it.

**Releasing the lock lifts the hold and pauses the queue.** Whoever releases a
held session's lock, the user with Force release or the owner, can answer the
prompt, so the hold lifts once the `lock:revoked` (or `lock:released`) row is
recorded, with `session:input-ready` `{"opening_event_id": null,
"released_by": "user" | "owner"}`, and nothing is typed in. Everything that was
waiting is paused instead, the owner's messages and any of Galaxy's own, and so
is an owner's message accepted before the release that reaches the inbox after
it. They stay paused through any turn the user starts, and go out in order once
the owner locks the session again, as a queue drains after a restart. The user
may send, un-pause or delete them meanwhile. Unlocked or undriven sessions
release the wait at once, as before.

## A message is typed once

Claude Code can be slow to record that it took a message, so Galaxy never types
one again by itself: a second typing would run it twice. It presses submit again
up to twice, then only watches, about 19 seconds in all, as long as three
typings once took. Nothing behind it is typed meanwhile. With no sign by then,
the message stays in the inbox marked unconfirmed, a driver's records
`session.input:unconfirmed`, and the messages behind it go out.

Galaxy looks again when a turn event or an idle report arrives, when the driver
asks to discard the message, or when a person presses Send now on it. If the
transcript shows it was taken, it leaves the inbox as delivered, a driver's
records `session.input:confirmed` (`{"input_id", "sent_event_id"}`), a discard
is refused as already taken and Send now types nothing. Otherwise the mark
stays, with no timer, limit or second warning.

**Only a record with the message's text counts.** Claude Code sometimes queues
a prompt behind a running turn without writing its text. That record counts for
nothing, and the message waits for the one written when it's taken. A turn
starting doesn't count either, since it may be another's, unless Galaxy has no
transcript to read.

If Galaxy types something whose record could pass for a marked message's, such
as the same first line or the same command, it stops looking for that message,
and the mark stays.

## A clear reaches a driver as three events and a turn

A clear, whether Galaxy's auto-clear, the menu or the driver's `clear`:

1. records the timeline event `context:cleared` (`context:compacted` for a
   compaction), from the ledger's `on_clear` and `on_compact` hooks;
2. then a `session:ready` with ref `clear` (or `compact`), which has no
   timeline row;
3. Galaxy waits for that ready and sends `/handoff` as an ordinary prompt, so a
   `turn:initiated` and a turn end follow.

Every one reaches `galaxy session watch` subscribers.

**A reset that isn't typed.** Before typing `/clear` or `/compact`, Galaxy
blanks the terminal and has Claude Code redraw it. If about 5 seconds of looking
show nothing drawn, it types nothing and records `session:reset-failed`
(`{"command": "/clear", "reason": "nothing_drawn", "inbox":
"released" | "held"}`, or `/compact` as the command), for any session, driven or
not. A locked driven session is `released`: the reset and its `/handoff` are
dropped, what's queued goes out into the uncleared conversation, and auto-clear
tries again at the next turn end. Any other is `held`: what's queued and
`/handoff` wait until the command is run in the terminal, and another Clear from
the menu replaces the held one. A held session that its driver locks again stays
held until it is stopped and resumed.

**The handoff re-reads only guideline files.** Its required reading lists
guideline files the session opened itself, never those only its agents opened,
from the folders in `guidelines.folders` (`galaxy-ledger config`, default
`agent-guidelines`), leaving out any that no longer exist. A skill loaded with
the Skill tool, or a `SKILL.md` read directly, isn't re-read, so a driver that
needs a skill after a clear must ask for it again.

## Diagnosing

- `galaxy session status <id>` shows the lock, the running state, the inbox's
  depth and the context.
- The Ledger tab shows the owner, the lock and the token.
- Every lock change, input, stop and exit is a timeline event.
