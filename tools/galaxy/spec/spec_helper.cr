require "file_utils"

ENV["GALAXY_SKIP_CLI"] = "1"

# Use a temporary directory for Galaxy config during tests.
# This prevents specs from reading or writing the real
# ~/.claude/galaxy/config.json.
SPEC_GALAXY_DIR = Path.new(Dir.tempdir) /
                  "galaxy-test-#{Random.rand(100000)}"
ENV["GALAXY_DIR"] = SPEC_GALAXY_DIR.to_s

Dir.mkdir_p(SPEC_GALAXY_DIR)

# A HOME holding nothing, so no claude-persona is found under it. Never
# created, and per run, so specs run side by side never share one.
SPEC_EMPTY_HOME = SPEC_GALAXY_DIR / "empty-home"

# Fixtures are copied into the temp directory and used from there. The
# delegation specs run the real claude-persona, which migrates any persona
# whose version is older than its own and so rewrote the committed fixture.
# Set before requiring galaxy so CLAUDE_PERSONA_DIR picks it up.
SPEC_FIXTURES = SPEC_GALAXY_DIR / "fixtures"
FileUtils.cp_r((Path[__DIR__] / "fixtures").to_s, SPEC_FIXTURES.to_s)
ENV["CLAUDE_PERSONA_DIR"] = SPEC_FIXTURES.to_s

require "spec"
require "../src/galaxy"

# A sandboxed HOME and GALAXY_DIR whose bin folder holds a stand-in
# releasekit-update with the given body, or none given nil, for running the dev
# binary's `update` without ever reaching the installed helper.
def with_installed_helper(body : String?, &)
  root = Path.new(Dir.tempdir) / "galaxy-update-spec-#{Random.rand(100000)}"
  helper = root / "galaxy" / "bin" / "releasekit-update"
  Dir.mkdir_p(helper.parent)
  if body
    File.write(helper, "#!/bin/sh\n#{body}\n")
    File.chmod(helper, 0o755)
  end
  begin
    yield({
      "PATH"       => "/usr/bin:/bin",
      "HOME"       => root.to_s,
      "GALAXY_DIR" => (root / "galaxy").to_s,
    })
  ensure
    FileUtils.rm_rf(root.to_s)
  end
end

# Clean up entire test directory after all specs
Spec.after_suite do
  if Dir.exists?(SPEC_GALAXY_DIR)
    FileUtils.rm_rf(SPEC_GALAXY_DIR.to_s)
  end
end
