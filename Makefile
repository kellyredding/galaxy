.PHONY: all clean audit hooks hooks-test install-guard-check package-test release-test signing-test scripts-check check releasekit-check install-test statusline-build statusline-dev statusline-test statusline-check statusline-install statusline-clean ledger-build ledger-dev ledger-test ledger-check ledger-install ledger-clean artifacts-build artifacts-dev artifacts-test artifacts-check artifacts-install artifacts-clean timeline-build timeline-dev timeline-test timeline-check timeline-install timeline-clean agents-build agents-dev agents-test agents-check agents-install agents-clean diff-build diff-dev diff-test diff-check diff-install diff-clean files-build files-dev files-test files-check files-install files-clean galaxy-build galaxy-dev galaxy-test galaxy-check galaxy-install galaxy-clean app-build app-smoke app-check app-release app-clean

all: statusline-build ledger-build artifacts-build timeline-build agents-build diff-build files-build galaxy-build

# Statusline tool
statusline-build:
	$(MAKE) -C tools/statusline build

statusline-dev:
	$(MAKE) -C tools/statusline dev

statusline-test:
	$(MAKE) -C tools/statusline test

statusline-check:
	$(MAKE) -C tools/statusline check

statusline-install:
	$(MAKE) -C tools/statusline install

statusline-clean:
	$(MAKE) -C tools/statusline clean

# Ledger tool
ledger-build:
	$(MAKE) -C tools/ledger build

ledger-dev:
	$(MAKE) -C tools/ledger dev

ledger-test:
	$(MAKE) -C tools/ledger test

ledger-check:
	$(MAKE) -C tools/ledger check

ledger-install:
	$(MAKE) -C tools/ledger install

ledger-clean:
	$(MAKE) -C tools/ledger clean

# Artifacts tool
artifacts-build:
	$(MAKE) -C tools/artifacts build

artifacts-dev:
	$(MAKE) -C tools/artifacts dev

artifacts-test:
	$(MAKE) -C tools/artifacts test

artifacts-check:
	$(MAKE) -C tools/artifacts check

artifacts-install:
	$(MAKE) -C tools/artifacts install

artifacts-clean:
	$(MAKE) -C tools/artifacts clean

# Timeline tool
timeline-build:
	$(MAKE) -C tools/timeline build

timeline-dev:
	$(MAKE) -C tools/timeline dev

timeline-test:
	$(MAKE) -C tools/timeline test

timeline-check:
	$(MAKE) -C tools/timeline check

timeline-install:
	$(MAKE) -C tools/timeline install

timeline-clean:
	$(MAKE) -C tools/timeline clean

# Agents tool
agents-build:
	$(MAKE) -C tools/agents build

agents-dev:
	$(MAKE) -C tools/agents dev

agents-test:
	$(MAKE) -C tools/agents test

agents-check:
	$(MAKE) -C tools/agents check

agents-install:
	$(MAKE) -C tools/agents install

agents-clean:
	$(MAKE) -C tools/agents clean

# Diff tool
diff-build:
	$(MAKE) -C tools/diff build

diff-dev:
	$(MAKE) -C tools/diff dev

diff-test:
	$(MAKE) -C tools/diff test

diff-check:
	$(MAKE) -C tools/diff check

diff-install:
	$(MAKE) -C tools/diff install

diff-clean:
	$(MAKE) -C tools/diff clean

# Files tool
files-build:
	$(MAKE) -C tools/files build

files-dev:
	$(MAKE) -C tools/files dev

files-test:
	$(MAKE) -C tools/files test

files-check:
	$(MAKE) -C tools/files check

files-install:
	$(MAKE) -C tools/files install

files-clean:
	$(MAKE) -C tools/files clean

# Galaxy orchestrator CLI
galaxy-build:
	$(MAKE) -C tools/galaxy build

galaxy-dev:
	$(MAKE) -C tools/galaxy dev

# Its specs run the signing scripts, so inside the guard (see signing-test).
galaxy-test:
	./scripts/keychain-list-guard $(MAKE) -C tools/galaxy test

galaxy-check:
	./scripts/keychain-list-guard $(MAKE) -C tools/galaxy check

galaxy-install:
	$(MAKE) -C tools/galaxy install

galaxy-clean:
	$(MAKE) -C tools/galaxy clean

