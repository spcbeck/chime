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

      # Lookahead linked-channel envelope limiter + hard safety clip guaranteeing `|x| <= ceiling_linear`.
      def self.limit(
        buffer : AudioBuffer,
        ceiling_dbfs : Float64 = -1.0,
        release_ms : Float64 = 50.0,
        lookahead_ms : Float64 = 5.0,
      ) : AudioBuffer
        frames = buffer.frames
        channels = buffer.channels
        return buffer.clone if frames == 0

        ceiling = Analyzer.db_to_linear(ceiling_dbfs).to_f32
        rel_samples = Math.max(1.0, buffer.sample_rate.to_f64 * (release_ms / 1000.0))
        rel_coeff = Math.exp(-1.0 / rel_samples)
        la_frames = Math.max(0, (buffer.sample_rate.to_f64 * (lookahead_ms / 1000.0)).round.to_i32)

        src = buffer.samples
        target_gains = Array(Float64).new(frames, 1.0)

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

          if frame_peak > ceiling
            target_gains[f_idx] = ceiling.to_f64 / frame_peak.to_f64
          end
          f_idx += 1
        end

        if la_frames > 0 && frames > 1
          inv_la = 1.0 / la_frames.to_f64
          f_idx = frames - 2
          while f_idx >= 0
            nxt = target_gains[f_idx + 1]
            if nxt < 1.0
              ramped = nxt + (1.0 - nxt) * inv_la
              target_gains[f_idx] = ramped if ramped < target_gains[f_idx]
            end
            f_idx -= 1
          end
        end

        dst = Slice(Float32).new(src.size)
        gain = 1.0
        f_idx = 0
        while f_idx < frames
          t_gain = target_gains[f_idx]
          if t_gain < gain
            gain = t_gain
          else
            gain = Math.min(t_gain, 1.0 - (1.0 - gain) * rel_coeff)
          end

          g32 = gain.to_f32
          base = f_idx * channels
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
        ceiling_dbfs : Float64? = -1.0,
      ) : AudioBuffer
        return buffer.clone if buffer.frames == 0

        cur_lufs = Analyzer.compute_integrated_lufs(buffer)
        return buffer.clone if cur_lufs <= Analyzer::FLOOR_DB + 1.0

        gain_db = target_lufs - cur_lufs
        gained = apply_gain_db(buffer, gain_db)
        if ceil = ceiling_dbfs
          limit(gained, ceiling_dbfs: ceil)
        else
          gained
        end
      end
    end
  end
end
