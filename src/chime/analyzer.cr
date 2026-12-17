require "json"

module Chime
  # Detailed loop-seam continuity metrics across the end -> start wrap boundary.
  struct LoopSeamMetrics
    include JSON::Serializable

    getter amplitude_jump_db : Float64
    getter slope_click_db : Float64
    getter rms_mismatch_db : Float64
    getter window_ms : Float64

    def initialize(
      @amplitude_jump_db : Float64 = -120.0,
      @slope_click_db : Float64 = -120.0,
      @rms_mismatch_db : Float64 = 0.0,
      @window_ms : Float64 = 0.0,
    )
    end
  end

  # Signal-level measurements computed from decoded PCM samples.
  struct SignalMetrics
    include JSON::Serializable

    getter peak_linear : Float64
    getter peak_dbfs : Float64
    getter true_peak_linear : Float64
    getter true_peak_dbtp : Float64
    getter rms_dbfs : Float64
    getter integrated_lufs : Float64
    getter dc_offset : Float64
    getter clipping_samples : Int64
    getter leading_silence_sec : Float64
    getter trailing_silence_sec : Float64
    getter loop_seam_db : Float64
    getter loop_seam : LoopSeamMetrics
    getter stereo_correlation : Float64?
    getter? fake_stereo : Bool
    getter loudness_range_lu : Float64

    def initialize(
      @peak_linear : Float64,
      @peak_dbfs : Float64,
      @rms_dbfs : Float64,
      @integrated_lufs : Float64,
      @dc_offset : Float64,
      @clipping_samples : Int64,
      @leading_silence_sec : Float64,
      @trailing_silence_sec : Float64,
      true_peak_linear : Float64? = nil,
      true_peak_dbtp : Float64? = nil,
      @loop_seam_db : Float64 = -120.0,
      @stereo_correlation : Float64? = nil,
      @fake_stereo : Bool = false,
      @loudness_range_lu : Float64 = 0.0,
      loop_seam : LoopSeamMetrics? = nil,
    )
      @true_peak_linear = true_peak_linear || @peak_linear
      @true_peak_dbtp = true_peak_dbtp || @peak_dbfs
      @loop_seam = loop_seam || LoopSeamMetrics.new(slope_click_db: @loop_seam_db)
    end
  end

  # Combined container + optional signal inspection report.
  struct InspectReport
    include JSON::Serializable

    getter info : AudioInfo
    getter metrics : SignalMetrics?

    def initialize(@info : AudioInfo, @metrics : SignalMetrics? = nil)
    end
  end

  # Computes sample peak, 4x oversampled true peak (dBTP), RMS, BS.1770-4 LUFS, DC offset, clipping, and silence.
  module Analyzer
    FLOOR_DB       =     -120.0
    CLIP_THRESHOLD = 0.9999_f32
    TP_TAPS        =         12
    TP_HALF_TAPS   =          5
    TP_PHASES      = build_true_peak_phases

    private def self.build_true_peak_phases : StaticArray(StaticArray(Float64, 12), 3)
      phases = StaticArray(StaticArray(Float64, 12), 3).new do |_|
        StaticArray(Float64, 12).new(0.0)
      end

      [1, 2, 3].each_with_index do |phase, p_idx|
        frac = phase.to_f64 / 4.0
        sum = 0.0
        taps = StaticArray(Float64, 12).new(0.0)
        TP_TAPS.times do |tap|
          k = tap - TP_HALF_TAPS
          d = frac - k.to_f64
          sinc = if d.abs < 1e-12
                   1.0
                 else
                   px = Math::PI * d
                   Math.sin(px) / px
                 end
          # 12-tap Hann window centered around d = 0 (radius 6.0)
          u = d / 6.0
          win = u.abs >= 1.0 ? 0.0 : 0.5 * (1.0 + Math.cos(Math::PI * u))
          val = sinc * win
          taps[tap] = val
          sum += val
        end
        TP_TAPS.times { |tap| taps[tap] /= sum }
        phases[p_idx] = taps
      end

      phases
    end

    private record BiquadCoeffs, b0 : Float64, b1 : Float64, b2 : Float64, a1 : Float64, a2 : Float64

    def self.analyze(
      buffer : AudioBuffer,
      silence_threshold_db : Float64 = -60.0,
      loop_region : LoopRegion? = nil,
      compute_true_peak : Bool = true,
      compute_loudness : Bool = true,
      compute_lra : Bool = true,
      compute_stereo : Bool = true,
      compute_loop_seam : Bool = true,
    ) : SignalMetrics
      frames = buffer.frames
      channels = buffer.channels
      samples = buffer.samples

      if frames == 0 || samples.empty?
        return SignalMetrics.new(0.0, FLOOR_DB, FLOOR_DB, FLOOR_DB, 0.0, 0_i64, 0.0, 0.0)
      end

      peak_lin = 0.0
      sum_sq = 0.0
      ch_sum = Array(Float64).new(channels, 0.0)
      clip_count = 0_i64
      sil_lin = 10.0 ** (silence_threshold_db / 20.0)

      first_non_silent : Int32? = nil
      last_non_silent = -1

      f_idx = 0
      while f_idx < frames
        base = f_idx * channels
        frame_peak = 0.0
        ch = 0
        while ch < channels
          v = samples[base + ch]
          av = v.abs.to_f64
          peak_lin = av if av > peak_lin
          frame_peak = av if av > frame_peak
          sum_sq += av * av
          ch_sum[ch] += v.to_f64
          clip_count += 1 if v.abs >= CLIP_THRESHOLD
          ch += 1
        end

        if frame_peak >= sil_lin
          first_non_silent = f_idx if first_non_silent.nil?
          last_non_silent = f_idx
        end
        f_idx += 1
      end

      total_samples = (frames * channels).to_f64
      rms_lin = Math.sqrt(sum_sq / total_samples)
      peak_db = linear_to_db(peak_lin)
      rms_db = linear_to_db(rms_lin)
      dc_offset = ch_sum.max_of { |sum| (sum / frames.to_f64).abs }

      sr = buffer.sample_rate.to_f64
      lead_sec, trail_sec = if fns = first_non_silent
                              {fns.to_f64 / sr, (frames - 1 - last_non_silent).to_f64 / sr}
                            else
                              {buffer.duration, 0.0}
                            end

      lufs, lra = if compute_loudness
                    compute_loudness_internal(buffer, compute_lra: compute_lra)
                  else
                    {FLOOR_DB, 0.0}
                  end
      true_peak_lin = compute_true_peak ? Math.max(peak_lin, compute_true_peak(buffer)) : peak_lin
      true_peak_db = linear_to_db(true_peak_lin)
      loop_seam = compute_loop_seam ? analyze_loop_seam(buffer, loop_region) : LoopSeamMetrics.new
      stereo_corr, is_fake_stereo = compute_stereo ? compute_stereo_metrics(buffer) : {nil, false}

      SignalMetrics.new(
        peak_linear: peak_lin,
        peak_dbfs: peak_db,
        true_peak_linear: true_peak_lin,
        true_peak_dbtp: true_peak_db,
        rms_dbfs: rms_db,
        integrated_lufs: lufs,
        dc_offset: dc_offset,
        clipping_samples: clip_count,
        leading_silence_sec: lead_sec,
        trailing_silence_sec: trail_sec,
        loop_seam_db: loop_seam.slope_click_db,
        loop_seam: loop_seam,
        stereo_correlation: stereo_corr,
        fake_stereo: is_fake_stereo,
        loudness_range_lu: lra
      )
    end

    # Fast `{peak_dbfs, true_peak_dbtp, clipping_samples}` measurement without LUFS/LRA/stereo/silence passes.
    def self.measure_peak_stats(buffer : AudioBuffer, compute_true_peak : Bool = true) : {Float64, Float64, Int64}
      samples = buffer.samples
      return {FLOOR_DB, FLOOR_DB, 0_i64} if buffer.frames == 0 || samples.empty?

      peak_lin, clip_count = SIMD.scan_peak_and_clips(samples.to_unsafe, samples.size, CLIP_THRESHOLD)

      tp_lin = compute_true_peak ? Math.max(peak_lin, compute_true_peak(buffer)) : peak_lin
      {linear_to_db(peak_lin), linear_to_db(tp_lin), clip_count}
    end

    def self.linear_to_db(lin : Float64) : Float64
      return FLOOR_DB if lin <= 1e-12
      Math.max(FLOOR_DB, 20.0 * Math.log10(lin))
    end

    def self.db_to_linear(db : Float64) : Float64
      10.0 ** (db / 20.0)
    end

    # ITU-R BS.1770-4 4x oversampled polyphase FIR true peak (linear amplitude).
    def self.compute_true_peak(buffer : AudioBuffer) : Float64
      frames = buffer.frames
      channels = buffer.channels
      samples = buffer.samples
      return 0.0 if frames == 0 || samples.empty?

      max_peak = 0.0
      t0 = TP_PHASES[0].to_unsafe
      t1 = TP_PHASES[1].to_unsafe
      t2 = TP_PHASES[2].to_unsafe

      f_idx = 0
      while f_idx < frames
        ch = 0
        while ch < channels
          val = frame_channel_true_peak(samples, frames, channels, f_idx, ch, t0, t1, t2)
          max_peak = val if val > max_peak
          ch += 1
        end
        f_idx += 1
      end

      max_peak
    end

    # Per-frame 4x oversampled polyphase FIR true-peak envelope across all channels.
    def self.compute_frame_true_peaks(buffer : AudioBuffer) : Array(Float64)
      frames = buffer.frames
      channels = buffer.channels
      samples = buffer.samples
      peaks = Array(Float64).new(frames, 0.0)
      return peaks if frames == 0 || samples.empty?

      t0 = TP_PHASES[0].to_unsafe
      t1 = TP_PHASES[1].to_unsafe
      t2 = TP_PHASES[2].to_unsafe

      f_idx = 0
      while f_idx < frames
        frame_peak = 0.0
        ch = 0
        while ch < channels
          val = frame_channel_true_peak(samples, frames, channels, f_idx, ch, t0, t1, t2)
          frame_peak = val if val > frame_peak
          ch += 1
        end
        peaks[f_idx] = frame_peak
        f_idx += 1
      end

      peaks
    end

    private def self.frame_channel_true_peak(
      samples : Slice(Float32),
      frames : Int32,
      channels : Int32,
      f_idx : Int32,
      ch : Int32,
      t0 : Pointer(Float64),
      t1 : Pointer(Float64),
      t2 : Pointer(Float64),
    ) : Float64
      local_peak = samples[f_idx * channels + ch].abs.to_f64
      acc0 = 0.0
      acc1 = 0.0
      acc2 = 0.0

      if f_idx >= TP_HALF_TAPS && f_idx + (TP_TAPS - 1 - TP_HALF_TAPS) < frames
        base_idx = (f_idx - TP_HALF_TAPS) * channels + ch
        acc0, acc1, acc2 = SIMD.fir12_polyphase3_dot(samples.to_unsafe, base_idx, channels, t0, t1, t2)
      else
        tap = 0
        while tap < TP_TAPS
          src_f = f_idx + tap - TP_HALF_TAPS
          if src_f >= 0 && src_f < frames
            smp = samples[src_f * channels + ch].to_f64
            acc0 += smp * t0[tap]
            acc1 += smp * t1[tap]
            acc2 += smp * t2[tap]
          end
          tap += 1
        end
      end

      a0 = acc0.abs
      a1 = acc1.abs
      a2 = acc2.abs
      local_peak = a0 if a0 > local_peak
      local_peak = a1 if a1 > local_peak
      local_peak = a2 if a2 > local_peak
      local_peak
    end

    # Detailed loop-seam continuity metrics (amplitude jump, slope/click discontinuity, and short-window RMS mismatch).
    def self.analyze_loop_seam(
      buffer : AudioBuffer,
      loop_region : LoopRegion? = nil,
      window_ms : Float64 = 50.0,
    ) : LoopSeamMetrics
      frames = buffer.frames
      channels = buffer.channels
      return LoopSeamMetrics.new if frames < 2

      start_f, end_f = if (lr = loop_region) && lr.start_frame >= 0 && lr.end_frame > lr.start_frame + 1 && lr.end_frame <= frames
                         {lr.start_frame.to_i32, lr.end_frame.to_i32}
                       else
                         {0, frames}
                       end
      span = end_f - start_f
      return LoopSeamMetrics.new if span < 2

      samples = buffer.samples
      max_jump = 0.0
      max_click = 0.0

      ch = 0
      while ch < channels
        x0 = samples[start_f * channels + ch].to_f64
        xn1 = samples[(end_f - 1) * channels + ch].to_f64
        jump = (x0 - xn1).abs
        max_jump = jump if jump > max_jump

        err = if span >= 4
                x1 = samples[(start_f + 1) * channels + ch].to_f64
                xn2 = samples[(end_f - 2) * channels + ch].to_f64
                expected_step = 0.5 * ((x1 - x0) + (xn1 - xn2))
                step_err = ((x0 - xn1) - expected_step).abs
                if span >= 6
                  x2 = samples[(start_f + 2) * channels + ch].to_f64
                  xn3 = samples[(end_f - 3) * channels + ch].to_f64
                  s_in1 = xn1 - xn2
                  s_in2 = xn2 - xn3
                  s_pred_in = 2.0 * s_in1 - s_in2
                  s_out1 = x1 - x0
                  s_out2 = x2 - x1
                  s_pred_out = 2.0 * s_out1 - s_out2
                  slope_err = 0.5 * (s_pred_out - s_pred_in).abs
                  Math.max(step_err, slope_err)
                else
                  step_err
                end
              else
                jump
              end
        max_click = err if err > max_click
        ch += 1
      end

      win_frames = Math.min(span // 4, Math.max(1, ((window_ms / 1000.0) * buffer.sample_rate.to_f64).round.to_i32))
      win_frames = 1 if win_frames < 1
      denom = (win_frames * channels).to_f64

      start_sq = 0.0
      end_sq = 0.0
      i = 0
      while i < win_frames
        s_base = (start_f + i) * channels
        e_base = (end_f - win_frames + i) * channels
        ch = 0
        while ch < channels
          sv = samples[s_base + ch].to_f64
          ev = samples[e_base + ch].to_f64
          start_sq += sv * sv
          end_sq += ev * ev
          ch += 1
        end
        i += 1
      end

      start_rms_db = linear_to_db(Math.sqrt(start_sq / denom))
      end_rms_db = linear_to_db(Math.sqrt(end_sq / denom))
      rms_mismatch_db = if start_rms_db <= FLOOR_DB + 0.1 && end_rms_db <= FLOOR_DB + 0.1
                          0.0
                        else
                          (end_rms_db - start_rms_db).abs
                        end
      actual_win_ms = buffer.sample_rate > 0 ? (win_frames.to_f64 / buffer.sample_rate.to_f64 * 1000.0).round(2) : 0.0

      LoopSeamMetrics.new(
        amplitude_jump_db: linear_to_db(max_jump),
        slope_click_db: linear_to_db(max_click),
        rms_mismatch_db: rms_mismatch_db,
        window_ms: actual_win_ms
      )
    end

    # Second-order/slope wrap discontinuity level (dBFS) across the end -> start loop boundary.
    def self.compute_loop_seam_db(buffer : AudioBuffer, loop_region : LoopRegion? = nil) : Float64
      analyze_loop_seam(buffer, loop_region).slope_click_db
    end

    # Pearson stereo phase correlation [-1.0, 1.0] and fake-stereo (dual-mono) check.
    def self.compute_stereo_metrics(buffer : AudioBuffer, tolerance_db : Float64 = -50.0) : {Float64?, Bool}
      return {nil, false} unless buffer.channels == 2
      frames = buffer.frames
      return {1.0, true} if frames == 0

      samples = buffer.samples
      sum_lr = 0.0
      sum_l2 = 0.0
      sum_r2 = 0.0
      max_diff = 0.0
      sum_sig_sq = 0.0
      sum_diff_sq = 0.0

      f_idx = 0
      while f_idx < frames
        base = f_idx * 2
        left = samples[base].to_f64
        right = samples[base + 1].to_f64
        sum_lr += left * right
        sum_l2 += left * left
        sum_r2 += right * right

        diff = (left - right).abs
        max_diff = diff if diff > max_diff
        mid = 0.5 * (left + right)
        sum_sig_sq += mid * mid
        sum_diff_sq += diff * diff
        f_idx += 1
      end

      denom = Math.sqrt(sum_l2 * sum_r2)
      corr = denom <= 1e-12 ? 1.0 : (sum_lr / denom).clamp(-1.0, 1.0)

      is_fake = if max_diff <= 1e-4
                  true
                else
                  sig_rms = Math.sqrt(sum_sig_sq / frames.to_f64)
                  diff_rms = Math.sqrt(sum_diff_sq / frames.to_f64)
                  sig_rms > 1e-8 && (diff_rms / sig_rms) <= db_to_linear(tolerance_db)
                end

      {corr, is_fake}
    end

    # ITU-R BS.1770-4 K-weighted integrated loudness in LUFS.
    def self.compute_integrated_lufs(buffer : AudioBuffer) : Float64
      compute_loudness_internal(buffer, compute_lra: false)[0]
    end

    # EBU R128 loudness range (LRA) in LU from 3 s short-term K-weighted blocks.
    def self.compute_loudness_range(buffer : AudioBuffer) : Float64
      compute_loudness_internal(buffer, compute_lra: true)[1]
    end

    # Computes `{integrated_lufs, loudness_range_lu}` in a single K-weighted pass.
    def self.compute_loudness_metrics(buffer : AudioBuffer) : {Float64, Float64}
      compute_loudness_internal(buffer, compute_lra: true)
    end

    private def self.compute_loudness_internal(buffer : AudioBuffer, compute_lra : Bool) : {Float64, Float64}
      frames = buffer.frames
      channels = buffer.channels
      sr = buffer.sample_rate.to_f64
      return {FLOOR_DB, 0.0} if frames == 0 || sr <= 0.0

      pre = build_shelf_coeffs(sr)
      rlb = build_rlb_coeffs(sr)
      pre_z1 = Array(Float64).new(channels, 0.0)
      pre_z2 = Array(Float64).new(channels, 0.0)
      rlb_z1 = Array(Float64).new(channels, 0.0)
      rlb_z2 = Array(Float64).new(channels, 0.0)
      weights = Array(Float64).new(channels) { |chan| channel_weight(chan, channels) }

      block_frames = Math.max(1, (0.4 * sr).round.to_i32)
      hop_frames = Math.max(1, (0.1 * sr).round.to_i32)
      st_frames = Math.max(1, (3.0 * sr).round.to_i32)
      use_hop_prefix = (block_frames == 4 * hop_frames) && (!compute_lra || st_frames == 30 * hop_frames)

      prefix_len = use_hop_prefix ? (frames // hop_frames + 1) : (frames + 1)
      prefix = Array(Float64).new(prefix_len, 0.0)
      samples = buffer.samples
      running = 0.0

      if use_hop_prefix
        hop_counter = 0
        hop_idx = 1
        f_idx = 0
        while f_idx < frames
          base = f_idx * channels
          e_sum = 0.0
          ch = 0
          while ch < channels
            w = weights[ch]
            if w > 0.0
              x = samples[base + ch].to_f64
              y1 = pre.b0 * x + pre_z1[ch]
              pre_z1[ch] = pre.b1 * x - pre.a1 * y1 + pre_z2[ch]
              pre_z2[ch] = pre.b2 * x - pre.a2 * y1

              y2 = rlb.b0 * y1 + rlb_z1[ch]
              rlb_z1[ch] = rlb.b1 * y1 - rlb.a1 * y2 + rlb_z2[ch]
              rlb_z2[ch] = rlb.b2 * y1 - rlb.a2 * y2

              e_sum += w * y2 * y2
            end
            ch += 1
          end
          running += e_sum
          hop_counter += 1
          if hop_counter == hop_frames
            prefix[hop_idx] = running
            hop_idx += 1
            hop_counter = 0
          end
          f_idx += 1
        end
      else
        f_idx = 0
        while f_idx < frames
          base = f_idx * channels
          e_sum = 0.0
          ch = 0
          while ch < channels
            w = weights[ch]
            if w > 0.0
              x = samples[base + ch].to_f64
              y1 = pre.b0 * x + pre_z1[ch]
              pre_z1[ch] = pre.b1 * x - pre.a1 * y1 + pre_z2[ch]
              pre_z2[ch] = pre.b2 * x - pre.a2 * y1

              y2 = rlb.b0 * y1 + rlb_z1[ch]
              rlb_z1[ch] = rlb.b1 * y1 - rlb.a1 * y2 + rlb_z2[ch]
              rlb_z2[ch] = rlb.b2 * y1 - rlb.a2 * y2

              e_sum += w * y2 * y2
            end
            ch += 1
          end
          running += e_sum
          prefix[f_idx + 1] = running
          f_idx += 1
        end
      end

      # For short clips (< 400 ms), fall back to ungated whole-clip K-weighted mean square.
      if frames < block_frames
        mean_e = running / frames.to_f64
        return {energy_to_lufs(mean_e), 0.0}
      end

      abs_thresh_e = 10.0 ** ((-70.0 + 0.691) / 10.0)
      limit = use_hop_prefix ? (frames // hop_frames) : frames
      win_slots = use_hop_prefix ? 4 : block_frames
      hop_slots = use_hop_prefix ? 1 : hop_frames
      st_win_slots = use_hop_prefix ? 30 : st_frames

      lufs = compute_gated_lufs(prefix, limit, win_slots, hop_slots, block_frames.to_f64, abs_thresh_e)
      lra = compute_lra ? compute_lra_from_prefix(prefix, limit, st_win_slots, hop_slots, st_frames.to_f64, abs_thresh_e) : 0.0
      {lufs, lra}
    end

    private def self.compute_gated_lufs(
      prefix : Array(Float64),
      limit : Int32,
      win_slots : Int32,
      hop_slots : Int32,
      norm_frames : Float64,
      abs_thresh_e : Float64,
    ) : Float64
      block_energies = [] of Float64
      start = 0
      while start + win_slots <= limit
        mean_e = (prefix[start + win_slots] - prefix[start]) / norm_frames
        block_energies << mean_e
        start += hop_slots
      end

      abs_gated = block_energies.select { |e| e >= abs_thresh_e }
      return FLOOR_DB if abs_gated.empty?

      abs_mean_e = abs_gated.sum / abs_gated.size.to_f64
      rel_thresh_lufs = energy_to_lufs(abs_mean_e) - 10.0
      rel_thresh_e = 10.0 ** ((rel_thresh_lufs + 0.691) / 10.0)

      rel_gated = abs_gated.select { |e| e >= rel_thresh_e }
      return FLOOR_DB if rel_gated.empty?

      energy_to_lufs(rel_gated.sum / rel_gated.size.to_f64)
    end

    private def self.compute_lra_from_prefix(
      prefix : Array(Float64),
      limit : Int32,
      st_win_slots : Int32,
      hop_slots : Int32,
      norm_frames : Float64,
      abs_thresh_e : Float64,
    ) : Float64
      return 0.0 if limit < st_win_slots

      st_energies = [] of Float64
      start = 0
      while start + st_win_slots <= limit
        mean_e = (prefix[start + st_win_slots] - prefix[start]) / norm_frames
        st_energies << mean_e if mean_e >= abs_thresh_e
        start += hop_slots
      end
      return 0.0 if st_energies.size < 2

      abs_mean_e = st_energies.sum / st_energies.size.to_f64
      rel_thresh_lufs = energy_to_lufs(abs_mean_e) - 20.0
      rel_thresh_e = 10.0 ** ((rel_thresh_lufs + 0.691) / 10.0)

      rel_gated_lufs = st_energies.select { |e| e >= rel_thresh_e }.map { |e| energy_to_lufs(e) }
      return 0.0 if rel_gated_lufs.size < 2

      rel_gated_lufs.sort!
      p10 = percentile_sorted(rel_gated_lufs, 0.10)
      p95 = percentile_sorted(rel_gated_lufs, 0.95)
      Math.max(0.0, p95 - p10)
    end

    private def self.percentile_sorted(sorted : Array(Float64), pct : Float64) : Float64
      return sorted[0] if sorted.size == 1
      pos = pct * (sorted.size - 1).to_f64
      lo = pos.floor.to_i32
      hi = Math.min(sorted.size - 1, pos.ceil.to_i32)
      frac = pos - lo.to_f64
      sorted[lo] * (1.0 - frac) + sorted[hi] * frac
    end

    private def self.energy_to_lufs(energy : Float64) : Float64
      return FLOOR_DB if energy <= 1e-12
      Math.max(FLOOR_DB, -0.691 + 10.0 * Math.log10(energy))
    end

    private def self.channel_weight(ch : Int32, total_channels : Int32) : Float64
      return 1.0 if total_channels <= 2
      if total_channels == 6
        case ch
        when 3    then 0.0 # LFE excluded in BS.1770
        when 4, 5 then 1.4125375446227544
        else           1.0
        end
      else
        1.0
      end
    end

    private def self.build_shelf_coeffs(fs : Float64) : BiquadCoeffs
      db = 3.999843853973347
      f0 = 1681.974450955533
      q = 0.7071752369554196
      k = Math.tan(Math::PI * Math.min(f0, fs * 0.45) / fs)
      vh = 10.0 ** (db / 20.0)
      vb = vh ** 0.4996667741545416
      a0 = 1.0 + k / q + k * k
      BiquadCoeffs.new(
        b0: (vh + vb * k / q + k * k) / a0,
        b1: 2.0 * (k * k - vh) / a0,
        b2: (vh - vb * k / q + k * k) / a0,
        a1: 2.0 * (k * k - 1.0) / a0,
        a2: (1.0 - k / q + k * k) / a0
      )
    end

    private def self.build_rlb_coeffs(fs : Float64) : BiquadCoeffs
      f0 = 38.13547087602444
      q = 0.5003270373238773
      k = Math.tan(Math::PI * Math.min(f0, fs * 0.45) / fs)
      a0 = 1.0 + k / q + k * k
      BiquadCoeffs.new(
        b0: 1.0 / a0,
        b1: -2.0 / a0,
        b2: 1.0 / a0,
        a1: 2.0 * (k * k - 1.0) / a0,
        a2: (1.0 - k / q + k * k) / a0
      )
    end
  end
end
