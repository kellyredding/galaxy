module Galaxy
  # `galaxy update` forwards to ReleaseKit's releasekit-update beside this
  # executable, as every app's update does (ReleaseKit's README,
  # "releasekit-update, every app's update"). Its words, help and exit status
  # are the helper's.
  module Updater
    extend self

    HELPER = "releasekit-update"

    # A Mach-O file's first four bytes, read big-endian: 32- and 64-bit, either
    # byte order, and a universal binary.
    MACH_O_MAGICS = [0xfeedface_u32, 0xfeedfacf_u32, 0xcefaedfe_u32, 0xcffaedfe_u32, 0xcafebabe_u32, 0xbebafeca_u32]

    # The folder this executable is in, links resolved.
    def own_folder(executable : String? = Process.executable_path) : Path
      Path.new(executable || PROGRAM_NAME).parent
    end

    # The helper when it is there and executable; galaxy doctor's own check.
    def helper_path(folder : Path = own_folder) : Path?
      path = folder / HELPER
      path if File.file?(path) && File::Info.executable?(path)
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
      helper = folder / HELPER
      # Nothing there, a link to nothing included.
      unless File.exists?(helper)
        error.puts "Error: there's no #{HELPER} in #{folder}, so this copy of Galaxy can't update itself; " \
                   "run the installed copy's update, or install Galaxy again."
        return 1
      end
      return cant_run(helper, error) unless program?(helper)

      # Ctrl-C reaches the helper too; it ends first, and its status says so.
      Signal::INT.trap { }
      Signal::QUIT.trap { }
      begin
        CLI.exit_code_for(Process.run(helper.to_s, args, input: :inherit, output: :inherit, error: :inherit))
      rescue IO::Error # File::Error is one
        cant_run(helper, error)
      ensure
        Signal::INT.reset
        Signal::QUIT.reset
      end
    end

    private def cant_run(helper : Path, error : IO) : Int32
      error.puts "Error: #{helper} is there but can't be run, so this copy of Galaxy can't update itself; " \
                 "install Galaxy again."
      1
    end
  end
end
