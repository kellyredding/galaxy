require "json"

module GalaxyLedger
  class Config
    include JSON::Serializable

    # Schema version for config migration tracking
    # This tracks which version of the schema this config was written with
    @[JSON::Field(key: "_schema_version")]
    property schema_version : String

    # CLI version (for display purposes)
    property version : String
    property thresholds : Thresholds
    property warnings : Warnings
    property storage : Storage
    # The default keeps a file without the key from failing to parse.
    property guidelines : Guidelines = Guidelines.new

    class Thresholds
      include JSON::Serializable

      property warning : Int32
      property critical : Int32

      def initialize(@warning = 70, @critical = 85)
      end
    end

    class Warnings
      include JSON::Serializable

      @[JSON::Field(key: "at_warning_threshold")]
      property at_warning_threshold : Bool

      @[JSON::Field(key: "at_critical_threshold")]
      property at_critical_threshold : Bool

      def initialize(
        @at_warning_threshold = true,
        @at_critical_threshold = true,
      )
      end
    end

    class Storage
      include JSON::Serializable

      @[JSON::Field(key: "postgres_enabled")]
      property postgres_enabled : Bool

      @[JSON::Field(key: "postgres_host_port")]
      property postgres_host_port : Int32

      @[JSON::Field(key: "embeddings_enabled")]
      property embeddings_enabled : Bool

      @[JSON::Field(key: "openai_api_key_env_var")]
      property openai_api_key_env_var : String

      def initialize(
        @postgres_enabled = false,
        @postgres_host_port = 5433,
        @embeddings_enabled = false,
        @openai_api_key_env_var = "GALAXY_OPENAI_API_KEY",
      )
      end
    end

    class Guidelines
      include JSON::Serializable

      property folders : Array(String) = ["agent-guidelines"]

      def initialize(@folders = ["agent-guidelines"])
      end
    end

    def initialize(
      @schema_version = VERSION,
      @version = VERSION,
      @thresholds = Thresholds.new,
      @warnings = Warnings.new,
      @storage = Storage.new,
      @guidelines = Guidelines.new,
    )
    end

    def self.default : Config
      Config.new
    end

    def self.load : Config
      ensure_config_dir

      unless File.exists?(CONFIG_FILE)
        config = default
        config.save
        return config
      end

      begin
        json_str = File.read(CONFIG_FILE)
        json = JSON.parse(json_str)

        # Run migrations if needed
        migrated_json, changed = Migrations.migrate_config(json)

        # Parse the (possibly migrated) config
        config = Config.from_json(migrated_json.to_json)

        # Ensure versions are current
        config.version = VERSION
        config.schema_version = VERSION

        # Save if migrations changed anything or if schema_version was missing
        if changed || json["_schema_version"]?.nil?
          config.save
        end

        config
      rescue Migrations::TooOldError
        default
      rescue ex
        STDERR.puts "Warning: Could not parse config, using defaults: #{ex.message}"
        default
      end
    end

    def save
      ensure_config_dir
      File.write(CONFIG_FILE, to_pretty_json)
    end

    def to_pretty_json : String
      JSON.build(indent: "  ") do |json|
        to_json(json)
      end
    end

    def set(key : String, value : String)
      parts = key.split(".")

      case parts[0]
      when "thresholds"
        set_threshold(parts[1]?, value)
      when "warnings"
        set_warning(parts[1]?, value)
      when "storage"
        set_storage(parts[1]?, value)
      when "guidelines"
        set_guidelines(parts[1]?, value)
      else
        raise "Unknown setting: #{key}"
      end
    end

    def get(key : String) : String
      parts = key.split(".")

      case parts[0]
      when "version"
        version
      when "thresholds"
        get_threshold(parts[1]?)
      when "warnings"
        get_warning(parts[1]?)
      when "storage"
        get_storage(parts[1]?)
      when "guidelines"
        get_guidelines(parts[1]?)
      else
        raise "Unknown setting: #{key}"
      end
    end

    private def set_threshold(field : String?, value : String)
      raise "Missing threshold field (e.g., thresholds.warning)" unless field

      int_value = value.to_i? || raise "Invalid threshold value: #{value} (must be integer)"
      unless (0..100).includes?(int_value)
        raise "Threshold must be between 0 and 100"
      end

      case field
      when "warning"  then thresholds.warning = int_value
      when "critical" then thresholds.critical = int_value
      else
        raise "Unknown threshold field: thresholds.#{field}"
      end
    end

    private def get_threshold(field : String?) : String
      raise "Missing threshold field (e.g., thresholds.warning)" unless field

      case field
      when "warning"  then thresholds.warning.to_s
      when "critical" then thresholds.critical.to_s
      else
        raise "Unknown threshold field: thresholds.#{field}"
      end
    end

    private def set_warning(field : String?, value : String)
      raise "Missing warnings field (e.g., warnings.at_warning_threshold)" unless field

      bool_value = parse_bool(value)

      case field
      when "at_warning_threshold"  then warnings.at_warning_threshold = bool_value
      when "at_critical_threshold" then warnings.at_critical_threshold = bool_value
      else
        raise "Unknown warnings field: warnings.#{field}"
      end
    end

    private def get_warning(field : String?) : String
      raise "Missing warnings field (e.g., warnings.at_warning_threshold)" unless field

      case field
      when "at_warning_threshold"  then warnings.at_warning_threshold.to_s
      when "at_critical_threshold" then warnings.at_critical_threshold.to_s
      else
        raise "Unknown warnings field: warnings.#{field}"
      end
    end

    private def set_storage(field : String?, value : String)
      raise "Missing storage field (e.g., storage.postgres_enabled)" unless field

      case field
      when "postgres_enabled"
        storage.postgres_enabled = parse_bool(value)
      when "postgres_host_port"
        int_value = value.to_i? || raise "Invalid port value: #{value} (must be integer)"
        storage.postgres_host_port = int_value
      when "embeddings_enabled"
        storage.embeddings_enabled = parse_bool(value)
      when "openai_api_key_env_var"
        storage.openai_api_key_env_var = value
      else
        raise "Unknown storage field: storage.#{field}"
      end
    end

    private def get_storage(field : String?) : String
      raise "Missing storage field (e.g., storage.postgres_enabled)" unless field

      case field
      when "postgres_enabled"       then storage.postgres_enabled.to_s
      when "postgres_host_port"     then storage.postgres_host_port.to_s
      when "embeddings_enabled"     then storage.embeddings_enabled.to_s
      when "openai_api_key_env_var" then storage.openai_api_key_env_var
      else
        raise "Unknown storage field: storage.#{field}"
      end
    end

    private def set_guidelines(field : String?, value : String)
      raise "Missing guidelines field (e.g., guidelines.folders)" unless field

      case field
      when "folders"
        guidelines.folders = value.split(',').map(&.strip).reject(&.empty?)
      else
        raise "Unknown guidelines field: guidelines.#{field}"
      end
    end

    private def get_guidelines(field : String?) : String
      raise "Missing guidelines field (e.g., guidelines.folders)" unless field

      case field
      when "folders" then guidelines.folders.join(",")
      else
        raise "Unknown guidelines field: guidelines.#{field}"
      end
    end

    private def parse_bool(value : String) : Bool
      case value.downcase
      when "true", "1", "yes" then true
      when "false", "0", "no" then false
      else
        raise "Invalid boolean value: #{value} (must be true/false)"
      end
    end

    protected def self.ensure_config_dir
      Dir.mkdir_p(CONFIG_DIR) unless Dir.exists?(CONFIG_DIR)
    end

    private def ensure_config_dir
      Config.ensure_config_dir
    end
  end
end
