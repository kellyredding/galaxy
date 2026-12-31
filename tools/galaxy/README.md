# galaxy

Launch Galaxy sessions from the terminal.

## Features

- **Directory-aware sessions** — Sessions start in the directory where you run `galaxy`
- **Native macOS integration** — Opens Galaxy.app via URL scheme
- **Self-updating** — Update to latest version with `galaxy update`, which
  runs ReleaseKit's `releasekit-update` installed beside it

## Installation

`galaxy` is installed with the rest of Galaxy; see the
[installation steps](../../README.md#installation).

## Prerequisites

- **Galaxy.app** installed in `~/Applications`

## Usage

### CLI Commands

```bash
galaxy                    # Open Galaxy.app, create session in current directory
galaxy version            # Show Galaxy's version: galaxy X.Y.Z
galaxy update             # Update to latest version
galaxy update preview     # Preview update without changes
galaxy update force       # Reinstall latest version
galaxy doctor             # Check the installed tools and app, and backups
galaxy doctor --json      # The same checks as JSON
galaxy help               # Show help
```

### Example Workflow

```bash
# Navigate to your project
cd ~/projects/acme/acme-products

# Launch Galaxy session
galaxy

# Galaxy.app opens (or activates if already running)
# A new Claude Code session starts in acme-products/
```

## How It Works

The CLI opens Galaxy.app via URL scheme, passing the current directory:

```
galaxy://new-session?path=/Users/you/projects/my-app&token=<32 hex characters>
```

These links are the command's own. Before it opens one, it writes the session to a one-use file, `~/.claude/galaxy/link-tokens/<token>` (in your home folder, whatever `GALAXY_DIR` says), and Galaxy starts the session that file describes. Any other `new-session` link starts nothing and is logged to `~/.claude/galaxy/galaxy.log` as `[Galaxy/url]`.

If Galaxy.app isn't running, macOS launches it. If it's already running, a new session is created in the specified directory.

A second link opens a session that already exists, by the id `galaxy session new` returns:

```
galaxy://session?id=<session id>
```

Galaxy comes forward and selects that session, as clicking its row in the sidebar does. A link to an unknown or dismissed session changes nothing but bringing Galaxy forward; it is logged to `~/.claude/galaxy/galaxy.log` as `[Galaxy/url]`.

## Development

```bash
make check    # lint + build + test
make dev      # build dev binary
make test     # run tests only
make format   # auto-format code
```

## License

MIT License - see [LICENSE](LICENSE) for details.
