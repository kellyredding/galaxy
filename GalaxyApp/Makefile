.PHONY: generate own-build build release clean validate-js smoke smoke-keystrokes smoke-lists smoke-sessions-panel smoke-turn-history smoke-driven smoke-sidebar smoke-mouse smoke-stall smoke-request smoke-publish smoke-redraw smoke-release canary sweep lint-log test-scripts check

# Always use -derivedDataPath to avoid polluting ~/Library/Developer/Xcode/DerivedData
DERIVED_DATA = build

# Two xcodebuilds into one derived-data folder at once break each other, so
# even `make -j` runs these targets one at a time.
.NOTPARALLEL:

# Every smoke tool, each also in project.yml's Smoke scheme.
SMOKE_TARGETS = KeystrokeSmoke ListSmoke SessionsPanelSmoke TurnHistorySmoke LockSmoke SidebarSmoke MouseSmoke StallSmoke RequestSmoke PublishSmoke RedrawSmoke

# Xcode registers every app it builds with Launch Services. The installed copy
# in ~/Applications is the one that should receive galaxy:// links, so each
# build unregisters what it just made.
LSREGISTER = /System/Library/Frameworks/CoreServices.framework/Versions/Current/Frameworks/LaunchServices.framework/Versions/Current/Support/lsregister

# Starts a recipe line that builds the app in configuration $(1), unregistering
# it however xcodebuild ends: Xcode registers the app before its build
# finishes, so a build that fails or is interrupted after that point would
# otherwise leave it behind.
unregister_on_exit = trap '$(LSREGISTER) -u "$(CURDIR)/$(DERIVED_DATA)/Build/Products/$(1)/Galaxy.app" 2>/dev/null || true' EXIT INT TERM

# project.yml is the source of truth; the generated project file is
# gitignored. Without this a fresh clone has no project to build at all, and
# an edited project.yml is silently ignored in favour of whatever was last
# generated — so a dependency bump can appear to succeed while the build
# still links the previous version.
generate:
	xcodegen generate

# xcodebuild trusts the absolute paths a derived-data folder recorded, so one
# carried over from another checkout (a copy, a clone) is built and cleaned as
# that checkout's: its files are rewritten and removed there, not here. The
# folder keeps the checkout it belongs to; any other, or none, starts over.
own-build:
	@[ "$$(cat $(DERIVED_DATA)/.checkout 2>/dev/null)" = "$(CURDIR)" ] || { \
	  rm -rf $(DERIVED_DATA); \
	  mkdir -p $(DERIVED_DATA); \
	  echo "$(CURDIR)" >$(DERIVED_DATA)/.checkout; }

# Syntax-check the JavaScript that ships inside the app — standalone
# Resources/*.js plus JS embedded in Swift """ literals marked with a
# `// js-validate` comment. xcodebuild treats embedded JS as opaque
# string data, so this gate catches syntax errors that would otherwise
# compile clean and only fail at runtime in the WebView.
validate-js:
	node scripts/validate-js.mjs

# SwiftTerm, through Galactic, compiles a Metal shader, so a build first asks
# for RK_XCODE_COMPONENTS (bin/package) through ReleaseKit: once per Xcode, but
# every time under the root Makefile's RK_SANDBOX, so twice in a package.
# RK_CLEAN_ENV, in front of every xcodebuild here, is the kit's too: a build
# saves the environment it is given in its build folder, credentials included.
include ../vendor/ReleaseKit/releasekit.mk

# In front of RK_CLEAN_ENV on the two builds `check` runs: fails one that saved
# a variable RK_CLEAN_ENV should have kept from it. Never around a nested make,
# which `make -n` runs, wrapper and all.
SAVED_ENV = ../vendor/ReleaseKit/test/saved-env $(DERIVED_DATA) --

build: own-build releasekit-xcode-components generate validate-js
	$(call unregister_on_exit,Debug); \
	$(SAVED_ENV) $(RK_CLEAN_ENV) xcodebuild -scheme GalaxyApp -configuration Debug -derivedDataPath $(DERIVED_DATA) -destination 'platform=macOS' build

# Releases run on Apple Silicon and Intel; development builds stay native.
release: own-build releasekit-xcode-components generate validate-js
	$(call unregister_on_exit,Release); \
	$(RK_CLEAN_ENV) xcodebuild -scheme GalaxyApp -configuration Release -derivedDataPath $(DERIVED_DATA) -destination 'platform=macOS' ARCHS="arm64 x86_64" ONLY_ACTIVE_ARCH=NO build

