.PHONY: build install clean test test-serial lint format check dev deps

PREFIX ?= $(HOME)/.claude/galaxy
BINDIR ?= $(PREFIX)/bin
LOCAL_BINDIR ?= $(HOME)/.local/bin
BUILDDIR ?= build

include ../build.mk

# Dependencies
deps: lib/.shards-installed

lib/.shards-installed: shard.yml
	shards install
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
	crystal build -o $(BUILDDIR)/galaxy-diff src/galaxy_diff.cr

# Release
build: deps
	$(call universal_build,galaxy-diff,src/galaxy_diff.cr)

INSTALL_GUARD_FLAGS = --writes-home

install:
	@$(INSTALL_GUARD)
	$(MAKE) check build
	install -d $(BINDIR)
	install -m 755 $(BUILDDIR)/galaxy-diff $(BINDIR)/galaxy-diff
	@# Symlink to local bin for PATH access
	@mkdir -p $(LOCAL_BINDIR)
	@ln -sf $(BINDIR)/galaxy-diff $(LOCAL_BINDIR)/galaxy-diff
	@# Install skill
	$(BINDIR)/galaxy-diff install

clean:
	rm -rf $(BUILDDIR) lib .shards releases
