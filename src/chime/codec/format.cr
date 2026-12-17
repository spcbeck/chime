require "json"

module Chime
  # Supported audio container formats in chime.
  enum Format
    WAV
    OGG
    FLAC
    AIFF
    MP3
    OPUS
    QOA

    def extension : String
      case self
      in WAV  then ".wav"
      in OGG  then ".ogg"
      in FLAC then ".flac"
      in AIFF then ".aiff"
      in MP3  then ".mp3"
      in OPUS then ".opus"
      in QOA  then ".qoa"
      end
    end

    def label : String
      case self
      in WAV  then "wav"
      in OGG  then "ogg"
      in FLAC then "flac"
      in AIFF then "aiff"
      in MP3  then "mp3"
      in OPUS then "opus"
      in QOA  then "qoa"
      end
    end

    def writable? : Bool
      case self
      in WAV, OGG, AIFF, MP3, OPUS then true
      in FLAC, QOA                 then false
      end
    end

    def lossy? : Bool
      case self
      in OGG, MP3, OPUS, QOA then true
      in WAV, FLAC, AIFF     then false
      end
    end

    def to_json(json : JSON::Builder) : Nil
      json.string(label)
    end

    def self.new(pull : JSON::PullParser) : self
      parse(pull.read_string)
    end

    def self.parse(str : String) : Format
      case str.strip.downcase.lstrip('.')
      when "wav", "wave"         then WAV
      when "ogg", "oga"          then OGG
      when "flac"                then FLAC
      when "aif", "aiff", "aifc" then AIFF
      when "mp3"                 then MP3
      when "opus"                then OPUS
      when "qoa"                 then QOA
      else
        raise ValidationError.new("Unsupported audio format '#{str}' (expected wav, ogg, flac, aiff, mp3, opus, or qoa)")
      end
    end

    def self.from_extension?(path : String) : Format?
      case File.extname(path).downcase
      when ".wav", ".wave"          then WAV
      when ".ogg", ".oga"           then OGG
      when ".flac"                  then FLAC
      when ".aif", ".aiff", ".aifc" then AIFF
      when ".mp3"                   then MP3
      when ".opus"                  then OPUS
      when ".qoa"                   then QOA
      end
    end

    def self.from_extension(path : String) : Format
      from_extension?(path) || raise FormatError.new("Unknown audio file extension for '#{path}'")
    end

    def self.detect(bytes : Bytes, filename : String? = nil) : Format
      if bytes.size >= 12 && bytes[0, 4] == "RIFF".to_slice && bytes[8, 4] == "WAVE".to_slice
        return WAV
      end
      if bytes.size >= 8 && bytes[0, 4] == "qoaf".to_slice
        return QOA
      end
      if bytes.size >= 4 && bytes[0, 4] == "OggS".to_slice
        if bytes.size >= 28
          seg_count = bytes[26].to_i32
          payload_off = 27 + seg_count
          if bytes.size >= payload_off + 8 && bytes[payload_off, 8] == "OpusHead".to_slice
            return OPUS
          end
        end
        return OGG
      end
      if bytes.size >= 4 && bytes[0, 4] == "fLaC".to_slice
        return FLAC
      end
      if bytes.size >= 12 && bytes[0, 4] == "FORM".to_slice && (bytes[8, 4] == "AIFF".to_slice || bytes[8, 4] == "AIFC".to_slice)
        return AIFF
      end
      if bytes.size >= 10 && bytes[0, 3] == "ID3".to_slice
        after = id3v2_payload_offset(bytes)
        if bytes.size >= after + 4 && bytes[after, 4] == "fLaC".to_slice
          return FLAC
        end
        return MP3
      end
      if looks_like_mp3_frame?(bytes)
        return MP3
      end
      if fname = filename
        if ext_fmt = from_extension?(fname)
          return ext_fmt
        end
      end
      raise FormatError.new("Unable to detect audio format#{filename ? " for '#{filename}'" : ""}")
    end

    def self.id3v2_payload_offset(bytes : Bytes) : Int32
      return 0 unless bytes.size >= 10 && bytes[0, 3] == "ID3".to_slice
      size = ((bytes[6].to_i32 & 0x7F) << 21) |
             ((bytes[7].to_i32 & 0x7F) << 14) |
             ((bytes[8].to_i32 & 0x7F) << 7) |
             (bytes[9].to_i32 & 0x7F)
      footer = (bytes[5] & 0x10_u8) != 0_u8 ? 10 : 0
      Math.min(bytes.size, 10 + size + footer)
    end

    private def self.looks_like_mp3_frame?(bytes : Bytes) : Bool
      return false if bytes.size < 4
      return false unless bytes[0] == 0xFF_u8 && (bytes[1] & 0xE0_u8) == 0xE0_u8
      version = (bytes[1] >> 3) & 0x03_u8
      layer = (bytes[1] >> 1) & 0x03_u8
      bitrate_idx = (bytes[2] >> 4) & 0x0F_u8
      sr_idx = (bytes[2] >> 2) & 0x03_u8
      version != 1_u8 && layer == 1_u8 && bitrate_idx >= 1_u8 && bitrate_idx <= 14_u8 && sr_idx <= 2_u8
    end
  end

  # Frame-accurate audio loop region `[start_frame, end_frame)` (end-exclusive).
  struct LoopRegion
    include JSON::Serializable

    getter start_frame : Int64
    getter end_frame : Int64

    def initialize(@start_frame : Int64, @end_frame : Int64)
      raise ValidationError.new("loop start_frame must be >= 0 (got #{@start_frame})") if @start_frame < 0
      raise ValidationError.new("loop end_frame (#{@end_frame}) must be >= start_frame (#{@start_frame})") if @end_frame < @start_frame
    end

    def length_frames : Int64
      Math.max(0_i64, @end_frame - @start_frame)
    end

    def clamp(frames : Int64) : LoopRegion?
      start_f = Math.min(@start_frame, frames)
      end_f = Math.min(@end_frame, frames)
      return if end_f < start_f
      LoopRegion.new(start_f, end_f)
    end

    def self.from_vorbis_tags(tags : Enumerable(String), frames : Int64? = nil) : LoopRegion?
      loop_start : Int64? = nil
      loop_length : Int64? = nil
      loop_end : Int64? = nil

      tags.each do |tag|
        if eq_idx = tag.index('=')
          key = tag[0...eq_idx].strip.upcase
          val = tag[(eq_idx + 1)..].strip
          case key
          when "LOOPSTART"  then loop_start = val.to_i64?
          when "LOOPLENGTH" then loop_length = val.to_i64?
          when "LOOPEND"    then loop_end = val.to_i64?
          end
        end
      end

      start_f = loop_start
      return unless start_f && start_f >= 0
      end_f = if len_f = loop_length
                start_f + len_f
              elsif e_f = loop_end
                e_f
              end
      return unless end_f && end_f >= start_f

      region = LoopRegion.new(start_f, end_f)
      frames ? region.clamp(frames) : region
    end
  end

  # Lightweight `CHIME_*` metadata tags embedded across WAV, OGG Vorbis, Opus, and AIFF containers.
  module ChimeTags
    LOOP_COOKED = "CHIME_LOOP_COOKED"
    LIMITED     = "CHIME_LIMITED"
    CEILING_DB  = "CHIME_CEILING_DB"

    def self.from_vorbis_tags(tags : Enumerable(String)) : Hash(String, String)?
      result = {} of String => String
      tags.each do |tag|
        if eq_idx = tag.index('=')
          key = tag[0...eq_idx].strip.upcase
          next unless key.starts_with?("CHIME_")
          val = tag[(eq_idx + 1)..].strip
          result[key] = val unless val.empty?
        end
      end
      result.empty? ? nil : result
    end

    def self.from_comment_text(text : String) : Hash(String, String)?
      cleaned = text.delete('\0').strip
      return if cleaned.empty?

      result = {} of String => String
      cleaned.split(/[;\n]+/) do |part|
        token = part.strip
        next if token.empty?
        if eq_idx = token.index('=')
          key = token[0...eq_idx].strip.upcase
          next unless key.starts_with?("CHIME_")
          val = token[(eq_idx + 1)..].strip
          result[key] = val unless val.empty?
        end
      end
      result.empty? ? nil : result
    end

    def self.to_comment_text(tags : Hash(String, String)) : String
      tags.keys.sort!.map { |key| "#{key}=#{tags[key]}" }.join(";")
    end
  end

  # Header-level metadata returned by `Chime.inspect_file` and `Codec.inspect`.
  struct AudioInfo
    include JSON::Serializable

    getter path : String?
    getter format : Format
    getter channels : Int32
    getter sample_rate : Int32
    getter bit_depth : Int32
    getter frames : Int64
    getter duration_sec : Float64
    getter bitrate_bps : Int64?
    getter file_size : Int64
    getter decoded_ram_bytes : Int64
    getter loop_region : LoopRegion?
    @[JSON::Field(emit_null: false)]
    getter bpm : Float64?
    @[JSON::Field(emit_null: false)]
    getter beat_count : Int32?
    @[JSON::Field(emit_null: false)]
    getter bar_beats : Int32?
    @[JSON::Field(emit_null: false)]
    getter chime_tags : Hash(String, String)?

    def initialize(
      @format : Format,
      @channels : Int32,
      @sample_rate : Int32,
      @bit_depth : Int32,
      @frames : Int64,
      @duration_sec : Float64,
      @file_size : Int64,
      @decoded_ram_bytes : Int64,
      @path : String? = nil,
      @bitrate_bps : Int64? = nil,
      @loop_region : LoopRegion? = nil,
      @bpm : Float64? = nil,
      @beat_count : Int32? = nil,
      @bar_beats : Int32? = nil,
      @chime_tags : Hash(String, String)? = nil,
    )
    end

    def chime_loop_cooked? : Bool
      @chime_tags.try(&.[ChimeTags::LOOP_COOKED]?) == "1"
    end

    def chime_limited? : Bool
      @chime_tags.try(&.[ChimeTags::LIMITED]?) == "1"
    end

    def chime_ceiling_db : Float64?
      @chime_tags.try(&.[ChimeTags::CEILING_DB]?).try(&.to_f64?)
    end
  end
end
