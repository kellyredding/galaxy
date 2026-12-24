.PHONY: build install clean test test-serial lint format check dev deps

PREFIX ?= $(HOME)/.claude/galaxy
BINDIR ?= $(PREFIX)/bin
LOCAL_BINDIR ?= $(HOME)/.local/bin
BUILDDIR ?= build
# Its specs run in under a second: more processes would only add start-up.
SPEC_PROCESSES ?= 1

include ../build.mk

# Dependencies
deps: lib/.shards-installed

lib/.shards-installed: shard.yml
	shards install
	@mkdir -p lib
	@touch lib/.shards-installed

# Development
test: deps
	../../vendor/ReleaseKit/bin/spec-split --processes $(SPEC_PROCESSES) --beside dev --tmpdir /tmp

test-serial: dev
	crystal spec

lint:
	crystal tool format --check src spec

format:
	crystal tool format src spec

check: lint test

dev: deps
	@mkdir -p $(BUILDDIR)
	crystal build -o $(BUILDDIR)/galaxy-files src/galaxy_files.cr

# Release
build: deps
	$(call universal_build,galaxy-files,src/galaxy_files.cr)

INSTALL_GUARD_FLAGS = --writes-home

install:
	@$(INSTALL_GUARD)
	$(MAKE) check build
	install -d $(BINDIR)
	install -m 755 $(BUILDDIR)/galaxy-files $(BINDIR)/galaxy-files
	@# Symlink to local bin for PATH access
	@mkdir -p $(LOCAL_BINDIR)
	@ln -sf $(BINDIR)/galaxy-files $(LOCAL_BINDIR)/galaxy-files
	@# Install skill
	$(BINDIR)/galaxy-files install

clean:
	rm -rf $(BUILDDIR) lib .shards releases
