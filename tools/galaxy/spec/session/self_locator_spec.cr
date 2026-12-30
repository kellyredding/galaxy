require "../spec_helper"

# A process tree and a ledger, faked: pid -> {parent, command}, and what the
# ledger answers for "--pid N" and "--session S".
private def locate(tree : Hash(Int64, {Int64, String}), ledger : Hash(String, Int64), env : String? = nil, start = 100_i64)
  Galaxy::SelfLocator.candidates(
    start, env,
    ->(pid : Int64) { tree[pid]? },
    ->(flag : String, value : String) { ledger["#{flag} #{value}"]? },
  )
end

describe Galaxy::SelfLocator do
  it "finds the Claude Code process above the caller and asks the ledger for its session" do
    tree = {100_i64 => {90_i64, "/bin/bash"}, 90_i64 => {80_i64, "claude"}, 80_i64 => {1_i64, "/Applications/Galaxy.app/Contents/MacOS/Galaxy"}}
    locate(tree, {"--pid 90" => 830_i64}).should eq([830_i64])
  end

  it "skips processes that aren't Claude Code, so a reused pid of an old session can't match" do
    tree = {100_i64 => {90_i64, "/bin/bash"}, 90_i64 => {80_i64, "claude"}, 80_i64 => {1_i64, "/usr/bin/login"}}
    locate(tree, {"--pid 100" => 7_i64, "--pid 80" => 8_i64, "--pid 90" => 830_i64}).should eq([830_i64])
  end

  it "lists a nested Claude Code first, then the one above it, then the environment's session" do
    tree = {100_i64 => {95_i64, "/bin/zsh"}, 95_i64 => {90_i64, "/Users/you/.local/share/claude/versions/2.1.337"},
            90_i64 => {85_i64, "/bin/bash"}, 85_i64 => {1_i64, "claude"}}
    ledger = {"--pid 95" => 901_i64, "--pid 85" => 830_i64, "--session env-id" => 830_i64}
    locate(tree, ledger, "env-id").should eq([901_i64, 830_i64])
  end

  it "falls back to the environment's session when no Claude Code is above" do
    tree = {100_i64 => {1_i64, "/bin/bash"}}
    locate(tree, {"--session env-id" => 43_i64}, "env-id").should eq([43_i64])
  end

  it "finds nothing outside a session, and stops at the top of the tree" do
    tree = {100_i64 => {50_i64, "/bin/bash"}, 50_i64 => {1_i64, "/usr/bin/login"}}
    locate(tree, {} of String => Int64).should be_empty
  end

  it "recognises Claude Code by name or by its versioned binary" do
    Galaxy::SelfLocator.claude?("claude").should be_true
    Galaxy::SelfLocator.claude?("/opt/homebrew/bin/claude").should be_true
    Galaxy::SelfLocator.claude?("/Users/you/.local/share/claude/versions/2.1.337").should be_true
    Galaxy::SelfLocator.claude?("/Users/you/.claude/galaxy/bin/galaxy-ledger").should be_false
    Galaxy::SelfLocator.claude?("claude-persona").should be_false
  end
end
