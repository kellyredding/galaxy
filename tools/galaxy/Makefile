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
	crystal build -o $(BUILDDIR)/galaxy src/galaxy.cr

# Release
build: deps
	$(call universal_build,galaxy,src/galaxy.cr)

install:
	@$(INSTALL_GUARD)
	$(MAKE) build
	install -d $(BINDIR)
	install -m 755 $(BUILDDIR)/galaxy $(BINDIR)/galaxy
	@# Symlink to local bin for PATH access
	@mkdir -p $(LOCAL_BINDIR)
	@ln -sf $(BINDIR)/galaxy $(LOCAL_BINDIR)/galaxy

clean:
	rm -rf $(BUILDDIR) lib .shards releases
