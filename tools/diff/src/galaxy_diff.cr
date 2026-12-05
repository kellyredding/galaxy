require "./galaxy_diff/*"

module GalaxyDiff
  VERSION = {{ `shards version "#{__DIR__}/.."`.chomp.stringify }}

  CLAUDE_CONFIG_DIR = Path.new(ENV.fetch("GALAXY_CLAUDE_CONFIG_DIR", (Path.home / ".claude").to_s))
  GALAXY_DIR        = Path.new(ENV.fetch("GALAXY_DIR", (CLAUDE_CONFIG_DIR / "galaxy").to_s))
  SKILLS_DIR        = GALAXY_DIR / "diff" / "skills"
  CLAUDE_SKILLS_DIR = CLAUDE_CONFIG_DIR / "skills"
end

unless ENV.has_key?("GALAXY_DIFF_SKIP_CLI")
  # Crystal makes an inherited stdin pipe non-blocking, and the flag is shared:
  # a shell `while read` loop calling this would then fail its next read.
  IO::FileDescriptor.set_blocking(STDIN.fd, true)
  GalaxyDiff::CLI.run(ARGV)
end
