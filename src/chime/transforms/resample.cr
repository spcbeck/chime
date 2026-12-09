module Chime
  module Transforms
    # Anti-aliased Lanczos-3 windowed-sinc sample rate converter.
    module Resample
      LANCZOS_A        =    3
      LANCZOS_LUT_RES  = 1024
      LANCZOS_LUT_SIZE = LANCZOS_A * LANCZOS_LUT_RES + 1
      LANCZOS_LUT      = build_lanczos_lut

      def self.call(buffer : AudioBuffer, target_rate : Int32) : AudioBuffer
        raise ValidationError.new("target_rate must be >= 1 (got #{target_rate})") if target_rate < 1
        return buffer.clone if buffer.sample_rate == target_rate
        return AudioBuffer.zeros(0, buffer.channels, target_rate) if buffer.frames == 0

        ratio = target_rate.to_f64 / buffer.sample_rate.to_f64
        resample_by_ratio(buffer, ratio, target_rate)
      end

      def self.resample_by_ratio(buffer : AudioBuffer, ratio : Float64, target_rate : Int32 = buffer.sample_rate) : AudioBuffer
        raise ValidationError.new("resample ratio must be > 0 (got #{ratio})") unless ratio.finite? && ratio > 0.0
        raise ValidationError.new("target_rate must be >= 1 (got #{target_rate})") if target_rate < 1
        return buffer.clone if (ratio - 1.0).abs < 1e-12 && buffer.sample_rate == target_rate
        return AudioBuffer.zeros(0, buffer.channels, target_rate) if buffer.frames == 0

        inv_ratio = 1.0 / ratio
        cutoff = ratio < 1.0 ? ratio : 1.0
        support = LANCZOS_A.to_f64 / cutoff

        src_frames = buffer.frames
        dst_frames = Math.max(1, (src_frames.to_f64 * ratio).round.to_i32)
        channels = buffer.channels
        src = buffer.samples
        dst = Slice(Float32).new(dst_frames * channels, 0.0_f32)
        lut = LANCZOS_LUT
        acc = Array(Float64).new(channels > 2 ? channels : 0, 0.0)

        f_idx = 0
        while f_idx < dst_frames
          src_pos = f_idx.to_f64 * inv_ratio
          lo = Math.max(0, (src_pos - support).floor.to_i32)
          hi = Math.min(src_frames - 1, (src_pos + support).ceil.to_i32)
          wsum = 0.0

          case channels
          when 1
            sum0 = 0.0
            k = lo
            while k <= hi
              w = lanczos_fast(lut, (src_pos - k.to_f64) * cutoff) * cutoff
              sum0 += src[k].to_f64 * w
              wsum += w
              k += 1
            end
            dst[f_idx] = (wsum > 1e-12 ? (sum0 / wsum) : 0.0).to_f32
          when 2
            sum0 = 0.0
            sum1 = 0.0
            k = lo
            while k <= hi
              w = lanczos_fast(lut, (src_pos - k.to_f64) * cutoff) * cutoff
              s_base = k * 2
              sum0 += src[s_base].to_f64 * w
              sum1 += src[s_base + 1].to_f64 * w
              wsum += w
              k += 1
            end
            d_base = f_idx * 2
            if wsum > 1e-12
              inv_w = 1.0 / wsum
              dst[d_base] = (sum0 * inv_w).to_f32
              dst[d_base + 1] = (sum1 * inv_w).to_f32
            else
              dst[d_base] = 0.0_f32
              dst[d_base + 1] = 0.0_f32
            end
          else
            acc.fill(0.0)
            k = lo
            while k <= hi
              w = lanczos_fast(lut, (src_pos - k.to_f64) * cutoff) * cutoff
              s_base = k * channels
              ch = 0
              while ch < channels
                acc[ch] += src[s_base + ch].to_f64 * w
                ch += 1
              end
              wsum += w
              k += 1
            end
            d_base = f_idx * channels
            inv_w = wsum > 1e-12 ? (1.0 / wsum) : 0.0
            ch = 0
            while ch < channels
              dst[d_base + ch] = (acc[ch] * inv_w).to_f32
              ch += 1
            end
          end
          f_idx += 1
        end

        AudioBuffer.new(dst, channels, target_rate)
      end

      private def self.build_lanczos_lut : Slice(Float64)
        lut = Slice(Float64).new(LANCZOS_LUT_SIZE)
        LANCZOS_LUT_SIZE.times do |idx|
          lut[idx] = lanczos(idx.to_f64 / LANCZOS_LUT_RES.to_f64)
        end
        lut
      end

      private def self.lanczos_fast(lut : Slice(Float64), x : Float64) : Float64
        ax = x.abs
        return 1.0 if ax < 1e-12
        return 0.0 if ax >= LANCZOS_A.to_f64
        scaled = ax * LANCZOS_LUT_RES.to_f64
        idx = scaled.to_i32
        return 0.0 if idx >= LANCZOS_LUT_SIZE - 1
        frac = scaled - idx.to_f64
        lut[idx] + (lut[idx + 1] - lut[idx]) * frac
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
