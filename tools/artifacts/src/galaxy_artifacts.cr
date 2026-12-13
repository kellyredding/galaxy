require "./galaxy_artifacts/*"

module GalaxyArtifacts
  VERSION = {{ `shards version "#{__DIR__}/.."`.chomp.stringify }}

  CLAUDE_CONFIG_DIR = Path.new(ENV.fetch("GALAXY_CLAUDE_CONFIG_DIR", (Path.home / ".claude").to_s))
  GALAXY_DIR        = Path.new(ENV.fetch("GALAXY_DIR", (CLAUDE_CONFIG_DIR / "galaxy").to_s))
  DATA_DIR          = GALAXY_DIR / "data"
  CONFIG_DIR        = Path.new(ENV.fetch("GALAXY_ARTIFACTS_CONFIG_DIR", (GALAXY_DIR / "artifacts").to_s))
  CONFIG_FILE       = CONFIG_DIR / "config.json"
  SKILLS_DIR        = GALAXY_DIR / "artifacts" / "skills"
  CLAUDE_SKILLS_DIR = CLAUDE_CONFIG_DIR / "skills"
  LEDGER_BIN        = Path.new(ENV.fetch("GALAXY_LEDGER_BIN", (GALAXY_DIR / "bin" / "galaxy-ledger").to_s))
  GALAXY_BIN        = Path.new(ENV.fetch("GALAXY_BIN", (GALAXY_DIR / "bin" / "galaxy").to_s))
  TIMELINE_BIN      = Path.new(
    ENV.fetch(
      "GALAXY_TIMELINE_BIN",
      (GALAXY_DIR / "bin" / "galaxy-timeline").to_s,
    ),
  )
end

unless ENV.has_key?("GALAXY_ARTIFACTS_SKIP_CLI")
  # Crystal makes an inherited stdin pipe non-blocking, and the flag is shared:
  # a shell `while read` loop calling this would then fail its next read.
  IO::FileDescriptor.set_blocking(STDIN.fd, true)
  GalaxyArtifacts::CLI.run(ARGV)
end
