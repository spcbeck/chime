require "json"
require "random/secure"

module Chime
  struct CookOptions
    property format : Format
    property quality : Float32
    property bit_depth : Int32
    property sample_rate : Int32?
    property channels : Int32?
    property? auto_mono : Bool
    property highpass_hz : Float64?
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
      @bit_depth : Int32 = 16,
      @sample_rate : Int32? = nil,
      @channels : Int32? = nil,
      @auto_mono : Bool = false,
      @highpass_hz : Float64? = nil,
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

  # Executes the deterministic DSP cooking pipeline and writes WAV/OGG outputs atomically.
  module Cooker
    def self.cook_buffer(buffer : AudioBuffer, options : CookOptions, is_loop : Bool = false) : AudioBuffer
      cur = options.remove_dc? ? Transforms::Normalize.remove_dc(buffer) : buffer.clone

      if hp_hz = options.highpass_hz
        cur = Transforms::Filter.highpass(cur, cutoff_hz: hp_hz)
      end

      if target_ch = options.channels
        cur = Transforms::Channels.convert(cur, target_ch)
      elsif options.auto_mono?
        cur = Transforms::Channels.auto_mono(cur)
      end

      if target_sr = options.sample_rate
        cur = Transforms::Resample.call(cur, target_sr)
      end

      if options.trim_silence?
        cur = Transforms::Trim.trim_silence(
          cur,
          threshold_db: options.trim_threshold_db,
          pad_ms: options.trim_pad_ms,
          fade_ms: options.trim_fade_ms
        )
      end

      fade_in = options.fade_in_ms || 0.0
      fade_out = options.fade_out_ms || 0.0
      if fade_in > 0.0 || fade_out > 0.0
        cur = Transforms::Fade.apply(cur, fade_in_ms: fade_in, fade_out_ms: fade_out)
      end

      xfade_ms = options.loop_crossfade_ms || (is_loop ? options.auto_loop_crossfade_ms : nil)
      if xms = xfade_ms
        cur = Transforms::Loop.crossfade_loop(cur, xms) if xms > 0.0
      end

      if lufs = options.target_lufs
        cur = Transforms::Normalize.normalize_lufs(
          cur,
          target_lufs: lufs,
          ceiling_dbfs: options.ceiling_db,
          true_peak: options.true_peak_limit?
        )
      elsif peak_db = options.target_peak_db
        cur = Transforms::Normalize.normalize_peak(cur, target_dbfs: peak_db)
        if ceil = options.ceiling_db
          cur = Transforms::Normalize.limit(cur, ceiling_dbfs: ceil, true_peak: options.true_peak_limit?)
        end
      elsif ceil = options.ceiling_db
        cur = Transforms::Normalize.limit(cur, ceiling_dbfs: ceil, true_peak: options.true_peak_limit?)
      end

      cur
    end

    def self.cook_file(input_path : String, output_path : String, options : CookOptions = CookOptions.new) : CookResult
      warnings = [] of String
      src_info = Chime.inspect_file(input_path)
      buf = Chime.read(input_path)
      stem = File.basename(input_path, File.extname(input_path)).downcase
      out_stem = File.basename(output_path, File.extname(output_path)).downcase
      is_loop = stem.ends_with?("_loop") || out_stem.ends_with?("_loop") || !src_info.loop_region.nil?

      if buf.frames == 0
        warnings << "Input audio '#{input_path}' has 0 frames"
      end

      cooked = cook_buffer(buf, options, is_loop: is_loop)
      if options.trim_silence? && cooked.frames == 0 && buf.frames > 0
        warnings << "Silence trimming removed all frames from '#{input_path}'"
      end

      xfade_ms = options.loop_crossfade_ms || (is_loop ? options.auto_loop_crossfade_ms : nil)
      out_loop = if options.preserve_loop_markers? && (src_lr = src_info.loop_region) && !options.trim_silence? && (xfade_ms.nil? || xfade_ms <= 0.0)
                   scale = buf.sample_rate > 0 ? (cooked.sample_rate.to_f64 / buf.sample_rate.to_f64) : 1.0
                   s_f = Math.min(cooked.frames.to_i64, (src_lr.start_frame.to_f64 * scale).round.to_i64)
                   e_f = Math.min(cooked.frames.to_i64, (src_lr.end_frame.to_f64 * scale).round.to_i64)
                   e_f >= s_f ? LoopRegion.new(s_f, e_f) : nil
                 end

      write_atomic(output_path, cooked, options, loop_region: out_loop)
      metrics = if options.verify_encoded?
                  encoded_buf = Chime.read(output_path)
                  analyzed = Analyzer.analyze(encoded_buf, loop_region: out_loop)
                  if ceil = options.ceiling_db
                    if options.format.ogg? && options.auto_headroom?
                      backoff_db = 0.0
                      2.times do
                        break unless encoded_exceeds_ceiling?(analyzed, ceil, options.true_peak_limit?)
                        measured_peak = options.true_peak_limit? ? Math.max(analyzed.peak_dbfs, analyzed.true_peak_dbtp) : analyzed.peak_dbfs
                        overshoot = Math.max(0.0, measured_peak - ceil)
                        step = overshoot > 0.0 ? (overshoot + 0.15) : 0.2
                        backoff_db = Math.min(3.0, backoff_db + step)
                        adjusted = Transforms::Normalize.limit(
                          cooked,
                          ceiling_dbfs: ceil - backoff_db,
                          true_peak: options.true_peak_limit?
                        )
                        write_atomic(output_path, adjusted, options, loop_region: out_loop)
                        encoded_buf = Chime.read(output_path)
                        analyzed = Analyzer.analyze(encoded_buf, loop_region: out_loop)
                      end
                    end

                    if analyzed.peak_dbfs > ceil + 0.1
                      warnings << "Encoded #{options.format.label.upcase} peak (#{analyzed.peak_dbfs.round(2)} dBFS) exceeded ceiling (#{ceil.round(2)} dBFS)"
                    end
                    if options.true_peak_limit? && analyzed.true_peak_dbtp > ceil + 0.1
                      warnings << "Encoded #{options.format.label.upcase} true peak (#{analyzed.true_peak_dbtp.round(2)} dBTP) exceeded ceiling (#{ceil.round(2)} dBTP)"
                    end
                    if analyzed.clipping_samples > 0
                      warnings << "Encoded #{options.format.label.upcase} contains #{analyzed.clipping_samples} clipping sample(s)"
                    end
                  end
                  analyzed
                else
                  Analyzer.analyze(cooked, loop_region: out_loop)
                end
      info = Chime.inspect_file(output_path)

      CookResult.new(
        input_path: input_path,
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
      pairs = files.map do |input_path|
        rel = Path[File.expand_path(input_path)].relative_to(base_path).to_s
        rel_dir = File.dirname(rel)
        dest_dir = rel_dir == "." ? output_dir : File.join(output_dir, rel_dir)
        stem = File.basename(input_path, File.extname(input_path))
        dest_path = File.join(dest_dir, "#{stem}#{options.format.extension}")
        {input_path, dest_path}
      end

      Parallel.map(pairs, jobs: jobs) do |(src, dst)|
        cook_file(src, dst, options)
      end
    end

    private def self.encoded_exceeds_ceiling?(
      analyzed : SignalMetrics,
      ceil : Float64,
      check_true_peak : Bool,
    ) : Bool
      analyzed.peak_dbfs > ceil + 0.1 ||
        (check_true_peak && analyzed.true_peak_dbtp > ceil + 0.1) ||
        analyzed.clipping_samples > 0
    end

    private def self.write_atomic(
      output_path : String,
      buffer : AudioBuffer,
      options : CookOptions,
      loop_region : LoopRegion? = nil,
    ) : Nil
      dir = File.dirname(output_path)
      Chime.mkdir_p(dir) unless dir.empty? || dir == "."
      tmp = File.join(dir, ".#{File.basename(output_path)}.#{Random::Secure.hex(6)}.tmp")
      begin
        File.open(tmp, "wb") do |io|
          Codec.encode(
            buffer,
            io,
            format: options.format,
            quality: options.quality,
            bit_depth: options.bit_depth,
            dither: options.dither?,
            loop_region: loop_region
          )
        end
        File.rename(tmp, output_path)
      rescue ex
        File.delete(tmp) if File.file?(tmp)
        raise ex
      end
    end
  end
end
