module Galaxy
  # `galaxy update` forwards to ReleaseKit's releasekit-update beside this
  # executable, as every app's update does (ReleaseKit's README,
  # "releasekit-update, every app's update"). Its words, help and exit status
  # are the helper's.
  module Updater
    extend self

    HELPER = "releasekit-update"

    # What the forwarder waits out while the helper runs, as ReleaseKit's does.
    STOP_SIGNALS = [Signal::INT, Signal::QUIT, Signal::HUP, Signal::TERM]

    # A Mach-O file's first four bytes, read big-endian: 32- and 64-bit, either
    # byte order, and a universal binary.
    MACH_O_MAGICS = [0xfeedface_u32, 0xfeedfacf_u32, 0xcefaedfe_u32, 0xcffaedfe_u32, 0xcafebabe_u32, 0xbebafeca_u32]

    # The folder this executable is in, links resolved.
    def own_folder(executable : String? = Process.executable_path) : Path
      Path.new(executable || PROGRAM_NAME).parent
    end

    # An executable file that starts as a program does: #! or a Mach-O magic
    # number. Crystal's Process.run runs any other file through a shell
    # (ReleaseKit's RULES.md, rule 13).
    def program?(path : Path) : Bool
      return false unless File.file?(path) && File::Info.executable?(path)
      head = Bytes.new(4)
      read = File.open(path) { |file| file.read(head) }
      return true if read >= 2 && head[0] == 0x23_u8 && head[1] == 0x21_u8
      read == 4 && MACH_O_MAGICS.includes?(IO::ByteFormat::BigEndian.decode(UInt32, head))
    rescue IO::Error # File::Error is one
      false
    end

    def run(args : Array(String), folder : Path = own_folder, error : IO = STDERR) : Int32
      forward(args, folder, error,
        missing: ->(dir : Path) {
          "Error: there's no #{HELPER} in #{dir}, so this copy of Galaxy can't update itself; " \
          "run the installed copy's update, or install Galaxy again."
        },
        cant_run: ->(helper : Path) {
          "Error: #{helper} is there but can't be run, so this copy of Galaxy can't update itself; " \
          "install Galaxy again."
        })
    end

    # Runs the helper beside this executable with the words as given and
    # returns its status; galaxy doctor forwards through it too. `missing` is
    # ReleaseKit's line for a folder with no helper, `cant_run` its line for a
    # helper there that can't be run. With no `cant_run` (the doctor's: the kit
    # has no such line for it), a helper that isn't executable counts as missing.
    def forward(args : Array(String), folder : Path, error : IO,
                missing : Path -> String, cant_run : (Path -> String)?,
                output : Process::Stdio = Process::Redirect::Inherit) : Int32
      helper = folder / HELPER
      # Nothing there, a link to nothing included.
      present = cant_run ? File.exists?(helper) : File.file?(helper) && File::Info.executable?(helper)
      unless present
        error.puts missing.call(folder)
        return 1
      end
      return not_run(helper, cant_run, error) unless program?(helper)

      # Ctrl-C, or a hang-up or TERM to the group, reaches the helper too: it
      # ends first, and its status says so. Trapped, so it starts with defaults.
      STOP_SIGNALS.each { |signal| signal.trap { } }
      begin
        CLI.exit_code_for(Process.run(helper.to_s, args, input: :inherit, output: output, error: :inherit))
      rescue IO::Error # File::Error is one
        not_run(helper, cant_run, error)
      ensure
        STOP_SIGNALS.each &.reset
      end
    end

    private def not_run(helper : Path, cant_run : (Path -> String)?, error : IO) : Int32
      error.puts(cant_run ? cant_run.call(helper) : "Error: could not run #{helper}.")
      1
    end
  end
end
