# ReleaseKit's three targets, under the same names in every app (README.md,
# "In every app"). The app's Makefile includes it, wherever it likes, and sets
# what its installer test expects and what its forwarder test runs:
#
#   include vendor/ReleaseKit/releasekit.mk
#   RK_INSTALL_TEST_ARGS = --expect .example-tool/bin/example-tool --version-cmd .local/bin/example-tool
#   RK_FORWARDER_TEST_ARGS = --app "Example Tool" .build/release/example-tool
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

.DEFAULT_GOAL := $(RK_MK_DEFAULT_GOAL)
