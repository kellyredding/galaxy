require "json"
require "socket"
require "file_utils"
require "./galaxy_files/*"

module GalaxyFiles
  VERSION = {{ `shards version "#{__DIR__}/.."`.chomp.stringify }}

  CLAUDE_CONFIG_DIR = Path.new(ENV.fetch("GALAXY_CLAUDE_CONFIG_DIR", (Path.home / ".claude").to_s))
  GALAXY_DIR        = Path.new(ENV.fetch("GALAXY_DIR", (CLAUDE_CONFIG_DIR / "galaxy").to_s))
  SKILLS_DIR        = GALAXY_DIR / "files" / "skills"
  CLAUDE_SKILLS_DIR = CLAUDE_CONFIG_DIR / "skills"
  LEDGER_BIN        = Path.new(ENV.fetch("GALAXY_LEDGER_BIN", (GALAXY_DIR / "bin" / "galaxy-ledger").to_s))
  SOCKET_PATH       = Path.new(ENV.fetch("GALAXY_SOCKET_PATH", (GALAXY_DIR / "galaxy.sock").to_s))
end

unless ENV.has_key?("GALAXY_FILES_SKIP_CLI")
  # Crystal makes an inherited stdin pipe non-blocking, and the flag is shared:
  # a shell `while read` loop calling this would then fail its next read.
  IO::FileDescriptor.set_blocking(STDIN.fd, true)
  GalaxyFiles::CLI.run(ARGV)
end
