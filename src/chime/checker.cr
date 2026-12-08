require "json"

module Chime
  module Checker
    struct Issue
      include JSON::Serializable

      getter path : String
      getter rule : String
      getter severity : String
      getter message : String

      def initialize(
        @path : String,
        @rule : String,
        @severity : String,
        @message : String,
      )
      end
    end

    struct Config
      property max_duration_sec : Float64?
      property min_duration_sec : Float64?
      property max_file_size : Int64?
      property max_ram_bytes : Int64?
      property expected_sample_rate : Int32?
      property expected_channels : Int32?
      property? require_mono : Bool
      property max_peak_db : Float64?
      property min_lufs : Float64?
      property max_lufs : Float64?
      property min_rms_db : Float64?
      property max_rms_db : Float64?
      property? forbid_clipping : Bool
      property max_dc_offset : Float64?
      property target : String?
      property? strict : Bool

      def initialize(
        @max_duration_sec : Float64? = nil,
        @min_duration_sec : Float64? = nil,
        @max_file_size : Int64? = nil,
        @max_ram_bytes : Int64? = nil,
        @expected_sample_rate : Int32? = nil,
        @expected_channels : Int32? = nil,
        @require_mono : Bool = false,
        @max_peak_db : Float64? = nil,
        @min_lufs : Float64? = nil,
        @max_lufs : Float64? = nil,
        @min_rms_db : Float64? = nil,
        @max_rms_db : Float64? = nil,
        @forbid_clipping : Bool = false,
        @max_dc_offset : Float64? = nil,
        @target : String? = nil,
        @strict : Bool = false,
      )
      end

      def needs_signal_analysis? : Bool
        !@max_peak_db.nil? ||
          !@min_lufs.nil? ||
          !@max_lufs.nil? ||
          !@min_rms_db.nil? ||
          !@max_rms_db.nil? ||
          @forbid_clipping ||
          !@max_dc_offset.nil?
      end
    end

    struct Report
      include JSON::Serializable

      getter files_checked : Int32
      getter error_count : Int32
      getter warning_count : Int32
      getter? passed : Bool
      getter issues : Array(Issue)

      def initialize(
        @files_checked : Int32,
        @error_count : Int32,
        @warning_count : Int32,
        @passed : Bool,
        @issues : Array(Issue),
      )
      end
    end

    def self.run(paths : Array(String), config : Config = Config.new) : Report
      files = collect_audio_files(paths)
      issues = [] of Issue

      files.each do |path|
        check_file(path, config, issues)
      end

      error_count = issues.count { |issue| issue.severity == "error" }
      warning_count = issues.count { |issue| issue.severity == "warning" }
      passed = error_count == 0 && (!config.strict? || warning_count == 0)

      Report.new(
        files_checked: files.size,
        error_count: error_count,
        warning_count: warning_count,
        passed: passed,
        issues: issues
      )
    end

    private def self.check_file(path : String, config : Config, issues : Array(Issue)) : Nil
      info = Chime.inspect_file(path)

      if max_dur = config.max_duration_sec
        if info.duration_sec > max_dur
          issues << Issue.new(path, "chime.max_duration", "error", "Duration #{info.duration_sec.round(3)}s exceeds max #{max_dur}s")
        end
      end

      if min_dur = config.min_duration_sec
        if info.duration_sec < min_dur
          issues << Issue.new(path, "chime.min_duration", "error", "Duration #{info.duration_sec.round(3)}s is below min #{min_dur}s")
        end
      end

      if max_fs = config.max_file_size
        if info.file_size > max_fs
          issues << Issue.new(path, "chime.max_file_size", "error", "Disk size #{info.file_size} bytes exceeds max #{max_fs} bytes")
        end
      end

      if max_ram = config.max_ram_bytes
        if info.decoded_ram_bytes > max_ram
          issues << Issue.new(path, "chime.max_ram", "error", "Decoded PCM RAM #{info.decoded_ram_bytes} bytes exceeds max #{max_ram} bytes")
        end
      end

      if exp_sr = config.expected_sample_rate
        if info.sample_rate != exp_sr
          issues << Issue.new(path, "chime.sample_rate", "error", "Sample rate #{info.sample_rate} Hz != expected #{exp_sr} Hz")
        end
      end

      if exp_ch = config.expected_channels
        if info.channels != exp_ch
          issues << Issue.new(path, "chime.channels", "error", "Channel count #{info.channels} != expected #{exp_ch}")
        end
      end

      if config.require_mono? && info.channels != 1
        issues << Issue.new(path, "chime.require_mono", "error", "Audio has #{info.channels} channel(s); mono required")
      end

      if config.needs_signal_analysis?
        buf = Chime.read(path)
        metrics = Analyzer.analyze(buf)

        if max_pk = config.max_peak_db
          if metrics.peak_dbfs > max_pk
            issues << Issue.new(path, "chime.max_peak_db", "error", "Peak #{metrics.peak_dbfs.round(2)} dBFS exceeds ceiling #{max_pk} dBFS")
          end
        end

        if config.forbid_clipping? && metrics.clipping_samples > 0
          issues << Issue.new(path, "chime.clipping", "error", "Detected #{metrics.clipping_samples} clipping sample(s) (|x| >= 0.9999)")
        end

        if min_l = config.min_lufs
          if metrics.integrated_lufs < min_l
            issues << Issue.new(path, "chime.min_lufs", "error", "Loudness #{metrics.integrated_lufs.round(2)} LUFS is below min #{min_l} LUFS")
          end
        end

        if max_l = config.max_lufs
          if metrics.integrated_lufs > max_l
            issues << Issue.new(path, "chime.max_lufs", "error", "Loudness #{metrics.integrated_lufs.round(2)} LUFS exceeds max #{max_l} LUFS")
          end
        end

        if min_r = config.min_rms_db
          if metrics.rms_dbfs < min_r
            issues << Issue.new(path, "chime.min_rms_db", "error", "RMS #{metrics.rms_dbfs.round(2)} dBFS is below min #{min_r} dBFS")
          end
        end

        if max_r = config.max_rms_db
          if metrics.rms_dbfs > max_r
            issues << Issue.new(path, "chime.max_rms_db", "error", "RMS #{metrics.rms_dbfs.round(2)} dBFS exceeds max #{max_r} dBFS")
          end
        end

        if max_dc = config.max_dc_offset
          if metrics.dc_offset > max_dc
            issues << Issue.new(path, "chime.dc_offset", "error", "DC offset #{metrics.dc_offset.round(4)} exceeds max #{max_dc}")
          end
        end
      end

      if config.target == "godot4"
        issues.concat(Godot::ImportAuditor.audit(path, info))
      end
    rescue ex : Chime::Error
      issues << Issue.new(path, "chime.decode_error", "error", ex.message || "Failed to inspect audio file")
    end

    private def self.collect_audio_files(paths : Array(String)) : Array(String)
      files = [] of String
      paths.each do |path|
        if File.directory?(path)
          walk_audio(path, files)
        elsif File.file?(path)
          files << path
        else
          raise ValidationError.new("Path does not exist: #{path}")
        end
      end
      files.uniq!.sort!
      files
    end

    private def self.walk_audio(dir : String, out_files : Array(String)) : Nil
      Dir.children(dir).sort!.each do |entry|
        next if entry.starts_with?('.')
        full = File.join(dir, entry)
        next if File.symlink?(full)
        if File.directory?(full)
          walk_audio(full, out_files)
        elsif File.file?(full) && Format.from_extension?(full)
          out_files << full
        end
      end
    end
  end
end
