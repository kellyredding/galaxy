# Contributing to galaxy

Galaxy is a personal toolkit with one developer, so there are no pull requests:
work lands on the `development` branch by fast-forward, and `main` catches up
at each release. Issues are welcome.

[SETUP.md](SETUP.md) covers building from source, installing your changes,
branches and releases. This file covers the conventions code here follows.

## Getting Started

1. Clone the repository:
   ```bash
   git clone https://github.com/kellyredding/galaxy.git
   cd galaxy
   git checkout development
   ```

2. Build and test a tool:
   ```bash
   cd tools/statusline
   make check
   ```

## Project Structure

Each CLI tool lives in its own directory under `tools/`, and the macOS app in
`GalaxyApp/`. They are released together as one suite version (`VERSION` at
the repository root). The `galaxy` tool's version is the suite's; each other
tool still records its own.

```
tools/
└── statusline/
    ├── README.md           # Tool documentation
    ├── Makefile            # Build configuration
    ├── shard.yml           # This tool's version (galaxy's: VERSION's), and its Crystal dependencies
    ├── src/                # Source code
    └── spec/               # Tests
```

## Development Workflow

Branches, landing work and releasing are described in
[SETUP.md](SETUP.md#branches). Before committing:

```bash
cd tools/<tool>
make check  # Runs lint + build + test
```

### Code Style

- Crystal code is formatted using `crystal tool format`
- Run `make format` to auto-format
- Run `make lint` to check formatting

### Testing

- Unit tests live in `spec/`
- Integration tests live in `spec/integration/`
- Run `make test` to run all tests
- Run `make check` to run lint + build + test

### This repository is public

It is a personal toolkit, so its licences and each tool's `shard.yml` name its
author. Everywhere else, whoever uses Galaxy is "the user", never a name. It
names its own paths freely, but a full home folder only as the table's
placeholder. It must not name an employer, their repositories, or their
infrastructure — and those arrive through example output and spec fixtures
rather than through anything deliberate, because the easiest example to write is
whatever happened to be on screen.

Use placeholders instead:

| For | Use |
|---|---|
| a project directory | `~/projects/my-app` |
| an organisation and repository | `~/projects/acme/acme-products` |
| a home directory in example output | `/Users/you` |

`make audit` enforces this from the repository root and runs as part of
`make check`. `scripts/check-author-name` keeps the author's name to those
places. `scripts/check-disclosure.sh` looks for the rest, in two layers:
structural patterns, which describe the *shape* of a leak and so catch cases
nobody anticipated; and a literal denylist kept deliberately outside the
repository, since a committed list of forbidden strings would be the disclosure
it prevents. Keep it at `~/.claude/galaxy/denylist.txt` — sharing one file with
the other public repos rather than keeping copies that drift — or point one run
at another with `GALAXY_DENYLIST`, which a release and `scripts/land` ignore. It
has a ripgrep pattern a line, in any case; blank lines and lines starting with
`#` don't count, and `allowed: TEXT` lets that very text stand. A find prints
its place and its kind, never the text.

`scripts/check-disclosure.sh` is assembled from Galaxy's patterns and the
values that are fine, in `scripts/check-disclosure.app.sh`, and ReleaseKit's
search. Edit that file, then run `vendor/ReleaseKit/bin/assemble`; `make check`
refuses any other edit (ReleaseKit's README, "Private details").

**With no such list,** which is everyone but the maintainer, the audit refuses
rather than cover less than it claims. For one command, go on with the
structural patterns alone:

```bash
RK_NO_PRIVATE_LIST=1 make check
RK_NO_PRIVATE_LIST=1 git commit
```

That counts by hand and at a commit, never for a push or `scripts/land`. If you
turned the hooks on (`make hooks`) and push to a fork, make a list of your own:
at least one name you wouldn't publish, your employer's say, and yourself as
your commits' author, which a push refuses otherwise. With a commit of yours
last on the branch:

```bash
mkdir -p ~/.claude/galaxy
git log -1 --format='allowed: %an <%ae>' >>~/.claude/galaxy/denylist.txt
```

Then drop `RK_NO_PRIVATE_LIST`, which is refused where there is a list.

`make audit` reads every file git doesn't ignore, a new one too. A leak that
reaches a commit is not fixable by a later one — git keeps the object — so the
hooks audit what each commit adds, its message, and every commit in a push, and
`scripts/land` audits each commit again before it pushes.

Build output is a common way for this to go wrong: a compiled binary embeds the
paths it was built from. Keep binaries out of the tree.

## Adding a New Tool

1. Create the tool directory:
   ```bash
   mkdir -p tools/newtool/{src,spec}
   ```

2. Copy scaffolding from an existing tool (e.g., statusline)

3. Update the root Makefile to include the new tool, each target in `.PHONY`:
   `bin/package` builds it with `make newtool-build`

4. Add the tool to the root README.md, to `GX_TOOLS` in `bin/lib/app.sh` and
   `RK_BINARIES` in `install.app.sh`, and to `rk_before_record` there if its
   `install` subcommand sets anything up; then run `vendor/ReleaseKit/bin/assemble`

## Release Process

Galaxy is released as a whole; see [SETUP.md](SETUP.md#release).

## Questions?

Open an issue for questions or discussion.
