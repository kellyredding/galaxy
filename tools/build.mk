# Shared by every tool's Makefile: `include ../build.mk`.

# Crystal's shared default cache holds one spec binary for every checkout, so
# two checkouts' specs at once can run, or delete, each other's. One per tool
# per checkout; a cache set from outside still wins.
export CRYSTAL_CACHE_DIR ?= $(CURDIR)/build/crystal-cache

# ReleaseKit's test marker: the specs point GALAXY_DIR at a sandbox but keep
# HOME, so an install.sh a spec reaches refuses rather than install into it.
export RK_SANDBOX = 1

RK_INSTALL_GUARD := $(abspath $(dir $(lastword $(MAKEFILE_LIST)))../vendor/ReleaseKit/scripts/install-guard)

# ReleaseKit's guard on an agent's developer install: the first line of every
# tool's `install` recipe, with the build after it in the same recipe, so an
# agent aimed at the live install is refused before anything builds. A tool
# whose install also runs its binary's own install sets
# INSTALL_GUARD_FLAGS = --writes-home.
INSTALL_GUARD = "$(RK_INSTALL_GUARD)" --live '~/.claude/galaxy' $(INSTALL_GUARD_FLAGS) \
  "$(notdir $(CURDIR))" "$(BINDIR)" "$(LOCAL_BINDIR)"

# `make test` runs the specs as this many processes side by side (ReleaseKit's
# bin/spec-split), building the dev binary they run beside them; `make
# test-serial` is the one-process run, for a single file or a debugger. A tool
# sets its own before including this file.
SPEC_PROCESSES ?= 4

# One target at a time, in the order written: `check build` writes over the dev
# binary the specs run, and ledger's `check-all` runs it once they're done.
.NOTPARALLEL:

# The linker takes each binary's minimum macOS from this. Unset, it is the
# building Mac's own version, and older Macs refuse to start the tool.
# bin/package sets it from RK_MIN_MACOS for every build it runs, and that wins.
export MACOSX_DEPLOYMENT_TARGET ?= 15.0

# A release binary for Apple Silicon and Intel in one file. Crystal only
# compiles the Intel object and prints the link command, so that command is
# rerun with `-arch x86_64` added; Crystal's bundled static libraries hold both.
#
#   $(call universal_build,<binary name>,<entry file>)
#
# The two compiles run side by side, each with a cache of its own in the tool's
# build folder: not under CRYSTAL_CACHE_DIR, which every tool may share and
# where a compile deletes all but the ten newest folders.
#
# The last build's files go first: crystal can pass and write nothing
# (--no-codegen), and lipo would then join that build's two slices.
UNIVERSAL_CACHE_DIR = $(CURDIR)/build/crystal-cache-release
define universal_build
	@mkdir -p $(BUILDDIR)
	@dir="$(BUILDDIR)"; name="$(1)"; \
	rm -f "$${dir:?}/$${name:?}" "$${dir:?}/$${name:?}-arm64" \
	  "$${dir:?}/$${name:?}-x86_64" "$${dir:?}/$${name:?}-link-x86_64.sh"
	CRYSTAL_CACHE_DIR=$(UNIVERSAL_CACHE_DIR)-arm64 \
	  crystal build --release --no-debug -o $(BUILDDIR)/$(1)-arm64 $(2) & arm64=$$!; \
	status=0; \
	CRYSTAL_CACHE_DIR=$(UNIVERSAL_CACHE_DIR)-x86_64 \
	  crystal build --release --no-debug --cross-compile \
	  --target x86_64-apple-macosx$(MACOSX_DEPLOYMENT_TARGET) \
	  -o $(BUILDDIR)/$(1)-x86_64 $(2) > $(BUILDDIR)/$(1)-link-x86_64.sh || status=$$?; \
	wait $$arm64 || status=1; \
	exit $$status
	sh -c "$$(sed 's/^cc /cc -arch x86_64 /' $(BUILDDIR)/$(1)-link-x86_64.sh)"
	lipo -create -output $(BUILDDIR)/$(1) $(BUILDDIR)/$(1)-arm64 $(BUILDDIR)/$(1)-x86_64
endef
