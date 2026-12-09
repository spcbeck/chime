require "json"
require "yaml"

module Chime
  # Parametric peaking EQ band specification (`FREQ:Q:GAIN_DB`).
  struct EQBand
    include JSON::Serializable
    include YAML::Serializable

    getter freq_hz : Float64
    getter q : Float64
    getter gain_db : Float64

    def initialize(@freq_hz : Float64, @q : Float64, @gain_db : Float64)
      validate!
    end

    def validate!(context : String = "eq") : Nil
      raise ValidationError.new("#{context} freq_hz must be finite and > 0 (got #{@freq_hz})") unless @freq_hz.finite? && @freq_hz > 0.0
      raise ValidationError.new("#{context} q must be finite and > 0 (got #{@q})") unless @q.finite? && @q > 0.0
      raise ValidationError.new("#{context} gain_db must be finite (got #{@gain_db})") unless @gain_db.finite?
    end

    def self.parse(spec : String) : EQBand
      parts = spec.strip.split(':')
      unless parts.size == 3
        raise ValidationError.new("Invalid --eq spec '#{spec}' (expected FREQ:Q:GAIN_DB, e.g. 1800:1.2:3.5)")
      end
      freq = parts[0].to_f64? || raise ValidationError.new("Invalid --eq frequency '#{parts[0]}' in '#{spec}'")
      q = parts[1].to_f64? || raise ValidationError.new("Invalid --eq Q '#{parts[1]}' in '#{spec}'")
      gain = parts[2].to_f64? || raise ValidationError.new("Invalid --eq gain_db '#{parts[2]}' in '#{spec}'")
      new(freq, q, gain)
    end
  end

  module Transforms
    # Second-order RBJ biquad filters: Butterworth high-pass, low-pass, and parametric peaking EQ.
    module Filter
      def self.highpass(
        buffer : AudioBuffer,
        cutoff_hz : Float64 = 40.0,
        q : Float64 = 0.7071067811865476,
      ) : AudioBuffer
        nyquist = buffer.sample_rate.to_f64 * 0.5
        if cutoff_hz <= 0.0 || cutoff_hz >= nyquist
          raise ValidationError.new("highpass cutoff_hz must be in (0, #{nyquist}) (got #{cutoff_hz})")
        end
        raise ValidationError.new("highpass q must be > 0 (got #{q})") if q <= 0.0
        return buffer.clone if buffer.frames == 0

        omega = Math::TAU * cutoff_hz / buffer.sample_rate.to_f64
        cos_w = Math.cos(omega)
        sin_w = Math.sin(omega)
        alpha = sin_w / (2.0 * q)
        a0 = 1.0 + alpha

        b0 = ((1.0 + cos_w) * 0.5) / a0
        b1 = -(1.0 + cos_w) / a0
        b2 = b0
        a1 = (-2.0 * cos_w) / a0
        a2 = (1.0 - alpha) / a0

        apply_biquad(buffer, b0, b1, b2, a1, a2)
      end

      def self.lowpass(
        buffer : AudioBuffer,
        cutoff_hz : Float64,
        q : Float64 = 0.7071067811865476,
      ) : AudioBuffer
        nyquist = buffer.sample_rate.to_f64 * 0.5
        if cutoff_hz <= 0.0 || cutoff_hz >= nyquist
          raise ValidationError.new("lowpass cutoff_hz must be in (0, #{nyquist}) (got #{cutoff_hz})")
        end
        raise ValidationError.new("lowpass q must be > 0 (got #{q})") if q <= 0.0
        return buffer.clone if buffer.frames == 0

        omega = Math::TAU * cutoff_hz / buffer.sample_rate.to_f64
        cos_w = Math.cos(omega)
        sin_w = Math.sin(omega)
        alpha = sin_w / (2.0 * q)
        a0 = 1.0 + alpha

        b0 = ((1.0 - cos_w) * 0.5) / a0
        b1 = (1.0 - cos_w) / a0
        b2 = b0
        a1 = (-2.0 * cos_w) / a0
        a2 = (1.0 - alpha) / a0

        apply_biquad(buffer, b0, b1, b2, a1, a2)
      end

      def self.peaking_eq(
        buffer : AudioBuffer,
        freq_hz : Float64,
        q : Float64,
        gain_db : Float64,
      ) : AudioBuffer
        nyquist = buffer.sample_rate.to_f64 * 0.5
        if freq_hz <= 0.0 || freq_hz >= nyquist
          raise ValidationError.new("peaking_eq freq_hz must be in (0, #{nyquist}) (got #{freq_hz})")
        end
        raise ValidationError.new("peaking_eq q must be > 0 (got #{q})") if q <= 0.0
        raise ValidationError.new("peaking_eq gain_db must be finite (got #{gain_db})") unless gain_db.finite?
        return buffer.clone if buffer.frames == 0 || gain_db.abs < 1e-9

        a_lin = 10.0 ** (gain_db / 40.0)
        omega = Math::TAU * freq_hz / buffer.sample_rate.to_f64
        cos_w = Math.cos(omega)
        sin_w = Math.sin(omega)
        alpha = sin_w / (2.0 * q)
        a0 = 1.0 + alpha / a_lin

        b0 = (1.0 + alpha * a_lin) / a0
        b1 = (-2.0 * cos_w) / a0
        b2 = (1.0 - alpha * a_lin) / a0
        a1 = b1
        a2 = (1.0 - alpha / a_lin) / a0

        apply_biquad(buffer, b0, b1, b2, a1, a2)
      end

      def self.peaking_eq(buffer : AudioBuffer, band : EQBand) : AudioBuffer
        peaking_eq(buffer, band.freq_hz, band.q, band.gain_db)
      end

      private def self.apply_biquad(
        buffer : AudioBuffer,
        b0 : Float64,
        b1 : Float64,
        b2 : Float64,
        a1 : Float64,
        a2 : Float64,
      ) : AudioBuffer
        frames = buffer.frames
        channels = buffer.channels
        src = buffer.samples
        dst = Slice(Float32).new(src.size)
        z1 = Array(Float64).new(channels, 0.0)
        z2 = Array(Float64).new(channels, 0.0)

        f_idx = 0
        while f_idx < frames
          base = f_idx * channels
          ch = 0
          while ch < channels
            x = src[base + ch].to_f64
            y = b0 * x + z1[ch]
            z1[ch] = b1 * x - a1 * y + z2[ch]
            z2[ch] = b2 * x - a2 * y
            dst[base + ch] = y.to_f32
            ch += 1
          end
          f_idx += 1
        end

        AudioBuffer.new(dst, channels, buffer.sample_rate)
      end
    end
  end
end
