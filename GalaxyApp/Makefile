.PHONY: generate build release clean validate-js smoke smoke-keystrokes smoke-lists smoke-sessions-panel smoke-turn-history smoke-driven smoke-mouse check

# Always use -derivedDataPath to avoid polluting ~/Library/Developer/Xcode/DerivedData
DERIVED_DATA = build

# Xcode registers every app it builds with Launch Services. The installed copy
# in ~/Applications is the one that should receive galaxy:// links, so each
# build unregisters what it just made.
LSREGISTER = /System/Library/Frameworks/CoreServices.framework/Versions/Current/Frameworks/LaunchServices.framework/Versions/Current/Support/lsregister

# Builds one configuration of the app, unregistering it however xcodebuild
# ends: Xcode registers the app before its build finishes, so a build that
# fails or is interrupted after that point would otherwise leave it behind.
# $(2) is extra build settings.
define build_app
	trap '$(LSREGISTER) -u "$(CURDIR)/$(DERIVED_DATA)/Build/Products/$(1)/Galaxy.app" 2>/dev/null || true' EXIT INT TERM; \
	xcodebuild -scheme GalaxyApp -configuration $(1) -derivedDataPath $(DERIVED_DATA) -destination 'platform=macOS' $(2) build
endef

# project.yml is the source of truth; the generated project file is
# gitignored. Without this a fresh clone has no project to build at all, and
# an edited project.yml is silently ignored in favour of whatever was last
# generated — so a dependency bump can appear to succeed while the build
# still links the previous version.
generate:
	xcodegen generate

# Syntax-check the JavaScript that ships inside the app — standalone
# Resources/*.js plus JS embedded in Swift """ literals marked with a
# `// js-validate` comment. xcodebuild treats embedded JS as opaque
# string data, so this gate catches syntax errors that would otherwise
# compile clean and only fail at runtime in the WebView.
validate-js:
	node scripts/validate-js.mjs

build: generate validate-js
	$(call build_app,Debug)

# Releases run on Apple Silicon and Intel; development builds stay native.
release: generate validate-js
	$(call build_app,Release,ARCHS="arm64 x86_64" ONLY_ACTIVE_ARCH=NO)

# Sandboxed smoke checks: build the standalone tools and run them. No app
# launch — each runs as its own process.
smoke: smoke-keystrokes smoke-lists smoke-sessions-panel smoke-turn-history smoke-driven smoke-mouse

# The ⌘/ catalog and its availability gates. Links Galactic so the concept
# searches run through the real matcher and the real glyph table, which is why
# the run step needs DYLD_FRAMEWORK_PATH — the same reason assist-ant's
# ItemsSmoke does.
smoke-keystrokes: generate
	xcodebuild -scheme KeystrokeSmoke -configuration Debug -derivedDataPath $(DERIVED_DATA) -destination 'platform=macOS' build
	DYLD_FRAMEWORK_PATH="$(DERIVED_DATA)/Build/Products/Debug/PackageFrameworks" \
	  ./$(DERIVED_DATA)/Build/Products/Debug/KeystrokeSmoke

# The sortable lists' ordering, selection and timestamp policy. Foundation
# only, so unlike the keystroke catalog this links nothing and needs no
# framework path to run.
smoke-lists: generate
	xcodebuild -scheme ListSmoke -configuration Debug -derivedDataPath $(DERIVED_DATA) -destination 'platform=macOS' build
	./$(DERIVED_DATA)/Build/Products/Debug/ListSmoke

# The sessions panel's preference-versus-condition rule. Foundation only, so
# like the lists this links nothing and needs no framework path to run.
smoke-sessions-panel: generate
	xcodebuild -scheme SessionsPanelSmoke -configuration Debug -derivedDataPath $(DERIVED_DATA) -destination 'platform=macOS' build
	./$(DERIVED_DATA)/Build/Products/Debug/SessionsPanelSmoke

# How a turn's two events become one pair, and what a truncated record
# becomes. Foundation only, so like the lists this links nothing and needs no
# framework path to run.
smoke-turn-history: generate
	xcodebuild -scheme TurnHistorySmoke -configuration Debug -derivedDataPath $(DERIVED_DATA) -destination 'platform=macOS' build
	./$(DERIVED_DATA)/Build/Products/Debug/TurnHistorySmoke

# Driven sessions' lock state, token and launch arguments. Foundation and
# Security only, so like the lists this needs no framework path to run.
smoke-driven: generate
	xcodebuild -scheme LockSmoke -configuration Debug -derivedDataPath $(DERIVED_DATA) -destination 'platform=macOS' build
	./$(DERIVED_DATA)/Build/Products/Debug/LockSmoke

# Which views take the first click on a window that isn't key. Links Galactic
# for its web views, so like the keystrokes it needs the framework path.
smoke-mouse: generate
	xcodebuild -scheme MouseSmoke -configuration Debug -derivedDataPath $(DERIVED_DATA) -destination 'platform=macOS' build
	DYLD_FRAMEWORK_PATH="$(DERIVED_DATA)/Build/Products/Debug/PackageFrameworks" \
	  ./$(DERIVED_DATA)/Build/Products/Debug/MouseSmoke

# The pre-commit gate: everything that can fail without launching the app.
#
# The keystroke *matcher* is still not checked here, and must not be: both
# halves of it — the Swift one and its JavaScript twin — live in Galactic and
# are asserted against a single fixture in a single process by `swift test`
# there. What `smoke` checks is this app's own ⌘/ catalog and the availability
# gates it restates from MainMenu, which nothing outside this repo can see.
check: build smoke

clean:
	xcodebuild -scheme GalaxyApp -derivedDataPath $(DERIVED_DATA) clean
	rm -rf $(DERIVED_DATA)
