require "json"
require "random/secure"

module Galaxy
  # The one-use file behind a `galaxy://new-session` link. Galaxy.app starts a
  # session from this file alone, for the link that carries its name.
  module LinkToken
    # Files older than this are cleared. The app itself sets no time limit.
    MAX_AGE = 1.hour

    # Where the app looks: in the home folder, whatever GALAXY_DIR says.
    def self.dir : Path
      Path.home / ".claude" / "galaxy" / "link-tokens"
    end

    # Writes the session to a new file and returns the token that names it.
    def self.write(path : String, persona : String?, vibe : Bool, resume : String?) : String
      Dir.mkdir_p(dir)
      File.chmod(dir, 0o700)
      clear_old
      token = Random::Secure.hex(16)
      create(dir / token, {path: path, persona: persona, vibe: vibe, resume: resume}.to_json)
      token
    end

    # Makes a new file only its owner can read. One already there is an error,
    # never written over.
    def self.create(file : Path, contents : String)
      flags = LibC::O_WRONLY | LibC::O_CREAT | LibC::O_EXCL | LibC::O_CLOEXEC
      fd = LibC.open(file.to_s, flags, 0o600)
      raise File::Error.from_errno("Error creating file", file: file.to_s) if fd < 0

      io = IO::FileDescriptor.new(fd)
      begin
        io << contents
      ensure
        io.close
      end
    end

    def self.remove(token : String)
      File.delete?(dir / token)
    end

    # An old entry that can't be cleared never stops a launch: it is passed
    # over, and the rest are still cleared.
    private def self.clear_old
      Dir.each_child(dir) do |name|
        info = File.info?(dir / name)
        File.delete?(dir / name) if info && info.modification_time < Time.utc - MAX_AGE
      rescue File::Error
      end
    end
  end
end
