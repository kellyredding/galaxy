module Galaxy
  # `galaxy doctor`'s own checks, of what isn't the install's: ReleaseKit's
  # forwarder runs them once its doctor has ended (Updater.doctor).
  module Doctor
    extend self

    # The word the forwarder calls Galaxy back with, then the helper's status;
    # left out of the help, as no user types it.
    ENTRY = "doctor-own-checks"

    record Finding, ok : Bool, text : String

    # Prints each check in ReleaseKit's line form (its README, "The app's
    # `doctor`"), which `doctor --json` is made from: the level, spaces, the
    # text. Only a blank line may come before the first.
    def own_checks(
      status : Int32,
      output : IO = STDOUT,
      own_findings : -> Array(Finding) = -> { [backup_finding_for_config] },
    ) : Int32
      findings = own_findings.call
      output.puts
      findings.each { |f| output.puts "#{f.ok ? "ok " : "off"}  #{f.text}" }
      return status unless status.zero?
      findings.all?(&.ok) ? 0 : 1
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
