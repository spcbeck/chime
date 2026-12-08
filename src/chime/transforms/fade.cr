module Chime
  module Transforms
    # Raised-cosine fade-in and fade-out envelopes.
    module Fade
      def self.apply(
        buffer : AudioBuffer,
        fade_in_ms : Float64 = 0.0,
        fade_out_ms : Float64 = 0.0,
      ) : AudioBuffer
        raise ValidationError.new("fade_in_ms must be >= 0 (got #{fade_in_ms})") if fade_in_ms < 0.0
        raise ValidationError.new("fade_out_ms must be >= 0 (got #{fade_out_ms})") if fade_out_ms < 0.0

        frames = buffer.frames
        channels = buffer.channels
        dst = buffer.samples.dup
        return AudioBuffer.new(dst, channels, buffer.sample_rate) if frames == 0

        in_frames = Math.min(frames, ((fade_in_ms / 1000.0) * buffer.sample_rate.to_f64).round.to_i32)
        out_frames = Math.min(frames, ((fade_out_ms / 1000.0) * buffer.sample_rate.to_f64).round.to_i32)

        if in_frames > 0
          denom = in_frames > 1 ? in_frames.to_f64 : 1.0
          i = 0
          while i < in_frames
            gain = (0.5 * (1.0 - Math.cos(Math::PI * (i.to_f64 / denom)))).to_f32
            base = i * channels
            ch = 0
            while ch < channels
              dst[base + ch] *= gain
              ch += 1
            end
            i += 1
          end
        end

        if out_frames > 0
          denom = out_frames > 1 ? out_frames.to_f64 : 1.0
          i = 0
          while i < out_frames
            remaining = out_frames - 1 - i
            gain = (0.5 * (1.0 - Math.cos(Math::PI * (remaining.to_f64 / denom)))).to_f32
            base = (frames - out_frames + i) * channels
            ch = 0
            while ch < channels
              dst[base + ch] *= gain
              ch += 1
            end
            i += 1
          end
        end

        AudioBuffer.new(dst, channels, buffer.sample_rate)
      end
    end
  end
end
