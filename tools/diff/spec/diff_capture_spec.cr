require "./spec_helper"

SHA40_RE = /\A[0-9a-f]{40}\z/

# git as a capture runs it. For a folder named in `origins`, every answer is made
# up from that address, with no repository and no program; for any other, git
# runs and what its diff said is kept.
module SpecGit
  class_getter origins = {} of String => String
  class_getter diffs = {} of String => String
end

module GalaxyDiff::DiffCapture
  private def run_git_with_status(
    dir : String, args : Array(String), silent : Bool = false,
  ) : {String, Process::Status}
    if url = SpecGit.origins[dir]?
      asked = args == ["remote", "get-url", "origin"]
      return {asked ? "#{url}\n" : "", Process::Status.new(asked ? 0 : 1 << 8)}
    end

    output, status = previous_def
    SpecGit.diffs[dir] = output if args.first == "diff"
    {output, status}
  end
end

# The `metadata.repo` of a capture whose `origin` is at this address.
private def repo_read_from(url : String) : String
  dir = "/nonexistent/galaxy-diff-remote-#{Random::Secure.hex(6)}"
  SpecGit.origins[dir] = url
  GalaxyDiff::DiffCapture.capture(from_ref: "HEAD", to_ref: nil, repo_path: dir).metadata.repo
end

private def entry(doc : GalaxyDiff::GdiffDocument, path : String) : GalaxyDiff::GdiffFile
  doc.files.find { |f| f.path == path }.not_nil!
end

