require "json"

module Chime
  struct CookOptions
    property format : Format
    property quality : Float32
    property bitrate : Int32?
    property mp3_quality : Int32
    property opus_profile : Codec::Opus::Profile
    property bit_depth : Int32
    property sample_rate : Int32?
    property channels : Int32?
    property? auto_mono : Bool
    property highpass_hz : Float64?
    property lowpass_hz : Float64?
    property eq_bands : Array(EQBand)
    property compressor : CompressorConfig?
    property loop_preroll_ms : Float64?
    property pitch_semitones : Float64?
    property preset : String?
    property? remove_dc : Bool
    property? trim_silence : Bool
    property trim_threshold_db : Float64
    property trim_pad_ms : Float64
    property trim_fade_ms : Float64
    property fade_in_ms : Float64?
    property fade_out_ms : Float64?
    property loop_crossfade_ms : Float64?
    property auto_loop_crossfade_ms : Float64?
    property target_lufs : Float64?
    property target_peak_db : Float64?
    property ceiling_db : Float64?
    property? true_peak_limit : Bool
    property? auto_headroom : Bool
    property? dither : Bool
    property? preserve_loop_markers : Bool
    property? verify_encoded : Bool

    def initialize(
      @format : Format = Format::OGG,
      @quality : Float32 = 0.6_f32,
      @bitrate : Int32? = nil,
      @mp3_quality : Int32 = Codec::MP3::DEFAULT_LAME_QUALITY,
      @opus_profile : Codec::Opus::Profile = Codec::Opus::Profile::Music,
      @bit_depth : Int32 = 16,
      @sample_rate : Int32? = nil,
      @channels : Int32? = nil,
      @auto_mono : Bool = false,
      @highpass_hz : Float64? = nil,
      @lowpass_hz : Float64? = nil,
      @eq_bands : Array(EQBand) = [] of EQBand,
      @compressor : CompressorConfig? = nil,
      @loop_preroll_ms : Float64? = nil,
      @pitch_semitones : Float64? = nil,
      @preset : String? = nil,
      @remove_dc : Bool = true,
      @trim_silence : Bool = false,
      @trim_threshold_db : Float64 = -60.0,
      @trim_pad_ms : Float64 = 10.0,
      @trim_fade_ms : Float64 = 5.0,
      @fade_in_ms : Float64? = nil,
      @fade_out_ms : Float64? = nil,
      @loop_crossfade_ms : Float64? = nil,
      @auto_loop_crossfade_ms : Float64? = nil,
      @target_lufs : Float64? = nil,
      @target_peak_db : Float64? = nil,
      @ceiling_db : Float64? = -1.0,
      @true_peak_limit : Bool = true,
      @auto_headroom : Bool = true,
      @dither : Bool = false,
      @preserve_loop_markers : Bool = true,
      @verify_encoded : Bool = true,
    )
    end
  end

  struct CookResult
    include JSON::Serializable

    getter input_path : String
    getter output_path : String
    getter info : AudioInfo
    getter metrics : SignalMetrics
    getter warnings : Array(String)

    def initialize(
      @input_path : String,
      @output_path : String,
      @info : AudioInfo,
      @metrics : SignalMetrics,
      @warnings : Array(String) = [] of String,
    )
    end
  end

  # Executes the deterministic DSP cooking pipeline and writes WAV/OGG/AIFF/MP3 outputs atomically.
  module Cooker
    def self.resolve_preset_options(
      options : CookOptions,
      custom_presets : Hash(String, PresetConfig)? = nil,
    ) : CookOptions
      preset_name = options.preset
      return options unless preset_name

      p = Presets.resolve(preset_name, custom: custom_presets)
      resolved = options
      resolved.highpass_hz = p.highpass_hz if resolved.highpass_hz.nil?
      resolved.lowpass_hz = p.lowpass_hz if resolved.lowpass_hz.nil?
      resolved.eq_bands = p.resolved_eq_bands + resolved.eq_bands
      resolved.compressor = p.resolved_compressor if resolved.compressor.nil?
      resolved.loop_preroll_ms = p.loop_preroll_ms if resolved.loop_preroll_ms.nil?
      resolved.pitch_semitones = p.pitch_semitones if resolved.pitch_semitones.nil?
      resolved.target_lufs = p.target_lufs if resolved.target_lufs.nil?
      resolved.target_peak_db = p.target_peak_db if resolved.target_peak_db.nil?
      resolved.ceiling_db = p.ceiling_db if !p.ceiling_db.nil? && resolved.ceiling_db == -1.0
      resolved.sample_rate = p.sample_rate if resolved.sample_rate.nil?
      if resolved.channels.nil?
        if p.mono? == true
          resolved.channels = 1
        elsif !p.channels.nil?
          resolved.channels = p.channels
        end
      end
      unless (am = p.auto_mono?).nil? || resolved.auto_mono?
        resolved.auto_mono = am
      end
      unless (ts = p.trim_silence?).nil? || resolved.trim_silence?
        resolved.trim_silence = ts
      end
      resolved.fade_in_ms = p.fade_in_ms if resolved.fade_in_ms.nil?
      resolved.fade_out_ms = p.fade_out_ms if resolved.fade_out_ms.nil?
      resolved.preset = nil
      resolved
    end

    def self.cook_buffer(buffer : AudioBuffer, options : CookOptions, is_loop : Bool = false) : AudioBuffer
      opts = options.preset ? resolve_preset_options(options) : options
      cur = opts.remove_dc? ? Transforms::Normalize.remove_dc(buffer) : buffer.clone

      if target_ch = opts.channels
        cur = Transforms::Channels.convert(cur, target_ch)
      elsif opts.auto_mono?
        cur = Transforms::Channels.auto_mono(cur)
      end

      if st = opts.pitch_semitones
        cur = Transforms::Pitch.shift(cur, st) if st.abs >= 1e-9
      end

      if target_sr = opts.sample_rate
        cur = Transforms::Resample.call(cur, target_sr)
      end

      preroll_ms = opts.loop_preroll_ms
      if preroll_ms && preroll_ms > 0.0
        if opts.trim_silence?
          cur = Transforms::Trim.trim_silence(
            cur,
            threshold_db: opts.trim_threshold_db,
            pad_ms: opts.trim_pad_ms,
            fade_ms: opts.trim_fade_ms
          )
        end

        fade_in = opts.fade_in_ms || 0.0
        fade_out = opts.fade_out_ms || 0.0
        if fade_in > 0.0 || fade_out > 0.0
          cur = Transforms::Fade.apply(cur, fade_in_ms: fade_in, fade_out_ms: fade_out)
        end

        xfade_ms = opts.loop_crossfade_ms || (is_loop ? opts.auto_loop_crossfade_ms : nil)
        if xms = xfade_ms
          cur = Transforms::Loop.crossfade_loop(cur, xms) if xms > 0.0
        end

        if has_stateful_mastering?(opts)
          cur = Transforms::Loop.with_preroll(cur, preroll_ms) do |wrapped|
            apply_stateful_mastering(wrapped, opts)
          end
        end

        cur = apply_loudness_and_limiting(cur, opts, loop_preroll_ms: preroll_ms)
      else
        cur = apply_filters(cur, opts)

        if opts.trim_silence?
          cur = Transforms::Trim.trim_silence(
            cur,
            threshold_db: opts.trim_threshold_db,
            pad_ms: opts.trim_pad_ms,
            fade_ms: opts.trim_fade_ms
          )
        end

        if comp = opts.compressor
          cur = Transforms::Compressor.call(cur, comp)
        end

        fade_in = opts.fade_in_ms || 0.0
        fade_out = opts.fade_out_ms || 0.0
        if fade_in > 0.0 || fade_out > 0.0
          cur = Transforms::Fade.apply(cur, fade_in_ms: fade_in, fade_out_ms: fade_out)
        end

        xfade_ms = opts.loop_crossfade_ms || (is_loop ? opts.auto_loop_crossfade_ms : nil)
        if xms = xfade_ms
          cur = Transforms::Loop.crossfade_loop(cur, xms) if xms > 0.0
        end

        cur = apply_loudness_and_limiting(cur, opts, loop_preroll_ms: nil)
      end

      cur
    end

    private def self.has_stateful_mastering?(opts : CookOptions) : Bool
      !opts.highpass_hz.nil? || !opts.lowpass_hz.nil? || !opts.eq_bands.empty? || !opts.compressor.nil?
    end

    private def self.apply_filters(buffer : AudioBuffer, opts : CookOptions) : AudioBuffer
      cur = buffer
      if hp_hz = opts.highpass_hz
        cur = Transforms::Filter.highpass(cur, cutoff_hz: hp_hz)
      end
      if lp_hz = opts.lowpass_hz
        cur = Transforms::Filter.lowpass(cur, cutoff_hz: lp_hz)
      end
      opts.eq_bands.each do |band|
        cur = Transforms::Filter.peaking_eq(cur, band)
      end
      cur
    end

    private def self.apply_stateful_mastering(buffer : AudioBuffer, opts : CookOptions) : AudioBuffer
      cur = apply_filters(buffer, opts)
      if comp = opts.compressor
        cur = Transforms::Compressor.call(cur, comp)
      end
      cur
    end

    private def self.apply_loudness_and_limiting(
      buffer : AudioBuffer,
      opts : CookOptions,
      loop_preroll_ms : Float64? = nil,
    ) : AudioBuffer
      cur = buffer
      if lufs = opts.target_lufs
        cur = Transforms::Normalize.normalize_lufs(
          cur,
          target_lufs: lufs,
          ceiling_dbfs: opts.ceiling_db,
          true_peak: opts.true_peak_limit?,
          loop_preroll_ms: loop_preroll_ms
        )
      elsif peak_db = opts.target_peak_db
        cur = Transforms::Normalize.normalize_peak(cur, target_dbfs: peak_db)
        if ceil = opts.ceiling_db
          cur = Transforms::Normalize.limit(
            cur,
            ceiling_dbfs: ceil,
            true_peak: opts.true_peak_limit?,
            loop_preroll_ms: loop_preroll_ms
          )
        end
      elsif ceil = opts.ceiling_db
        cur = Transforms::Normalize.limit(
          cur,
          ceiling_dbfs: ceil,
          true_peak: opts.true_peak_limit?,
          loop_preroll_ms: loop_preroll_ms
        )
      end
      cur
    end

    def self.cook_file(input_path : String, output_path : String, options : CookOptions = CookOptions.new) : CookResult
      src_info, buf = Chime.inspect_and_read(input_path)
      loop_flag = Chime.loop_asset?(input_path, src_info) || Chime.loop_asset?(output_path)
      cook_buffer_to_file(
        buf,
        output_path,
        options,
        input_label: input_path,
        src_loop_region: src_info.loop_region,
        src_frames: buf.frames.to_i64,
        is_loop: loop_flag
      )
    end

    def self.cook_buffer_to_file(
      buffer : AudioBuffer,
      output_path : String,
      options : CookOptions = CookOptions.new,
      input_label : String = "<buffer>",
      src_loop_region : LoopRegion? = nil,
      src_frames : Int64? = nil,
      is_loop : Bool? = nil,
      custom_presets : Hash(String, PresetConfig)? = nil,
    ) : CookResult
      opts = options.preset ? resolve_preset_options(options, custom_presets: custom_presets) : options
      warnings = [] of String
      loop_flag = is_loop.nil? ? Chime.loop_asset?(output_path) : is_loop

      if buffer.frames == 0
        warnings << "Input audio '#{input_label}' has 0 frames"
      end

      cooked = cook_buffer(buffer, opts, is_loop: loop_flag)
      if opts.trim_silence? && cooked.frames == 0 && buffer.frames > 0
        warnings << "Silence trimming removed all frames from '#{input_label}'"
      end

      xfade_ms = opts.loop_crossfade_ms || (loop_flag ? opts.auto_loop_crossfade_ms : nil)
      orig_frames = src_frames || buffer.frames.to_i64
      out_loop = if opts.preserve_loop_markers? && (src_lr = src_loop_region) && !opts.trim_silence? && (xfade_ms.nil? || xfade_ms <= 0.0)
                   scale = orig_frames > 0 ? (cooked.frames.to_f64 / orig_frames.to_f64) : 1.0
                   s_f = Math.min(cooked.frames.to_i64, (src_lr.start_frame.to_f64 * scale).round.to_i64)
                   e_f = Math.min(cooked.frames.to_i64, (src_lr.end_frame.to_f64 * scale).round.to_i64)
                   e_f >= s_f ? LoopRegion.new(s_f, e_f) : nil
                 end

      encoded_bytes = encode_in_memory(cooked, opts, out_loop)
      metrics = if opts.verify_encoded?
                  if opts.format.mp3? && !Codec::MP3.decode_supported?
                    warnings << "Skipping post-encode MP3 verification (chime built with -Dwithout_mpg123)"
                    Analyzer.analyze(cooked, loop_region: out_loop)
                  elsif opts.format.opus? && !Codec::Opus.decode_supported?
                    warnings << "Skipping post-encode Opus verification (chime built with -Dwithout_opus)"
                    Analyzer.analyze(cooked, loop_region: out_loop)
                  else
                    encoded_buf = Codec.decode(encoded_bytes, format: opts.format, filename: output_path)
                    if (ceil = opts.ceiling_db) && opts.format.lossy? && opts.auto_headroom?
                      backoff_db = 0.0
                      2.times do
                        peak_db, tp_db, clips = Analyzer.measure_peak_stats(encoded_buf, compute_true_peak: opts.true_peak_limit?)
                        break unless peak_stats_exceed_ceiling?(peak_db, tp_db, clips, ceil, opts.true_peak_limit?)
                        measured_peak = opts.true_peak_limit? ? Math.max(peak_db, tp_db) : peak_db
                        overshoot = Math.max(0.0, measured_peak - ceil)
                        step = overshoot > 0.0 ? (overshoot + 0.15) : 0.2
                        backoff_db = Math.min(3.0, backoff_db + step)
                        adjusted = Transforms::Normalize.limit(
                          cooked,
                          ceiling_dbfs: ceil - backoff_db,
                          true_peak: opts.true_peak_limit?,
                          loop_preroll_ms: opts.loop_preroll_ms
                        )
                        encoded_bytes = encode_in_memory(adjusted, opts, out_loop)
                        encoded_buf = Codec.decode(encoded_bytes, format: opts.format, filename: output_path)
                      end
                    end

                    analyzed = Analyzer.analyze(encoded_buf, loop_region: out_loop)
                    if ceil = opts.ceiling_db
                      if analyzed.peak_dbfs > ceil + 0.1
                        warnings << "Encoded #{opts.format.label.upcase} peak (#{analyzed.peak_dbfs.round(2)} dBFS) exceeded ceiling (#{ceil.round(2)} dBFS)"
                      end
                      if opts.true_peak_limit? && analyzed.true_peak_dbtp > ceil + 0.1
                        warnings << "Encoded #{opts.format.label.upcase} true peak (#{analyzed.true_peak_dbtp.round(2)} dBTP) exceeded ceiling (#{ceil.round(2)} dBTP)"
                      end
                      if analyzed.clipping_samples > 0
                        warnings << "Encoded #{opts.format.label.upcase} contains #{analyzed.clipping_samples} clipping sample(s)"
                      end
                    end
                    analyzed
                  end
                else
                  Analyzer.analyze(cooked, loop_region: out_loop)
                end

      Chime.write_atomic_bytes(output_path, encoded_bytes)
      info = Codec.inspect(encoded_bytes, filename: output_path, format: opts.format)

      CookResult.new(
        input_path: input_label,
        output_path: output_path,
        info: info,
        metrics: metrics,
        warnings: warnings
      )
    end

    def self.cook_directory(
      input_dir : String,
      output_dir : String,
      options : CookOptions = CookOptions.new,
      jobs : Int32 = Parallel.default_jobs,
    ) : Array(CookResult)
      unless Dir.exists?(input_dir)
        raise ValidationError.new("Input directory does not exist: #{input_dir}")
      end

      files = Inspector.collect_files([input_dir])
      base_path = Path[File.expand_path(input_dir)]
      seen_dests = {} of String => String
      pairs = files.map do |input_path|
        rel = Path[File.expand_path(input_path)].relative_to(base_path).to_s
        rel_dir = File.dirname(rel)
        dest_dir = rel_dir == "." ? output_dir : File.join(output_dir, rel_dir)
        stem = File.basename(input_path, File.extname(input_path))
        dest_path = File.join(dest_dir, "#{stem}#{options.format.extension}")
        canon_dest = File.expand_path(dest_path)
        if prev_src = seen_dests[canon_dest]?
          raise ValidationError.new("Output collision in cook_directory: '#{prev_src}' and '#{input_path}' both target '#{dest_path}'")
        end
        seen_dests[canon_dest] = input_path
        {input_path, dest_path}
      end

      Parallel.map(pairs, jobs: jobs) do |(src, dst)|
        cook_file(src, dst, options)
      end
    end

    private def self.encode_in_memory(
      buffer : AudioBuffer,
      options : CookOptions,
      loop_region : LoopRegion? = nil,
    ) : Bytes
      Codec.encode(
        buffer,
        format: options.format,
        quality: options.quality,
        bit_depth: options.bit_depth,
        dither: options.dither?,
        loop_region: loop_region,
        bitrate: options.bitrate,
        mp3_quality: options.mp3_quality,
        opus_profile: options.opus_profile
      )
    end

    private def self.peak_stats_exceed_ceiling?(
      peak_dbfs : Float64,
      true_peak_dbtp : Float64,
      clipping_samples : Int64,
      ceil : Float64,
      check_true_peak : Bool,
    ) : Bool
      peak_dbfs > ceil + 0.1 ||
        (check_true_peak && true_peak_dbtp > ceil + 0.1) ||
        clipping_samples > 0
    end
  end
end
