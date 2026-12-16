module Galaxy
  # `galaxy update` forwards to ReleaseKit's releasekit-update beside this
  # executable, as every app's update does (ReleaseKit's README,
  # "releasekit-update, every app's update"). Its words, help and exit status
  # are the helper's.
  module Updater
    extend self

    HELPER = "releasekit-update"

    # The folder this executable is in, links resolved.
    def own_folder(executable : String? = Process.executable_path) : Path
      Path.new(executable || PROGRAM_NAME).parent
    end

    def helper_path(folder : Path = own_folder) : Path?
      path = folder / HELPER
      path if File.file?(path) && File::Info.executable?(path)
    end

    def run(args : Array(String), folder : Path = own_folder, error : IO = STDERR) : Int32
      helper = helper_path(folder)
      unless helper
        error.puts "Error: there's no #{HELPER} in #{folder}, so this copy of Galaxy can't update itself; " \
                   "run the installed copy's update, or install Galaxy again."
        return 1
      end

      # Ctrl-C reaches the helper too; it ends first, and its status says so.
      Signal::INT.trap { }
      Signal::QUIT.trap { }
      begin
        CLI.exit_code_for(Process.run(helper.to_s, args, input: :inherit, output: :inherit, error: :inherit))
      ensure
        Signal::INT.reset
        Signal::QUIT.reset
      end
    end
  end
end
