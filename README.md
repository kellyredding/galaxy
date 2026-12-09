# Galaxy

**Galaxy brain for Claude Code** — Multi-agent orchestration tools for Claude Code.

## Tools

| Tool | Description | Status |
|------|-------------|--------|
| [statusline](tools/statusline/) | Customizable status line with context usage, git status, and more | Active |
| [ledger](tools/ledger/) | Continuous context management for Claude Code | Active |
| [artifacts](tools/artifacts/) | Session artifact management for Claude Code | Active |
| [timeline](tools/timeline/) | Session timeline event recording for Claude Code | Active |
| [agents](tools/agents/) | Subagent lifecycle tracking for Claude Code | Active |
| [diff](tools/diff/) | Structured diff capture for code review in Galaxy.app | Active |
| [files](tools/files/) | Lets an agent open files for the user in Galaxy.app's Files tab | Active |
| [galaxy](tools/galaxy/) | Terminal CLI launcher for Galaxy.app sessions (directory-aware, URL-scheme integration, self-updating) | Active |

## Installation

Galaxy runs on Apple Silicon and Intel Macs with macOS 15 or later, and needs
[Claude Code](https://claude.com/claude-code).

```bash
curl -fsSL https://raw.githubusercontent.com/kellyredding/galaxy/main/install.sh | bash
```

That installs the CLI tools into `~/.claude/galaxy/bin` (linked into
`~/.local/bin`) and Galaxy.app into `~/Applications`. After that:

```bash
galaxy update     # install the latest release
galaxy doctor     # check what is installed
```

Install with the script, not a browser download. Galaxy.app is signed with
its own certificate rather than an Apple developer ID, and macOS blocks an app
like that when a browser downloaded it. A script's download is not flagged,
so it opens normally.

To build from source, or work on Galaxy, see [SETUP.md](SETUP.md).

## Tool Overview

### statusline

A customizable status line for Claude Code sessions that displays:

- Working directory (width-adaptive)
- Git branch and status (ahead/behind, dirty, staged, stashed)
- Context window usage (visual progress bar with color thresholds)
- Model name and session cost

**Example output:**
```
~/projects/galaxy[main=*] | ████████████░░░░░░░░ 62% | Sonnet | $0.42
```

See [tools/statusline/README.md](tools/statusline/README.md) for detailed documentation.

### artifacts

Session artifact management for Claude Code. Stores, retrieves, and manages documents, data exports, diagrams, and other files produced during a session.

See [tools/artifacts/](tools/artifacts/) for detailed documentation.

### timeline

Session timeline event recording for Claude Code. Records timestamped events across the Galaxy ecosystem, providing a unified chronological log of session activity (starts, stops, clears, turns, etc.).

See [tools/timeline/](tools/timeline/) for detailed documentation.

### agents

Subagent lifecycle tracking for Claude Code. Records when agents start, stop, fail, or are abandoned, with timeline event publishing and real-time socket notifications.

See [tools/agents/](tools/agents/) for detailed documentation.

### diff

Structured diff capture for code review in Galaxy.app. Parses `git diff` output, reads full before/after file contents, and emits `.gdiff` JSON to stdout. Pipe into `galaxy-artifacts save` to produce an annotatable diff artifact with syntax highlighting, hunk overlay, and line-level annotations.

See [tools/diff/](tools/diff/) for detailed documentation.

### files

Lets an agent open files for the user in Galaxy.app's Files tab. `galaxy-files open` puts them in a file set of the agent's own and brings it on screen; `list`, `view`, `show`, `rename` and `delete` cover the rest. The rules live in the app — an agent reads every set but never changes the user's Default set, and deletes only sets it made that hold no unsent notes — and the tool installs the `galaxy:files` skill that teaches an agent to use it.

Run `galaxy-files --help` for the commands.

## Development

Each tool is self-contained in its own directory under `tools/`. Tools may be written in different languages, but currently all are written in [Crystal](https://crystal-lang.org/).

- [SETUP.md](SETUP.md): building, installing your changes, branches and releases
- [docs/sessions.md](docs/sessions.md): what Stop does to a session, and the guard Resume runs first
- [docs/driven-sessions.md](docs/driven-sessions.md): driving a session from another program, beside `galaxy session --help`
- [docs/troubleshooting.md](docs/troubleshooting.md): Full Disk Access and 1Password, a split conversation, a dead keystroke, stale Launch Services registrations

### Prerequisites

- Crystal >= 1.0.0
- Git

### Building All Tools

```bash
make all                  # Build all tools
make statusline-build     # Build statusline
make statusline-test      # Test statusline
make statusline-check     # Lint + build + test statusline
```

### Project Structure

```
galaxy/
├── README.md                 # This file
├── LICENSE                   # MIT License
├── CONTRIBUTING.md           # Development guidelines
├── Makefile                  # Root orchestration
├── bin/                      # Root scripts (future)
├── shared/                   # Shared code (if needed)
└── tools/
    ├── statusline/           # Status line tool
    ├── ledger/               # Continuous context management
    ├── artifacts/            # Session artifact management
    ├── timeline/             # Session timeline events
    ├── agents/               # Subagent lifecycle tracking
    ├── diff/                 # Structured diff capture
    ├── files/                # Opening files in the Files tab for an agent
    └── galaxy/               # Terminal CLI launcher for Galaxy.app
```

## License

MIT License - see [LICENSE](LICENSE) for details.
