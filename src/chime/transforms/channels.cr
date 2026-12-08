module Chime
  module Transforms
    # Channel layout conversions (mono downmix, stereo upmix/extract).
    module Channels
      def self.to_mono(buffer : AudioBuffer) : AudioBuffer
        return buffer.clone if buffer.channels == 1

        frames = buffer.frames
        ch_count = buffer.channels
        src = buffer.samples
        dst = Slice(Float32).new(frames)
        inv = 1.0_f32 / ch_count.to_f32

        f_idx = 0
        while f_idx < frames
          base = f_idx * ch_count
          acc = 0.0_f32
          ch = 0
          while ch < ch_count
            acc += src[base + ch]
            ch += 1
          end
          dst[f_idx] = acc * inv
          f_idx += 1
        end

        AudioBuffer.new(dst, 1, buffer.sample_rate)
      end

      def self.to_stereo(buffer : AudioBuffer) : AudioBuffer
        return buffer.clone if buffer.channels == 2

        frames = buffer.frames
        src_ch = buffer.channels
        src = buffer.samples
        dst = Slice(Float32).new(frames * 2)

        if src_ch == 1
          f_idx = 0
          while f_idx < frames
            v = src[f_idx]
            d_base = f_idx * 2
            dst[d_base] = v
            dst[d_base + 1] = v
            f_idx += 1
          end
        else
          f_idx = 0
          while f_idx < frames
            s_base = f_idx * src_ch
            d_base = f_idx * 2
            dst[d_base] = src[s_base]
            dst[d_base + 1] = src[s_base + 1]
            f_idx += 1
          end
        end

        AudioBuffer.new(dst, 2, buffer.sample_rate)
      end

      def self.fake_stereo?(buffer : AudioBuffer, tolerance_db : Float64 = -50.0) : Bool
        return false unless buffer.channels == 2
        frames = buffer.frames
        return true if frames == 0

        samples = buffer.samples
        max_diff = 0.0
        sum_sig_sq = 0.0
        sum_diff_sq = 0.0

        f_idx = 0
        while f_idx < frames
          base = f_idx * 2
          left = samples[base].to_f64
          right = samples[base + 1].to_f64
          diff = (left - right).abs
          max_diff = diff if diff > max_diff
          mid = 0.5 * (left + right)
          sum_sig_sq += mid * mid
          sum_diff_sq += diff * diff
          f_idx += 1
        end

        return true if max_diff <= 1e-4

        sig_rms = Math.sqrt(sum_sig_sq / frames.to_f64)
        diff_rms = Math.sqrt(sum_diff_sq / frames.to_f64)
        return false if sig_rms <= 1e-8

        (diff_rms / sig_rms) <= Analyzer.db_to_linear(tolerance_db)
      end

      def self.auto_mono(buffer : AudioBuffer, tolerance_db : Float64 = -50.0) : AudioBuffer
        fake_stereo?(buffer, tolerance_db) ? to_mono(buffer) : buffer.clone
      end

      def self.convert(buffer : AudioBuffer, target_channels : Int32) : AudioBuffer
        case target_channels
        when 1 then to_mono(buffer)
        when 2 then to_stereo(buffer)
        else
          raise ValidationError.new("Unsupported target channel count #{target_channels} (expected 1 or 2)")
        end
      end
    end
  end
end
