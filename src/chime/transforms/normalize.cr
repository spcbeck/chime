module Chime
  module Transforms
    # DC removal, gain, brickwall peak limiting, and peak/LUFS loudness normalization.
    module Normalize
      def self.remove_dc(buffer : AudioBuffer) : AudioBuffer
        frames = buffer.frames
        channels = buffer.channels
        return buffer.clone if frames == 0

        src = buffer.samples
        means = Array(Float64).new(channels, 0.0)
        f_idx = 0
        while f_idx < frames
          base = f_idx * channels
          ch = 0
          while ch < channels
            means[ch] += src[base + ch].to_f64
            ch += 1
          end
          f_idx += 1
        end

        channels.times { |chan| means[chan] /= frames.to_f64 }

        dst = Slice(Float32).new(src.size)
        f_idx = 0
        while f_idx < frames
          base = f_idx * channels
          ch = 0
          while ch < channels
            dst[base + ch] = (src[base + ch].to_f64 - means[ch]).to_f32
            ch += 1
          end
          f_idx += 1
        end

        AudioBuffer.new(dst, channels, buffer.sample_rate)
      end

      def self.apply_gain_db(buffer : AudioBuffer, gain_db : Float64) : AudioBuffer
        gain = Analyzer.db_to_linear(gain_db).to_f32
        src = buffer.samples
        dst = Slice(Float32).new(src.size)
        i = 0
        while i < src.size
          dst[i] = src[i] * gain
          i += 1
        end
        AudioBuffer.new(dst, buffer.channels, buffer.sample_rate)
      end

      # Linked-channel envelope limiter + hard safety clip guaranteeing `|x| <= ceiling_linear`.
      def self.limit(
        buffer : AudioBuffer,
        ceiling_dbfs : Float64 = -1.0,
        release_ms : Float64 = 50.0,
      ) : AudioBuffer
        frames = buffer.frames
        channels = buffer.channels
        return buffer.clone if frames == 0

        ceiling = Analyzer.db_to_linear(ceiling_dbfs).to_f32
        rel_samples = Math.max(1.0, buffer.sample_rate.to_f64 * (release_ms / 1000.0))
        rel_coeff = Math.exp(-1.0 / rel_samples)

        src = buffer.samples
        dst = Slice(Float32).new(src.size)
        gain = 1.0

        f_idx = 0
        while f_idx < frames
          base = f_idx * channels
          frame_peak = 0.0_f32
          ch = 0
          while ch < channels
            av = src[base + ch].abs
            frame_peak = av if av > frame_peak
            ch += 1
          end

          target_gain = frame_peak > ceiling ? (ceiling.to_f64 / frame_peak.to_f64) : 1.0
          if target_gain < gain
            gain = target_gain
          else
            gain = 1.0 - (1.0 - gain) * rel_coeff
          end

          g32 = gain.to_f32
          ch = 0
          while ch < channels
            dst[base + ch] = (src[base + ch] * g32).clamp(-ceiling, ceiling)
            ch += 1
          end
          f_idx += 1
        end

        AudioBuffer.new(dst, channels, buffer.sample_rate)
      end

      def self.normalize_peak(buffer : AudioBuffer, target_dbfs : Float64 = -1.0) : AudioBuffer
        return buffer.clone if buffer.frames == 0

        peak = 0.0_f32
        buffer.samples.each do |smp|
          av = smp.abs
          peak = av if av > peak
        end
        return buffer.clone if peak <= 1e-8_f32

        target_lin = Analyzer.db_to_linear(target_dbfs)
        gain_db = 20.0 * Math.log10(target_lin / peak.to_f64)
        apply_gain_db(buffer, gain_db)
      end

      def self.normalize_lufs(
        buffer : AudioBuffer,
        target_lufs : Float64 = -16.0,
        ceiling_dbfs : Float64 = -1.0,
      ) : AudioBuffer
        return buffer.clone if buffer.frames == 0

        cur_lufs = Analyzer.compute_integrated_lufs(buffer)
        return buffer.clone if cur_lufs <= Analyzer::FLOOR_DB + 1.0

        gain_db = target_lufs - cur_lufs
        gained = apply_gain_db(buffer, gain_db)
        limit(gained, ceiling_dbfs: ceiling_dbfs)
      end
    end
  end
end
