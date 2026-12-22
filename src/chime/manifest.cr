require "json"
require "yaml"

module Chime
  # Declarative `chime.yml` audio pipeline and budget configuration.
  class Manifest
    include YAML::Serializable

    class BudgetFields
      include YAML::Serializable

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
      getter loop_globs : Array(String)?
      getter non_loop_globs : Array(String)?
      getter? strict : Bool?

      def initialize
      end
    end

    module CookFields
      getter format : String?
      @[YAML::Field(converter: Chime::YamlFloatConverter)]
      getter quality : Float64?
      getter bitrate : Int32?
      getter mp3_quality : Int32?
      getter opus_profile : String?
      getter bit_depth : Int32?
      getter sample_rate : Int32?
      getter channels : Int32?
      getter? mono : Bool?
      getter? auto_mono : Bool?
      getter preset : String?
      @[YAML::Field(converter: Chime::YamlFloatConverter)]
      getter highpass_hz : Float64?
      @[YAML::Field(converter: Chime::YamlFloatConverter)]
      getter lowpass_hz : Float64?
      getter eq : Array(EQBand | String)?
      getter compress : CompressorConfig | String?
      getter compress_mode : String?
      @[YAML::Field(converter: Chime::YamlFloatConverter)]
      getter loop_preroll_ms : Float64?
      @[YAML::Field(converter: Chime::YamlFloatConverter)]
      getter pitch_semitones : Float64?
      getter? remove_dc : Bool?
      getter? trim_silence : Bool?
      @[YAML::Field(converter: Chime::YamlFloatConverter)]
      getter trim_threshold_db : Float64?
      @[YAML::Field(converter: Chime::YamlFloatConverter)]
      getter trim_pad_ms : Float64?
      @[YAML::Field(converter: Chime::YamlFloatConverter)]
      getter trim_fade_ms : Float64?
      @[YAML::Field(converter: Chime::YamlFloatConverter)]
      getter fade_in_ms : Float64?
      @[YAML::Field(converter: Chime::YamlFloatConverter)]
      getter fade_out_ms : Float64?
      @[YAML::Field(converter: Chime::YamlFloatConverter)]
      getter loop_crossfade_ms : Float64?
      @[YAML::Field(converter: Chime::YamlFloatConverter)]
      getter auto_loop_crossfade_ms : Float64?
      @[YAML::Field(converter: Chime::YamlFloatConverter)]
      getter target_lufs : Float64?
      @[YAML::Field(converter: Chime::YamlFloatConverter)]
      getter target_peak_db : Float64?
      @[YAML::Field(converter: Chime::YamlFloatConverter)]
      getter ceiling_db : Float64?
      getter? no_limiter : Bool?
      getter? true_peak_limit : Bool?
      getter? auto_headroom : Bool?
      getter? dither : Bool?
      getter? preserve_loop_markers : Bool?
      getter? verify_encoded : Bool?
      @[YAML::Field(converter: Chime::YamlFloatConverter)]
      getter bpm : Float64?
      getter beat_count : Int32?
      getter bar_beats : Int32?
      @[YAML::Field(converter: Chime::YamlFloatConverter)]
      getter start_sec : Float64?
      @[YAML::Field(converter: Chime::YamlFloatConverter)]
      getter duration_sec : Float64?
      @[YAML::Field(converter: Chime::YamlFloatConverter)]
      getter end_sec : Float64?
      getter? snap_zero_crossing : Bool?
      @[YAML::Field(converter: Chime::YamlFloatConverter)]
      getter snap_window_ms : Float64?
      getter? skip_crossfade_if_looped : Bool?
      getter? respect_chime_tags : Bool?
      getter? write_chime_tags : Bool?
      getter loop_globs : Array(String)?
      getter non_loop_globs : Array(String)?
      getter? emit_randomizer : Bool?
      getter randomizer_mode : String?
      @[YAML::Field(converter: Chime::YamlFloatConverter)]
      getter random_pitch : Float64?
      @[YAML::Field(converter: Chime::YamlFloatConverter)]
      getter random_volume_offset_db : Float64?
      getter group_suffix_regex : String?
      getter output_suffix : String?
      getter budgets : BudgetFields?

      def validate_fields!(context : String) : Nil
        if fmt = format
          parsed = Format.parse(fmt)
          unless parsed.writable?
            raise ValidationError.new("#{context}: output format '#{fmt}' is decode-only")
          end
        end
        if q = quality
          raise ValidationError.new("#{context}: quality must be in [-0.1, 1.0] (got #{q})") if q < -0.1 || q > 1.0
        end
        if br = bitrate
          is_opus = format.try(&.strip.downcase.lstrip('.')) == "opus"
          min_kbps = is_opus ? 6 : 8
          max_kbps = is_opus ? 510 : 320
          raise ValidationError.new("#{context}: bitrate must be in [#{min_kbps}, #{max_kbps}] kbps (got #{br})") if br < min_kbps || br > max_kbps
        end
        if mq = mp3_quality
          raise ValidationError.new("#{context}: mp3_quality must be in [0, 9] (got #{mq})") if mq < 0 || mq > 9
        end
        if op = opus_profile
          Codec::Opus::Profile.parse(op)
        end
        if bd = bit_depth
          raise ValidationError.new("#{context}: bit_depth must be 16, 24, or 32 (got #{bd})") unless bd.in?(16, 24, 32)
        end
        if sr = sample_rate
          raise ValidationError.new("#{context}: sample_rate must be > 0 (got #{sr})") if sr <= 0
        end
        if ch = channels
          raise ValidationError.new("#{context}: channels must be 1 or 2 (got #{ch})") unless ch.in?(1, 2)
        end
        if rm = randomizer_mode
          Godot::RandomizerEmitter::PlaybackMode.parse(rm)
        end
        if rp = random_pitch
          raise ValidationError.new("#{context}: random_pitch must be >= 1.0 (got #{rp})") if rp < 1.0
        end
        if hz = highpass_hz
          raise ValidationError.new("#{context}: highpass_hz must be > 0 (got #{hz})") if hz <= 0.0
        end
        if lhz = lowpass_hz
          raise ValidationError.new("#{context}: lowpass_hz must be > 0 (got #{lhz})") if lhz <= 0.0
        end
        resolved_eq_bands("#{context}: eq")
        resolved_compressor("#{context}: compress")
        if cm = compress_mode
          CompressorDetector.parse(cm)
        end
        if pre = loop_preroll_ms
          raise ValidationError.new("#{context}: loop_preroll_ms must be >= 0 (got #{pre})") if pre < 0.0
        end
        if st = pitch_semitones
          unless st.finite? && st >= -48.0 && st <= 48.0
            raise ValidationError.new("#{context}: pitch_semitones must be in [-48, 48] (got #{st})")
          end
        end
        if b = bpm
          raise ValidationError.new("#{context}: bpm must be > 0 (got #{b})") unless b.finite? && b > 0.0
        end
        if bc = beat_count
          raise ValidationError.new("#{context}: beat_count must be > 0 (got #{bc})") unless bc > 0
        end
        if bb = bar_beats
          raise ValidationError.new("#{context}: bar_beats must be >= 2 (got #{bb})") unless bb >= 2
        end
        if !duration_sec.nil? && !end_sec.nil?
          raise ValidationError.new("#{context}: cannot specify both duration_sec and end_sec")
        end
        if s_sec = start_sec
          raise ValidationError.new("#{context}: start_sec must be >= 0 (got #{s_sec})") unless s_sec.finite? && s_sec >= 0.0
        end
        if d_sec = duration_sec
          raise ValidationError.new("#{context}: duration_sec must be > 0 (got #{d_sec})") unless d_sec.finite? && d_sec > 0.0
        end
        if e_sec = end_sec
          raise ValidationError.new("#{context}: end_sec must be > 0 (got #{e_sec})") unless e_sec.finite? && e_sec > 0.0
          if (s_sec = start_sec) && e_sec <= s_sec
            raise ValidationError.new("#{context}: end_sec (#{e_sec}) must be > start_sec (#{s_sec})")
          end
        end
        if sw = snap_window_ms
          raise ValidationError.new("#{context}: snap_window_ms must be >= 0 (got #{sw})") unless sw.finite? && sw >= 0.0
        end
        if rx = group_suffix_regex
          begin
            Regex.new(rx)
          rescue ex : ArgumentError
            raise ValidationError.new("#{context}: invalid group_suffix_regex '#{rx}': #{ex.message}")
          end
        end
        [
          {"trim_pad_ms", trim_pad_ms},
          {"trim_fade_ms", trim_fade_ms},
          {"fade_in_ms", fade_in_ms},
          {"fade_out_ms", fade_out_ms},
          {"loop_crossfade_ms", loop_crossfade_ms},
          {"auto_loop_crossfade_ms", auto_loop_crossfade_ms},
        ].each do |(field_name, val)|
          if num = val
            raise ValidationError.new("#{context}: #{field_name} must be >= 0 (got #{num})") if num < 0.0
          end
        end
      end

      def resolved_eq_bands(context : String = "eq") : Array(EQBand)
        bands = [] of EQBand
        if list = eq
          list.each do |item|
            band = case item
                   when EQBand then item
                   when String then EQBand.parse(item)
                   else             raise ValidationError.new("#{context}: invalid eq entry")
                   end
            band.validate!(context)
            bands << band
          end
        end
        bands
      end

      def resolved_compressor(context : String = "compress") : CompressorConfig?
        det = (cm = compress_mode) ? CompressorDetector.parse(cm) : nil
        comp = compress
        return unless comp
        cfg = case comp
              when CompressorConfig
                det ? comp.with_detector(det) : comp
              when String
                CompressorConfig.parse(comp, detector: det || CompressorDetector::RMS)
              else
                raise ValidationError.new("#{context}: invalid compress entry")
              end
        cfg.validate!(context)
        cfg
      end
    end

    class Defaults
      include YAML::Serializable
      include CookFields

      def initialize
      end
    end

    class SetEntry
      include YAML::Serializable
      include CookFields

      getter name : String
      getter source : String
      getter output : String

      def initialize(@name : String, @source : String, @output : String)
      end
    end

    struct CookManifestReport
      include JSON::Serializable

      getter sets_cooked : Int32
      getter files_cooked : Int32
      getter randomizers_emitted : Int32
      getter results : Array(CookResult)
      getter randomizer_paths : Array(String)

      def initialize(
        @sets_cooked : Int32,
        @files_cooked : Int32,
        @randomizers_emitted : Int32,
        @results : Array(CookResult),
        @randomizer_paths : Array(String),
      )
      end
    end

    getter version : Int32
    getter target : String?
    getter res_root : String?
    getter loop_globs : Array(String)?
    getter non_loop_globs : Array(String)?
    getter presets : Hash(String, PresetConfig)?
    getter defaults : Defaults?
    getter sets : Array(SetEntry)

    def self.load(path : String) : Manifest
      raise Error.new("Manifest '#{path}' not found") unless File.file?(path)
      raw = begin
        File.read(path)
      rescue ex : File::Error
        raise Error.new("Cannot read manifest '#{path}': #{ex.message}")
      end
      manifest = from_yaml(raw)
      manifest.validate!
      manifest
    rescue ex : YAML::ParseException
      raise ValidationError.new("Invalid YAML in '#{path}': #{ex.message}")
    end

    def validate! : Nil
      raise ValidationError.new("Unsupported manifest version #{@version} (expected 1)") unless @version == 1
      if t = @target
        Target.parse(t)
      end
      @presets.try do |map|
        map.each { |k, v| v.validate!("manifest preset '#{k}'") }
      end
      @defaults.try(&.validate_fields!("manifest defaults"))
      @sets.each do |entry|
        entry.validate_fields!("manifest set '#{entry.name}'")
        if pname = entry.preset
          Presets.resolve(pname, custom: @presets)
        end
      end
      if dpname = @defaults.try(&.preset)
        Presets.resolve(dpname, custom: @presets)
      end
    end

    def cook(manifest_path : String, jobs : Int32 = Parallel.default_jobs) : CookManifestReport
      base_dir = File.dirname(File.expand_path(manifest_path))
      eff_res_root = if rr = @res_root
                       File.expand_path(rr, base_dir)
                     else
                       base_dir
                     end

      all_results = [] of CookResult
      all_randomizers = [] of String

      @sets.each do |entry|
        src_abs = File.expand_path(entry.source, base_dir)
        out_abs = File.expand_path(entry.output, base_dir)
        cook_base_dir = File.directory?(src_abs) ? src_abs : base_dir
        cook_opts = resolve_cook_options(entry, base_dir: cook_base_dir)

        if File.directory?(src_abs)
          results = Cooker.cook_directory(src_abs, out_abs, cook_opts, jobs: jobs)
          all_results.concat(results)
          if resolve_bool(entry.emit_randomizer?, @defaults.try(&.emit_randomizer?), false)
            rand_opts = resolve_randomizer_options(entry)
            all_randomizers.concat(
              Godot::RandomizerEmitter.emit_for_directory(out_abs, eff_res_root, options: rand_opts)
            )
          end
        elsif File.file?(src_abs)
          dest_file = if Dir.exists?(out_abs) || File.extname(out_abs).empty?
                        stem = File.basename(src_abs, File.extname(src_abs))
                        File.join(out_abs, "#{stem}#{cook_opts.format.extension}")
                      else
                        out_abs
                      end
          all_results << Cooker.cook_file(src_abs, dest_file, cook_opts)
        else
          raise ValidationError.new("Manifest set '#{entry.name}' source does not exist: #{src_abs}")
        end
      end

      CookManifestReport.new(
        sets_cooked: @sets.size,
        files_cooked: all_results.size,
        randomizers_emitted: all_randomizers.size,
        results: all_results,
        randomizer_paths: all_randomizers.sort!
      )
    end

    def check(
      manifest_path : String,
      strict : Bool = false,
      jobs : Int32 = Parallel.default_jobs,
    ) : Checker::Report
      base_dir = File.dirname(File.expand_path(manifest_path))
      parsed_target = @target.try { |target_str| Target.parse(target_str) }

      total_files = 0
      all_issues = [] of AuditIssue
      all_passed = true

      @sets.each do |entry|
        out_abs = File.expand_path(entry.output, base_dir)
        check_base_dir = Dir.exists?(out_abs) ? out_abs : File.dirname(out_abs)
        cfg = resolve_check_config(entry, parsed_target, strict: strict, jobs: jobs, base_dir: check_base_dir)
        rep = Checker.run([out_abs], cfg)
        total_files += rep.files_checked
        all_issues.concat(rep.issues)
        all_passed = false unless rep.passed?
      end

      error_count = all_issues.count(&.severity.error?)
      warning_count = all_issues.count(&.severity.warning?)

      Checker::Report.new(
        files_checked: total_files,
        error_count: error_count,
        warning_count: warning_count,
        passed: all_passed,
        issues: all_issues
      )
    end

    private def resolve_cook_options(entry : SetEntry, base_dir : String? = nil) : CookOptions
      d = @defaults
      preset_name = entry.preset || d.try(&.preset)
      p = preset_name ? Presets.resolve(preset_name, custom: @presets) : nil

      fmt_str = entry.format || d.try(&.format) || "ogg"
      fmt = Format.parse(fmt_str)
      quality = (entry.quality || d.try(&.quality) || 0.6).to_f32
      bitrate = entry.bitrate || d.try(&.bitrate)
      mp3_quality = entry.mp3_quality || d.try(&.mp3_quality) || Codec::MP3::DEFAULT_LAME_QUALITY
      opus_profile_str = entry.opus_profile || d.try(&.opus_profile)
      opus_profile = opus_profile_str ? Codec::Opus::Profile.parse(opus_profile_str) : Codec::Opus::Profile::Music
      bit_depth = entry.bit_depth || d.try(&.bit_depth) || 16
      sample_rate = entry.sample_rate || d.try(&.sample_rate) || p.try(&.sample_rate)
      is_mono = resolve_bool(entry.mono?, d.try(&.mono?), p.try(&.mono?) || false)
      channels = is_mono ? 1 : (entry.channels || d.try(&.channels) || p.try(&.channels))
      no_limiter = resolve_bool(entry.no_limiter?, d.try(&.no_limiter?), false)
      ceiling_db = no_limiter ? nil : (entry.ceiling_db || d.try(&.ceiling_db) || p.try(&.ceiling_db) || -1.0)

      eq_bands = [] of EQBand
      eq_bands.concat(p.resolved_eq_bands) if p
      if d_bands = d.try(&.resolved_eq_bands)
        eq_bands.concat(d_bands)
      end
      eq_bands.concat(entry.resolved_eq_bands)

      compressor = entry.resolved_compressor || d.try(&.resolved_compressor) || p.try(&.resolved_compressor)
      if compressor && (cm = entry.compress_mode || d.try(&.compress_mode))
        compressor = compressor.with_detector(CompressorDetector.parse(cm))
      end

      CookOptions.new(
        format: fmt,
        quality: quality,
        bitrate: bitrate,
        mp3_quality: mp3_quality,
        opus_profile: opus_profile,
        bit_depth: bit_depth,
        sample_rate: sample_rate,
        channels: channels,
        auto_mono: resolve_bool(entry.auto_mono?, d.try(&.auto_mono?), p.try(&.auto_mono?) || false),
        highpass_hz: entry.highpass_hz || d.try(&.highpass_hz) || p.try(&.highpass_hz),
        lowpass_hz: entry.lowpass_hz || d.try(&.lowpass_hz) || p.try(&.lowpass_hz),
        eq_bands: eq_bands,
        compressor: compressor,
        loop_preroll_ms: entry.loop_preroll_ms || d.try(&.loop_preroll_ms) || p.try(&.loop_preroll_ms),
        pitch_semitones: entry.pitch_semitones || d.try(&.pitch_semitones) || p.try(&.pitch_semitones),
        remove_dc: resolve_bool(entry.remove_dc?, d.try(&.remove_dc?), true),
        trim_silence: resolve_bool(entry.trim_silence?, d.try(&.trim_silence?), p.try(&.trim_silence?) || false),
        trim_threshold_db: entry.trim_threshold_db || d.try(&.trim_threshold_db) || -60.0,
        trim_pad_ms: entry.trim_pad_ms || d.try(&.trim_pad_ms) || 10.0,
        trim_fade_ms: entry.trim_fade_ms || d.try(&.trim_fade_ms) || 5.0,
        fade_in_ms: entry.fade_in_ms || d.try(&.fade_in_ms) || p.try(&.fade_in_ms),
        fade_out_ms: entry.fade_out_ms || d.try(&.fade_out_ms) || p.try(&.fade_out_ms),
        loop_crossfade_ms: entry.loop_crossfade_ms || d.try(&.loop_crossfade_ms),
        auto_loop_crossfade_ms: entry.auto_loop_crossfade_ms || d.try(&.auto_loop_crossfade_ms),
        target_lufs: entry.target_lufs || d.try(&.target_lufs) || p.try(&.target_lufs),
        target_peak_db: entry.target_peak_db || d.try(&.target_peak_db) || p.try(&.target_peak_db),
        ceiling_db: ceiling_db,
        true_peak_limit: resolve_bool(entry.true_peak_limit?, d.try(&.true_peak_limit?), true),
        auto_headroom: resolve_bool(entry.auto_headroom?, d.try(&.auto_headroom?), true),
        dither: resolve_bool(entry.dither?, d.try(&.dither?), false),
        preserve_loop_markers: resolve_bool(entry.preserve_loop_markers?, d.try(&.preserve_loop_markers?), true),
        verify_encoded: resolve_bool(entry.verify_encoded?, d.try(&.verify_encoded?), true),
        bpm: entry.bpm || d.try(&.bpm),
        beat_count: entry.beat_count || d.try(&.beat_count),
        bar_beats: entry.bar_beats || d.try(&.bar_beats),
        start_sec: entry.start_sec || d.try(&.start_sec),
        duration_sec: entry.duration_sec || d.try(&.duration_sec),
        end_sec: entry.end_sec || d.try(&.end_sec),
        snap_zero_crossing: resolve_bool(entry.snap_zero_crossing?, d.try(&.snap_zero_crossing?), false),
        snap_window_ms: entry.snap_window_ms || d.try(&.snap_window_ms) || 25.0,
        skip_crossfade_if_looped: resolve_bool(entry.skip_crossfade_if_looped?, d.try(&.skip_crossfade_if_looped?), false),
        respect_chime_tags: resolve_bool(entry.respect_chime_tags?, d.try(&.respect_chime_tags?), false),
        write_chime_tags: resolve_bool(entry.write_chime_tags?, d.try(&.write_chime_tags?), true),
        loop_globs: entry.loop_globs || entry.budgets.try(&.loop_globs) || d.try(&.loop_globs) || d.try(&.budgets).try(&.loop_globs) || @loop_globs,
        non_loop_globs: entry.non_loop_globs || entry.budgets.try(&.non_loop_globs) || d.try(&.non_loop_globs) || d.try(&.budgets).try(&.non_loop_globs) || @non_loop_globs,
        base_dir: base_dir
      )
    end

    private def resolve_randomizer_options(entry : SetEntry) : Godot::RandomizerEmitter::Options
      d = @defaults
      mode_str = entry.randomizer_mode || d.try(&.randomizer_mode)
      mode = mode_str ? Godot::RandomizerEmitter::PlaybackMode.parse(mode_str) : Godot::RandomizerEmitter::PlaybackMode::RandomNoRepeats
      pitch = entry.random_pitch || d.try(&.random_pitch) || 1.1
      vol = entry.random_volume_offset_db || d.try(&.random_volume_offset_db) || 0.0
      rx = entry.group_suffix_regex || d.try(&.group_suffix_regex)
      suffix = entry.output_suffix || d.try(&.output_suffix) || ""

      Godot::RandomizerEmitter::Options.new(
        playback_mode: mode,
        random_pitch: pitch,
        random_volume_offset_db: vol,
        group_suffix_regex: rx,
        output_suffix: suffix
      )
    end

    private def resolve_check_config(
      entry : SetEntry,
      target : Target?,
      strict : Bool,
      jobs : Int32,
      base_dir : String? = nil,
    ) : Checker::Config
      sb = entry.budgets
      db = @defaults.try(&.budgets)

      Checker::Config.new(
        max_duration_sec: sb.try(&.max_duration) || db.try(&.max_duration),
        min_duration_sec: sb.try(&.min_duration) || db.try(&.min_duration),
        max_file_size: sb.try(&.max_file_size) || db.try(&.max_file_size),
        max_ram_bytes: sb.try(&.max_ram) || db.try(&.max_ram),
        expected_sample_rate: sb.try(&.sample_rate) || db.try(&.sample_rate),
        expected_channels: sb.try(&.channels) || db.try(&.channels),
        require_mono: resolve_bool(sb.try(&.require_mono?), db.try(&.require_mono?), false),
        max_peak_db: sb.try(&.max_peak_db) || db.try(&.max_peak_db),
        max_true_peak_dbtp: sb.try(&.max_true_peak_dbtp) || db.try(&.max_true_peak_dbtp),
        min_lufs: sb.try(&.min_lufs) || db.try(&.min_lufs),
        max_lufs: sb.try(&.max_lufs) || db.try(&.max_lufs),
        min_rms_db: sb.try(&.min_rms_db) || db.try(&.min_rms_db),
        max_rms_db: sb.try(&.max_rms_db) || db.try(&.max_rms_db),
        forbid_clipping: resolve_bool(sb.try(&.forbid_clipping?), db.try(&.forbid_clipping?), false),
        max_dc_offset: sb.try(&.max_dc_offset) || db.try(&.max_dc_offset),
        max_leading_silence_ms: sb.try(&.max_leading_silence_ms) || db.try(&.max_leading_silence_ms),
        max_trailing_silence_ms: sb.try(&.max_trailing_silence_ms) || db.try(&.max_trailing_silence_ms),
        forbid_fake_stereo: resolve_bool(sb.try(&.forbid_fake_stereo?), db.try(&.forbid_fake_stereo?), false),
        min_stereo_correlation: sb.try(&.min_stereo_correlation) || db.try(&.min_stereo_correlation),
        max_loop_seam_db: sb.try(&.max_loop_seam_db) || db.try(&.max_loop_seam_db),
        max_loop_seam_rms_db: sb.try(&.max_loop_seam_rms_db) || db.try(&.max_loop_seam_rms_db),
        max_lra_lu: sb.try(&.max_lra_lu) || db.try(&.max_lra_lu),
        loop_globs: sb.try(&.loop_globs) || entry.loop_globs || db.try(&.loop_globs) || @defaults.try(&.loop_globs) || @loop_globs,
        non_loop_globs: sb.try(&.non_loop_globs) || entry.non_loop_globs || db.try(&.non_loop_globs) || @defaults.try(&.non_loop_globs) || @non_loop_globs,
        base_dir: base_dir,
        target: target,
        strict: strict || resolve_bool(sb.try(&.strict?), db.try(&.strict?), false),
        jobs: jobs
      )
    end

    private def resolve_bool(primary : Bool?, fallback : Bool?, default : Bool) : Bool
      return primary unless primary.nil?
      return fallback unless fallback.nil?
      default
    end
  end
end
