require "json"

module Chime
  module Checker
    alias Issue = AuditIssue

    struct Config
      property max_duration_sec : Float64?
      property min_duration_sec : Float64?
      property max_file_size : Int64?
      property max_ram_bytes : Int64?
      property expected_sample_rate : Int32?
      property expected_channels : Int32?
      property? require_mono : Bool
      property max_peak_db : Float64?
      property max_true_peak_dbtp : Float64?
      property min_lufs : Float64?
      property max_lufs : Float64?
      property min_rms_db : Float64?
      property max_rms_db : Float64?
      property? forbid_clipping : Bool
      property max_dc_offset : Float64?
      property max_leading_silence_ms : Float64?
      property max_trailing_silence_ms : Float64?
      property? forbid_fake_stereo : Bool
      property min_stereo_correlation : Float64?
      property max_loop_seam_db : Float64?
      property max_loop_seam_rms_db : Float64?
      property max_lra_lu : Float64?
      property target : Target?
      property loop_globs : Array(String)?
      property non_loop_globs : Array(String)?
      property base_dir : String?
      property? strict : Bool
      property jobs : Int32

      def initialize(
        @max_duration_sec : Float64? = nil,
        @min_duration_sec : Float64? = nil,
        @max_file_size : Int64? = nil,
        @max_ram_bytes : Int64? = nil,
        @expected_sample_rate : Int32? = nil,
        @expected_channels : Int32? = nil,
        @require_mono : Bool = false,
        @max_peak_db : Float64? = nil,
        @max_true_peak_dbtp : Float64? = nil,
        @min_lufs : Float64? = nil,
        @max_lufs : Float64? = nil,
        @min_rms_db : Float64? = nil,
        @max_rms_db : Float64? = nil,
        @forbid_clipping : Bool = false,
        @max_dc_offset : Float64? = nil,
        @max_leading_silence_ms : Float64? = nil,
        @max_trailing_silence_ms : Float64? = nil,
        @forbid_fake_stereo : Bool = false,
        @min_stereo_correlation : Float64? = nil,
        @max_loop_seam_db : Float64? = nil,
        @max_loop_seam_rms_db : Float64? = nil,
        @max_lra_lu : Float64? = nil,
        @target : Target? = nil,
        @loop_globs : Array(String)? = nil,
        @non_loop_globs : Array(String)? = nil,
        @base_dir : String? = nil,
        @strict : Bool = false,
        @jobs : Int32 = Parallel.default_jobs,
      )
      end

      def needs_signal_analysis? : Bool
        !@max_peak_db.nil? ||
          !@max_true_peak_dbtp.nil? ||
          !@min_lufs.nil? ||
          !@max_lufs.nil? ||
          !@min_rms_db.nil? ||
          !@max_rms_db.nil? ||
          @forbid_clipping ||
          !@max_dc_offset.nil? ||
          !@max_leading_silence_ms.nil? ||
          !@max_trailing_silence_ms.nil? ||
          @forbid_fake_stereo ||
          !@min_stereo_correlation.nil? ||
          !@max_loop_seam_db.nil? ||
          !@max_loop_seam_rms_db.nil? ||
          !@max_lra_lu.nil?
      end
    end

    struct Report
      include JSON::Serializable

      getter files_checked : Int32
      getter error_count : Int32
      getter warning_count : Int32
      getter? passed : Bool
      getter issues : Array(AuditIssue)

      def initialize(
        @files_checked : Int32,
        @error_count : Int32,
        @warning_count : Int32,
        @passed : Bool,
        @issues : Array(AuditIssue),
      )
      end
    end

    def self.run(paths : Array(String), config : Config = Config.new) : Report
      files = Inspector.collect_files(paths)
      eff_config = config
      if eff_config.base_dir.nil? && paths.size == 1 && Dir.exists?(paths[0])
        eff_config.base_dir = File.expand_path(paths[0])
      end
      per_file_issues = Parallel.map(files, jobs: eff_config.jobs) do |path|
        check_file(path, eff_config)
      end

      issues = [] of AuditIssue
      per_file_issues.each { |file_issues| issues.concat(file_issues) }

      error_count = issues.count(&.severity.error?)
      warning_count = issues.count(&.severity.warning?)
      passed = error_count == 0 && (!eff_config.strict? || warning_count == 0)

      Report.new(
        files_checked: files.size,
        error_count: error_count,
        warning_count: warning_count,
        passed: passed,
        issues: issues
      )
    end

    def self.run(
      paths : Array(String),
      budget_config : BudgetConfig,
      cli_config : Config = Config.new,
      cli_set : Set(Symbol) = Set(Symbol).new,
    ) : Report
      files = Inspector.collect_files(paths)
      base_dirs = paths.select { |path| Dir.exists?(path) }.map { |path| File.expand_path(path) }
      base_dirs << budget_config.config_dir unless base_dirs.includes?(budget_config.config_dir)

      results = Parallel.map(files, jobs: cli_config.jobs) do |path|
        eff_cfg = budget_config.resolve_for(path, base_dirs, cli_config, cli_set)
        {eff_cfg.strict?, check_file(path, eff_cfg)}
      end

      issues = [] of AuditIssue
      strict_failed = false
      results.each do |(file_strict, file_issues)|
        issues.concat(file_issues)
        if file_strict && file_issues.any?(&.severity.warning?)
          strict_failed = true
        end
      end

      error_count = issues.count(&.severity.error?)
      warning_count = issues.count(&.severity.warning?)
      passed = error_count == 0 && !strict_failed && (!cli_config.strict? || warning_count == 0)

      Report.new(
        files_checked: files.size,
        error_count: error_count,
        warning_count: warning_count,
        passed: passed,
        issues: issues
      )
    end

    private def self.check_file(path : String, config : Config) : Array(AuditIssue)
      issues = [] of AuditIssue
      bytes = Chime.read_bytes(path)
      fmt = Format.detect(bytes, path)
      info = Codec.inspect(bytes, filename: path, format: fmt)

      if max_dur = config.max_duration_sec
        if info.duration_sec > max_dur
          issues << AuditIssue.new(path, "chime.max_duration", Severity::Error, "Duration #{info.duration_sec.round(3)}s exceeds max #{max_dur}s")
        end
      end

      if min_dur = config.min_duration_sec
        if info.duration_sec < min_dur
          issues << AuditIssue.new(path, "chime.min_duration", Severity::Error, "Duration #{info.duration_sec.round(3)}s is below min #{min_dur}s")
        end
      end

      if max_fs = config.max_file_size
        if info.file_size > max_fs
          issues << AuditIssue.new(path, "chime.max_file_size", Severity::Error, "Disk size #{info.file_size} bytes exceeds max #{max_fs} bytes")
        end
      end

      if max_ram = config.max_ram_bytes
        if info.decoded_ram_bytes > max_ram
          issues << AuditIssue.new(path, "chime.max_ram", Severity::Error, "Decoded PCM RAM #{info.decoded_ram_bytes} bytes exceeds max #{max_ram} bytes")
        end
      end

      if exp_sr = config.expected_sample_rate
        if info.sample_rate != exp_sr
          issues << AuditIssue.new(path, "chime.sample_rate", Severity::Error, "Sample rate #{info.sample_rate} Hz != expected #{exp_sr} Hz")
        end
      end

      if exp_ch = config.expected_channels
        if info.channels != exp_ch
          issues << AuditIssue.new(path, "chime.channels", Severity::Error, "Channel count #{info.channels} != expected #{exp_ch}")
        end
      end

      if config.require_mono? && info.channels != 1
        issues << AuditIssue.new(path, "chime.require_mono", Severity::Error, "Audio has #{info.channels} channel(s); mono required")
      end

      if config.needs_signal_analysis?
        if info.format.mp3? && !Codec::MP3.decode_supported?
          issues << AuditIssue.new(path, "chime.mp3_decode_unavailable", Severity::Warning, "Skipping signal checks for MP3 (chime built with -Dwithout_mpg123)")
        else
          buf = Codec.decode(bytes, format: fmt, filename: path)
          need_tp = !config.max_true_peak_dbtp.nil?
          need_loudness = !config.min_lufs.nil? || !config.max_lufs.nil? || !config.max_lra_lu.nil?
          need_lra = !config.max_lra_lu.nil?
          need_stereo = config.forbid_fake_stereo? || !config.min_stereo_correlation.nil?
          need_seam = (!config.max_loop_seam_db.nil? || !config.max_loop_seam_rms_db.nil?) && Chime.loop_asset?(path, info, loop_globs: config.loop_globs, base_dir: config.base_dir, non_loop_globs: config.non_loop_globs)
          metrics = Analyzer.analyze(
            buf,
            loop_region: info.loop_region,
            compute_true_peak: need_tp,
            compute_loudness: need_loudness,
            compute_lra: need_lra,
            compute_stereo: need_stereo,
            compute_loop_seam: need_seam
          )

          if max_pk = config.max_peak_db
            if metrics.peak_dbfs > max_pk
              issues << AuditIssue.new(path, "chime.max_peak_db", Severity::Error, "Peak #{metrics.peak_dbfs.round(2)} dBFS exceeds ceiling #{max_pk} dBFS")
            end
          end

          if max_tp = config.max_true_peak_dbtp
            if metrics.true_peak_dbtp > max_tp
              issues << AuditIssue.new(path, "chime.max_true_peak_dbtp", Severity::Error, "True peak #{metrics.true_peak_dbtp.round(2)} dBTP exceeds ceiling #{max_tp} dBTP")
            end
          end

          if config.forbid_clipping? && metrics.clipping_samples > 0
            issues << AuditIssue.new(path, "chime.clipping", Severity::Error, "Detected #{metrics.clipping_samples} clipping sample(s) (|x| >= 0.9999)")
          end

          if min_l = config.min_lufs
            if metrics.integrated_lufs < min_l
              issues << AuditIssue.new(path, "chime.min_lufs", Severity::Error, "Loudness #{metrics.integrated_lufs.round(2)} LUFS is below min #{min_l} LUFS")
            end
          end

          if max_l = config.max_lufs
            if metrics.integrated_lufs > max_l
              issues << AuditIssue.new(path, "chime.max_lufs", Severity::Error, "Loudness #{metrics.integrated_lufs.round(2)} LUFS exceeds max #{max_l} LUFS")
            end
          end

          if min_r = config.min_rms_db
            if metrics.rms_dbfs < min_r
              issues << AuditIssue.new(path, "chime.min_rms_db", Severity::Error, "RMS #{metrics.rms_dbfs.round(2)} dBFS is below min #{min_r} dBFS")
            end
          end

          if max_r = config.max_rms_db
            if metrics.rms_dbfs > max_r
              issues << AuditIssue.new(path, "chime.max_rms_db", Severity::Error, "RMS #{metrics.rms_dbfs.round(2)} dBFS exceeds max #{max_r} dBFS")
            end
          end

          if max_dc = config.max_dc_offset
            if metrics.dc_offset > max_dc
              issues << AuditIssue.new(path, "chime.dc_offset", Severity::Error, "DC offset #{metrics.dc_offset.round(4)} exceeds max #{max_dc}")
            end
          end

          mp3_pad_ms = info.format.mp3? ? Codec::MP3.uncompensated_padding_ms(bytes) : 0.0

          if max_lead = config.max_leading_silence_ms
            lead_ms = metrics.leading_silence_sec * 1000.0
            if lead_ms > max_lead + mp3_pad_ms
              issues << AuditIssue.new(path, "chime.max_leading_silence_ms", Severity::Error, "Leading silence #{lead_ms.round(2)} ms exceeds max #{max_lead} ms")
            end
          end

          if max_trail = config.max_trailing_silence_ms
            trail_ms = metrics.trailing_silence_sec * 1000.0
            if trail_ms > max_trail + mp3_pad_ms
              issues << AuditIssue.new(path, "chime.max_trailing_silence_ms", Severity::Error, "Trailing silence #{trail_ms.round(2)} ms exceeds max #{max_trail} ms")
            end
          end

          if config.forbid_fake_stereo? && metrics.fake_stereo?
            issues << AuditIssue.new(path, "chime.fake_stereo", Severity::Error, "Stereo audio has identical L/R channels (fake stereo); downmix to mono")
          end

          if min_corr = config.min_stereo_correlation
            if corr = metrics.stereo_correlation
              if corr < min_corr
                issues << AuditIssue.new(path, "chime.stereo_correlation", Severity::Error, "Stereo phase correlation #{corr.round(3)} is below min #{min_corr}")
              end
            end
          end

          if max_seam = config.max_loop_seam_db
            if Chime.loop_asset?(path, info, loop_globs: config.loop_globs, base_dir: config.base_dir, non_loop_globs: config.non_loop_globs) && metrics.loop_seam_db > max_seam
              seam = metrics.loop_seam
              issues << AuditIssue.new(path, "chime.loop_seam", Severity::Error, "Loop seam discontinuity #{metrics.loop_seam_db.round(2)} dBFS exceeds max #{max_seam} dBFS (jump=#{seam.amplitude_jump_db.round(2)} dBFS, rms_diff=#{seam.rms_mismatch_db.round(2)} dB)")
            end
          end

          if max_seam_rms = config.max_loop_seam_rms_db
            if Chime.loop_asset?(path, info, loop_globs: config.loop_globs, base_dir: config.base_dir, non_loop_globs: config.non_loop_globs) && metrics.loop_seam.rms_mismatch_db > max_seam_rms
              issues << AuditIssue.new(path, "chime.loop_seam_rms", Severity::Error, "Loop seam RMS mismatch #{metrics.loop_seam.rms_mismatch_db.round(2)} dB exceeds max #{max_seam_rms} dB")
            end
          end

          if max_lra = config.max_lra_lu
            if metrics.loudness_range_lu > max_lra
              issues << AuditIssue.new(path, "chime.max_lra_lu", Severity::Error, "Loudness range #{metrics.loudness_range_lu.round(2)} LU exceeds max #{max_lra} LU")
            end
          end
        end
      end

      if config.target.try(&.godot4?)
        issues.concat(Godot::ImportAuditor.audit(path, info, loop_globs: config.loop_globs, base_dir: config.base_dir, non_loop_globs: config.non_loop_globs))
      elsif config.target.try(&.ue5?)
        if info.format.ogg? || info.format.mp3? || info.format.opus? || info.format.qoa?
          issues << AuditIssue.new(
            path,
            "ue5.lossy_audio_source",
            Severity::Warning,
            "Audio is lossy (#{info.format.label}); UE5 prefers lossless PCM WAV so Unreal applies platform compression without double transcoding"
          )
        end
        if config.expected_sample_rate.nil? && info.sample_rate != 48000
          issues << AuditIssue.new(
            path,
            "ue5.non_48khz_sample_rate",
            Severity::Warning,
            "Sample rate #{info.sample_rate} Hz differs from UE5 standard 48000 Hz"
          )
        end
      end

      issues
    rescue ex : Chime::Error
      [AuditIssue.new(path, "chime.decode_error", Severity::Error, ex.message || "Failed to inspect audio file")]
    end
  end
end
