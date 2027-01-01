.PHONY: build install clean test test-serial test-all lint format check check-all dev deps sandbox e2e spec-timeline

PREFIX ?= $(HOME)/.claude/galaxy
BINDIR ?= $(PREFIX)/bin
LOCAL_BINDIR ?= $(HOME)/.local/bin
BUILDDIR ?= build
# The largest suite, and mostly waiting on the processes its specs start.
SPEC_PROCESSES ?= 8
SPEC_TIMELINE = $(BUILDDIR)/spec-timeline

include ../build.mk

# Dependencies
deps: lib/.shards-installed

lib/.shards-installed: shard.yml
	shards install
	@touch lib/.shards-installed

# Development
test: deps
	../../vendor/ReleaseKit/bin/spec-split --processes $(SPEC_PROCESSES) --beside dev --beside spec-timeline --tmpdir /tmp

test-serial: dev spec-timeline
	crystal spec

# The timeline's check runs beside this one, and two `shards install` into its
# lib/ can remove each other's files, so this build has libraries of its own.
spec-timeline: $(SPEC_TIMELINE)/lib/.shards-installed
	CRYSTAL_PATH="$(abspath $(SPEC_TIMELINE))/lib:$$(crystal env CRYSTAL_PATH)" \
	  $(MAKE) --no-print-directory -C ../timeline -o lib/.shards-installed \
	  dev BUILDDIR="$(abspath $(SPEC_TIMELINE))"

$(SPEC_TIMELINE)/lib/.shards-installed: ../timeline/shard.yml
	cd ../timeline && SHARDS_INSTALL_PATH="$(abspath $(SPEC_TIMELINE))/lib" shards install
	@touch $@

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

test-all: dev spec-timeline
	crystal spec

lint:
	crystal tool format --check src spec

format:
	crystal tool format src spec

check: lint test

# Everything, including the sandbox scenarios.
check-all: check sandbox

dev: deps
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
