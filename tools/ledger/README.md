# galaxy-ledger

A context continuity system for Claude Code that tracks what a session says and touches, then helps the agent pick it up again after `/clear` or compaction.

## Features

- **Context restoration** - After `/clear` or auto-compact, points the agent at what to reread and what was said
- **File operation tracking** - Records reads, edits, and writes
- **SQLite storage** - Full-text search across all sessions
- **Notes** (off by default) - Saves decisions, learnings and directions with a background Claude run after each message and reply: `galaxy-ledger config set extraction.enabled true`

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
galaxy-ledger list-entries             # List recent entries
galaxy-ledger search "query"          # Search the ledger (FTS)
galaxy-ledger session list            # List all sessions
galaxy-ledger session show SESSION_ID # Show session details
galaxy-ledger buffer show             # Show pending buffer entries
galaxy-ledger config                  # Show current config
```

## Hook Recursion Prevention

Ledger suggests session names, and extracts notes when that's on, by spawning `claude -p` one-shot subprocesses. Without safeguards, this would cause infinite recursion: the subprocess triggers hooks → hooks spawn extraction → extraction triggers hooks → ∞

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
