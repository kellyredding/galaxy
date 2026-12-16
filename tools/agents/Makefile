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

test: format
	../spec-split $(SPEC_SPLIT_N)

test-serial: format
	crystal spec

lint:
	crystal tool format --check src spec

format:
	crystal tool format src spec

check: dev test lint

dev: deps format
	@mkdir -p $(BUILDDIR)
	crystal build -o $(BUILDDIR)/galaxy-agents \
	  src/galaxy_agents.cr

build: deps
	$(call universal_build,galaxy-agents,src/galaxy_agents.cr)

install:
	@$(INSTALL_GUARD)
	$(MAKE) check build
	install -d $(BINDIR)
	install -m 755 $(BUILDDIR)/galaxy-agents \
	  $(BINDIR)/galaxy-agents
	@mkdir -p $(LOCAL_BINDIR)
	@ln -sf $(BINDIR)/galaxy-agents \
	  $(LOCAL_BINDIR)/galaxy-agents

clean:
	rm -rf $(BUILDDIR) lib .shards releases
