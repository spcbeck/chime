require "json"
require "random/secure"

module Chime
  struct CookOptions
    property format : Format
    property quality : Float32
    property bit_depth : Int32
    property sample_rate : Int32?
    property channels : Int32?
    property? remove_dc : Bool
    property? trim_silence : Bool
    property trim_threshold_db : Float64
    property trim_pad_ms : Float64
    property trim_fade_ms : Float64
    property loop_crossfade_ms : Float64?
    property auto_loop_crossfade_ms : Float64?
    property target_lufs : Float64?
    property target_peak_db : Float64?
    property ceiling_db : Float64?

    def initialize(
      @format : Format = Format::OGG,
      @quality : Float32 = 0.6_f32,
      @bit_depth : Int32 = 16,
      @sample_rate : Int32? = nil,
      @channels : Int32? = nil,
      @remove_dc : Bool = true,
      @trim_silence : Bool = false,
      @trim_threshold_db : Float64 = -60.0,
      @trim_pad_ms : Float64 = 10.0,
      @trim_fade_ms : Float64 = 5.0,
      @loop_crossfade_ms : Float64? = nil,
      @auto_loop_crossfade_ms : Float64? = nil,
      @target_lufs : Float64? = nil,
      @target_peak_db : Float64? = nil,
      @ceiling_db : Float64? = -1.0,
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

      if target_ch = options.channels
        cur = Transforms::Channels.convert(cur, target_ch)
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

      xfade_ms = options.loop_crossfade_ms || (is_loop ? options.auto_loop_crossfade_ms : nil)
      if xms = xfade_ms
        cur = Transforms::Loop.crossfade_loop(cur, xms) if xms > 0.0
      end

      ceiling = options.ceiling_db || -1.0
      if lufs = options.target_lufs
        cur = Transforms::Normalize.normalize_lufs(cur, target_lufs: lufs, ceiling_dbfs: ceiling)
      elsif peak_db = options.target_peak_db
        cur = Transforms::Normalize.normalize_peak(cur, target_dbfs: peak_db)
        if ceil = options.ceiling_db
          cur = Transforms::Normalize.limit(cur, ceiling_dbfs: ceil)
        end
      elsif ceil = options.ceiling_db
        cur = Transforms::Normalize.limit(cur, ceiling_dbfs: ceil)
      end

      cur
    end

    def self.cook_file(input_path : String, output_path : String, options : CookOptions = CookOptions.new) : CookResult
      warnings = [] of String
      buf = Chime.read(input_path)
      stem = File.basename(input_path, File.extname(input_path)).downcase
      out_stem = File.basename(output_path, File.extname(output_path)).downcase
      is_loop = stem.ends_with?("_loop") || out_stem.ends_with?("_loop")

      if buf.frames == 0
        warnings << "Input audio '#{input_path}' has 0 frames"
      end

      cooked = cook_buffer(buf, options, is_loop: is_loop)
      if options.trim_silence? && cooked.frames == 0 && buf.frames > 0
        warnings << "Silence trimming removed all frames from '#{input_path}'"
      end

      write_atomic(output_path, cooked, options)
      info = Chime.inspect_file(output_path)
      metrics = Analyzer.analyze(cooked)

      CookResult.new(
        input_path: input_path,
        output_path: output_path,
        info: info,
        metrics: metrics,
        warnings: warnings
      )
    end

    private def self.write_atomic(output_path : String, buffer : AudioBuffer, options : CookOptions) : Nil
      dir = File.dirname(output_path)
      Chime.mkdir_p(dir) unless dir.empty? || dir == "."
      tmp = File.join(dir, ".#{File.basename(output_path)}.#{Random::Secure.hex(6)}.tmp")
      begin
        File.open(tmp, "wb") do |io|
          Codec.encode(buffer, io, format: options.format, quality: options.quality, bit_depth: options.bit_depth)
        end
        File.rename(tmp, output_path)
      rescue ex
        File.delete(tmp) if File.file?(tmp)
        raise ex
      end
    end
  end
end