# Sandboxed smoke checks: build every standalone tool in one xcodebuild run
# (the Smoke scheme), then run them side by side. No app launch — each runs as
# its own process. The smoke-* targets below build and run one alone.
smoke: own-build generate
	$(SAVED_ENV) $(RK_CLEAN_ENV) xcodebuild -scheme Smoke -configuration Debug -derivedDataPath $(DERIVED_DATA) -destination 'platform=macOS' build
	scripts/run-smokes.sh $(DERIVED_DATA)/Build/Products/Debug $(SMOKE_TARGETS)

# The ⌘/ catalog and its availability gates. Links Galactic so the concept
# searches run through the real matcher and the real glyph table, which is why
# the run step needs DYLD_FRAMEWORK_PATH — the same reason assist-ant's
# ItemsSmoke does.
smoke-keystrokes: own-build generate
	$(RK_CLEAN_ENV) xcodebuild -scheme KeystrokeSmoke -configuration Debug -derivedDataPath $(DERIVED_DATA) -destination 'platform=macOS' build
	DYLD_FRAMEWORK_PATH="$(DERIVED_DATA)/Build/Products/Debug/PackageFrameworks" \
	  ./$(DERIVED_DATA)/Build/Products/Debug/KeystrokeSmoke

# The sortable lists' ordering, selection and timestamp policy. Foundation
# only, so unlike the keystroke catalog this links nothing and needs no
# framework path to run.
smoke-lists: own-build generate
	$(RK_CLEAN_ENV) xcodebuild -scheme ListSmoke -configuration Debug -derivedDataPath $(DERIVED_DATA) -destination 'platform=macOS' build
	./$(DERIVED_DATA)/Build/Products/Debug/ListSmoke

# The sessions panel's preference-versus-condition rule. Foundation only, so
# like the lists this links nothing and needs no framework path to run.
smoke-sessions-panel: own-build generate
	$(RK_CLEAN_ENV) xcodebuild -scheme SessionsPanelSmoke -configuration Debug -derivedDataPath $(DERIVED_DATA) -destination 'platform=macOS' build
	./$(DERIVED_DATA)/Build/Products/Debug/SessionsPanelSmoke

# How a turn's two events become one pair, and what a truncated record
# becomes. Foundation only, so like the lists this links nothing and needs no
# framework path to run.
smoke-turn-history: own-build generate
	$(RK_CLEAN_ENV) xcodebuild -scheme TurnHistorySmoke -configuration Debug -derivedDataPath $(DERIVED_DATA) -destination 'platform=macOS' build
	./$(DERIVED_DATA)/Build/Products/Debug/TurnHistorySmoke

# Driven sessions' lock state, token and launch arguments, and where a resume
# finds its conversation. That search is Galactic's, so like the keystrokes this
# needs the framework path to run.
smoke-driven: own-build generate
	$(RK_CLEAN_ENV) xcodebuild -scheme LockSmoke -configuration Debug -derivedDataPath $(DERIVED_DATA) -destination 'platform=macOS' build
	DYLD_FRAMEWORK_PATH="$(DERIVED_DATA)/Build/Products/Debug/PackageFrameworks" \
	  ./$(DERIVED_DATA)/Build/Products/Debug/LockSmoke

# The sidebar's rules for programs: moves, markers, refusals and events.
# Foundation and CryptoKit only, so it needs no framework path to run.
smoke-sidebar: own-build generate
	$(RK_CLEAN_ENV) xcodebuild -scheme SidebarSmoke -configuration Debug -derivedDataPath $(DERIVED_DATA) -destination 'platform=macOS' build
	./$(DERIVED_DATA)/Build/Products/Debug/SidebarSmoke

# Which views take the first click on a window that isn't key. Links Galactic
# for its web views, so like the keystrokes it needs the framework path.
smoke-mouse: own-build generate
	$(RK_CLEAN_ENV) xcodebuild -scheme MouseSmoke -configuration Debug -derivedDataPath $(DERIVED_DATA) -destination 'platform=macOS' build
	DYLD_FRAMEWORK_PATH="$(DERIVED_DATA)/Build/Products/Debug/PackageFrameworks" \
	  ./$(DERIVED_DATA)/Build/Products/Debug/MouseSmoke

# The stall watchdog's classifier, capture budget and request lines, and the
# watchdog itself against queues it blocks. Foundation only, so it needs no
# framework path to run.
smoke-stall: own-build generate
	$(RK_CLEAN_ENV) xcodebuild -scheme StallSmoke -configuration Debug -derivedDataPath $(DERIVED_DATA) -destination 'platform=macOS' build
	./$(DERIVED_DATA)/Build/Products/Debug/StallSmoke

