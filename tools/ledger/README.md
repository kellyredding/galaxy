# galaxy-ledger

A context continuity system for Claude Code that tracks what a session says and touches, then helps the agent pick it up again after `/clear` or compaction.

## Features

- **Context restoration** - After `/clear` or auto-compact, points the agent at what to reread and what was said
- **File operation tracking** - Records reads, edits, and writes
- **SQLite storage** - Sessions, their files and their usage
- **Session names** - Suggests a name for each session with a Claude one-shot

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

## Hook Recursion Prevention

Ledger suggests session names by spawning `claude -p` one-shot subprocesses. Without safeguards, this would cause infinite recursion: the subprocess triggers hooks → hooks spawn a one-shot → the one-shot triggers hooks → ∞

**Solution:** The `GALAXY_SKIP_HOOKS` environment variable.

When ledger spawns Claude CLI, it sets `GALAXY_SKIP_HOOKS=1`. All hook handlers check for this and return early:

```crystal
return if ENV["GALAXY_SKIP_HOOKS"]? == "1"
```

This is a Galaxy-wide convention for any tool that spawns Claude CLI subprocesses.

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
