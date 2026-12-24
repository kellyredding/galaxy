module Galaxy
  # `galaxy update` and `galaxy doctor` exec ReleaseKit's forwarder through
  # /bin/bash (its README, "A program in another language").
  module Updater
    extend self

    RK_FORWARD = {{ read_file("#{__DIR__}/../../../../vendor/ReleaseKit/scripts/update-forward.sh") }}

    BASH = "/bin/bash"

    # ReleaseKit's line for a /bin/bash that won't start: its printf format,
    # one %s for the app's name, ending in its own newline.
    NO_BASH = {{ read_file("#{__DIR__}/../../../../vendor/ReleaseKit/scripts/update-forward-no-bash.txt") }} % "Galaxy"

    def program : String
      Process.executable_path.not_nil!
    end

    # bash's arguments for the forwarder's COMMAND, update or doctor, run for
    # PROGRAM with the words after it; OWN_CHECKS the doctor's entry back.
    def forward_args(command : String, program : String, words : Array(String), own_checks : String? = nil) : Array(String)
      head = own_checks ? [command, "--own-checks", own_checks] : [command]
      ["-c", RK_FORWARD, "releasekit-forward"] + head + ["Galaxy", program] + words
    end

    # Becomes bash, which runs the helper and exits with its status; returns 1
    # only when bash itself can't start.
    def update(words : Array(String), program : String = self.program, error : IO = STDERR, bash : String = BASH) : Int32
      hand_over(bash, forward_args("update", program, words), error)
    end

    # Becomes bash, which runs the helper's doctor with WORDS, then Galaxy's
    # own checks (Doctor::ENTRY) given its status, and with --json prints both
    # as JSON; returns 1 only as update does.
    def doctor(words : Array(String), program : String = self.program, error : IO = STDERR, bash : String = BASH) : Int32
      hand_over(bash, forward_args("doctor", program, words, own_checks: Doctor::ENTRY), error)
    end

    private def hand_over(bash : String, args : Array(String), error : IO) : Int32
      # Crystal ignores SIGPIPE as it starts and exec keeps that; bash can't
      # set it back, so the helper and its installer would err, not end.
      Signal::PIPE.reset
      Process.exec(bash, args)
    rescue IO::Error # File::Error is one
      error.print NO_BASH
      1
    end
  end
end
