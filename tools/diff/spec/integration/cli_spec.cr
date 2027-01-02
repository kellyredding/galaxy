require "../spec_helper"
require "json"

describe "CLI (galaxy-diff)", tags: "integration" do
  it "prints help when run with no args" do
    result = run_binary([] of String)
    result[:status].should eq(0)
    result[:output].should contain("galaxy-diff")
    result[:output].should contain("capture")
  end

  it "prints help with --help" do
    run_here(["--help"]).should contain("USAGE")
  end

  it "prints version with version subcommand" do
    result = run_binary(["version"])
    result[:status].should eq(0)
    result[:output].should contain(
      "galaxy-diff #{GalaxyDiff::VERSION}",
    )
  end

  it "prints version with --version" do
    run_here(["--version"]).should contain(
      "galaxy-diff #{GalaxyDiff::VERSION}",
    )
  end

  it "shows capture help with capture --help" do
    output = run_here(["capture", "--help"])
    output.should contain("capture")
    output.should contain("--from")
    output.should contain("--to")
  end

  it "errors on unknown top-level command" do
    result = run_binary(["bogus"])
    result[:status].should_not eq(0)
    result[:error].should contain("Unknown command 'bogus'")
  end

  it "errors on unknown capture flag" do
    result = run_binary(["capture", "--bogus"])
    result[:status].should_not eq(0)
    result[:error].should contain("Unknown option '--bogus'")
  end

  it "captures a working-tree diff as valid JSON" do
    with_temp_repo do |repo|
      File.write(File.join(repo, "app.rb"), "v2\n")

      result = run_binary(["capture"], chdir: repo)
      result[:status].should eq(0)

      # Must be a single JSON object on stdout.
      doc = GalaxyDiff::GdiffDocument.from_json(
        result[:output],
      )
      doc.version.should eq(1)
      # "HEAD" resolves to the commit SHA so the .gdiff
      # records a durable snapshot.
      doc.metadata.ref_from.should match(
        /\A[0-9a-f]{40}\z/,
      )
      doc.metadata.ref_to.should eq("working-tree")
      doc.files.size.should eq(1)
      doc.files[0].path.should eq("app.rb")
      doc.files[0].before.should eq("one\ntwo\n")
      doc.files[0].after.should eq("v2\n")
    end
  end

  # Run from elsewhere, so only --repo leads to this repository and its origin.
  it "captures via --repo, keeping a bad ref as given with no changes" do
    with_temp_repo(origin: "git@github.com:spec/elsewhere.git") do |repo|
      result = run_binary(
        ["capture", "--repo", repo, "--from", "NONEXISTENT_REF"],
      )
      # git writes its error to stderr; we still emit
      # valid (empty-files) JSON to stdout and exit 0.
      result[:status].should eq(0)
      doc = GalaxyDiff::GdiffDocument.from_json(
        result[:output],
      )
      doc.metadata.repo.should eq("spec/elsewhere")
      doc.metadata.ref_from.should eq("NONEXISTENT_REF")
      doc.files.should be_empty
      doc.metadata.summary.should eq(
        "0 files changed, 0 insertions, 0 deletions",
      )
    end
  end
end
