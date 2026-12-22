require "file_utils"
require "random/secure"
require "yaml"

module Chime
  # Accepts both integer and floating-point YAML scalars for Float64 fields.
  module YamlFloatConverter
    def self.from_yaml(ctx : YAML::ParseContext, node : YAML::Nodes::Node) : Float64
      unless node.is_a?(YAML::Nodes::Scalar)
        node.raise "Expected numeric scalar"
      end
      val = node.value.to_f64?
      node.raise "Invalid numeric value '#{node.value}'" unless val && val.finite?
      val
    end

    def self.to_yaml(value : Float64, yaml : YAML::Nodes::Builder) : Nil
      yaml.scalar(value)
    end
  end
end

require "./chime/errors"
require "./chime/target"
require "./chime/audit_issue"
require "./chime/parallel"
require "./chime/simd"
require "./chime/audio_buffer"
require "./chime/codec/codec"
require "./chime/analyzer"
require "./chime/inspector"
require "./chime/transforms/channels"
require "./chime/transforms/filter"
require "./chime/transforms/fade"
require "./chime/transforms/resample"
require "./chime/transforms/pitch"
require "./chime/transforms/normalize"
require "./chime/transforms/compressor"
require "./chime/transforms/trim"
require "./chime/transforms/loop"
require "./chime/transforms/loop_finder"
require "./chime/transforms/slice"
require "./chime/presets"
require "./chime/godot/import_auditor"
require "./chime/godot/import_enforcer"
require "./chime/godot/randomizer_emitter"
require "./chime/godot/interactive_emitter"
require "./chime/deduplicator"
require "./chime/checker"
require "./chime/budget_config"
require "./chime/cooker"
require "./chime/manifest"

