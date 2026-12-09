require "json"
require "yaml"

module Chime
  enum CompressorDetector
    RMS
    Peak

    def self.parse(str : String) : CompressorDetector
      case str.strip.downcase
      when "rms"  then RMS
      when "peak" then Peak
      else
        raise ValidationError.new("Unsupported compressor detector '#{str}' (expected rms or peak)")
      end
    end

    def label : String
      case self
      in RMS  then "rms"
      in Peak then "peak"
      end
    end

    def to_json(json : JSON::Builder) : Nil
      json.string(label)
    end

    def self.new(pull : JSON::PullParser) : self
      parse(pull.read_string)
    end

    def to_yaml(yaml : YAML::Nodes::Builder) : Nil
      yaml.scalar(label)
    end

    def self.new(ctx : YAML::ParseContext, node : YAML::Nodes::Node) : self
      unless node.is_a?(YAML::Nodes::Scalar)
        node.raise "Expected scalar for CompressorDetector"
      end
      parse(node.value)
    end
  end

  # Feed-forward dynamic range compressor configuration (`THRESHOLD_DB:RATIO:ATTACK_MS:RELEASE_MS[:MAKEUP_DB]`).
  struct CompressorConfig
    include JSON::Serializable
    include YAML::Serializable

    getter threshold_db : Float64
    getter ratio : Float64
    getter attack_ms : Float64
    getter release_ms : Float64
    getter makeup_db : Float64 = 0.0
    getter knee_db : Float64 = 0.0
    getter detector : CompressorDetector = CompressorDetector::RMS

    def initialize(
      @threshold_db : Float64 = -18.0,
      @ratio : Float64 = 4.0,
      @attack_ms : Float64 = 10.0,
      @release_ms : Float64 = 80.0,
      @makeup_db : Float64 = 0.0,
      @knee_db : Float64 = 0.0,
      @detector : CompressorDetector = CompressorDetector::RMS,
    )
      validate!
    end

    def validate!(context : String = "compress") : Nil
      raise ValidationError.new("#{context} threshold_db must be finite (got #{@threshold_db})") unless @threshold_db.finite?
      raise ValidationError.new("#{context} ratio must be >= 1.0 (got #{@ratio})") unless @ratio.finite? && @ratio >= 1.0
      raise ValidationError.new("#{context} attack_ms must be >= 0 (got #{@attack_ms})") unless @attack_ms.finite? && @attack_ms >= 0.0
      raise ValidationError.new("#{context} release_ms must be >= 0 (got #{@release_ms})") unless @release_ms.finite? && @release_ms >= 0.0
      raise ValidationError.new("#{context} makeup_db must be finite (got #{@makeup_db})") unless @makeup_db.finite?
      raise ValidationError.new("#{context} knee_db must be >= 0 (got #{@knee_db})") unless @knee_db.finite? && @knee_db >= 0.0
    end

    def with_detector(detector : CompressorDetector) : CompressorConfig
      CompressorConfig.new(
        threshold_db: @threshold_db,
        ratio: @ratio,
        attack_ms: @attack_ms,
        release_ms: @release_ms,
        makeup_db: @makeup_db,
        knee_db: @knee_db,
        detector: detector
      )
    end

    def self.parse(spec : String, detector : CompressorDetector = CompressorDetector::RMS) : CompressorConfig
      parts = spec.strip.split(':')
      unless parts.size.in?(4, 5)
        raise ValidationError.new("Invalid --compress spec '#{spec}' (expected THRESHOLD_DB:RATIO:ATTACK_MS:RELEASE_MS[:MAKEUP_DB])")
      end

      thresh = parts[0].to_f64? || raise ValidationError.new("Invalid --compress threshold_db '#{parts[0]}' in '#{spec}'")
      ratio = parts[1].to_f64? || raise ValidationError.new("Invalid --compress ratio '#{parts[1]}' in '#{spec}'")
      attack = parts[2].to_f64? || raise ValidationError.new("Invalid --compress attack_ms '#{parts[2]}' in '#{spec}'")
      release = parts[3].to_f64? || raise ValidationError.new("Invalid --compress release_ms '#{parts[3]}' in '#{spec}'")
      makeup = if parts.size == 5
                 parts[4].to_f64? || raise ValidationError.new("Invalid --compress makeup_db '#{parts[4]}' in '#{spec}'")
               else
                 0.0
               end

      new(
        threshold_db: thresh,
        ratio: ratio,
        attack_ms: attack,
        release_ms: release,
        makeup_db: makeup,
        detector: detector
      )
    end
  end

  module Transforms
    # Stereo-linked feed-forward dynamic range compressor supporting RMS and Peak detection.
    module Compressor
      RMS_WINDOW_SEC = 0.010

      def self.call(buffer : AudioBuffer, config : CompressorConfig) : AudioBuffer
        config.validate!
        frames = buffer.frames
        channels = buffer.channels
        return buffer.clone if frames == 0

        sr = buffer.sample_rate.to_f64
        atk_coeff = config.attack_ms <= 0.0 ? 0.0 : Math.exp(-1.0 / (sr * (config.attack_ms / 1000.0)))
        rel_coeff = config.release_ms <= 0.0 ? 0.0 : Math.exp(-1.0 / (sr * (config.release_ms / 1000.0)))
        rms_coeff = Math.exp(-1.0 / (sr * RMS_WINDOW_SEC))

        src = buffer.samples
        dst = Slice(Float32).new(src.size)
        inv_ch = 1.0 / channels.to_f64
        slope = 1.0 - (1.0 / config.ratio)
        thresh = config.threshold_db
        knee = config.knee_db
        makeup = config.makeup_db

        rms_sq = 0.0
        env_lin = 0.0
        gr_db = 0.0

        f_idx = 0
        while f_idx < frames
          base = f_idx * channels

          if config.detector.rms?
            sq_sum = 0.0
            ch = 0
            while ch < channels
              v = src[base + ch].to_f64
              sq_sum += v * v
              ch += 1
            end
            rms_sq = rms_coeff * rms_sq + (1.0 - rms_coeff) * (sq_sum * inv_ch)
            level_db = rms_sq <= 1e-24 ? Analyzer::FLOOR_DB : Math.max(Analyzer::FLOOR_DB, 10.0 * Math.log10(rms_sq))
            target_gr_db = gain_reduction_db(level_db, thresh, slope, knee)
            coeff = target_gr_db > gr_db ? atk_coeff : rel_coeff
            gr_db = coeff * gr_db + (1.0 - coeff) * target_gr_db
          else
            frame_peak = 0.0
            ch = 0
            while ch < channels
              av = src[base + ch].abs.to_f64
              frame_peak = av if av > frame_peak
              ch += 1
            end
            coeff = frame_peak > env_lin ? atk_coeff : rel_coeff
            env_lin = coeff * env_lin + (1.0 - coeff) * frame_peak
            level_db = Analyzer.linear_to_db(env_lin)
            gr_db = gain_reduction_db(level_db, thresh, slope, knee)
          end

          gain = Analyzer.db_to_linear(-gr_db + makeup).to_f32
          ch = 0
          while ch < channels
            dst[base + ch] = src[base + ch] * gain
            ch += 1
          end
          f_idx += 1
        end

        AudioBuffer.new(dst, channels, buffer.sample_rate)
      end

      private def self.gain_reduction_db(level_db : Float64, threshold_db : Float64, slope : Float64, knee_db : Float64) : Float64
        diff = level_db - threshold_db
        if knee_db <= 0.0
          diff > 0.0 ? diff * slope : 0.0
        else
          half_w = knee_db * 0.5
          if diff < -half_w
            0.0
          elsif diff <= half_w
            x = diff + half_w
            slope * (x * x) / (2.0 * knee_db)
          else
            diff * slope
          end
        end
      end
    end
  end
end
