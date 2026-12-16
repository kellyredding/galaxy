# ReleaseKit's three targets, under the same names in every app (README.md,
# "In every app"), and the line that ends each of the app's gates. The app's
# Makefile includes it, wherever it likes, and sets what its installer test
# expects and what its forwarder test runs:
#
#   include vendor/ReleaseKit/releasekit.mk
#   RK_INSTALL_TEST_ARGS = --expect .example-tool/bin/example-tool --version-cmd .local/bin/example-tool
#   RK_FORWARDER_TEST_ARGS = --app "Example Tool" .build/release/example-tool
#
# A gate its release runs ends with RK_GATE_PASSED, naming what it ran, so a
# release of the commit it passed on trusts it ("A gate's record"):
#
#   check: lint specs
#   	@$(RK_GATE_PASSED) lint specs
#
# Including it leaves the app's default goal its own, at the top of the
# Makefile too. Written for macOS's make 3.81.

RK_MK_DIR := $(patsubst %/,%,$(dir $(lastword $(MAKEFILE_LIST))))
RK_MK_DEFAULT_GOAL := $(.DEFAULT_GOAL)

.PHONY: releasekit-check install-test forwarder-test

releasekit-check:
	$(RK_MK_DIR)/bin/check

install-test:
	$(RK_MK_DIR)/bin/install-test $(RK_INSTALL_TEST_ARGS)

forwarder-test:
	$(RK_MK_DIR)/test/forwarder $(RK_FORWARDER_TEST_ARGS)

# The tree as the first make here found it, read once, as it reads this file:
# its commit when clean. Exported, so the makes a gate starts in this folder
# inherit it rather than read it again; a make in another folder reads its own.
ifneq ($(RK_GATE_ROOT),$(CURDIR))
RK_GATE_ROOT := $(CURDIR)
RK_GATE_START := $(shell $(RK_MK_DIR)/scripts/gate-record --start 2>/dev/null)
export RK_GATE_ROOT RK_GATE_START
endif
# A gate target's last line: records the target, and the targets it names
# after it, as passed on that commit.
RK_GATE_PASSED = $(RK_MK_DIR)/scripts/gate-record --passed $@

.DEFAULT_GOAL := $(RK_MK_DEFAULT_GOAL)