describe GalaxyDiff::DiffCapture do
  # One working tree holds every kind of change, so the facts about each share a
  # capture.
  it "captures what a working tree changed, tracked or not, within the paths given" do
    with_temp_repo(origin: "git@github.com:kellyredding/galaxy.git") do |repo|
      SpecRepo.commit(repo, {
        "app.rb"       => "one\ntwo\n",
        "gone.rb"      => "one\ntwo\n",
        "same.rb"      => "unchanged\n",
        "img.png"      => binary_content(128),
        "latin1.txt"   => "cafe\n",
        "late_nul.txt" => "short\n",
        "keep/a.txt"   => "one\n",
        "skip/b.txt"   => "two\n",
      })
      {
        "app.rb"     => "one\ntwo\nthree\n",
        "img.png"    => binary_content,
        "keep/a.txt" => "one changed\n",
        "skip/b.txt" => "two changed\n",
        # latin-1 é
        "latin1.txt"   => String.new(Bytes[0x63, 0x61, 0x66, 0xE9, 0x0A]),
        "late_nul.txt" => late_nul_content,
        # Untracked, all of these.
        "fresh.rb"      => "line one\nline two\n",
        ".gitignore"    => "*.log\n",
        "noisy.log"     => "ignored\n",
        "new.png"       => binary_content,
        "odd.dat"       => invalid_utf8_content,
        "elsewhere.txt" => "new\n",
        "keep/new.txt"  => "new\n",
      }.each { |path, content| File.write(File.join(repo, path), content) }
      File.delete(File.join(repo, "gone.rb"))

      doc = GalaxyDiff::DiffCapture.capture(
        from_ref: "main", to_ref: nil, repo_path: repo,
      )

      doc.version.should eq(1)
      # A branch name resolves to its tip commit's SHA
      # (durable snapshot over the mutable ref).
      doc.metadata.ref_from.should match(SHA40_RE)
      doc.metadata.ref_to.should eq("working-tree")
      doc.metadata.repo.should eq("kellyredding/galaxy")
      # Neither the unchanged file nor the ignored one is here.
      doc.files.map(&.path).sort.should eq([
        ".gitignore", "app.rb", "elsewhere.txt", "fresh.rb", "gone.rb", "img.png", "keep/a.txt",
        "keep/new.txt", "late_nul.txt", "latin1.txt", "new.png", "odd.dat", "skip/b.txt",
      ])

      modified = entry(doc, "app.rb")
      modified.status.should eq("modified")
      modified.language.should eq("ruby")
      modified.before.should eq("one\ntwo\n")
      modified.after.should eq("one\ntwo\nthree\n")
      modified.hunks.size.should eq(1)
      # A text file is neither flagged nor sized.
      modified.binary.should be_false
      modified.before_bytes.should be_nil

      deleted = entry(doc, "gone.rb")
      deleted.status.should eq("deleted")
      deleted.after.should be_nil
      deleted.before.should eq("one\ntwo\n")

      # `git diff` would miss an untracked file, so the
      # capture synthesizes an added entry for it.
      untracked = entry(doc, "fresh.rb")
      untracked.status.should eq("added")
      untracked.before.should be_nil
      untracked.after.should eq("line one\nline two\n")
      untracked.language.should eq("ruby")
      untracked.hunks.size.should eq(1)
      untracked.hunks[0].lines.size.should eq(2)
      untracked.hunks[0].lines.all?(&.type.add?).should be_true

      # Every other spec here reads the parsed document, and a round-trip cannot
      # see that the serialized form is unreadable. These two read the bytes.
      doc.to_json.valid_encoding?.should be_true
      doc.to_json.includes?("\\u0000").should be_false

      # git calls only the image binary: the rest reach only the encoding and
      # NUL checks of the capture itself.
      SpecGit.diffs[repo].lines.select(&.starts_with?("Binary files"))
        .should eq(["Binary files a/img.png and b/img.png differ"])

      image = entry(doc, "img.png")
      image.binary.should be_true
      image.status.should eq("modified")
      image.before_bytes.should eq(128)
      image.after_bytes.should eq(256)

      # The default invocation's hole. Bytes used to land in
      # `after` AND, split on 0x0A, in every synthesized line.
      new_image = entry(doc, "new.png")
      new_image.binary.should be_true
      # nil rather than "": the reader renders "" as a blank card.
      new_image.before.should be_nil
      new_image.after.should be_nil
      new_image.hunks.should be_empty
      new_image.after_bytes.should eq(256)

      # High bytes and no NUL: only the encoding guard can catch it.
      high_bytes = entry(doc, "odd.dat")
      high_bytes.binary.should be_true
      high_bytes.after.should be_nil

      invalid = entry(doc, "latin1.txt")
      invalid.binary.should be_true
      invalid.after.should be_nil
      invalid.hunks.should be_empty

      # `valid_encoding?` accepts NUL — it is a legal codepoint
      # — and git only sniffs the first 8000 bytes, so this is
      # text to git and valid to Crystal.
      entry(doc, "late_nul.txt").binary.should be_true

      narrowed = GalaxyDiff::DiffCapture.capture(
        from_ref: "main", to_ref: nil, repo_path: repo,
        pathspecs: ["keep"],
      )
      narrowed.files.map(&.path).sort.should eq(["keep/a.txt", "keep/new.txt"])
    end
  end

  it "captures what is staged, keeping 'staged' as its ref" do
    with_temp_repo do |repo|
      SpecRepo.commit(repo, {
        "app.rb"   => "one\ntwo\n",
        "old.rb"   => "alpha\nbeta\n",
        "gone.png" => binary_content(high: 0xC0),
      })
      SpecRepo.stage(repo, {
        "app.rb"   => "v2\n",
        "moved.rb" => "alpha\nbeta\n",
        "new.rb"   => "new file\n",
        "img.png"  => binary_content,
      })
      # Not staged, so no part of the capture.
      File.write(File.join(repo, "app.rb"), "unstaged\n")

      doc = GalaxyDiff::DiffCapture.capture(
        from_ref: "HEAD", to_ref: "staged",
        repo_path: repo,
      )

      # "staged" isn't resolvable to a single commit;
      # falls back to the input string. The reader's
      # SHA-shape check will correctly suppress the
      # remote-link affordance for this capture.
      doc.metadata.ref_to.should eq("staged")
      doc.files.map(&.path).sort.should eq(["app.rb", "gone.png", "img.png", "moved.rb", "new.rb"])
      doc.to_json.valid_encoding?.should be_true

      entry(doc, "app.rb").after.should eq("v2\n")

      added = entry(doc, "new.rb")
      added.status.should eq("added")
      added.before.should be_nil
      added.after.should eq("new file\n")

      renamed = entry(doc, "moved.rb")
      renamed.status.should eq("renamed")
      renamed.old_path.should eq("old.rb")
      # Before content reads from old_path at HEAD.
      renamed.before.should eq("alpha\nbeta\n")

      # Both images have to be binary to git itself, or they reach only the
      # encoding guard.
      SpecGit.diffs[repo].lines.select(&.starts_with?("Binary files")).should eq([
        "Binary files a/gone.png and /dev/null differ",
        "Binary files /dev/null and b/img.png differ",
      ])

      added_image = entry(doc, "img.png")
      added_image.binary.should be_true
      added_image.status.should eq("added")
      added_image.after.should be_nil
      added_image.before.should be_nil
      added_image.hunks.should be_empty
      added_image.before_bytes.should eq(0)
      added_image.after_bytes.should eq(256)

      deleted_image = entry(doc, "gone.png")
      deleted_image.binary.should be_true
      deleted_image.status.should eq("deleted")
      deleted_image.before.should be_nil
      deleted_image.before_bytes.should eq(256)
      deleted_image.after_bytes.should eq(0)
    end
  end

  it "captures between two commits, resolving both refs to SHAs, with a summary of line counts" do
    with_temp_repo do |repo|
      SpecRepo.commit(repo, {"app.rb" => "one\nTWO\nthree\n"})
      # Neither a later edit nor an untracked file belongs to two commits.
      File.write(File.join(repo, "app.rb"), "later\n")
      File.write(File.join(repo, "fresh.rb"), "x\n")

      doc = GalaxyDiff::DiffCapture.capture(
        from_ref: "HEAD~1", to_ref: "HEAD",
        repo_path: repo,
      )

      doc.metadata.ref_from.should match(SHA40_RE)
      doc.metadata.ref_to.should match(SHA40_RE)
      # Distinct commits → distinct SHAs.
      doc.metadata.ref_from.should_not eq(
        doc.metadata.ref_to,
      )
      doc.metadata.repo.should eq("")
      doc.metadata.summary.should eq(
        "1 file changed, 2 insertions, 1 deletion",
      )
      doc.files.map(&.path).should eq(["app.rb"])
      doc.files[0].before.should eq("one\ntwo\n")
      doc.files[0].after.should eq("one\nTWO\nthree\n")
    end
  end

  describe "repo origin parsing" do
    it "parses an SSH GitHub remote into owner/repo" do
      repo_read_from("git@github.com:kellyredding/galaxy.git").should eq("kellyredding/galaxy")
    end

    it "parses an HTTPS GitHub remote into owner/repo" do
      repo_read_from("https://github.com/kellyredding/galaxy.git").should eq("kellyredding/galaxy")
    end

    it "handles HTTPS GitHub remotes without a .git suffix" do
      repo_read_from("https://github.com/kellyredding/galaxy").should eq("kellyredding/galaxy")
    end

    it "returns '' when origin is a non-GitHub remote" do
      repo_read_from("git@gitlab.com:kellyredding/galaxy.git").should eq("")
    end
  end
end
