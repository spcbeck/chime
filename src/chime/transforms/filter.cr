module Chime
  module Transforms
    # Second-order Butterworth high-pass biquad filter for sub-audible rumble removal.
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

        frames = buffer.frames
        channels = buffer.channels
        return buffer.clone if frames == 0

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
