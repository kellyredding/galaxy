.PHONY: all clean audit author-name-test hooks hooks-test land-test package-test release-test signing-test wiring-check scripts-check check statusline-build statusline-dev statusline-test statusline-check statusline-install statusline-clean ledger-build ledger-dev ledger-test ledger-check ledger-install ledger-clean artifacts-build artifacts-dev artifacts-test artifacts-check artifacts-install artifacts-clean timeline-build timeline-dev timeline-test timeline-check timeline-install timeline-clean agents-build agents-dev agents-test agents-check agents-install agents-clean diff-build diff-dev diff-test diff-check diff-install diff-clean files-build files-dev files-test files-check files-install files-clean galaxy-build galaxy-dev galaxy-test galaxy-check galaxy-install galaxy-clean app-build app-smoke app-sweep app-check app-release app-clean forwarder-galaxy

# ReleaseKit's test marker, for every target: an install a test reaches goes
# only into a sandboxed HOME, or is refused. tools/build.mk sets it too, for a
# tool's make run in its own folder.
export RK_SANDBOX := 1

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
	vendor/ReleaseKit/bin/keychain-list-guard $(MAKE) -C tools/galaxy test

galaxy-check:
	vendor/ReleaseKit/bin/keychain-list-guard $(MAKE) -C tools/galaxy check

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

# The sweep for the shapes Swift miscompiles, a gate bin/package runs beside
# the build.
app-sweep:
	$(MAKE) -C GalaxyApp sweep

# A release gate: its record covers the sweep, which the app's check runs.
app-check:
	$(MAKE) -C GalaxyApp check
	@$(RK_GATE_PASSED) app-sweep

app-release:
	$(MAKE) -C GalaxyApp release

app-clean:
	$(MAKE) -C GalaxyApp clean

clean: statusline-clean ledger-clean artifacts-clean timeline-clean agents-clean diff-clean files-clean galaxy-clean app-clean

# --- Disclosure audit ---

# Refuses employer- and deployment-specific details in every file git doesn't
# ignore. This repository is public, and example output and spec fixtures are
# where such details arrive by accident — the easiest example to write is
# whatever was on screen at the time.
#
# A leak cannot be undone by a later commit, so the only useful time to catch
# one is before it is committed. Run this before committing, not after.
#
# It refuses too a tracked file that names Galaxy's author for its user.
audit:
	./scripts/check-disclosure.sh
	./scripts/check-author-name

# scripts/check-author-name against a scratch repository.
author-name-test:
	./scripts/test-author-name

# --- Commit hooks ---

# Turns on the hooks in .githooks/ for this checkout: no commit on main, and
# the audit of what each commit adds, of its message and of every push. Once
# per checkout, canon and each workspace; scripts/land refuses a checkout that
# hasn't run it.
hooks:
	git config core.hooksPath .githooks

# The hooks against a scratch repository: what they let through and refuse.
hooks-test:
	./scripts/test-hooks

# scripts/land between scratch checkouts: which checks a landing runs, which a
# gate's record for its commit spares, and what the audit stops.
land-test:
	./scripts/test-land

# Every test that runs signing code sets HOME to a sandbox of its own and runs
# inside ReleaseKit's keychain-list-guard, which fails it if the user's
# keychain search list changed meanwhile.

# bin/package and bin/release with stand-in builds and checks: Galaxy's hooks
# and settings over the kit's cores, which the kit's own specs cover.
package-test:
	vendor/ReleaseKit/bin/keychain-list-guard ./scripts/test-package

release-test:
	vendor/ReleaseKit/bin/keychain-list-guard ./scripts/test-release

# ReleaseKit's signing over Galaxy's settings, as bin/package runs it, against
# stand-ins: Galaxy's 1Password item, and only the pinned identity, sign.
signing-test:
	vendor/ReleaseKit/bin/keychain-list-guard ./scripts/test-signing

# releasekit-check, install-test, forwarder-test and full-check, as in every app.
include vendor/ReleaseKit/releasekit.mk
RK_INSTALL_TEST_ARGS = --expect .claude/galaxy/bin/galaxy --expect Applications/Galaxy.app \
  --expect .claude/galaxy/installed-manifest.json --version-cmd .local/bin/galaxy --helper .claude/galaxy/bin/releasekit-update
RK_FORWARDER_TEST_ARGS = --app Galaxy --doctor tools/galaxy/build/forwarder/galaxy
# make check writes under tools/ and make app-check under GalaxyApp/, so they
# run side by side, as scripts/land runs them; install-test's package builds
# where both build and test, so it runs last, alone. The app's check runs the
# sweep, so app-sweep needs no run of its own.
RK_FULL_CHECK_UNIT = check
RK_FULL_CHECK_APP = app-check
RK_FULL_CHECK_INSTALL = install-test

# Its own build and compile cache, so forwarder-test runs beside galaxy-check
# without racing it on tools/galaxy/build/galaxy or the shared cache.
forwarder-test: forwarder-galaxy
forwarder-galaxy:
	$(MAKE) -C tools/galaxy dev BUILDDIR=build/forwarder CRYSTAL_CACHE_DIR=$(CURDIR)/tools/galaxy/build/forwarder-cache

# ReleaseKit's wiring check: bin/package and bin/release source this copy's
# cores, load no key or approval source of Galaxy's own, and take one from
# RK_KEY_SOURCE_PATH; a release is approved by Galaxy's names alone.
wiring-check:
	env -u RK_KEY_SOURCE_PATH -u RK_APPROVAL_SOURCE_PATH vendor/ReleaseKit/scripts/wiring-check --sandbox \
	    --key-source none --approval-source none --names "Galaxy, galaxy" --other-apps "" \
	    --approves "release Galaxy" --refuses "release it now"
	env -u RK_APPROVAL_SOURCE_PATH RK_KEY_SOURCE_PATH=/nonexistent/key-source.sh \
	    vendor/ReleaseKit/scripts/wiring-check --sandbox --key-source missing

# Set outside, each narrows a gate, moves a build from where bin/package looks
# (BUILDDIR) or can have a compile write nothing (CRYSTAL_OPTS). Never
# MACOSX_DEPLOYMENT_TARGET: bin/package exports it, so it would refuse itself.
RK_GATE_VARIABLES = SPEC_SPLIT BUILDDIR CRYSTAL_OPTS

# The tests of the repository's own scripts, in make check, which scripts/land
# runs whenever a landing touches anything outside one tool or the app.
SCRIPT_TESTS = hooks-test land-test author-name-test releasekit-check wiring-check package-test release-test signing-test
scripts-check: $(SCRIPT_TESTS)

TOOLS = statusline ledger artifacts timeline agents diff files galaxy

# The pre-commit gate: the audit, then the scripts' tests and every tool's own
# lint + build + specs, and ReleaseKit's forwarder test on a galaxy of its own,
# all side by side, each one's output whole in its own log (scripts/checks,
# through ReleaseKit's runner). make 3.81, the one macOS ships, can't keep -j's
# output apart by target, which is why the runner runs them rather than -j.
#
# Deliberately not wired into `all`, which is a build target. A release gate:
# run on a clean commit, its last line records it for that commit's release.
check: audit
	$(MAKE) -C tools/galaxy deps
	vendor/ReleaseKit/bin/keychain-list-guard scripts/checks $(SCRIPT_TESTS) $(TOOLS) forwarder-test
	@$(RK_GATE_PASSED)
