module Chime
  module Transforms
    # Leading/trailing silence trimmer with configurable padding and edge fades.
    module Trim
      def self.trim_silence(
        buffer : AudioBuffer,
        threshold_db : Float64 = -60.0,
        pad_ms : Float64 = 10.0,
        fade_ms : Float64 = 5.0,
      ) : AudioBuffer
        frames = buffer.frames
        channels = buffer.channels
        return buffer.clone if frames == 0

        thresh = Analyzer.db_to_linear(threshold_db).to_f32
        src = buffer.samples

        first_active : Int32? = nil
        f_idx = 0
        while f_idx < frames
          base = f_idx * channels
          ch = 0
          while ch < channels
            if src[base + ch].abs >= thresh
              first_active = f_idx
              break
            end
            ch += 1
          end
          break if first_active
          f_idx += 1
        end

        return AudioBuffer.zeros(0, channels, buffer.sample_rate) unless first_active

        last_active = first_active
        b_idx = frames - 1
        while b_idx > first_active
          base = b_idx * channels
          found = false
          ch = 0
          while ch < channels
            if src[base + ch].abs >= thresh
              found = true
              break
            end
            ch += 1
          end
          if found
            last_active = b_idx
            break
          end
          b_idx -= 1
        end

        pad_frames = Math.max(0, ((pad_ms / 1000.0) * buffer.sample_rate.to_f64).round.to_i32)
        start_f = Math.max(0, first_active - pad_frames)
        end_f = Math.min(frames - 1, last_active + pad_frames)
        out_frames = end_f - start_f + 1

        dst = Slice(Float32).new(out_frames * channels)
        src[start_f * channels, out_frames * channels].copy_to(dst)

        fade_frames = Math.min(out_frames // 2, Math.max(0, ((fade_ms / 1000.0) * buffer.sample_rate.to_f64).round.to_i32))
        if fade_frames > 1
          i = 0
          while i < fade_frames
            in_gain = i.to_f32 / fade_frames.to_f32
            out_gain = (fade_frames - 1 - i).to_f32 / fade_frames.to_f32
            in_base = i * channels
            out_base = (out_frames - fade_frames + i) * channels
            ch = 0
            while ch < channels
              dst[in_base + ch] *= in_gain
              dst[out_base + ch] *= out_gain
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
