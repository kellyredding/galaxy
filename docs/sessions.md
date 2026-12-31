# Session processes: Stop and Resume

Every session, plain or persona, runs `claude` as Galaxy's direct child:
claude-persona replaces itself with `claude`, so no wrapper sits between them.
forkpty makes that child lead its own process group, so the group is `claude`
and whatever it started: tool subprocesses and MCP servers.

## Starting from a link

`galaxy://new-session` links are the `galaxy` command's own. For each launch
the command writes a one-use file, `~/.claude/galaxy/link-tokens/<token>`,
holding the folder, persona, vibe and resume, and opens a link ending in
`&token=<token>`. Galaxy deletes the file and starts the session it describes,
whatever else the link says: the link's other values are there for a Galaxy
not yet restarted since an update.

Any other `new-session` link starts nothing and is logged on the `url` channel
of `~/.claude/galaxy/galaxy.log`.

A file has no time limit, so a slow start of Galaxy loses nothing. The command
clears files over an hour old the next time it starts a session.

## What Stop does

Stop signals the child's whole process group: SIGHUP, then SIGTERM, then
SIGKILL, skipping each step once the group is empty. The escalation holds only
the group id, so it outlives the terminal backend, which Galaxy releases as
soon as the session ends. The terminal backend lives in
[Galactic](https://github.com/kellyredding/Galactic) (`SwiftTermBackend`,
`ProcessTreeSignal`), which owns the timing.

A Galaxy that quits exits before the escalation's first step. What stops its
sessions then is the terminal closing, which hangs up each session's group, and
`claude` exits on SIGHUP.

## The resume guard

Resume runs a guard first (`SessionManager.releaseConversation`):

1. It follows `continued-in` records from the session's `claudeSessionId` to
   the newest transcript, and moves the session onto that id.
2. It asks `claude agents --json` which live process, interactive or
   background, holds any id along that chain.
3. If one does, it asks "Session Is Still Open Elsewhere" ("Still Working
   Elsewhere" when the holder is mid-turn), with Stop and Resume or Cancel,
   then stops the holder and waits for it to exit before resuming.

A listing that fails resumes anyway, as Galaxy did before the guard. What the
guard did is logged on the `events` channel of `~/.claude/galaxy/galaxy.log`.
A driven session's `galaxy session resume` is refused instead, naming the
holder's pid, unless it passes `--stop-holder`.

**Why it exists:** resuming a conversation another process still holds makes
Claude Code continue it in a new transcript, and a session left on the old id
later reopens the conversation as it stood before the move. That once cost half
an hour of a session, after a Stop left `claude` running under the launcher.

To find out whether a conversation was split, see
[troubleshooting](troubleshooting.md#a-split-conversation).
