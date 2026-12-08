module Chime
  module Transforms
    # Anti-aliased Lanczos-3 windowed-sinc sample rate converter.
    module Resample
      LANCZOS_A = 3

      def self.call(buffer : AudioBuffer, target_rate : Int32) : AudioBuffer
        raise ValidationError.new("target_rate must be >= 1 (got #{target_rate})") if target_rate < 1
        return buffer.clone if buffer.sample_rate == target_rate
        return AudioBuffer.zeros(0, buffer.channels, target_rate) if buffer.frames == 0

        src_rate = buffer.sample_rate.to_f64
        dst_rate = target_rate.to_f64
        ratio = dst_rate / src_rate
        cutoff = ratio < 1.0 ? ratio : 1.0
        support = LANCZOS_A.to_f64 / cutoff

        src_frames = buffer.frames
        dst_frames = Math.max(1, (src_frames.to_f64 * ratio).round.to_i32)
        channels = buffer.channels
        src = buffer.samples
        dst = Slice(Float32).new(dst_frames * channels, 0.0_f32)

        f_idx = 0
        while f_idx < dst_frames
          src_pos = f_idx.to_f64 / ratio
          lo = Math.max(0, (src_pos - support).floor.to_i32)
          hi = Math.min(src_frames - 1, (src_pos + support).ceil.to_i32)

          ch = 0
          while ch < channels
            sum = 0.0
            wsum = 0.0
            k = lo
            while k <= hi
              dx = (src_pos - k.to_f64) * cutoff
              w = lanczos(dx) * cutoff
              sum += src[k * channels + ch].to_f64 * w
              wsum += w
              k += 1
            end
            dst[f_idx * channels + ch] = (wsum > 1e-12 ? (sum / wsum) : 0.0).to_f32
            ch += 1
          end
          f_idx += 1
        end

        AudioBuffer.new(dst, channels, target_rate)
      end

      private def self.lanczos(x : Float64) : Float64
        ax = x.abs
        return 1.0 if ax < 1e-12
        return 0.0 if ax >= LANCZOS_A.to_f64
        sinc(x) * sinc(x / LANCZOS_A.to_f64)
      end

      private def self.sinc(x : Float64) : Float64
        px = Math::PI * x
        Math.sin(px) / px
      end
    end
  end
end
