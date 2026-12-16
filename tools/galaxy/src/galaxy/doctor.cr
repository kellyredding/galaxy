module Galaxy
  # `galaxy doctor`: ReleaseKit's install check (releasekit-update --doctor
  # beside this executable, through galaxy update's forwarder), then Galaxy's
  # own checks of what isn't the install's.
  module Doctor
    extend self

    record Finding, ok : Bool, text : String

    def run(
      folder : Path = Updater.own_folder,
      output : IO = STDOUT,
      error : IO = STDERR,
      own_findings : -> Array(Finding) = -> { [backup_finding_for_config] },
    ) : Int32
      install_ok = Updater.forward(["--doctor"], folder, error, missing: ->missing_helper(Path), cant_run: nil,
        output: output).zero?

      findings = own_findings.call
      output.puts
      findings.each { |f| output.puts "#{f.ok ? "ok " : "off"}  #{f.text}" }
      install_ok && findings.all?(&.ok) ? 0 : 1
    end

    # ReleaseKit's doctor line for a copy with no helper beside it, word for
    # word (its README, "The app's `doctor`, when it has one, forwards the same way").
    def missing_helper(folder : Path) : String
      "Error: there's no #{Updater::HELPER} in #{folder}, so this copy of Galaxy can't check its install; " \
      "run the installed copy's doctor, or install Galaxy again."
    end

    STALE_BACKUP_DAYS = 2

    # A backup runs at the first session start of each day, so one older than
    # a couple of days means that step has stopped running.
    def backup_finding(enabled : Bool, date_dirs : Array(String), today : Time) : Finding
      return Finding.new(true, "Backups are turned off (galaxy config)") unless enabled
      newest = date_dirs.select(&.matches?(/^\d{4}-\d{2}-\d{2}$/)).max?
      return Finding.new(false, "No backups yet. Run `galaxy backups create`.") unless newest

      age = (today.at_beginning_of_day - Time.parse(newest, "%Y-%m-%d", today.location)).days
      if age > STALE_BACKUP_DAYS
        Finding.new(false, "The newest backup is #{age} days old (#{newest}). Run `galaxy backups create`.")
      else
        Finding.new(true, "Newest backup: #{newest}")
      end
    end

    def backup_finding_for_config : Finding
      config = SharedConfig.load
      dir = config.effective_backup_path
      dirs = Dir.exists?(dir) ? Dir.children(dir) : [] of String
      backup_finding(config.backups.enabled, dirs, Time.local)
    end
  end
end
