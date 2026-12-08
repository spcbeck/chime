require "json"

module Chime
  # Supported audio container formats in chime.
  enum Format
    WAV
    OGG

    def extension : String
      case self
      in WAV then ".wav"
      in OGG then ".ogg"
      end
    end

    def label : String
      case self
      in WAV then "wav"
      in OGG then "ogg"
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
      when "wav", "wave" then WAV
      when "ogg", "oga"  then OGG
      else
        raise ValidationError.new("Unsupported audio format '#{str}' (expected wav or ogg)")
      end
    end

    def self.from_extension?(path : String) : Format?
      case File.extname(path).downcase
      when ".wav", ".wave" then WAV
      when ".ogg", ".oga"  then OGG
      end
    end

    def self.from_extension(path : String) : Format
      from_extension?(path) || raise FormatError.new("Unknown audio file extension for '#{path}'")
    end

    def self.detect(bytes : Bytes, filename : String? = nil) : Format
      if bytes.size >= 12 && bytes[0, 4] == "RIFF".to_slice && bytes[8, 4] == "WAVE".to_slice
        return WAV
      end
      if bytes.size >= 4 && bytes[0, 4] == "OggS".to_slice
        return OGG
      end
      if fname = filename
        if ext_fmt = from_extension?(fname)
          return ext_fmt
        end
      end
      raise FormatError.new("Unable to detect audio format#{filename ? " for '#{filename}'" : ""}")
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
    )
    end
  end
end