# Pure-Crystal WAV & DSP audio pipeline library and CLI with native `libogg`/`libvorbis` support.
module Chime
  VERSION = "0.10.0"

  @@mkdir_mutex = Sync::Mutex.new

  def self.mkdir_p(path : String) : Nil
    return if path.empty? || path == "." || Dir.exists?(path)
    @@mkdir_mutex.synchronize do
      return if Dir.exists?(path)
      FileUtils.mkdir_p(path)
    end
  end

  def self.decode(bytes : Bytes, format : Format? = nil, filename : String? = nil) : AudioBuffer
    Codec.decode(bytes, format: format, filename: filename)
  end

  def self.encode(
    buffer : AudioBuffer,
    format : Format = Format::OGG,
    quality : Float32 = 0.6_f32,
    bit_depth : Int32 = 16,
    dither : Bool = false,
    loop_region : LoopRegion? = nil,
    bitrate : Int32? = nil,
    mp3_quality : Int32 = Codec::MP3::DEFAULT_LAME_QUALITY,
    opus_profile : Codec::Opus::Profile = Codec::Opus::Profile::Music,
    bpm : Float64? = nil,
    beat_count : Int32? = nil,
    bar_beats : Int32? = nil,
    chime_tags : Hash(String, String)? = nil,
  ) : Bytes
    Codec.encode(
      buffer,
      format: format,
      quality: quality,
      bit_depth: bit_depth,
      dither: dither,
      loop_region: loop_region,
      bitrate: bitrate,
      mp3_quality: mp3_quality,
      opus_profile: opus_profile,
      bpm: bpm,
      beat_count: beat_count,
      bar_beats: bar_beats,
      chime_tags: chime_tags
    )
  end

  def self.read_bytes(path : String) : Bytes
    raise FormatError.new("Audio file not found: #{path}") unless File.file?(path)
    File.open(path, "rb", &.getb_to_end)
  end

  def self.inspect_and_read(path : String, format : Format? = nil) : {AudioInfo, AudioBuffer}
    bytes = read_bytes(path)
    fmt = format || Format.detect(bytes, path)
    info = Codec.inspect(bytes, filename: path, format: fmt)
    buf = Codec.decode(bytes, format: fmt, filename: path)
    {info, buf}
  end

  def self.write_atomic(path : String, &block : IO -> Nil) : Nil
    dir = File.dirname(path)
    mkdir_p(dir) unless dir.empty? || dir == "."
    tmp = File.join(dir, ".#{File.basename(path)}.#{Random::Secure.hex(6)}.tmp")
    begin
      File.open(tmp, "wb") { |io| block.call(io) }
      File.rename(tmp, path)
    rescue ex
      File.delete(tmp) if File.file?(tmp)
      raise ex
    end
  end

  def self.write_atomic_bytes(path : String, bytes : Bytes) : Nil
    write_atomic(path, &.write(bytes))
  end

  def self.write_atomic_text(path : String, content : String) : Nil
    write_atomic(path, &.print(content))
  end

  DEFAULT_LOOP_GLOBS = ["*_loop.*"]

  def self.match_glob?(pattern : String, path : String, base_dir : String? = nil) : Bool
    pat = pattern.strip.tr("\\", "/").downcase
    return false if pat.empty?

    norm = path.tr("\\", "/").downcase
    if pat.includes?('/')
      if base = base_dir
        base_abs = Path[File.expand_path(base)].normalize
        path_abs = Path[File.expand_path(path)].normalize
        rel = path_abs.relative_to(base_abs).to_s.tr("\\", "/").downcase
        if rel != "." && rel != ".." && !rel.starts_with?("../")
          return true if File.match?(pat, rel)
          return true if !pat.starts_with?("/") && !pat.starts_with?("**/") && File.match?("**/#{pat}", rel)
        end
      end
      return true if File.match?(pat, norm)
      return true if !pat.starts_with?("/") && !pat.starts_with?("**/") && File.match?("**/#{pat}", norm)
      false
    else
      File.match?(pat, File.basename(norm)) || File.match?(pat, norm)
    end
  end

  def self.loop_asset?(
    path : String,
    info : AudioInfo? = nil,
    loop_globs : Array(String)? = nil,
    base_dir : String? = nil,
    non_loop_globs : Array(String)? = nil,
  ) : Bool
    if nlgs = non_loop_globs
      return false if !nlgs.empty? && nlgs.any? { |glob| match_glob?(glob, path, base_dir: base_dir) }
    end
    return true unless info.try(&.loop_region).nil?
    globs = (loop_globs && !loop_globs.empty?) ? loop_globs : DEFAULT_LOOP_GLOBS
    globs.any? { |glob| match_glob?(glob, path, base_dir: base_dir) }
  end

  def self.read(path : String, format : Format? = nil) : AudioBuffer
    bytes = read_bytes(path)
    fmt = format || Format.detect(bytes, path)
    Codec.decode(bytes, format: fmt, filename: path)
  end

  def self.write(
    path : String,
    buffer : AudioBuffer,
    format : Format? = nil,
    quality : Float32 = 0.6_f32,
    bit_depth : Int32 = 16,
    dither : Bool = false,
    loop_region : LoopRegion? = nil,
    bitrate : Int32? = nil,
    mp3_quality : Int32 = Codec::MP3::DEFAULT_LAME_QUALITY,
    bpm : Float64? = nil,
    beat_count : Int32? = nil,
    bar_beats : Int32? = nil,
    chime_tags : Hash(String, String)? = nil,
  ) : Nil
    fmt = format || Format.from_extension(path)
    write_atomic(path) do |io|
      Codec.encode(
        buffer,
        io,
        format: fmt,
        quality: quality,
        bit_depth: bit_depth,
        dither: dither,
        loop_region: loop_region,
        bitrate: bitrate,
        mp3_quality: mp3_quality,
        bpm: bpm,
        beat_count: beat_count,
        bar_beats: bar_beats,
        chime_tags: chime_tags
      )
    end
  end

  def self.inspect_file(path : String) : AudioInfo
    bytes = read_bytes(path)
    Codec.inspect(bytes, filename: path)
  end

  def self.analyze_file(path : String, silence_threshold_db : Float64 = -60.0) : InspectReport
    info, buf = inspect_and_read(path)
    metrics = Analyzer.analyze(buf, silence_threshold_db: silence_threshold_db, loop_region: info.loop_region)
    InspectReport.new(info: info, metrics: metrics)
  end
end
