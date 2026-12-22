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
    property bpm : Float64?
    property beat_count : Int32?
    property bar_beats : Int32?
    property start_sec : Float64?
    property duration_sec : Float64?
    property end_sec : Float64?
    property? snap_zero_crossing : Bool
    property snap_window_ms : Float64
    property? skip_crossfade_if_looped : Bool
    property? respect_chime_tags : Bool
    property? write_chime_tags : Bool
    property loop_globs : Array(String)?
    property non_loop_globs : Array(String)?
    property base_dir : String?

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
      @bpm : Float64? = nil,
      @beat_count : Int32? = nil,
      @bar_beats : Int32? = nil,
      @start_sec : Float64? = nil,
      @duration_sec : Float64? = nil,
      @end_sec : Float64? = nil,
      @snap_zero_crossing : Bool = false,
      @snap_window_ms : Float64 = 25.0,
      @skip_crossfade_if_looped : Bool = false,
      @respect_chime_tags : Bool = false,
      @write_chime_tags : Bool = true,
      @loop_globs : Array(String)? = nil,
      @non_loop_globs : Array(String)? = nil,
      @base_dir : String? = nil,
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
    getter? skipped_crossfade : Bool
    getter? skipped_limiting : Bool

    def initialize(
      @input_path : String,
      @output_path : String,
      @info : AudioInfo,
      @metrics : SignalMetrics,
      @warnings : Array(String) = [] of String,
      @skipped_crossfade : Bool = false,
      @skipped_limiting : Bool = false,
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

    def self.cook_buffer(
      buffer : AudioBuffer,
      options : CookOptions,
      is_loop : Bool = false,
      loop_start_frame : Int64 = 0_i64,
    ) : AudioBuffer
      cook_buffer_with_state(buffer, options, is_loop: is_loop, loop_start_frame: loop_start_frame)[0]
    end

    private def self.cook_buffer_with_state(
      buffer : AudioBuffer,
      options : CookOptions,
      is_loop : Bool = false,
      loop_start_frame : Int64 = 0_i64,
    ) : {AudioBuffer, Bool}
      opts = options.preset ? resolve_preset_options(options) : options
      unless opts.snap_window_ms.finite? && opts.snap_window_ms >= 0.0
        raise ValidationError.new("snap_window_ms must be >= 0 (got #{opts.snap_window_ms})")
      end
      did_crossfade = false

      has_range = !opts.start_sec.nil? || !opts.duration_sec.nil? || !opts.end_sec.nil?
      eff_loop_start = loop_start_frame
      cur = if has_range || opts.snap_zero_crossing?
              start_f, end_f = Transforms::Trim.resolve_range_frames(
                buffer,
                start_sec: opts.start_sec,
                duration_sec: opts.duration_sec,
                end_sec: opts.end_sec
              )
              if opts.snap_zero_crossing? && end_f > start_f
                work_buf = opts.remove_dc? ? remove_dc_using_range(buffer, start_f, end_f) : buffer
                snap_s, snap_e = Transforms::LoopFinder.snap_boundaries(
                  work_buf,
                  start_f,
                  end_f,
                  search_ms: opts.snap_window_ms
                )
                sliced = Transforms::Trim.slice_frames(work_buf, snap_s, snap_e)
                opts.remove_dc? ? Transforms::Normalize.remove_dc(sliced) : sliced
              else
                sliced = Transforms::Trim.slice_frames(buffer, start_f, end_f)
                opts.remove_dc? ? Transforms::Normalize.remove_dc(sliced) : sliced
              end
            else
              opts.remove_dc? ? Transforms::Normalize.remove_dc(buffer) : buffer.clone
            end
      eff_loop_start = 0_i64 if has_range || opts.snap_zero_crossing?

      if target_ch = opts.channels
        cur = Transforms::Channels.convert(cur, target_ch)
      elsif opts.auto_mono?
        cur = Transforms::Channels.auto_mono(cur)
      end

      if st = opts.pitch_semitones
        if st.abs >= 1e-9
          prev_f = cur.frames
          cur = Transforms::Pitch.shift(cur, st)
          if eff_loop_start > 0 && prev_f > 0
            eff_loop_start = ((eff_loop_start.to_f64 * cur.frames.to_f64) / prev_f.to_f64).round.to_i64
          end
        end
      end

      if target_sr = opts.sample_rate
        prev_f = cur.frames
        cur = Transforms::Resample.call(cur, target_sr)
        if eff_loop_start > 0 && prev_f > 0
          eff_loop_start = ((eff_loop_start.to_f64 * cur.frames.to_f64) / prev_f.to_f64).round.to_i64
        end
      end

      preroll_ms = opts.loop_preroll_ms
      use_preroll = !preroll_ms.nil? && preroll_ms > 0.0 && eff_loop_start == 0
      if use_preroll && preroll_ms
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
          if xms > 0.0
            pre_frames = cur.frames
            cur = Transforms::Loop.crossfade_loop(cur, xms)
            did_crossfade = cur.frames < pre_frames
          end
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
          if xms > 0.0
            xfade_start = opts.trim_silence? ? 0_i64 : eff_loop_start
            pre_frames = cur.frames
            cur = Transforms::Loop.crossfade_loop(cur, xms, loop_start_frame: xfade_start)
            did_crossfade = cur.frames < pre_frames
          end
        end

        cur = apply_loudness_and_limiting(cur, opts, loop_preroll_ms: nil)
      end

      {cur, did_crossfade}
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

    private def self.resolve_loop_flag(
      input_path : String?,
      output_path : String,
      src_info : AudioInfo?,
      opts : CookOptions,
    ) : Bool
      if nlgs = opts.non_loop_globs
        unless nlgs.empty?
          if in_path = input_path
            return false if nlgs.any? { |glob| Chime.match_glob?(glob, in_path, base_dir: opts.base_dir) }
          end
          return false if nlgs.any? { |glob| Chime.match_glob?(glob, output_path, base_dir: opts.base_dir) }
        end
      end
      if in_path = input_path
        return true if Chime.loop_asset?(in_path, src_info, loop_globs: opts.loop_globs, base_dir: opts.base_dir, non_loop_globs: opts.non_loop_globs)
      end
      Chime.loop_asset?(output_path, input_path ? nil : src_info, loop_globs: opts.loop_globs, base_dir: opts.base_dir, non_loop_globs: opts.non_loop_globs)
    end

    def self.cook_file(
      input_path : String,
      output_path : String,
      options : CookOptions = CookOptions.new,
      is_loop : Bool? = nil,
    ) : CookResult
      src_info, buf = Chime.inspect_and_read(input_path)
      loop_flag = is_loop.nil? ? resolve_loop_flag(input_path, output_path, src_info, options) : is_loop
      cook_buffer_to_file(
        buf,
        output_path,
        options,
        input_label: input_path,
        src_loop_region: src_info.loop_region,
        src_frames: buf.frames.to_i64,
        is_loop: loop_flag,
        src_bpm: src_info.bpm,
        src_beat_count: src_info.beat_count,
        src_bar_beats: src_info.bar_beats,
        src_chime_tags: src_info.chime_tags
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
      src_bpm : Float64? = nil,
      src_beat_count : Int32? = nil,
      src_bar_beats : Int32? = nil,
      src_chime_tags : Hash(String, String)? = nil,
    ) : CookResult
      opts = options.preset ? resolve_preset_options(options, custom_presets: custom_presets) : options
      warnings = [] of String
      loop_flag = is_loop.nil? ? Chime.loop_asset?(output_path, nil, loop_globs: opts.loop_globs, base_dir: opts.base_dir, non_loop_globs: opts.non_loop_globs) : is_loop

      if b = opts.bpm
        raise ValidationError.new("bpm must be > 0 (got #{b})") unless b.finite? && b > 0.0
      end
      if bc = opts.beat_count
        raise ValidationError.new("beat_count must be > 0 (got #{bc})") unless bc > 0
      end
      if bb = opts.bar_beats
        raise ValidationError.new("bar_beats must be >= 2 (got #{bb})") unless bb >= 2
      end

      if buffer.frames == 0
        warnings << "Input audio '#{input_label}' has 0 frames"
      end

      range_modified = !opts.start_sec.nil? || !opts.duration_sec.nil? || !opts.end_sec.nil? || opts.trim_silence? || opts.snap_zero_crossing?
      src_loop_cooked = src_chime_tags.try(&.[ChimeTags::LOOP_COOKED]?) == "1"
      requested_xfade_ms = opts.loop_crossfade_ms || (loop_flag ? opts.auto_loop_crossfade_ms : nil)
      should_skip_crossfade = (opts.skip_crossfade_if_looped? || opts.respect_chime_tags?) && src_loop_cooked && !range_modified
      skipped_crossfade = should_skip_crossfade && !requested_xfade_ms.nil? && requested_xfade_ms > 0.0

      eff_opts = opts
      if should_skip_crossfade
        eff_opts.loop_crossfade_ms = nil
        eff_opts.auto_loop_crossfade_ms = nil
      end

      xfade_ms = eff_opts.loop_crossfade_ms || (loop_flag ? eff_opts.auto_loop_crossfade_ms : nil)
      applied_crossfade = !xfade_ms.nil? && xfade_ms > 0.0 && buffer.frames >= 4

      src_limited = src_chime_tags.try(&.[ChimeTags::LIMITED]?) == "1"
      src_ceiling = src_chime_tags.try(&.[ChimeTags::CEILING_DB]?).try(&.to_f64?)
      same_sr = eff_opts.sample_rate.nil? || eff_opts.sample_rate == buffer.sample_rate
      same_ch = (eff_opts.channels.nil? || eff_opts.channels == buffer.channels) && !eff_opts.auto_mono?
      no_dsp_alteration = !has_stateful_mastering?(eff_opts) &&
                          eff_opts.pitch_semitones.nil? &&
                          eff_opts.fade_in_ms.nil? &&
                          eff_opts.fade_out_ms.nil? &&
                          !applied_crossfade &&
                          !range_modified &&
                          same_sr &&
                          same_ch
      req_ceil = eff_opts.ceiling_db
      ceiling_compatible = req_ceil.nil? || src_ceiling.nil? || src_ceiling <= req_ceil + 0.05
      skipped_limiting = false

      if eff_opts.respect_chime_tags? && src_limited && no_dsp_alteration && ceiling_compatible && !req_ceil.nil?
        if eff_opts.target_lufs.nil? && eff_opts.target_peak_db.nil?
          eff_opts.ceiling_db = nil
          eff_opts.auto_headroom = false
          skipped_limiting = true
        elsif t_lufs = eff_opts.target_lufs
          cur_lufs = Analyzer.compute_integrated_lufs(buffer)
          if (cur_lufs - t_lufs).abs <= 0.25
            eff_opts.target_lufs = nil
            eff_opts.ceiling_db = nil
            eff_opts.auto_headroom = false
            skipped_limiting = true
          elsif t_lufs < cur_lufs
            eff_opts.ceiling_db = nil
            eff_opts.auto_headroom = false
            skipped_limiting = true
          end
        end
      end

      raw_loop_start = (!range_modified && (slr = src_loop_region) && slr.start_frame > 0) ? slr.start_frame : 0_i64
      if (pre = eff_opts.loop_preroll_ms) && pre > 0.0 && raw_loop_start > 0
        warnings << "Skipping loop_preroll_ms (#{pre} ms) because audio has an intro before loop start (frame #{raw_loop_start})"
      end
      cooked, did_crossfade = cook_buffer_with_state(buffer, eff_opts, is_loop: loop_flag, loop_start_frame: raw_loop_start)
      if eff_opts.trim_silence? && cooked.frames == 0 && buffer.frames > 0
        warnings << "Silence trimming removed all frames from '#{input_label}'"
      end

      orig_frames = src_frames || buffer.frames.to_i64
      out_loop = if eff_opts.preserve_loop_markers? && (src_lr = src_loop_region) && !range_modified
                   scale = orig_frames > 0 ? (cooked.frames.to_f64 / orig_frames.to_f64) : 1.0
                   if xfade_ms.nil? || xfade_ms <= 0.0
                     s_f = Math.min(cooked.frames.to_i64, (src_lr.start_frame.to_f64 * scale).round.to_i64)
                     e_f = Math.min(cooked.frames.to_i64, (src_lr.end_frame.to_f64 * scale).round.to_i64)
                     e_f >= s_f ? LoopRegion.new(s_f, e_f) : nil
                   elsif src_lr.start_frame > 0
                     # Intro + crossfaded loop body: preserve scaled loop_start up to the crossfaded end.
                     pre_xfade_frames = begin
                       f = orig_frames.to_f64
                       if st = eff_opts.pitch_semitones
                         f /= (2.0 ** (st / 12.0)) if st.abs >= 1e-9
                       end
                       if target_sr = eff_opts.sample_rate
                         f = f * target_sr.to_f64 / buffer.sample_rate.to_f64 if buffer.sample_rate > 0
                       end
                       f
                     end
                     start_scale = orig_frames > 0 ? (pre_xfade_frames / orig_frames.to_f64) : 1.0
                     s_f = Math.min(cooked.frames.to_i64, (src_lr.start_frame.to_f64 * start_scale).round.to_i64)
                     LoopRegion.new(s_f, cooked.frames.to_i64)
                   end
                 end

      eff_bpm = eff_opts.bpm || src_bpm
      eff_bar_beats = eff_opts.bar_beats || src_bar_beats
      eff_beat_count = eff_opts.beat_count
      if eff_beat_count.nil? && (bpm_val = eff_bpm) && cooked.frames > 0
        loop_dur_sec = if lr = out_loop
                         (lr.length_frames.to_f64 / cooked.sample_rate.to_f64)
                       else
                         cooked.duration
                       end
        exact_beats = loop_dur_sec * bpm_val / 60.0
        rounded = exact_beats.round.to_i32
        if rounded > 0
          eff_beat_count = rounded
          if loop_flag && (exact_beats - rounded).abs > 0.02
            warnings << "Looping audio duration (#{loop_dur_sec.round(3)}s) at #{bpm_val} BPM is #{exact_beats.round(3)} beats (not integer-aligned)"
          end
        end
      elsif eff_beat_count.nil?
        eff_beat_count = src_beat_count
      end

      if loop_flag && (bc = eff_beat_count) && (bb = eff_bar_beats) && (bc % bb != 0)
        warnings << "Looping audio beat_count (#{bc}) is not divisible by bar_beats (#{bb})"
      end

      out_chime_tags = if eff_opts.write_chime_tags? && !eff_opts.format.mp3?
                         tags_map = {} of String => String
                         if did_crossfade || (src_loop_cooked && !range_modified)
                           tags_map[ChimeTags::LOOP_COOKED] = "1"
                         end
                         if ceil = eff_opts.ceiling_db
                           tags_map[ChimeTags::LIMITED] = "1"
                           tags_map[ChimeTags::CEILING_DB] = format_tag_number(ceil)
                         elsif skipped_limiting || (src_limited && no_dsp_alteration && eff_opts.target_lufs.nil? && eff_opts.target_peak_db.nil?)
                           tags_map[ChimeTags::LIMITED] = "1"
                           if sc = src_ceiling
                             tags_map[ChimeTags::CEILING_DB] = format_tag_number(sc)
                           end
                         end
                         tags_map.empty? ? nil : tags_map
                       end

      encoded_bytes = encode_in_memory(
        cooked,
        eff_opts,
        out_loop,
        bpm: eff_bpm,
        beat_count: eff_beat_count,
        bar_beats: eff_bar_beats,
        chime_tags: out_chime_tags
      )
      metrics = if eff_opts.verify_encoded?
                  if eff_opts.format.mp3? && !Codec::MP3.decode_supported?
                    warnings << "Skipping post-encode MP3 verification (chime built with -Dwithout_mpg123)"
                    Analyzer.analyze(cooked, loop_region: out_loop)
                  elsif eff_opts.format.opus? && !Codec::Opus.decode_supported?
                    warnings << "Skipping post-encode Opus verification (chime built with -Dwithout_opus)"
                    Analyzer.analyze(cooked, loop_region: out_loop)
                  else
                    encoded_buf = Codec.decode(encoded_bytes, format: eff_opts.format, filename: output_path)
                    if (ceil = eff_opts.ceiling_db) && eff_opts.format.lossy? && eff_opts.auto_headroom?
                      backoff_db = 0.0
                      2.times do
                        peak_db, tp_db, clips = Analyzer.measure_peak_stats(encoded_buf, compute_true_peak: eff_opts.true_peak_limit?)
                        break unless peak_stats_exceed_ceiling?(peak_db, tp_db, clips, ceil, eff_opts.true_peak_limit?)
                        measured_peak = eff_opts.true_peak_limit? ? Math.max(peak_db, tp_db) : peak_db
                        overshoot = Math.max(0.0, measured_peak - ceil)
                        step = overshoot > 0.0 ? (overshoot + 0.15) : 0.2
                        backoff_db = Math.min(3.0, backoff_db + step)
                        adjusted = Transforms::Normalize.limit(
                          cooked,
                          ceiling_dbfs: ceil - backoff_db,
                          true_peak: eff_opts.true_peak_limit?,
                          loop_preroll_ms: eff_opts.loop_preroll_ms
                        )
                        encoded_bytes = encode_in_memory(
                          adjusted,
                          eff_opts,
                          out_loop,
                          bpm: eff_bpm,
                          beat_count: eff_beat_count,
                          bar_beats: eff_bar_beats,
                          chime_tags: out_chime_tags
                        )
                        encoded_buf = Codec.decode(encoded_bytes, format: eff_opts.format, filename: output_path)
                      end
                    end

                    analyzed = Analyzer.analyze(encoded_buf, loop_region: out_loop)
                    if ceil = eff_opts.ceiling_db
                      if analyzed.peak_dbfs > ceil + 0.1
                        warnings << "Encoded #{eff_opts.format.label.upcase} peak (#{analyzed.peak_dbfs.round(2)} dBFS) exceeded ceiling (#{ceil.round(2)} dBFS)"
                      end
                      if eff_opts.true_peak_limit? && analyzed.true_peak_dbtp > ceil + 0.1
                        warnings << "Encoded #{eff_opts.format.label.upcase} true peak (#{analyzed.true_peak_dbtp.round(2)} dBTP) exceeded ceiling (#{ceil.round(2)} dBTP)"
                      end
                      if analyzed.clipping_samples > 0
                        warnings << "Encoded #{eff_opts.format.label.upcase} contains #{analyzed.clipping_samples} clipping sample(s)"
                      end
                    end
                    analyzed
                  end
                else
                  Analyzer.analyze(cooked, loop_region: out_loop)
                end

      Chime.write_atomic_bytes(output_path, encoded_bytes)
      info = Codec.inspect(encoded_bytes, filename: output_path, format: eff_opts.format)

      CookResult.new(
        input_path: input_label,
        output_path: output_path,
        info: info,
        metrics: metrics,
        warnings: warnings,
        skipped_crossfade: skipped_crossfade,
        skipped_limiting: skipped_limiting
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

      dir_opts = options
      dir_opts.base_dir = File.expand_path(input_dir) if dir_opts.base_dir.nil?
      Parallel.map(pairs, jobs: jobs) do |(src, dst)|
        cook_file(src, dst, dir_opts)
      end
    end

    private def self.remove_dc_using_range(buffer : AudioBuffer, start_frame : Int32, end_frame : Int32) : AudioBuffer
      copy = buffer.clone
      span = end_frame - start_frame
      return copy if span <= 0

      channels = copy.channels
      samples = copy.samples
      means = Array(Float64).new(channels, 0.0)
      f = start_frame
      while f < end_frame
        base = f * channels
        ch = 0
        while ch < channels
          means[ch] += samples[base + ch].to_f64
          ch += 1
        end
        f += 1
      end

      ch = 0
      while ch < channels
        means[ch] /= span.to_f64
        ch += 1
      end

      f = 0
      while f < copy.frames
        base = f * channels
        ch = 0
        while ch < channels
          samples[base + ch] = (samples[base + ch].to_f64 - means[ch]).to_f32
          ch += 1
        end
        f += 1
      end
      copy
    end

    private def self.format_tag_number(value : Float64) : String
      rounded = value.round
      if (value - rounded).abs < 1e-6
        rounded.to_i64.to_s
      else
        value.round(4).to_s
      end
    end

    private def self.encode_in_memory(
      buffer : AudioBuffer,
      options : CookOptions,
      loop_region : LoopRegion? = nil,
      bpm : Float64? = nil,
      beat_count : Int32? = nil,
      bar_beats : Int32? = nil,
      chime_tags : Hash(String, String)? = nil,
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
        opus_profile: options.opus_profile,
        bpm: bpm,
        beat_count: beat_count,
        bar_beats: bar_beats,
        chime_tags: chime_tags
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
