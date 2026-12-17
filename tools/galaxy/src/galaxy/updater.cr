module Galaxy
  # `galaxy update` and the doctor's install check run ReleaseKit's forwarder
  # through /bin/bash (its README, "A program in another language").
  module Updater
    extend self

    RK_FORWARD = {{ read_file("#{__DIR__}/../../../../vendor/ReleaseKit/scripts/update-forward.sh") }}

    BASH = "/bin/bash"

    # ReleaseKit's line for a /bin/bash that won't start, word for word.
    NO_BASH = "Error: /bin/bash can't be started, so this copy of Galaxy can't update itself or check its install."

    def program : String
      Process.executable_path.not_nil!
    end

    # bash's arguments for the forwarder's COMMAND, update or doctor, run for
    # PROGRAM with the words after it.
    def forward_args(command : String, program : String, words : Array(String)) : Array(String)
      ["-c", RK_FORWARD, "releasekit-forward", command, "Galaxy", program] + words
    end

    # Becomes bash, which runs the helper and exits with its status; returns 1
    # only when bash itself can't start.
    def update(words : Array(String), program : String = self.program, error : IO = STDERR, bash : String = BASH) : Int32
      # Crystal ignores SIGPIPE as it starts and exec keeps that; bash can't
      # set it back, so the helper and its installer would err, not end.
      Signal::PIPE.reset
      Process.exec(bash, forward_args("update", program, words))
    rescue IO::Error # File::Error is one
      error.puts NO_BASH
      1
    end

    # Waited out while the doctor's bash runs: trapped, never ignored, so bash
    # and the helper start with each one's default.
    STOP = [Signal::INT, Signal::QUIT, Signal::HUP, Signal::TERM]

    # Runs the kit's doctor as a child, SIGPIPE at its default as for the
    # update, and returns its status, 128 + N after a signal N.
    def doctor(program : String = self.program, output : IO = STDOUT, error : IO = STDERR, bash : String = BASH) : Int32
      Signal::PIPE.reset
      STOP.each { |signal| signal.trap { } }
      CLI.exit_code_for(Process.run(bash, forward_args("doctor", program, [] of String),
        input: :inherit, output: output, error: error))
    rescue IO::Error # File::Error is one
      error.puts NO_BASH
      1
    ensure
      STOP.each(&.reset)
      Signal::PIPE.ignore
    end
  end
end
