.PHONY: build install clean test test-serial test-all lint format check check-all dev deps sandbox e2e

PREFIX ?= $(HOME)/.claude/galaxy
BINDIR ?= $(PREFIX)/bin
LOCAL_BINDIR ?= $(HOME)/.local/bin
BUILDDIR ?= build
# The largest suite, and mostly waiting on the processes its specs start.
SPEC_SPLIT_N ?= 8

include ../build.mk

# Dependencies
deps: lib/.shards-installed

lib/.shards-installed: shard.yml
	shards install
	@touch lib/.shards-installed

# Development
test: format
	../spec-split $(SPEC_SPLIT_N)

test-serial: format
	crystal spec

# End-to-end accrual checks against a throwaway database.
# Requires a current $(BUILDDIR)/galaxy-ledger — run `make dev` first.
sandbox:
	./script/sandbox/accrual-scenarios.sh
	./script/sandbox/resume-scenarios.sh
	./script/sandbox/fork-scenarios.sh

# Turn tracking against a live Claude Code session, so on neither `check` nor
# `check-all`. LEDGER=build/galaxy-ledger tests a dev build; CWD=DIR starts the
# session outside the repo root. See script/e2e/README.md.
e2e:
	python3 script/e2e/turn-tracking.py $(if $(LEDGER),--ledger $(LEDGER)) $(if $(CWD),--cwd $(CWD))

test-all:
	crystal spec

lint:
	crystal tool format --check src spec

format:
	crystal tool format src spec

# check builds dev binary first (integration specs need it)
check: dev test lint

# Everything, including the sandbox scenarios.
check-all: check sandbox

dev: deps format
	@mkdir -p $(BUILDDIR)
	crystal build -o $(BUILDDIR)/galaxy-ledger src/galaxy_ledger.cr

# Release
build: deps
	$(call universal_build,galaxy-ledger,src/galaxy_ledger.cr)

INSTALL_GUARD_FLAGS = --writes-home

install:
	@$(INSTALL_GUARD)
	$(MAKE) check build
	install -d $(BINDIR)
	install -m 755 $(BUILDDIR)/galaxy-ledger $(BINDIR)/galaxy-ledger
	@# Symlink to local bin for PATH access
	@mkdir -p $(LOCAL_BINDIR)
	@ln -sf $(BINDIR)/galaxy-ledger $(LOCAL_BINDIR)/galaxy-ledger
	@# Install hooks + skills
	$(BINDIR)/galaxy-ledger install

clean:
	rm -rf $(BUILDDIR) lib .shards releases
