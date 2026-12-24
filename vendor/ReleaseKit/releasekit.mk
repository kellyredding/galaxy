# ReleaseKit's four targets, under the same names in every app (README.md,
# "In every app"), the check a build target that needs Xcode's components
# depends on (releasekit-xcode-components), the line that ends each of the
# app's gates, and the target the cores ask before they run one
# (releasekit-gate-why). The app's
# Makefile includes it, wherever it likes, and sets what its installer test
# expects, what its forwarder test runs, and what its full check runs:
#
#   include vendor/ReleaseKit/releasekit.mk
#   RK_INSTALL_TEST_ARGS = --expect .example-tool/bin/example-tool --version-cmd .local/bin/example-tool
#   RK_FORWARDER_TEST_ARGS = --app "Example Tool" .build/release/example-tool
#   RK_FULL_CHECK_UNIT = check
#   RK_FULL_CHECK_APP = app-check
#   RK_FULL_CHECK_INSTALL = install-test
#
# A gate its release runs ends with RK_GATE_PASSED, naming what it ran, so a
# release of the same clean tree it passed on trusts it ("A gate's record"):
#
#   check: lint specs
#   	@$(RK_GATE_PASSED) lint specs
#
# and the app names, once, every variable its gates read that the environment
# could set to change what they run, so a run with one of them set there
# records nothing, and bin/release and bin/package refuse to run then:
#
#   RK_GATE_VARIABLES = TOOLS SPEC_FILTER
#
# and any gate, or target a gate covers, that reads more than the tree (the
# commit, its history or tags), so its record is trusted only on the commit it
# passed on:
#
#   RK_GATE_BY_COMMIT = changelog-check
#
# Each xcodebuild or swift build starts behind RK_CLEAN_ENV, right in front of
# the tool and after GH_GIT, since a build saves the environment it is given,
# credentials included ("What a build is given"):
#
#   build:
#   	$(GH_GIT) $(RK_CLEAN_ENV) swift build -c release
#
# Including it leaves the app's default goal its own, at the top of the
# Makefile too. Written for macOS's make 3.81.

RK_MK_DIR := $(patsubst %/,%,$(dir $(lastword $(MAKEFILE_LIST))))
RK_MK_DEFAULT_GOAL := $(.DEFAULT_GOAL)
# := so a variable of the same name in the environment never replaces it.
RK_CLEAN_ENV := $(RK_MK_DIR)/bin/clean-env

.PHONY: releasekit-check install-test forwarder-test full-check

releasekit-check:
	$(RK_MK_DIR)/bin/check

install-test:
	$(RK_MK_DIR)/bin/install-test $(RK_INSTALL_TEST_ARGS)

forwarder-test:
	$(RK_MK_DIR)/test/forwarder $(RK_FORWARDER_TEST_ARGS)

# Every check the app names: its unit and app checks side by side, then its
# install test once they all passed, then a line for each, inside the keychain
# guard. Each runs as its Makefile says, as from a shell: make's options to this
# make (-j's job server, -i, -k) reach none of them through MAKEFLAGS.
full-check:
	@env -u MAKEFLAGS -u MFLAGS $(RK_MK_DIR)/bin/keychain-list-guard $(RK_MK_DIR)/bin/full-check \
	  --unit "$(RK_FULL_CHECK_UNIT)" --app "$(RK_FULL_CHECK_APP)" --install "$(RK_FULL_CHECK_INSTALL)"

# Whether this machine's Xcode has the components the app's build needs, as
# its bin/package names them (RK_XCODE_COMPONENTS), refused in bin/package's
# preflight words: a build target that needs them depends on it,
#
#   build: releasekit-xcode-components
#
# and a pass stamped for this Xcode isn't asked again, so a build pays for
# xcodebuild's start-up once an Xcode.
.PHONY: releasekit-xcode-components
releasekit-xcode-components:
	@$(RK_MK_DIR)/../../bin/package --xcode-components

# The tree as the first make here found it, read once, as it reads this file:
# its commit and the tree's id when clean ("COMMIT TREE"). Exported, so the
# makes a gate starts in this folder inherit it rather than read it again; a
# make in another folder reads its own.
RK_MK_GATE_FIRST :=
ifneq ($(RK_GATE_ROOT),$(CURDIR))
RK_GATE_ROOT := $(CURDIR)
RK_GATE_START := $(shell $(RK_MK_DIR)/scripts/gate-record --start 2>/dev/null)
export RK_GATE_ROOT RK_GATE_START
RK_MK_GATE_FIRST := yes
endif
ifeq ($(MAKELEVEL),0)
RK_MK_GATE_FIRST := yes
endif
# Which of RK_GATE_VARIABLES came from the first make's environment, where
# $(origin) says so ("environment", or "environment override" under -e), and
# not from the Makefile (?= loses to the environment; = and override win).
# Recursive, so it is read when a recipe runs, the whole Makefile read, and
# exported, so a make a gate starts here hands on that first make's view
# rather than take a default the Makefile exported as set from outside.
ifeq ($(RK_MK_GATE_FIRST),yes)
RK_GATE_ENVIRONMENT = $(strip $(foreach rk_mk_var,$(RK_GATE_VARIABLES),$(if $(filter environment%,$(origin $(rk_mk_var))),$(rk_mk_var))))
endif
export RK_GATE_ENVIRONMENT
# A gate target's last line: records the target, and the targets it names
# after it, as passed on that clean tree, trusted by commit when one of them
# is in RK_GATE_BY_COMMIT, which is exported for it.
RK_GATE_PASSED = $(RK_MK_DIR)/scripts/gate-record --passed $@
export RK_GATE_BY_COMMIT
# Whether a record bin/package would trust says TARGET passed on this clean
# tree, by its status alone, so a recipe skips work a record covers:
#   @$(RK_GATE_HAS) specs || $(RK_CLEAN_ENV) swift test
RK_GATE_HAS = $(RK_MK_DIR)/scripts/gate-record --has

# Why a gate run here and now wouldn't run as the Makefile says, and what to
# change, or nothing: bin/release and bin/package run it before every package
# or release, a trusted record or not, into RK_GATE_WHY, and refuse on
# anything it says.
.PHONY: releasekit-gate-why
releasekit-gate-why:
	@$(RK_MK_DIR)/scripts/gate-record --why >"$${RK_GATE_WHY:-/dev/stdout}"

.DEFAULT_GOAL := $(RK_MK_DEFAULT_GOAL)
