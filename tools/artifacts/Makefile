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
test: format
	../spec-split $(SPEC_SPLIT_N)

test-serial: format
	crystal spec

lint:
	crystal tool format --check src spec

format:
	crystal tool format src spec

# check builds dev binary first (integration specs need it)
check: dev test lint

dev: deps format
	@mkdir -p $(BUILDDIR)
	crystal build -o $(BUILDDIR)/galaxy-artifacts src/galaxy_artifacts.cr

# Release
build: deps
	$(call universal_build,galaxy-artifacts,src/galaxy_artifacts.cr)

INSTALL_GUARD_FLAGS = --writes-home

install:
	@$(INSTALL_GUARD)
	$(MAKE) check build
	install -d $(BINDIR)
	install -m 755 $(BUILDDIR)/galaxy-artifacts $(BINDIR)/galaxy-artifacts
	@# Symlink to local bin for PATH access
	@mkdir -p $(LOCAL_BINDIR)
	@ln -sf $(BINDIR)/galaxy-artifacts $(LOCAL_BINDIR)/galaxy-artifacts
	@# Install skill
	$(BINDIR)/galaxy-artifacts install

clean:
	rm -rf $(BUILDDIR) lib .shards releases
