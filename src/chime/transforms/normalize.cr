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

      # Lookahead linked-channel envelope limiter (with optional 4x oversampled true-peak detection
      # and optional loop pre-roll wrapping so limiter gain state matches at sample 0).
      def self.limit(
        buffer : AudioBuffer,
        ceiling_dbfs : Float64 = -1.0,
        release_ms : Float64 = 50.0,
        lookahead_ms : Float64 = 5.0,
        true_peak : Bool = true,
        loop_preroll_ms : Float64? = nil,
      ) : AudioBuffer
        frames = buffer.frames
        return buffer.clone if frames == 0

        if pre_ms = loop_preroll_ms
          if pre_ms > 0.0
            post_ms = Math.max(10.0, lookahead_ms * 2.0)
            return Transforms::Loop.with_preroll(buffer, pre_ms, postroll_ms: post_ms) do |wrapped|
              limit_core(wrapped, ceiling_dbfs, release_ms, lookahead_ms, true_peak)
            end
          end
        end

        limit_core(buffer, ceiling_dbfs, release_ms, lookahead_ms, true_peak)
      end

      private def self.limit_core(
        buffer : AudioBuffer,
        ceiling_dbfs : Float64,
        release_ms : Float64,
        lookahead_ms : Float64,
        true_peak : Bool,
      ) : AudioBuffer
        ceiling = Analyzer.db_to_linear(ceiling_dbfs).to_f32
        rel_samples = Math.max(1.0, buffer.sample_rate.to_f64 * (release_ms / 1000.0))
        rel_coeff = Math.exp(-1.0 / rel_samples)
        la_frames = Math.max(0, (buffer.sample_rate.to_f64 * (lookahead_ms / 1000.0)).round.to_i32)

        limited, engaged = apply_envelope_limit(buffer, ceiling, rel_coeff, la_frames, true_peak)

        if true_peak && engaged
          tp = Analyzer.compute_true_peak(limited)
          if tp > ceiling.to_f64 * 1.0005
            limited, _ = apply_envelope_limit(limited, ceiling, rel_coeff, la_frames, true_peak: true)
            tp = Analyzer.compute_true_peak(limited)
          end
          if tp > ceiling.to_f64
            safety_scale = (ceiling.to_f64 / tp).to_f32
            scaled = Slice(Float32).new(limited.samples.size)
            limited.samples.each_with_index do |smp, idx|
              scaled[idx] = (smp * safety_scale).clamp(-ceiling, ceiling)
            end
            limited = AudioBuffer.new(scaled, limited.channels, limited.sample_rate)
          end
        end

        limited
      end

      private def self.apply_envelope_limit(
        buffer : AudioBuffer,
        ceiling : Float32,
        rel_coeff : Float64,
        la_frames : Int32,
        true_peak : Bool,
      ) : {AudioBuffer, Bool}
        frames = buffer.frames
        channels = buffer.channels
        src = buffer.samples
        target_gains = Array(Float64).new(frames, 1.0)
        ceiling_f64 = ceiling.to_f64
        engaged = false

        if true_peak
          frame_peaks = Analyzer.compute_frame_true_peaks(buffer)
          f_idx = 0
          while f_idx < frames
            fp = frame_peaks[f_idx]
            if fp > ceiling_f64
              target_gains[f_idx] = ceiling_f64 / fp
              engaged = true
            end
            f_idx += 1
          end
        else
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
              target_gains[f_idx] = ceiling_f64 / frame_peak.to_f64
              engaged = true
            end
            f_idx += 1
          end
        end

        return {buffer.clone, false} unless engaged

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

        {AudioBuffer.new(dst, channels, buffer.sample_rate), true}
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
        true_peak : Bool = true,
        max_iterations : Int32 = 4,
        tolerance_lu : Float64 = 0.25,
        loop_preroll_ms : Float64? = nil,
      ) : AudioBuffer
        raise ValidationError.new("max_iterations must be >= 1 (got #{max_iterations})") if max_iterations < 1
        raise ValidationError.new("tolerance_lu must be > 0 (got #{tolerance_lu})") if tolerance_lu <= 0.0
        return buffer.clone if buffer.frames == 0

        cur_lufs = Analyzer.compute_integrated_lufs(buffer)
        return buffer.clone if cur_lufs <= Analyzer::FLOOR_DB + 1.0

        ceil = ceiling_dbfs
        unless ceil
          return apply_gain_db(buffer, target_lufs - cur_lufs)
        end

        cur = buffer.clone
        total_gain_db = 0.0
        max_iterations.times do |iter|
          delta_db = (target_lufs - cur_lufs).clamp(-48.0, 36.0)
          break if iter > 0 && delta_db.abs <= tolerance_lu

          trial_gain_db = (total_gain_db + delta_db).clamp(-60.0, 60.0)
          gained = apply_gain_db(buffer, trial_gain_db)
          candidate = limit(gained, ceiling_dbfs: ceil, true_peak: true_peak, loop_preroll_ms: loop_preroll_ms)
          cand_lufs = Analyzer.compute_integrated_lufs(candidate)

          if iter == 0 || (cand_lufs - target_lufs).abs < (cur_lufs - target_lufs).abs - 0.05
            cur = candidate
            cur_lufs = cand_lufs
            total_gain_db = trial_gain_db
          else
            break
          end
        end

        cur
      end
    end
  end
end
