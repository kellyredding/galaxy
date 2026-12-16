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
	crystal build -o $(BUILDDIR)/galaxy-statusline src/galaxy_statusline.cr

# Release
build: deps
	$(call universal_build,galaxy-statusline,src/galaxy_statusline.cr)

install:
	@$(INSTALL_GUARD)
	$(MAKE) check build
	install -d $(BINDIR)
	install -m 755 $(BUILDDIR)/galaxy-statusline $(BINDIR)/galaxy-statusline
	@# Symlink to local bin for PATH access
	@mkdir -p $(LOCAL_BINDIR)
	@ln -sf $(BINDIR)/galaxy-statusline $(LOCAL_BINDIR)/galaxy-statusline

clean:
	rm -rf $(BUILDDIR) lib .shards releases