# Galaxy.app (SwiftUI Mac app)
# Delegated so the embedded-JavaScript syntax gate runs here too. Calling
# xcodebuild directly from this file skipped validate-js, leaving a gate that
# only fired when the app was built from its own directory. Derived data still
# lands in GalaxyApp/build either way.
app-build:
	$(MAKE) -C GalaxyApp build

# Delegated for the same reason app-build is: the smoke tool's run step uses a
# path relative to GalaxyApp/, and `check` there is build + smoke — which is
# where the JavaScript syntax gate runs.
app-smoke:
	$(MAKE) -C GalaxyApp smoke

app-check:
	$(MAKE) -C GalaxyApp check

app-release:
	$(MAKE) -C GalaxyApp release

app-clean:
	$(MAKE) -C GalaxyApp clean

clean: statusline-clean ledger-clean artifacts-clean timeline-clean agents-clean diff-clean files-clean galaxy-clean app-clean

# --- Disclosure audit ---

# Refuses employer- and deployment-specific details in tracked files. This
# repository is public, and example output and spec fixtures are where such
# details arrive by accident — the easiest example to write is whatever was on
# screen at the time.
#
# A leak cannot be undone by a later commit, so the only useful time to catch
# one is before it is committed. Run this before committing, not after.
audit:
	./scripts/check-disclosure.sh

# --- Commit hooks ---

# Turns on the hooks in .githooks/ for this checkout: no commit on main, and
# the audit before every commit. Once per checkout, canon and each workspace;
# scripts/land refuses a checkout that hasn't run it.
hooks:
	git config core.hooksPath .githooks

# The hooks against a scratch repository: what they let through and refuse.
hooks-test:
	./scripts/test-hooks

# Each tool's install refuses an agent session aimed at the live tools.
install-guard-check:
	./scripts/check-install-guard.sh

# Every test that runs signing code sets HOME to a sandbox of its own and runs
# inside scripts/keychain-list-guard, which fails it if the user's keychain
# search list changed meanwhile.

# bin/package and bin/release with stand-in builds and checks: what runs side
# by side, that a failure stops them before staging, signing or packaging, and
# that an agent releases only on Kelly's word naming Galaxy.
package-test:
	./scripts/keychain-list-guard ./scripts/test-package

release-test:
	./scripts/keychain-list-guard ./scripts/test-release

# bin/lib/sign-app.sh with and without A+'s key source, and install.sh's
# certificate check, against stand-ins: only the pinned identity signs.
signing-test:
	./scripts/keychain-list-guard ./scripts/test-signing

# The vendored ReleaseKit is its tag's, file for file, and releasekit.conf
# holds only choices it knows.
releasekit-check:
	vendor/ReleaseKit/bin/check

# install.sh held to ReleaseKit's RULES.md on an archive signed ad hoc, which
# the installer test's codesign shows signed with Galaxy's own certificate.
# The archive's every binary, releasekit-update included, is first held to
# the universal check bin/release verifies a release with.
install-test:
	./scripts/keychain-list-guard bin/package --local --sign adhoc --out dist/install-test
	./scripts/check-universal dist/install-test/galaxy-darwin.tar.gz
	./scripts/keychain-list-guard vendor/ReleaseKit/test/installer --install-sh install.sh \
	  --archive dist/install-test/galaxy-darwin.tar.gz --pass --no-register \
	  --expect .claude/galaxy/bin/galaxy --expect Applications/Galaxy.app \
	  --version-cmd .claude/galaxy/bin/galaxy --helper .claude/galaxy/bin/releasekit-update \
	  --certificate certificates/galaxy-release.der --authority "Galaxy Release Signing"

# The tests of the repository's own scripts. scripts/land runs these whenever a
# landing touches anything outside one tool or the app.
scripts-check: hooks-test install-guard-check releasekit-check package-test release-test signing-test

TOOLS = statusline ledger artifacts timeline agents diff files galaxy

# The pre-commit gate: the audit and the scripts' tests, then every tool's own
# lint + build + specs, side by side, each tool's output whole in its own log
# (scripts/checks, through ReleaseKit's runner). make 3.81, the one macOS
# ships, can't keep -j's output apart by target, which is why the runner runs
# them rather than -j.
#
# Deliberately not wired into `all`, which is a build target.
check: audit scripts-check
	./scripts/keychain-list-guard scripts/checks $(TOOLS)
