module Chime
  module Transforms
    # Seamless equal-power loop crossfader wrapping tail audio into the head.
    module Loop
      def self.crossfade_loop(buffer : AudioBuffer, crossfade_ms : Float64 = 100.0) : AudioBuffer
        raise ValidationError.new("crossfade_ms must be >= 0 (got #{crossfade_ms})") if crossfade_ms < 0.0
        frames = buffer.frames
        channels = buffer.channels
        return buffer.clone if frames < 4 || crossfade_ms == 0.0

        xfade = ((crossfade_ms / 1000.0) * buffer.sample_rate.to_f64).round.to_i32
        xfade = Math.min(xfade, frames // 3)
        return buffer.clone if xfade < 2

        out_frames = frames - xfade
        src = buffer.samples
        dst = Slice(Float32).new(out_frames * channels)
        src[0, out_frames * channels].copy_to(dst)

        # Equal-power crossfade: head[0...xfade] fades in while tail[out_frames...frames] fades out.
        i = 0
        while i < xfade
          t = i.to_f64 / (xfade - 1).to_f64
          theta = t * (Math::PI / 2.0)
          head_gain = Math.sin(theta).to_f32
          tail_gain = Math.cos(theta).to_f32

          head_base = i * channels
          tail_base = (out_frames + i) * channels
          ch = 0
          while ch < channels
            dst[head_base + ch] = src[head_base + ch] * head_gain + src[tail_base + ch] * tail_gain
            ch += 1
          end
          i += 1
        end

        AudioBuffer.new(dst, channels, buffer.sample_rate)
      end
    end
  end
end
