# galaxy-ledger

A context continuity system for Claude Code that tracks what a session says and touches, then helps the agent pick it up again after `/clear` or compaction.

## Features

- **Context restoration** - After `/clear` or auto-compact, points the agent at what to reread and what was said. After a clear it points at the guides the session itself opened, not those only its agents did
- **File operation tracking** - Records reads, edits, and writes
- **SQLite storage** - Sessions, their files and their usage

## Installation

```bash
git clone https://github.com/kellyredding/galaxy.git
cd galaxy/tools/ledger
make install
```

## Hook Installation

Ledger uses Claude Code hooks for automatic tracking:

```bash
galaxy-ledger hooks install   # Add hooks to ~/.claude/settings.json
galaxy-ledger hooks status    # Check installed hooks
galaxy-ledger hooks uninstall # Remove hooks
```

## Commands

```bash
galaxy-ledger list-files --pid PID    # Files a session read, edited or searched
galaxy-ledger sessions --json         # Session state
galaxy-ledger spend                   # Token and cost usage over time
galaxy-ledger prune --summary         # What old sessions' file records hold
galaxy-ledger config                  # Show current config
```

## Skipping Hooks

A `claude -p` subprocess run with `GALAXY_SKIP_HOOKS=1` in its environment fires no ledger hooks, so it can't be tracked as a session or trigger further work. All hook handlers check for the variable and return early:

```crystal
return if ENV["GALAXY_SKIP_HOOKS"]? == "1"
```

This is a Galaxy-wide convention for any tool that spawns Claude CLI subprocesses.

## Driven Sessions

A session whose environment has `GALAXY_DRIVEN=1` is one A+ drives. Its hooks still track everything else, but do no artifact work: no Artifact Awareness or Artifact Capture text in injected context, no artifact list in a handoff, no auto-capture of files the Write tool makes, and no copy of a subagent's transcript (`galaxy-agents`). Any other value, or none, leaves artifacts on.

## Development

```bash
make check    # lint + build + test
make dev      # build dev binary
make test     # run tests only
make e2e      # turn tracking against a real Claude Code session (live calls, a few minutes)
```

`make e2e` is the one check that exercises timing Claude Code owns: queued
messages, interrupts, notifications delivered together, the idle
notification. Run it after changing turn tracking or upgrading Claude Code.
See [script/e2e/README.md](script/e2e/README.md).

## License

MIT License - see [LICENSE](../../LICENSE) for details.
