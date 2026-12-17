require "./format"
require "./pcm"
require "./wav"
require "./vorbis"
require "./aiff"
require "./flac"
require "./mp3"
require "./opus"
require "./qoa"

module Chime
  module Codec
    def self.decode(bytes : Bytes, format : Format? = nil, filename : String? = nil) : AudioBuffer
      fmt = format || Format.detect(bytes, filename)
      case fmt
      when .wav?  then WAV.decode(bytes)
      when .ogg?  then Vorbis.decode(bytes)
      when .aiff? then AIFF.decode(bytes)
      when .flac? then FLAC.decode(bytes)
      when .mp3?  then MP3.decode(bytes)
      when .opus? then Opus.decode(bytes)
      when .qoa?  then QOA.decode(bytes)
      else             raise FormatError.new("Unsupported audio format #{fmt}")
      end
    end

    def self.decode(io : IO, format : Format? = nil, filename : String? = nil) : AudioBuffer
      decode(io.getb_to_end, format, filename)
    end

    def self.encode(
      buffer : AudioBuffer,
      io : IO,
      format : Format = Format::OGG,
      quality : Float32 = 0.6_f32,
      bit_depth : Int32 = 16,
      dither : Bool = false,
      loop_region : LoopRegion? = nil,
      bitrate : Int32? = nil,
      mp3_quality : Int32 = MP3::DEFAULT_LAME_QUALITY,
      opus_profile : Opus::Profile = Opus::Profile::Music,
      bpm : Float64? = nil,
      beat_count : Int32? = nil,
      bar_beats : Int32? = nil,
      chime_tags : Hash(String, String)? = nil,
    ) : Nil
      case format
      when .wav?  then WAV.encode(buffer, io, bit_depth: bit_depth, dither: dither, loop_region: loop_region, chime_tags: chime_tags)
      when .ogg?  then Vorbis.encode(buffer, io, quality: quality, loop_region: loop_region, bpm: bpm, beat_count: beat_count, bar_beats: bar_beats, chime_tags: chime_tags)
      when .aiff? then AIFF.encode(buffer, io, bit_depth: bit_depth, dither: dither, loop_region: loop_region, chime_tags: chime_tags)
      when .mp3?  then MP3.encode(buffer, io, quality: quality, bitrate: bitrate, mp3_quality: mp3_quality)
      when .opus? then Opus.encode(buffer, io, quality: quality, bitrate: bitrate, profile: opus_profile, loop_region: loop_region, chime_tags: chime_tags)
      when .flac?, .qoa?
        raise ValidationError.new("Format '#{format.label}' is decode-only; cannot encode to #{format.label}")
      else
        raise FormatError.new("Unsupported audio format #{format}")
      end
    end

    def self.encode(
      buffer : AudioBuffer,
      format : Format = Format::OGG,
      quality : Float32 = 0.6_f32,
      bit_depth : Int32 = 16,
      dither : Bool = false,
      loop_region : LoopRegion? = nil,
      bitrate : Int32? = nil,
      mp3_quality : Int32 = MP3::DEFAULT_LAME_QUALITY,
      opus_profile : Opus::Profile = Opus::Profile::Music,
      bpm : Float64? = nil,
      beat_count : Int32? = nil,
      bar_beats : Int32? = nil,
      chime_tags : Hash(String, String)? = nil,
    ) : Bytes
      io = IO::Memory.new
      encode(
        buffer,
        io,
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
      io.to_slice
    end

    def self.inspect(bytes : Bytes, filename : String? = nil, format : Format? = nil) : AudioInfo
      fmt = format || Format.detect(bytes, filename)
      case fmt
      when .wav?  then WAV.inspect(bytes, filename)
      when .ogg?  then Vorbis.inspect(bytes, filename)
      when .aiff? then AIFF.inspect(bytes, filename)
      when .flac? then FLAC.inspect(bytes, filename)
      when .mp3?  then MP3.inspect(bytes, filename)
      when .opus? then Opus.inspect(bytes, filename)
      when .qoa?  then QOA.inspect(bytes, filename)
      else             raise FormatError.new("Unsupported audio format #{fmt}")
      end
    end
  end
end
