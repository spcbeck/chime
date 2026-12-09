module Chime
  module Transforms
    # Timestamp-guided transient onset slicer with optional pitch shift and edge fades.
    module Slicer
      struct Result
        getter buffer : AudioBuffer
        getter start_frame : Int32
        getter end_frame : Int32
        getter peak_frame : Int32
        getter onset_sec : Float64
        getter peak_sec : Float64
        getter duration_sec : Float64

        def initialize(
          @buffer : AudioBuffer,
          @start_frame : Int32,
          @end_frame : Int32,
          @peak_frame : Int32,
          @onset_sec : Float64,
          @peak_sec : Float64,
          @duration_sec : Float64,
        )
        end
      end

      def self.extract(
        buffer : AudioBuffer,
        at_sec : Float64 = 0.0,
        window_ms : Float64 = 0.0,
        duration_ms : Float64? = nil,
        onset_threshold_db : Float64 = -30.0,
        fade_in_ms : Float64 = 0.0,
        fade_out_ms : Float64 = 0.0,
        pitch_semitones : Float64? = nil,
      ) : Result
        raise ValidationError.new("at_sec must be >= 0 (got #{at_sec})") unless at_sec.finite? && at_sec >= 0.0
        raise ValidationError.new("window_ms must be >= 0 (got #{window_ms})") unless window_ms.finite? && window_ms >= 0.0
        if dur = duration_ms
          raise ValidationError.new("duration_ms must be > 0 (got #{dur})") unless dur.finite? && dur > 0.0
        end
        raise ValidationError.new("onset_threshold_db must be <= 0 (got #{onset_threshold_db})") unless onset_threshold_db.finite? && onset_threshold_db <= 0.0
        raise ValidationError.new("fade_in_ms must be >= 0 (got #{fade_in_ms})") unless fade_in_ms.finite? && fade_in_ms >= 0.0
        raise ValidationError.new("fade_out_ms must be >= 0 (got #{fade_out_ms})") unless fade_out_ms.finite? && fade_out_ms >= 0.0

        frames = buffer.frames
        channels = buffer.channels
        sr = buffer.sample_rate.to_f64
        raise ValidationError.new("Cannot slice an empty audio buffer") if frames == 0

        center_f = (at_sec * sr).round.to_i32
        if center_f >= frames
          raise ValidationError.new("Slice timestamp #{at_sec}s (frame #{center_f}) exceeds audio duration #{buffer.duration.round(3)}s (#{frames} frames)")
        end

        src = buffer.samples
        peak_f = center_f
        onset_f = center_f

        if window_ms > 0.0
          half_win = ((window_ms * 0.5 / 1000.0) * sr).round.to_i32
          win_start = Math.max(0, center_f - half_win)
          win_end = Math.min(frames - 1, center_f + half_win)

          peak_amp = -1.0
          f_idx = win_start
          while f_idx <= win_end
            amp = frame_peak(src, f_idx, channels)
            if amp > peak_amp
              peak_amp = amp
              peak_f = f_idx
            end
            f_idx += 1
          end

          if peak_amp > 1e-6
            onset_thresh = peak_amp * Analyzer.db_to_linear(onset_threshold_db)
            pre_attack_margin = (0.02 * sr).round.to_i32
            scan_floor = Math.max(0, win_start - pre_attack_margin)
            hold_frames = Math.max(1, (0.002 * sr).round.to_i32)

            onset_f = peak_f
            quiet_run = 0
            f_idx = peak_f
            while f_idx >= scan_floor
              if frame_peak(src, f_idx, channels) >= onset_thresh
                onset_f = f_idx
                quiet_run = 0
              else
                quiet_run += 1
                break if quiet_run >= hold_frames
              end
              f_idx -= 1
            end
          end
        end

        end_f = if dur = duration_ms
                  dur_frames = Math.max(1, ((dur / 1000.0) * sr).round.to_i32)
                  Math.min(frames, onset_f + dur_frames)
                else
                  frames
                end

        out_frames = end_f - onset_f
        dst = Slice(Float32).new(out_frames * channels)
        src[onset_f * channels, out_frames * channels].copy_to(dst)
        sliced = AudioBuffer.new(dst, channels, buffer.sample_rate)

        if st = pitch_semitones
          sliced = Pitch.shift(sliced, st) if st.abs >= 1e-9
        end

        if fade_in_ms > 0.0 || fade_out_ms > 0.0
          sliced = Fade.apply(sliced, fade_in_ms: fade_in_ms, fade_out_ms: fade_out_ms)
        end

        Result.new(
          buffer: sliced,
          start_frame: onset_f,
          end_frame: end_f,
          peak_frame: peak_f,
          onset_sec: onset_f.to_f64 / sr,
          peak_sec: peak_f.to_f64 / sr,
          duration_sec: sliced.duration
        )
      end

      private def self.frame_peak(samples : Slice(Float32), frame : Int32, channels : Int32) : Float64
        base = frame * channels
        peak = 0.0
        ch = 0
        while ch < channels
          av = samples[base + ch].abs.to_f64
          peak = av if av > peak
          ch += 1
        end
        peak
      end
    end
  end
end
