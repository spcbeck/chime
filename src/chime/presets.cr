require "json"
require "yaml"

module Chime
  # Declarative mastering DSP preset definition used in built-in presets, `chime.yml`, and `--config` files.
  class PresetConfig
    include YAML::Serializable
    include JSON::Serializable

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
    @[YAML::Field(converter: Chime::YamlFloatConverter)]
    getter target_lufs : Float64?
    @[YAML::Field(converter: Chime::YamlFloatConverter)]
    getter target_peak_db : Float64?
    @[YAML::Field(converter: Chime::YamlFloatConverter)]
    getter ceiling_db : Float64?
    getter sample_rate : Int32?
    getter channels : Int32?
    getter? mono : Bool?
    getter? auto_mono : Bool?
    getter? trim_silence : Bool?
    @[YAML::Field(converter: Chime::YamlFloatConverter)]
    getter fade_in_ms : Float64?
    @[YAML::Field(converter: Chime::YamlFloatConverter)]
    getter fade_out_ms : Float64?

    def initialize(
      @highpass_hz : Float64? = nil,
      @lowpass_hz : Float64? = nil,
      @eq : Array(EQBand | String)? = nil,
      @compress : CompressorConfig | String? = nil,
      @compress_mode : String? = nil,
      @loop_preroll_ms : Float64? = nil,
      @pitch_semitones : Float64? = nil,
      @target_lufs : Float64? = nil,
      @target_peak_db : Float64? = nil,
      @ceiling_db : Float64? = nil,
      @sample_rate : Int32? = nil,
      @channels : Int32? = nil,
      @mono : Bool? = nil,
      @auto_mono : Bool? = nil,
      @trim_silence : Bool? = nil,
      @fade_in_ms : Float64? = nil,
      @fade_out_ms : Float64? = nil,
    )
    end

    def resolved_eq_bands : Array(EQBand)
      bands = [] of EQBand
      if list = @eq
        list.each do |item|
          band = case item
                 when EQBand then item
                 when String then EQBand.parse(item)
                 else             raise ValidationError.new("Invalid eq entry")
                 end
          band.validate!
          bands << band
        end
      end
      bands
    end

    def resolved_compressor : CompressorConfig?
      det = (cm = @compress_mode) ? CompressorDetector.parse(cm) : nil
      comp = @compress
      return unless comp
      cfg = case comp
            when CompressorConfig
              comp.validate!
              det ? comp.with_detector(det) : comp
            when String
              CompressorConfig.parse(comp, detector: det || CompressorDetector::RMS)
            else
              raise ValidationError.new("Invalid compress config")
            end
      cfg.validate!
      cfg
    end

    def validate!(context : String = "preset") : Nil
      if hp = @highpass_hz
        raise ValidationError.new("#{context}: highpass_hz must be > 0 (got #{hp})") if hp <= 0.0
      end
      if lp = @lowpass_hz
        raise ValidationError.new("#{context}: lowpass_hz must be > 0 (got #{lp})") if lp <= 0.0
      end
      resolved_eq_bands.each(&.validate!("#{context}: eq"))
      resolved_compressor.try(&.validate!("#{context}: compress"))
      if cm = @compress_mode
        CompressorDetector.parse(cm)
      end
      if pre = @loop_preroll_ms
        raise ValidationError.new("#{context}: loop_preroll_ms must be >= 0 (got #{pre})") if pre < 0.0
      end
      if st = @pitch_semitones
        unless st.finite? && st >= -48.0 && st <= 48.0
          raise ValidationError.new("#{context}: pitch_semitones must be in [-48, 48] (got #{st})")
        end
      end
      if sr = @sample_rate
        raise ValidationError.new("#{context}: sample_rate must be > 0 (got #{sr})") if sr <= 0
      end
      if ch = @channels
        raise ValidationError.new("#{context}: channels must be 1 or 2 (got #{ch})") unless ch.in?(1, 2)
      end
      if fi = @fade_in_ms
        raise ValidationError.new("#{context}: fade_in_ms must be >= 0 (got #{fi})") if fi < 0.0
      end
      if fo = @fade_out_ms
        raise ValidationError.new("#{context}: fade_out_ms must be >= 0 (got #{fo})") if fo < 0.0
      end
    end
  end

  # Built-in and user-defined mastering DSP presets.
  module Presets
    private class PresetFileWrapper
      include YAML::Serializable
      getter presets : Hash(String, PresetConfig)?

      def initialize
      end
    end

    BUILTINS = {
      "radio_clean" => PresetConfig.new(
        highpass_hz: 300.0,
        lowpass_hz: 3400.0,
        eq: ["1800:1.2:3.5", "600:1.0:-2.0"] of (EQBand | String),
        compress: "-20:4:5:80:3",
        compress_mode: "rms"
      ),
      "radio_gritty" => PresetConfig.new(
        highpass_hz: 450.0,
        lowpass_hz: 2800.0,
        eq: ["1400:1.8:6.0", "2400:2.0:4.0", "500:1.2:-3.5"] of (EQBand | String),
        compress: "-24:8:2:50:6",
        compress_mode: "peak"
      ),
      "sfx_punch" => PresetConfig.new(
        highpass_hz: 35.0,
        eq: ["120:1.0:2.5", "3500:1.2:2.0"] of (EQBand | String),
        compress: "-14:3.5:10:70:2",
        compress_mode: "peak"
      ),
    }

    def self.builtin_names : Array(String)
      BUILTINS.keys.sort!
    end

    def self.resolve(name : String, custom : Hash(String, PresetConfig)? = nil) : PresetConfig
      key = name.strip
      if map = custom
        if found = map[key]?
          found.validate!("preset '#{name}'")
          return found
        end
        lower = key.downcase
        map.each do |k, v|
          if k.downcase == lower
            v.validate!("preset '#{name}'")
            return v
          end
        end
      end

      if builtin = BUILTINS[key.downcase]?
        return builtin
      end

      available = (BUILTINS.keys + (custom ? custom.keys : [] of String)).uniq.sort!
      raise ValidationError.new("Unknown preset '#{name}' (available: #{available.join(", ")})")
    end

    def self.load_file(path : String) : Hash(String, PresetConfig)
      raise Error.new("Preset config file '#{path}' not found") unless File.file?(path)
      raw = File.read(path)
      wrapper = PresetFileWrapper.from_yaml(raw)
      if map = wrapper.presets
        map.each { |k, v| v.validate!("preset '#{k}'") }
        return map
      end

      direct = Hash(String, PresetConfig).from_yaml(raw)
      direct.each { |k, v| v.validate!("preset '#{k}'") }
      direct
    rescue ex : YAML::ParseException
      raise ValidationError.new("Invalid preset config '#{path}': #{ex.message}")
    end
  end
end
