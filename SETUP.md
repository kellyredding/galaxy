# Developing Galaxy

To use Galaxy, install it with the one-line script in the
[README](README.md#installation). This guide is for building it from source,
installing your changes, and making releases.

## Prerequisites

- **Apple Silicon, macOS 26** or later. That is for building; a release runs on
  Apple Silicon and Intel machines with macOS 15 or later (`RK_ARCHS` and
  `RK_MIN_MACOS` in `install.app.sh`), and nothing is built on an Intel
  machine.
- **Xcode** with Swift 6, pointed at by the developer tools:
  ```bash
  sudo xcode-select -s /Applications/Xcode.app/Contents/Developer
  sudo xcodebuild -license accept
  ```
- **Xcode's Metal toolchain** — SwiftTerm compiles a Metal shader, and a build
  without it fails with "missing Metal Toolchain". It is a separate download:
  ```bash
  xcodebuild -downloadComponent MetalToolchain
  ```
- **XcodeGen** — generates the Xcode project from `GalaxyApp/project.yml`:
  ```bash
  brew install xcodegen
  ```
- **ast-grep** — the app's check, and the optimized smoke every install runs,
  refuse Swift written in a shape the optimizer miscompiles
  (`GalaxyApp/Lint/rules`):
  ```bash
  brew install ast-grep
  ```
- **Crystal** (`crystal` and `shards`) for the CLI tools, via
  [mise](https://mise.jdx.dev/):
  ```bash
  mise install crystal@latest
  ```
- **ripgrep** — the disclosure audit searches with it, and refuses without it:
  ```bash
  brew install ripgrep
  ```
- **Node** — the app build syntax-checks the JavaScript it ships.
- **Claude Code**, installed and signed in — the ledger's specs call
  `claude -p`.

For releases, also the 1Password CLI (`op`) and the GitHub CLI (`gh`), both
signed in, and the two signing variables in your shell profile
([The signing identity](#the-signing-identity)). A key source or an approval
source is set there too, when you have one ([A key source](#a-key-source),
[Release](#release)).

## Install your changes

From anywhere in your checkout:

```bash
galaxy update --local
```

That builds every CLI tool and a Release Galaxy.app from your working tree,
uncommitted changes included, and installs them the way a release is
installed: the tools into `~/.claude/galaxy/bin` (linked into
`~/.local/bin`), the app into `~/Applications/Galaxy.app`. A Galaxy still
running the build from before must be restarted now, as the install's last
line says. `galaxy update` puts you back on the latest release, and
`galaxy update help` lists the rest.

A tool's own `make install` (or `make <tool>-install` from the root) copies an
unsigned dev build into those same places instead, and the ledger, artifacts,
diff and files tools rewrite their hooks and skills under `~/.claude` too. In a
Claude Code agent session it refuses, before anything builds, unless `PREFIX`,
`LOCAL_BINDIR` and, for those four, `HOME` point at scratch directories:
ReleaseKit's install guard, the first line of each tool's `install` recipe
(`tools/build.mk`), refuses anything in or around `~/.claude/galaxy` and
`~/.local/bin`.

The app is signed with the release identity, so it keeps its privacy
permissions. `op` reads the identity from 1Password, or a key source brings it
([A key source](#a-key-source)). Without either, or without Galaxy's two
signing variables ([The signing identity](#the-signing-identity)), the build
refuses, and `install.sh` takes nothing `certificates/release.der` didn't sign
(ReleaseKit's README, "Choices" and "The installer").
`make install-test` runs the installer on an ad hoc archive in a sandboxed
`HOME`, giving ReleaseKit's installer test that certificate.

A fresh Galaxy asks for no notification permission: every notification
setting starts off, and macOS asks when you turn the first one on in Settings
(or at launch, if one is already on).

Underneath, that is `bin/package --local`, which writes
`galaxy-darwin.tar.gz`, and `install.sh --from` that archive. `galaxy update`
hands both, and every other update, to ReleaseKit's `releasekit-update`,
installed beside `galaxy` in `~/.claude/galaxy/bin`. `galaxy doctor` runs that
helper's install check, then checks Galaxy's backups (ReleaseKit's README,
"`releasekit-update --doctor`").

`install.sh` is ReleaseKit's installer, assembled from Galaxy's names and
hooks in `install.app.sh`. Change `install.app.sh`, then run
`vendor/ReleaseKit/bin/assemble`; `make check` refuses an `install.sh` edited
by hand (ReleaseKit's README, "The installer").

## Apple Silicon and Intel

Release tools and the release app hold both architectures; development builds
(`make dev`, `make app-build`) stay native, so specs and day-to-day builds are
no slower. Each tool's `build` compiles natively, cross-compiles for Intel and
joins the two with `lipo` (`tools/build.mk`); the app's `release` builds both
(`GalaxyApp/Makefile`). The minimum macOS lives in three places that must move
together: `tools/build.mk`, `GalaxyApp/project.yml` and `RK_MIN_MACOS` in
`install.app.sh`. A floor moved in one place but not the others fails
packaging (ReleaseKit's README, "Packaging").

## Build and check without installing

```bash
make hooks                 # once per checkout: turn on the commit hooks
make check                 # disclosure audit, then side by side the scripts' tests,
                           # the vendored ReleaseKit's check and every tool's lint + specs
make app-check             # the app's Debug build and its smoke checks
make install-test          # install.sh held to ReleaseKit's rules, on an ad hoc archive
make full-check            # all of them, by ReleaseKit: check and app-check side by side, then install-test
make -C tools/ledger dev   # one tool's development binary
```

Never open a second Galaxy without a bundle id and a home folder of its own
(`CFFIXED_USER_HOME`, since `HOME` alone doesn't move the app's folders): when
it quits, it deletes the running one's sockets, and that one then hears nothing
from its sessions until it's restarted.

Run `make check` before committing. `make audit` on its own is quick: this
repository is public, and it refuses employer- and deployment-specific details,
and the author's name where a text means the user. It also looks for the words
on a private list, and refuses where there is none:
`RK_NO_PRIVATE_LIST=1 make check`, or `make full-check`, goes on without one
([CONTRIBUTING.md](CONTRIBUTING.md#this-repository-is-public)).
`make check` runs ReleaseKit's forwarder test, which needs `cc` from Xcode's
command line tools.

`make check` and `make app-check` are the release's gates. Run as written on
a clean commit, each records its pass, and a release of that commit doesn't
run it again (ReleaseKit's README, "A gate's record"). `make app-check`'s
record covers `make app-sweep`, the gate `bin/package` runs beside the build.
The variables that narrow a gate or change a build are `RK_GATE_VARIABLES`, in
the Makefile: `bin/package` and `bin/release` refuse to run with one set.

Xcode and SwiftPM save the environment they are started with in their build
folders, credentials included. So every `xcodebuild` in `GalaxyApp/Makefile`
starts behind `$(RK_CLEAN_ENV)`, ReleaseKit's `clean-env`, which passes on a
short list of variables. The two builds `make app-check` runs, the app's and
the smoke tools', start behind `$(SAVED_ENV)` too, ReleaseKit's `saved-env`,
and fail when they saved any other. Name one a build needs in `RK_CLEAN_KEEP`,
never a secret, and put `vendor/ReleaseKit/bin/clean-env` in front of an
`xcodebuild` or `swift build` run by hand (ReleaseKit's README, "What a build
is given").

## Branches

`development` is where work lands. `main` is the release branch, and it only
ever moves by fast-forwarding to `development` at a release. Galaxy has one
developer, so there are no pull requests.

- Start each piece of work on a branch off an up-to-date `development`:
  ```bash
  git checkout development && git pull --ff-only
  git checkout -b kr/feature-name01-task-name
  ```
- Land it by fast-forwarding `development` once its checks pass, then delete
  the branch:
  ```bash
  git checkout development && git pull --ff-only
  git merge --ff-only kr/feature-name01-task-name
  git push origin development
  git branch -d kr/feature-name01-task-name
  ```
  If the fast-forward refuses, `development` has moved: rebase the branch onto
  it and try again, rather than merging.
- Nothing is ever committed on `main` directly.

Run `make hooks` once in every checkout: the main one and each kx workspace.
It turns on `.githooks/`: no commit while `main` is checked out, and the
disclosure audit of what each commit adds, of its message, and of every commit
in a push. `scripts/land` refuses a checkout without them, and audits every
commit and message it is about to push itself. With no private list, a commit
takes `RK_NO_PRIVATE_LIST=1`, and a push takes a list of your own
([CONTRIBUTING.md](CONTRIBUTING.md#this-repository-is-public)).

## Release

Releases are made from `main` after it catches up with `development`:

1. On a branch off `development`, bump `VERSION` (the suite version), the
   quoted `version:` in `tools/galaxy/shard.yml` to match it (`galaxy
   --version` prints it, and `bin/release` refuses the two differing), and the
   `version:` in each other changed tool's `shard.yml`, the only place a
   tool's version is written; the binary reads it when it is built.
2. In the same branch, add `release-notes/vX.Y.Z.md`: the changes since the
   last release, grouped by what a user notices. Each group is a `###` heading
   led by an emoji, with two or three bullets under it. Ask your agent to draft
   it from `git log <last tag>..HEAD`, then edit it. See
   `release-notes/v0.1.0.md` for the shape.
3. Land that branch on `development` (above), then fast-forward `main` to it:
   ```bash
   git checkout main && git pull --ff-only
   git merge --ff-only development
   git push origin main
   ```
   If that fast-forward refuses, `main` has a commit `development` lacks; sort
   that out before releasing rather than merging.
4. On that `main`, from a terminal that can show 1Password's prompt:
   ```bash
   bin/release --dry-run   # everything but the tag; prints the release description
   bin/release             # tag vX.Y.Z and publish the GitHub release
   ```

A release is the owner's. Galaxy names no approval source: a signer with one
exports `RK_APPROVAL_SOURCE_PATH` in their own shell profile, and its options
are then in `bin/release --help` (ReleaseKit's README, "An installed approval
source"). Without one, a real release goes on only when the person running it
types `yes` at their own terminal, and an agent's shell is refused
(ReleaseKit's README, "Who may release"). `--dry-run` needs neither, so any
agent may run it and show them what it prints.

`bin/package` and `bin/release` are built over ReleaseKit's cores, vendored at
a ReleaseKit commit (named in `vendor/ReleaseKit/VERSION`) in
`vendor/ReleaseKit` and never edited there: `releasekit.conf` holds
Galaxy's choices, `install.app.sh` the names the installer shares with them,
`bin/lib/app.sh` the rest, and each script its hooks. `bin/package` builds
each tool and the app through its target in the root `Makefile`
(`RK_PACKAGE_JOBS`), side by side, the first failure stopping the rest, and its
`rk_after_build` runs the optimized smoke checks once every build has ended.
`bin/release` refuses without the notes file, and unless the disclosure audit
passes over the whole tree with the list at `~/.claude/galaxy/denylist.txt`,
whatever `GALAXY_DENYLIST` or `RK_NO_PRIVATE_LIST` says. It runs its gates,
`RK_RELEASE_GATES` (`make check` and `make app-check`, side by side), but for
any whose record says it passed on this very commit. Then it packages,
verifies the archive, installs that signed archive in a throwaway home with
`make install-test`, and tags and publishes, with the notes under how to
install and update as the release description (ReleaseKit's README, "Releasing").
Users get it with `galaxy update`. It commits nothing, only a tag, so `main`
and `development` stay on the same commit; switch back to `development`
afterwards.

A release right after a dry run of the same commit reuses that run's archive,
skipping Galaxy's checks and build (several minutes); `bin/release --fresh`
forces a full run, say after changing a toolchain. If a release fails partway,
run `bin/release` again: it finishes what was left (both in ReleaseKit's
README, "Releasing"). A tag for this version on a different commit is
refused: bump `VERSION` instead.

### The signing identity

Releases are signed with a self-signed identity, whose certificate's common
name is "Galaxy Release Signing", kept only in 1Password. Packaging signs
Galaxy.app and every tool with it (ReleaseKit's README, "Signing").

Signing finds the identity through two variables, which you set in your own
shell profile. The repository names no 1Password account, vault or item, and
neither variable has a default:

```bash
export GALAXY_SIGNING_OP_ACCOUNT='<account>.1password.com'   # sign-in address or account ID
export GALAXY_SIGNING_OP_ITEM='op://<vault>/<item>'          # the identity's item
```

Without them, `bin/package` (and so `galaxy update --local`) and `bin/release`
refuse before doing any work. `bin/package --local --sign adhoc` needs
neither, and `bin/signing-identity --help` says what it does without the item
variable.

```bash
bin/signing-identity show     # its SHA-1, read from 1Password
bin/signing-identity pin      # the SHA-1 Galaxy pins, from its certificate
bin/signing-identity create   # first time only; refuses if it exists
```

Every release must be signed with the same identity: macOS keys privacy
permissions to it, so a new one makes every user grant them again. Its
certificate, public, is `certificates/release.der`, which
`RK_CERTIFICATE` in `install.app.sh` names: packaging pins its SHA-1, and
`install.sh`, which runs on its own when downloaded, carries the same pin.
`make install-test` gives ReleaseKit's installer test that certificate so an
archive signed ad hoc passes the pin. Anything another identity signed is
refused at every step (ReleaseKit's README, "Signing").

### A key source

Signing can take the identity through a key source, a bash file another app
installs, which ReleaseKit loads from the path `RK_KEY_SOURCE_PATH` holds.
Galaxy names none: a signer with one exports the variable in their own shell
profile, and without it signing is 1Password at the machine alone. That covers
`galaxy update --local` and `bin/release` alike, and whichever way the
identity comes, it must be the pinned one. When ReleaseKit signs at the
machine instead is in its README, "An installed key source".

A key source that keeps the identity itself takes it once from the item
`GALAXY_SIGNING_OP_ITEM` names, under the signing's name, `RK_SIGNING_NAME` in
`bin/lib/signing-env.sh`, pinned to `bin/signing-identity pin`; its own guide
says how. That changes neither the identity nor its certificate.
