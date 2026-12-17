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

      def self.resolve_range_frames(
        buffer : AudioBuffer,
        start_sec : Float64? = nil,
        duration_sec : Float64? = nil,
        end_sec : Float64? = nil,
      ) : {Int32, Int32}
        if !duration_sec.nil? && !end_sec.nil?
          raise ValidationError.new("Cannot specify both duration_sec and end_sec")
        end

        if s_sec = start_sec
          raise ValidationError.new("start_sec must be >= 0 (got #{s_sec})") unless s_sec.finite? && s_sec >= 0.0
        end
        if dur = duration_sec
          raise ValidationError.new("duration_sec must be > 0 (got #{dur})") unless dur.finite? && dur > 0.0
        end
        if e_sec = end_sec
          raise ValidationError.new("end_sec must be > 0 (got #{e_sec})") unless e_sec.finite? && e_sec > 0.0
          if s_sec = start_sec
            if e_sec <= s_sec
              raise ValidationError.new("end_sec (#{e_sec}) must be > start_sec (#{s_sec})")
            end
          end
        end

        frames = buffer.frames
        if frames == 0
          if (s_sec = start_sec) && s_sec > 0.0
            raise ValidationError.new("Start time #{s_sec}s exceeds empty audio buffer")
          end
          return {0, 0}
        end

        sr = buffer.sample_rate.to_f64
        start_f = start_sec ? (start_sec * sr).round.to_i32 : 0
        if start_f >= frames
          raise ValidationError.new("Start time #{start_sec}s (frame #{start_f}) exceeds audio duration #{buffer.duration.round(3)}s (#{frames} frames)")
        end

        end_f = if dur = duration_sec
                  dur_frames = Math.max(1, (dur * sr).round.to_i32)
                  Math.min(frames, start_f + dur_frames)
                elsif e_sec = end_sec
                  target_end = Math.min(frames, (e_sec * sr).round.to_i32)
                  if target_end <= start_f
                    raise ValidationError.new("End time #{e_sec}s produces an empty range starting at #{start_sec || 0.0}s")
                  end
                  target_end
                else
                  frames
                end

        {start_f, end_f}
      end

      def self.extract_range(
        buffer : AudioBuffer,
        start_sec : Float64? = nil,
        duration_sec : Float64? = nil,
        end_sec : Float64? = nil,
      ) : AudioBuffer
        start_f, end_f = resolve_range_frames(
          buffer,
          start_sec: start_sec,
          duration_sec: duration_sec,
          end_sec: end_sec
        )
        slice_frames(buffer, start_f, end_f)
      end

      def self.slice_frames(buffer : AudioBuffer, start_frame : Int32, end_frame : Int32) : AudioBuffer
        frames = buffer.frames
        channels = buffer.channels
        s_f = start_frame.clamp(0, frames)
        e_f = end_frame.clamp(s_f, frames)
        out_frames = e_f - s_f
        dst = Slice(Float32).new(out_frames * channels)
        if out_frames > 0
          buffer.samples[s_f * channels, out_frames * channels].copy_to(dst)
        end
        AudioBuffer.new(dst, channels, buffer.sample_rate)
      end
    end
  end
end
