module Galaxy
  # `galaxy update`: ReleaseKit's releasekit-update, which install.sh puts
  # beside galaxy and keeps off PATH, is the whole command. Its words, help and
  # exit status are the helper's.
  module Updater
    extend self

    HELPER = "releasekit-update"

    # Beside this executable, links resolved, else in the installed bin folder,
    # so a dev build still reaches the installed helper.
    def helper_path(executable : String? = Process.executable_path, bin_dir : Path = BIN_DIR) : Path?
      places = [] of Path
      places << Path.new(executable).parent / HELPER if executable
      places << bin_dir / HELPER
      places.find { |path| File.file?(path) && File::Info.executable?(path) }
    end

    # As a child, never exec, as ReleaseKit asks of every app's update.
    def run(args : Array(String), helper : Path? = helper_path) : Int32
      unless helper
        STDERR.puts "Error: galaxy update runs #{HELPER}, which isn't beside galaxy or in #{BIN_DIR}; " \
                    "install Galaxy with: curl -fsSL #{INSTALL_SCRIPT_URL} | bash"
        return 1
      end
      CLI.exit_code_for(Process.run(helper.to_s, args, input: :inherit, output: :inherit, error: :inherit))
    rescue error : File::Error
      STDERR.puts "Error: could not run #{helper}: #{error.message}"
      1
    end
  end
end
