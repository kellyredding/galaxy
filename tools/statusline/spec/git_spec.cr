require "./spec_helper"

private REPO_TEMPLATE = (SPEC_GALAXY_DIR / "repo-template").to_s

# One commit of README.md, made once a spec process. No `-b`: the branch is
# whatever the machine's git names it.
private def repo_template : String
  return REPO_TEMPLATE if Dir.exists?(REPO_TEMPLATE)

  Dir.mkdir_p(REPO_TEMPLATE)
  Process.run("git", ["init"], chdir: REPO_TEMPLATE, output: Process::Redirect::Close, error: Process::Redirect::Close)
  # maintenance.auto: without it every `git commit` starts a second git.
  File.open(Path[REPO_TEMPLATE] / ".git" / "config", "a") do |config|
    config << "[user]\n\temail = test@test.com\n\tname = Test\n"
    config << "[maintenance]\n\tauto = false\n"
  end
  File.write(Path[REPO_TEMPLATE] / "README.md", "# Test")
  Process.run("git", ["add", "README.md"], chdir: REPO_TEMPLATE, output: Process::Redirect::Close, error: Process::Redirect::Close)
  Process.run("git", ["commit", "-m", "Initial commit"], chdir: REPO_TEMPLATE, output: Process::Redirect::Close, error: Process::Redirect::Close)
  REPO_TEMPLATE
end

private def create_temp_git_repo : String
  temp_dir = File.tempname("git-test", nil)
  FileUtils.cp_r(repo_template, temp_dir)
  temp_dir
end

private def cleanup_temp_dir(dir : String)
  FileUtils.rm_rf(dir) if Dir.exists?(dir)
end

describe GalaxyStatusline::Git do
  # One example for all a clean repository shows: each read of one starts five
  # gits, and the parallel runner may give each example a process of its own.
  describe "a clean repository" do
    # The statusline renders on every turn in the repo an agent is committing
    # in, so a read that takes index.lock fails the agent's write.
    it "is read on its branch with nothing dirty or staged, and its index is never rewritten" do
      dir = create_temp_git_repo
      begin
        # An ignored file, whose .gitignore ignores itself to spare a commit,
        # and a tracked file whose stat changed.
        File.write(Path[dir] / ".gitignore", "ignored.txt\n.gitignore\n")
        File.write(Path[dir] / "ignored.txt", "should be ignored")
        File.touch(Path[dir] / "README.md", Time.utc + 5.seconds)
        index = Path[dir] / ".git" / "index"
        before = File.read(index)

        git = GalaxyStatusline::Git.new(dir)
        git.in_git_repo?.should eq(true)
        # Default branch could be main or master depending on git config
        ["main", "master"].should contain(git.branch)
        {"dirty", git.dirty}.should eq({"dirty", false})
        {"staged", git.staged}.should eq({"staged", false})
        File.read(index).should eq(before)
      ensure
        cleanup_temp_dir(dir)
      end
    end
  end

  describe "#in_git_repo?" do
    it "returns false for a non-git directory" do
      temp_dir = File.tempname("non-git", nil)
      Dir.mkdir(temp_dir)

      begin
        git = GalaxyStatusline::Git.new(temp_dir)
        git.in_git_repo?.should eq(false)
      ensure
        cleanup_temp_dir(temp_dir)
      end
    end

    it "returns false for nil directory" do
      git = GalaxyStatusline::Git.new(nil)
      git.in_git_repo?.should eq(false)
    end
  end

  describe "#dirty" do
    it "returns true for untracked directories" do
      dir = create_temp_git_repo
      begin
        # Create an untracked directory with a file
        untracked_dir = Path[dir] / "new_directory"
        Dir.mkdir(untracked_dir)
        File.write(untracked_dir / "file.txt", "content")

        git = GalaxyStatusline::Git.new(dir)
        git.dirty.should eq(true)
      ensure
        cleanup_temp_dir(dir)
      end
    end
  end

  describe "#staged" do
    it "reads a newly staged file, with nothing else changed, as staged only" do
      dir = create_temp_git_repo
      begin
        # Create and stage a new file
        File.write(Path[dir] / "staged.txt", "staged content")
        Process.run("git", ["add", "staged.txt"], chdir: dir, output: Process::Redirect::Close, error: Process::Redirect::Close)

        git = GalaxyStatusline::Git.new(dir)
        git.staged.should eq(true)
        git.dirty.should eq(false)
      ensure
        cleanup_temp_dir(dir)
      end
    end

    it "reads a staged file edited again as both staged and dirty" do
      dir = create_temp_git_repo
      begin
        File.write(Path[dir] / "README.md", "# Staged")
        Process.run("git", ["add", "README.md"], chdir: dir, output: Process::Redirect::Close, error: Process::Redirect::Close)
        File.write(Path[dir] / "README.md", "# Staged, then edited")

        git = GalaxyStatusline::Git.new(dir)
        git.staged.should eq(true)
        git.dirty.should eq(true)
      ensure
        cleanup_temp_dir(dir)
      end
    end
  end

  describe ".parse_status" do
    it "reads untracked as dirty" do
      GalaxyStatusline::Git.parse_status("?? new.txt\n").should eq({true, false})
    end

    it "reads the index column as staged and the worktree column as dirty" do
      GalaxyStatusline::Git.parse_status("M  a.txt\n").should eq({false, true})
      GalaxyStatusline::Git.parse_status(" M a.txt\n").should eq({true, false})
      GalaxyStatusline::Git.parse_status("MM a.txt\n").should eq({true, true})
      GalaxyStatusline::Git.parse_status(" D gone.txt\n").should eq({true, false})
      GalaxyStatusline::Git.parse_status("R  old -> new\n").should eq({false, true})
    end

    it "reads nothing as clean" do
      GalaxyStatusline::Git.parse_status("").should eq({false, false})
    end
  end
end