# The socket listener on a /tmp socket while the main thread is blocked:
# reads answer and hook events are read. Foundation only, so it
# needs no framework path to run.
smoke-request: own-build generate
	$(RK_CLEAN_ENV) xcodebuild -scheme RequestSmoke -configuration Debug -derivedDataPath $(DERIVED_DATA) -destination 'platform=macOS' build
	./$(DERIVED_DATA)/Build/Products/Debug/RequestSmoke

# What reaches the main thread's views: the status coalescer, the ledger
# version's bump rule and the agent refresh subject. Foundation and Combine
# only, so it needs no framework path to run.
smoke-publish: own-build generate
	$(RK_CLEAN_ENV) xcodebuild -scheme PublishSmoke -configuration Debug -derivedDataPath $(DERIVED_DATA) -destination 'platform=macOS' build
	./$(DERIVED_DATA)/Build/Products/Debug/PublishSmoke

# The status dot's animation and the waiting line's clock, in a window that
# never shows. SwiftUI and AppKit only, so it needs no framework path to run.
smoke-redraw: own-build generate
	$(RK_CLEAN_ENV) xcodebuild -scheme RedrawSmoke -configuration Debug -derivedDataPath $(DERIVED_DATA) -destination 'platform=macOS' build
	./$(DERIVED_DATA)/Build/Products/Debug/RedrawSmoke

# Every smoke check again, built as the installed app is: Release, so -O and
# whole-module, for this Mac's chip. Every install runs it (bin/package), not
# every landing.
#
# MEASURED (Swift 6.4.2, Xcode 27.2): an optimizer bug lost a value a Debug
# build kept, and A+'s Debug-only smoke passed the code that crashed its
# Release app at launch. Its own folder, so it never mixes with Debug's.
SMOKE_RELEASE_DATA = $(DERIVED_DATA)/smoke-release
SMOKE_RELEASE_PRODUCTS = $(SMOKE_RELEASE_DATA)/Build/Products/Release

# The canary compiles with swiftc into a folder of its own, so it runs while
# xcodebuild builds; its report prints once both are done.
smoke-release: own-build sweep generate
	@mkdir -p $(DERIVED_DATA)/canary
	scripts/canary.sh $(DERIVED_DATA)/canary >$(DERIVED_DATA)/canary/report.log 2>&1 & canary=$$!; \
	status=0; \
	{ $(RK_CLEAN_ENV) xcodebuild -scheme Smoke -configuration Release -derivedDataPath $(SMOKE_RELEASE_DATA) \
	    -destination 'platform=macOS' ONLY_ACTIVE_ARCH=YES build && \
	  scripts/run-smokes.sh $(SMOKE_RELEASE_PRODUCTS) $(SMOKE_TARGETS); } || status=$$?; \
	wait $$canary || status=1; \
	cat $(DERIVED_DATA)/canary/report.log; \
	exit $$status

# For each shape Canary/main.swift holds, whether this Swift is affected or fixed.
canary:
	scripts/canary.sh $(DERIVED_DATA)/canary

# Refuses both shapes the canary reproduces in every Swift file here, and a
# transcript receipt that searches on the caller's thread in the app's
# (Lint/rules), after the rules' own tests. The canary keeps its shapes on
# purpose.
sweep:
	@command -v ast-grep >/dev/null || { \
	  echo "ast-grep is missing (the sweep's structural rules for Swift). Run:" >&2; \
	  echo "  brew install ast-grep" >&2; \
	  exit 1; }
	ast-grep test --skip-snapshot-tests
	ast-grep scan

# No NSLog, print or GalaxyLog.dbg in the app's sources.
lint-log:
	scripts/lint-log.sh

# What the log lint and the sweep's ast-grep check refuse and let through,
# which build folders a checkout keeps, that every build line starts behind
# RK_CLEAN_ENV, what the canary calls affected, fixed or broken, and that every
# smoke counts and ends through the one shared file.
test-scripts:
	scripts/test-own-build.sh
	scripts/test-lint-log.sh
	scripts/test-sweep.sh
	scripts/test-canary.sh
	scripts/test-smokes.sh

# The pre-commit gate: everything that can fail without launching the app.
#
# The keystroke *matcher* is still not checked here, and must not be: both
# halves of it — the Swift one and its JavaScript twin — live in Galactic and
# are asserted against a single fixture in a single process by `swift test`
# there. What `smoke` checks is this app's own ⌘/ catalog and the availability
# gates it restates from MainMenu, which nothing outside this repo can see.
check: test-scripts lint-log sweep build smoke

clean: own-build
	$(RK_CLEAN_ENV) xcodebuild -scheme GalaxyApp -derivedDataPath $(DERIVED_DATA) clean
	rm -rf $(DERIVED_DATA)
