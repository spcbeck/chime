require "file_utils"
require "random/secure"
require "./chime/errors"
require "./chime/target"
require "./chime/audit_issue"
require "./chime/parallel"
require "./chime/audio_buffer"
require "./chime/codec/codec"
require "./chime/analyzer"
require "./chime/inspector"
require "./chime/transforms/channels"
require "./chime/transforms/filter"
require "./chime/transforms/fade"
require "./chime/transforms/resample"
require "./chime/transforms/normalize"
require "./chime/transforms/trim"
require "./chime/transforms/loop"
require "./chime/godot/import_auditor"
require "./chime/godot/import_enforcer"
require "./chime/godot/randomizer_emitter"
require "./chime/deduplicator"
require "./chime/checker"
require "./chime/cooker"
require "./chime/manifest"

# Pure-Crystal WAV & DSP audio pipeline library and CLI with native `libogg`/`libvorbis` support.
module Chime
  VERSION = "0.3.1"

  @@mkdir_mutex = Mutex.new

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
  ) : Bytes
    Codec.encode(buffer, format: format, quality: quality, bit_depth: bit_depth, dither: dither, loop_region: loop_region)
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

  def self.loop_asset?(path : String, info : AudioInfo? = nil) : Bool
    stem = File.basename(path, File.extname(path)).downcase
    stem.ends_with?("_loop") || !info.try(&.loop_region).nil?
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
  ) : Nil
    fmt = format || Format.from_extension(path)
    dir = File.dirname(path)
    mkdir_p(dir) unless dir.empty? || dir == "."
    File.open(path, "wb") do |io|
      Codec.encode(buffer, io, format: fmt, quality: quality, bit_depth: bit_depth, dither: dither, loop_region: loop_region)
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
