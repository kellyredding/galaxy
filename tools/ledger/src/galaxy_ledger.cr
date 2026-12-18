require "./galaxy_ledger/*"

module GalaxyLedger
  # Also the database and config schema version (see migrations.cr).
  VERSION = {{ `shards version "#{__DIR__}/.."`.chomp.stringify }}

  # Claude config directory (can be overridden for testing)
  # This is the base directory where Claude Code stores its configuration
  # Default: ~/.claude
  CLAUDE_CONFIG_DIR = Path.new(
    ENV.fetch(
      "GALAXY_CLAUDE_CONFIG_DIR",
      (Path.home / ".claude").to_s
    )
  )

  # Claude Code settings file (hooks are installed here)
  SETTINGS_FILE = CLAUDE_CONFIG_DIR / "settings.json"

  # Galaxy-level directories (shared between tools)
  # Can also be overridden directly for testing
  GALAXY_DIR = Path.new(
    ENV.fetch(
      "GALAXY_DIR",
      (CLAUDE_CONFIG_DIR / "galaxy").to_s
    )
  )

  # Data directory for databases (shared between tools)
  DATA_DIR = GALAXY_DIR / "data"

  # Ledger-specific directories
  CONFIG_DIR = Path.new(
    ENV.fetch(
      "GALAXY_LEDGER_CONFIG_DIR",
      (GALAXY_DIR / "ledger").to_s
    )
  )
  CONFIG_FILE = CONFIG_DIR / "config.json"

  # Skills directories
  SKILLS_DIR        = GALAXY_DIR / "ledger" / "skills"
  CLAUDE_SKILLS_DIR = CLAUDE_CONFIG_DIR / "skills"
  TIMELINE_BIN      = Path.new(
    ENV.fetch(
      "GALAXY_TIMELINE_BIN",
      (GALAXY_DIR / "bin" / "galaxy-timeline").to_s
    )
  )
  AGENTS_BIN = Path.new(
    ENV.fetch(
      "GALAXY_AGENTS_BIN",
      (GALAXY_DIR / "bin" / "galaxy-agents").to_s
    )
  )
  ARTIFACTS_BIN = Path.new(
    ENV.fetch(
      "GALAXY_ARTIFACTS_BIN",
      (GALAXY_DIR / "bin" / "galaxy-artifacts").to_s
    )
  )
  GALAXY_BIN = Path.new(
    ENV.fetch(
      "GALAXY_BIN",
      (GALAXY_DIR / "bin" / "galaxy").to_s
    )
  )
end

# Only run CLI when executed directly, not when required by specs
unless ENV.has_key?("GALAXY_LEDGER_SKIP_CLI")
  # Crystal makes an inherited stdin pipe non-blocking, and the flag is shared:
  # a shell `while read` loop calling this would then fail its next read.
  IO::FileDescriptor.set_blocking(STDIN.fd, true)
  begin
    GalaxyLedger::CLI.run(ARGV)
  rescue GalaxyLedger::Migrations::TooOldError
    exit(1)
  end
end
