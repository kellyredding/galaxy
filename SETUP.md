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
- **Node** — the app build syntax-checks the JavaScript it ships.
- **Claude Code**, installed and signed in — the ledger's specs call
  `claude -p`.

For releases, also the 1Password CLI (`op`) and the GitHub CLI (`gh`), both
signed in, and the two signing variables in your shell profile
([The signing identity](#the-signing-identity)).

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

The app is signed with the release identity, which the 1Password CLI (`op`)
reads from 1Password, or A+'s key source brings
([Approving a signing on your phone](#approving-a-signing-on-your-phone));
without either, or without the two variables that say where the identity is
([The signing identity](#the-signing-identity)), the build refuses. macOS
keys an app's privacy permissions to its signature, so a build signed any
other way loses them, and `install.sh` refuses an archive holding anything
not signed with the certificate in `certificates/release.der`.
`make install-test` runs the installer on an ad hoc archive in a sandboxed
`HOME`, giving ReleaseKit's installer test that certificate.

A fresh Galaxy asks for no notification permission: every notification
setting starts off, and macOS asks when you turn the first one on in Settings
(or at launch, if one is already on).

Underneath, that is `bin/package --local`, which writes
`galaxy-darwin.tar.gz`, and `install.sh --from` that archive. `galaxy update`
hands both, and every other update, to ReleaseKit's `releasekit-update`, which
`bin/package` builds into every archive and `install.sh` puts beside `galaxy`
in `~/.claude/galaxy/bin`, never linked onto `PATH`. `galaxy doctor` runs on
demand, never after an install: it runs the same helper's install check
(`releasekit-update --doctor`), then checks Galaxy's backups. The installer
checks what matters at the end of an install itself.

`install.sh` is ReleaseKit's installer, assembled from Galaxy's names and
hooks in `install.app.sh` by `vendor/ReleaseKit/bin/assemble`. Change
`install.app.sh`, then assemble again; never edit `install.sh` by hand
(`make check` refuses one that isn't the assembly).

## Apple Silicon and Intel

Release tools and the release app hold both architectures; development builds
(`make dev`, `make app-build`) stay native, so specs and day-to-day builds are
no slower. Each tool's `build` compiles natively, cross-compiles for Intel and
joins the two with `lipo` (`tools/build.mk`); the app's `release` builds both
(`GalaxyApp/Makefile`). The minimum macOS lives in three places that must move
together: `tools/build.mk`, `GalaxyApp/project.yml` and `RK_MIN_MACOS` in
`install.app.sh`. `bin/package` and `bin/release` refuse any binary missing an
architecture `RK_ARCHS` names or built for a newer macOS, so a floor moved in
one place but not the others fails there, and refuse a Galaxy.app that holds a
`Frameworks` folder or a second Mach-O (`bin/lib/static-linking.sh`).

## Build and check without installing

```bash
make hooks                 # once per checkout: turn on the commit hooks
make check                 # disclosure audit, the scripts' tests and the vendored
                           # ReleaseKit's check, then every tool's lint + specs
make app-check             # the app's Debug build and its smoke checks
make install-test          # install.sh held to ReleaseKit's rules, on an ad hoc archive
make -C tools/ledger dev   # one tool's development binary
```

Run `make check` before committing. `make audit` on its own is quick: this
repository is public, and it refuses employer- and deployment-specific details.

`make check` and `make app-check` are the release's gates. Run on a clean
committed tree, as written (no `-i`, `-o` or `VAR=value`), each records that
it passed on that commit (ReleaseKit's README, "A gate's record"), and a
release of that commit doesn't run it again. `make app-check`'s record covers
`make app-sweep`, the gate `bin/package` runs beside the build. A gate run
with one of `RK_GATE_VARIABLES` (the Makefile) set in its environment, each of
which has it check less, records nothing, and `bin/release` and `bin/package`
refuse to run one then.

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
It turns on `.githooks/`, whose pre-commit refuses a commit while `main` is
checked out and runs the disclosure audit, refusing on a finding.
`scripts/land` refuses a checkout without them, since a commit there skips the
audit.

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

A release is Kelly's. A real release is approved through A+'s approval
source, `~/.a-plus/lib/approval-source.sh`, which every A+ install writes and
ReleaseKit loads (`RK_APPROVAL_SOURCE_PATH` in `bin/release`); its options
are in `bin/release --help`. With no approval source there, a real release is
refused. `--dry-run` needs none, so any agent may run it and show him what it
prints.

`bin/package` and `bin/release` are built over ReleaseKit's cores, vendored by
tag in `vendor/ReleaseKit` and never edited there: `releasekit.conf` holds
Galaxy's choices, `install.app.sh` the names the installer shares with them,
`bin/lib/app.sh` the rest, and each script its hooks: `bin/package`'s
`rk_after_build` runs the optimized smoke checks once every build has ended.
`bin/release` refuses without the notes file. It runs its gates,
`RK_RELEASE_GATES` (`make check` and `make app-check`, side by side), but for
any whose record says it passed on this very commit, then packages,
verifies the archive (versions, commit, a clean tree, every signature by the
pinned certificate, both architectures and the minimum macOS of every
binary, and the app's static linking), then tags and publishes, with the notes under the install
instructions as the release description. Users get it with `galaxy update`. It commits nothing,
only a tag, so `main` and `development` stay on the same commit; switch back to
`development` afterwards.

A release right after a dry run of the same commit reuses that run's archive:
it skips the checks and the build (several minutes), verifies the archive
again, and publishes. Any new commit means a full run. `bin/release --fresh`
forces one anyway, say after changing a toolchain, and trusts no gate's
record.

If a release fails partway, run `bin/release` again. It picks up where the
earlier run stopped: a tag that was made but not pushed is pushed, and a
GitHub release left incomplete gets its files and notes and is published.
Once the release is complete it says so and exits, so running it twice is
harmless. A tag for this version on a different commit is refused: bump
`VERSION` instead.

### The signing identity

Releases are signed with a self-signed identity, whose certificate's common
name is "Galaxy Release Signing", kept only in 1Password. Packaging fetches it
into a throwaway keychain, signs Galaxy.app and every tool with it, and deletes
the keychain afterwards.

Signing finds the identity through two variables, which you set in your own
shell profile. The repository names no 1Password account, vault or item, and
neither variable has a default:

```bash
export GALAXY_SIGNING_OP_ACCOUNT='<account>.1password.com'   # sign-in address or account ID
export GALAXY_SIGNING_OP_ITEM='op://<vault>/<item>'          # the identity's item
```

Without either, or with an item that is not `op://VAULT/ITEM`, `bin/package`
(and so `galaxy update --local`) and `bin/release` refuse with exit 2 before
doing any work. `bin/package --local --sign adhoc`
needs neither, and `bin/signing-identity --help` says what it does without
the item variable.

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
archive signed ad hoc passes the pin. Signing refuses any other identity, and
`install.sh` and `bin/release` anything another certificate signed, whatever
its name.

### Approving a signing on your phone

With A+ installed, Galaxy.app signs through A+'s key source,
`~/.a-plus/lib/key-source.sh`, which every A+ install writes and ReleaseKit
loads (`RK_KEY_SOURCE_PATH` in `bin/lib/signing-env.sh`), so a signing can be
approved on the phone paired with A+ instead of at the machine: when A+ shows
you away, or when 1Password's approval at the machine times out. That covers
`galaxy update --local` and `bin/release` alike. The phone's card reads
"Galaxy.app" and names the version and commit being signed, and hears how the
signing ended. Whichever way the identity comes, it must be the pinned one,
and A+'s key source says which way it chose, the phone or this machine.
Setting `RK_KEY_SOURCE_PATH` points signing at another copy.

ReleaseKit signs at the machine, saying why in one line, when the key source
can't be used: `a-plus` is neither on `PATH` nor in `~/.local/bin`, where A+
links it; users other than its owner can change the file; or it doesn't
define what Galaxy's signing needs (installing A+ again brings it up to
date). Without it,
signing is 1Password at the machine alone.

Galaxy joins A+'s signing bundle once, from the repository root, approving the
1Password prompt at the machine (A+'s `SETUP.md` has the rest):

```bash
. bin/lib/signing-env.sh
a-plus signing keys enroll "$RK_SIGNING_NAME" --item "$GALAXY_SIGNING_OP_ITEM" \
  --kind mac-p12 --pin "sha1:$(bin/signing-identity pin)" --title "Galaxy.app"
```

The item must be in the 1Password account that holds A+'s signing bundle.
Enrolling changes neither the identity nor its certificate.
