module Galaxy
  # `galaxy doctor`: ReleaseKit's install check, through the kit's forwarder,
  # then Galaxy's own checks of what isn't the install's.
  module Doctor
    extend self

    record Finding, ok : Bool, text : String

    def run(
      program : String = Updater.program,
      output : IO = STDOUT,
      error : IO = STDERR,
      own_findings : -> Array(Finding) = -> { [backup_finding_for_config] },
    ) : Int32
      status = Updater.doctor(program, output, error)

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
