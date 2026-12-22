require "yaml"

module Chime
  module Checker
    # Single glob-scoped (or default) audio budget rule loaded by `BudgetConfig`.
    class BudgetRule
      include YAML::Serializable

      getter name : String?
      getter glob : String?
      getter globs : Array(String)?
      getter target : String?
      getter? strict : Bool?
      getter loop_globs : Array(String)?
      getter non_loop_globs : Array(String)?
      @[YAML::Field(converter: Chime::YamlFloatConverter)]
      getter max_duration : Float64?
      @[YAML::Field(converter: Chime::YamlFloatConverter)]
      getter min_duration : Float64?
      getter max_file_size : Int64?
      getter max_ram : Int64?
      getter sample_rate : Int32?
      getter channels : Int32?
      getter? require_mono : Bool?
      @[YAML::Field(converter: Chime::YamlFloatConverter)]
      getter max_peak_db : Float64?
      @[YAML::Field(converter: Chime::YamlFloatConverter)]
      getter max_true_peak_dbtp : Float64?
      @[YAML::Field(converter: Chime::YamlFloatConverter)]
      getter min_lufs : Float64?
      @[YAML::Field(converter: Chime::YamlFloatConverter)]
      getter max_lufs : Float64?
      @[YAML::Field(converter: Chime::YamlFloatConverter)]
      getter min_rms_db : Float64?
      @[YAML::Field(converter: Chime::YamlFloatConverter)]
      getter max_rms_db : Float64?
      getter? forbid_clipping : Bool?
      @[YAML::Field(converter: Chime::YamlFloatConverter)]
      getter max_dc_offset : Float64?
      @[YAML::Field(converter: Chime::YamlFloatConverter)]
      getter max_leading_silence_ms : Float64?
      @[YAML::Field(converter: Chime::YamlFloatConverter)]
      getter max_trailing_silence_ms : Float64?
      getter? forbid_fake_stereo : Bool?
      @[YAML::Field(converter: Chime::YamlFloatConverter)]
      getter min_stereo_correlation : Float64?
      @[YAML::Field(converter: Chime::YamlFloatConverter)]
      getter max_loop_seam_db : Float64?
      @[YAML::Field(converter: Chime::YamlFloatConverter)]
      getter max_loop_seam_rms_db : Float64?
      @[YAML::Field(converter: Chime::YamlFloatConverter)]
      getter max_lra_lu : Float64?

      def initialize
      end

      def patterns : Array(String)
        pats = [] of String
        if g = @glob
          pats << g unless g.strip.empty?
        end
        if gs = @globs
          gs.each { |item| pats << item unless item.strip.empty? }
        end
        pats
      end

      def matches?(file_path : String, base_dirs : Array(String)) : Bool
        pats = patterns
        return false if pats.empty?
        pats.any? do |pat|
          if base_dirs.empty?
            Chime.match_glob?(pat, file_path)
          else
            base_dirs.any? { |bdir| Chime.match_glob?(pat, file_path, base_dir: bdir) } || Chime.match_glob?(pat, file_path)
          end
        end
      end

      def validate!(context : String, require_glob : Bool = false) : Nil
        if require_glob && patterns.empty?
          raise ValidationError.new("#{context}: rule must define 'glob' or 'globs'")
        end
        if t = @target
          Target.parse(t)
        end
        if sr = @sample_rate
          raise ValidationError.new("#{context}: sample_rate must be > 0 (got #{sr})") if sr <= 0
        end
        if ch = @channels
          raise ValidationError.new("#{context}: channels must be 1 or 2 (got #{ch})") unless ch.in?(1, 2)
        end
      end

      def apply_to(cfg : Config) : Config
        cfg.max_duration_sec = @max_duration unless @max_duration.nil?
        cfg.min_duration_sec = @min_duration unless @min_duration.nil?
        cfg.max_file_size = @max_file_size unless @max_file_size.nil?
        cfg.max_ram_bytes = @max_ram unless @max_ram.nil?
        cfg.expected_sample_rate = @sample_rate unless @sample_rate.nil?
        cfg.expected_channels = @channels unless @channels.nil?
        cfg.require_mono = (@require_mono == true) unless @require_mono.nil?
        cfg.max_peak_db = @max_peak_db unless @max_peak_db.nil?
        cfg.max_true_peak_dbtp = @max_true_peak_dbtp unless @max_true_peak_dbtp.nil?
        cfg.min_lufs = @min_lufs unless @min_lufs.nil?
        cfg.max_lufs = @max_lufs unless @max_lufs.nil?
        cfg.min_rms_db = @min_rms_db unless @min_rms_db.nil?
        cfg.max_rms_db = @max_rms_db unless @max_rms_db.nil?
        cfg.forbid_clipping = (@forbid_clipping == true) unless @forbid_clipping.nil?
        cfg.max_dc_offset = @max_dc_offset unless @max_dc_offset.nil?
        cfg.max_leading_silence_ms = @max_leading_silence_ms unless @max_leading_silence_ms.nil?
        cfg.max_trailing_silence_ms = @max_trailing_silence_ms unless @max_trailing_silence_ms.nil?
        cfg.forbid_fake_stereo = (@forbid_fake_stereo == true) unless @forbid_fake_stereo.nil?
        cfg.min_stereo_correlation = @min_stereo_correlation unless @min_stereo_correlation.nil?
        cfg.max_loop_seam_db = @max_loop_seam_db unless @max_loop_seam_db.nil?
        cfg.max_loop_seam_rms_db = @max_loop_seam_rms_db unless @max_loop_seam_rms_db.nil?
        cfg.max_lra_lu = @max_lra_lu unless @max_lra_lu.nil?
        cfg.loop_globs = @loop_globs unless @loop_globs.nil?
        cfg.non_loop_globs = @non_loop_globs unless @non_loop_globs.nil?
        if t = @target
          cfg.target = Target.parse(t)
        end
        cfg.strict = (@strict == true) unless @strict.nil?
        cfg
      end
    end

    # Per-glob audio budget configuration (YAML or JSON) for `chime check --config`.
    class BudgetConfig
      include YAML::Serializable

      getter target : String?
      getter? strict : Bool?
      getter loop_globs : Array(String)?
      getter non_loop_globs : Array(String)?
      getter defaults : BudgetRule?
      getter rules : Array(BudgetRule) = [] of BudgetRule

      @[YAML::Field(ignore: true)]
      property config_dir : String = "."

      def initialize
      end

      def self.load(path : String) : BudgetConfig
        raise Error.new("Budget config '#{path}' not found") unless File.file?(path)
        raw = File.read(path)
        cfg = from_yaml(raw)
        cfg.config_dir = File.dirname(File.expand_path(path))
        cfg.validate!
        cfg
      rescue ex : YAML::ParseException
        raise ValidationError.new("Invalid budget config '#{path}': #{ex.message}")
      end

      def validate! : Nil
        if t = @target
          Target.parse(t)
        end
        @defaults.try(&.validate!("budget defaults", require_glob: false))
        @rules.each_with_index do |rule, idx|
          label = rule.name || "rules[#{idx}]"
          rule.validate!("budget rule '#{label}'", require_glob: true)
        end
      end

      def resolve_for(
        file_path : String,
        base_dirs : Array(String),
        cli_config : Config,
        cli_set : Set(Symbol),
      ) : Config
        eff = Config.new(jobs: cli_config.jobs)
        if t = @target
          eff.target = Target.parse(t)
        end
        eff.strict = (@strict == true) unless @strict.nil?
        eff.loop_globs = @loop_globs unless @loop_globs.nil?
        eff.non_loop_globs = @non_loop_globs unless @non_loop_globs.nil?
        eff.base_dir = cli_config.base_dir || base_dirs.first?

        if defs = @defaults
          eff = defs.apply_to(eff)
        end

        @rules.each do |rule|
          if rule.matches?(file_path, base_dirs)
            eff = rule.apply_to(eff)
          end
        end

        apply_cli_overrides(eff, cli_config, cli_set)
      end

      private def apply_cli_overrides(eff : Config, cli : Config, cli_set : Set(Symbol)) : Config
        eff.max_duration_sec = cli.max_duration_sec if cli_set.includes?(:max_duration)
        eff.min_duration_sec = cli.min_duration_sec if cli_set.includes?(:min_duration)
        eff.max_file_size = cli.max_file_size if cli_set.includes?(:max_file_size)
        eff.max_ram_bytes = cli.max_ram_bytes if cli_set.includes?(:max_ram)
        eff.expected_sample_rate = cli.expected_sample_rate if cli_set.includes?(:sample_rate)
        eff.expected_channels = cli.expected_channels if cli_set.includes?(:channels)
        eff.require_mono = cli.require_mono? if cli_set.includes?(:require_mono)
        eff.max_peak_db = cli.max_peak_db if cli_set.includes?(:max_peak)
        eff.max_true_peak_dbtp = cli.max_true_peak_dbtp if cli_set.includes?(:max_true_peak)
        eff.min_lufs = cli.min_lufs if cli_set.includes?(:min_lufs)
        eff.max_lufs = cli.max_lufs if cli_set.includes?(:max_lufs)
        eff.min_rms_db = cli.min_rms_db if cli_set.includes?(:min_rms)
        eff.max_rms_db = cli.max_rms_db if cli_set.includes?(:max_rms)
        eff.forbid_clipping = cli.forbid_clipping? if cli_set.includes?(:forbid_clipping)
        eff.max_dc_offset = cli.max_dc_offset if cli_set.includes?(:max_dc)
        eff.max_leading_silence_ms = cli.max_leading_silence_ms if cli_set.includes?(:max_leading_silence)
        eff.max_trailing_silence_ms = cli.max_trailing_silence_ms if cli_set.includes?(:max_trailing_silence)
        eff.forbid_fake_stereo = cli.forbid_fake_stereo? if cli_set.includes?(:forbid_fake_stereo)
        eff.min_stereo_correlation = cli.min_stereo_correlation if cli_set.includes?(:min_phase_correlation)
        eff.max_loop_seam_db = cli.max_loop_seam_db if cli_set.includes?(:max_loop_seam)
        eff.max_loop_seam_rms_db = cli.max_loop_seam_rms_db if cli_set.includes?(:max_loop_seam_rms)
        eff.max_lra_lu = cli.max_lra_lu if cli_set.includes?(:max_lra)
        eff.loop_globs = cli.loop_globs if cli_set.includes?(:loop_globs)
        eff.non_loop_globs = cli.non_loop_globs if cli_set.includes?(:non_loop_globs)
        eff.target = cli.target if cli_set.includes?(:target)
        eff.strict = true if cli.strict?
        eff
      end
    end
  end
end
