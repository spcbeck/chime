require "json"

module Chime
  # Signal-level measurements computed from decoded PCM samples.
  struct SignalMetrics
    include JSON::Serializable

    getter peak_linear : Float64
    getter peak_dbfs : Float64
    getter rms_dbfs : Float64
    getter integrated_lufs : Float64
    getter dc_offset : Float64
    getter clipping_samples : Int64
    getter leading_silence_sec : Float64
    getter trailing_silence_sec : Float64

    def initialize(
      @peak_linear : Float64,
      @peak_dbfs : Float64,
      @rms_dbfs : Float64,
      @integrated_lufs : Float64,
      @dc_offset : Float64,
      @clipping_samples : Int64,
      @leading_silence_sec : Float64,
      @trailing_silence_sec : Float64,
    )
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

  # Computes sample peak, RMS, BS.1770-4 K-weighted integrated LUFS, DC offset, clipping, and silence.
  module Analyzer
    FLOOR_DB       =     -120.0
    CLIP_THRESHOLD = 0.9999_f32

    private class Biquad
      def initialize(@b0 : Float64, @b1 : Float64, @b2 : Float64, @a1 : Float64, @a2 : Float64)
        @z1 = 0.0
        @z2 = 0.0
      end

      def process(x : Float64) : Float64
        y = @b0 * x + @z1
        @z1 = @b1 * x - @a1 * y + @z2
        @z2 = @b2 * x - @a2 * y
        y
      end
    end

    def self.analyze(buffer : AudioBuffer, silence_threshold_db : Float64 = -60.0) : SignalMetrics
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

      lufs = compute_integrated_lufs(buffer)

      SignalMetrics.new(
        peak_linear: peak_lin,
        peak_dbfs: peak_db,
        rms_dbfs: rms_db,
        integrated_lufs: lufs,
        dc_offset: dc_offset,
        clipping_samples: clip_count,
        leading_silence_sec: lead_sec,
        trailing_silence_sec: trail_sec
      )
    end

    def self.linear_to_db(lin : Float64) : Float64
      return FLOOR_DB if lin <= 1e-12
      Math.max(FLOOR_DB, 20.0 * Math.log10(lin))
    end

    def self.db_to_linear(db : Float64) : Float64
      10.0 ** (db / 20.0)
    end

    # ITU-R BS.1770-4 K-weighted integrated loudness in LUFS.
    def self.compute_integrated_lufs(buffer : AudioBuffer) : Float64
      frames = buffer.frames
      channels = buffer.channels
      sr = buffer.sample_rate.to_f64
      return FLOOR_DB if frames == 0 || sr <= 0.0

      # Compute K-weighted squared energy per frame across weighted channels.
      pre_filters = Array(Biquad).new(channels) { build_shelf_biquad(sr) }
      rlb_filters = Array(Biquad).new(channels) { build_rlb_biquad(sr) }

      frame_energy = Array(Float64).new(frames, 0.0)
      samples = buffer.samples

      f_idx = 0
      while f_idx < frames
        base = f_idx * channels
        e_sum = 0.0
        ch = 0
        while ch < channels
          w = channel_weight(ch, channels)
          if w > 0.0
            y1 = pre_filters[ch].process(samples[base + ch].to_f64)
            y2 = rlb_filters[ch].process(y1)
            e_sum += w * y2 * y2
          end
          ch += 1
        end
        frame_energy[f_idx] = e_sum
        f_idx += 1
      end

      block_frames = Math.max(1, (0.4 * sr).round.to_i32)
      hop_frames = Math.max(1, (0.1 * sr).round.to_i32)

      # For short clips (< 400 ms), fall back to ungated whole-clip K-weighted mean square.
      if frames < block_frames
        mean_e = frame_energy.sum / frames.to_f64
        return energy_to_lufs(mean_e)
      end

      # Prefix sum for O(1) sliding window energy averages.
      prefix = Array(Float64).new(frames + 1, 0.0)
      frames.times do |i|
        prefix[i + 1] = prefix[i] + frame_energy[i]
      end

      block_energies = [] of Float64
      start = 0
      while start + block_frames <= frames
        mean_e = (prefix[start + block_frames] - prefix[start]) / block_frames.to_f64
        block_energies << mean_e
        start += hop_frames
      end

      abs_thresh_e = 10.0 ** ((-70.0 + 0.691) / 10.0)
      abs_gated = block_energies.select { |e| e >= abs_thresh_e }
      return FLOOR_DB if abs_gated.empty?

      abs_mean_e = abs_gated.sum / abs_gated.size.to_f64
      rel_thresh_lufs = energy_to_lufs(abs_mean_e) - 10.0
      rel_thresh_e = 10.0 ** ((rel_thresh_lufs + 0.691) / 10.0)

      rel_gated = abs_gated.select { |e| e >= rel_thresh_e }
      return FLOOR_DB if rel_gated.empty?

      energy_to_lufs(rel_gated.sum / rel_gated.size.to_f64)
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

    private def self.build_shelf_biquad(fs : Float64) : Biquad
      db = 3.999843853973347
      f0 = 1681.974450955533
      q = 0.7071752369554196
      k = Math.tan(Math::PI * Math.min(f0, fs * 0.45) / fs)
      vh = 10.0 ** (db / 20.0)
      vb = vh ** 0.4996667741545416
      a0 = 1.0 + k / q + k * k
      Biquad.new(
        b0: (vh + vb * k / q + k * k) / a0,
        b1: 2.0 * (k * k - vh) / a0,
        b2: (vh - vb * k / q + k * k) / a0,
        a1: 2.0 * (k * k - 1.0) / a0,
        a2: (1.0 - k / q + k * k) / a0
      )
    end

    private def self.build_rlb_biquad(fs : Float64) : Biquad
      f0 = 38.13547087602444
      q = 0.5003270373238773
      k = Math.tan(Math::PI * Math.min(f0, fs * 0.45) / fs)
      a0 = 1.0 + k / q + k * k
      Biquad.new(
        b0: 1.0 / a0,
        b1: -2.0 / a0,
        b2: 1.0 / a0,
        a1: 2.0 * (k * k - 1.0) / a0,
        a2: (1.0 - k / q + k * k) / a0
      )
    end
  end
end
