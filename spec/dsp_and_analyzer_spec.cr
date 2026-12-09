require "./spec_helper"

describe "Chime DSP transforms and signal analyzer" do
  it "computes peak, true peak, RMS, BS.1770-4 LUFS, DC offset, clipping, and silence" do
    # 1 second of 1 kHz sine at 0.5 amplitude (-6.02 dBFS peak, ~-9.03 dBFS RMS)
    sine = Chime::AudioBuffer.sine(frames: 48000, sample_rate: 48000, channels: 2, frequency: 1000.0, amplitude: 0.5_f32)
    metrics = Chime::Analyzer.analyze(sine)
    metrics.peak_dbfs.should be_close(-6.02, 0.1)
    metrics.true_peak_dbtp.should be_close(-6.02, 0.15)
    metrics.true_peak_linear.should be >= metrics.peak_linear
    metrics.rms_dbfs.should be_close(-9.03, 0.1)
    metrics.integrated_lufs.should be_close(-6.5, 1.5)
    metrics.dc_offset.should be < 0.001
    metrics.clipping_samples.should eq(0)

    # Verify DC + clipping + leading/trailing silence detection
    padded = Chime::AudioBuffer.zeros(frames: 4800, sample_rate: 48000, channels: 1)
    (1200...3600).each { |idx| padded.set_sample(idx, 0, 1.0_f32) }
    p_metrics = Chime::Analyzer.analyze(padded)
    p_metrics.clipping_samples.should eq(2400)
    p_metrics.dc_offset.should be_close(0.5, 0.001)
    p_metrics.leading_silence_sec.should be_close(0.025, 0.002)
    p_metrics.trailing_silence_sec.should be_close(0.025, 0.002)
  end

  it "detects fs/4 45-degree inter-sample true peak overshoot (~0 dBTP vs -3.01 dBFS sample peak)" do
    frames = 400
    buf = Chime::AudioBuffer.zeros(frames: frames, sample_rate: 48000, channels: 1)
    frames.times do |idx|
      val = Math.sin(Math::PI * 0.5 * idx.to_f64 + Math::PI * 0.25).to_f32
      buf.set_sample(idx, 0, val)
    end
    metrics = Chime::Analyzer.analyze(buf)
    metrics.peak_dbfs.should be_close(-3.01, 0.05)
    metrics.true_peak_dbtp.should be_close(0.0, 0.2)
  end

  it "handles empty, silent, and short (<400ms) buffers gracefully" do
    empty = Chime::AudioBuffer.zeros(frames: 0, sample_rate: 44100, channels: 1)
    e_metrics = Chime::Analyzer.analyze(empty)
    e_metrics.peak_dbfs.should eq(Chime::Analyzer::FLOOR_DB)
    e_metrics.true_peak_dbtp.should eq(Chime::Analyzer::FLOOR_DB)

    short = Chime::AudioBuffer.sine(frames: 2400, sample_rate: 48000, channels: 1, frequency: 1000.0, amplitude: 0.5_f32)
    s_metrics = Chime::Analyzer.analyze(short)
    s_metrics.integrated_lufs.should be_close(-9.1, 1.0)
  end

  it "removes DC, converts channels, resamples, trims silence, crossfades loops, and normalizes LUFS without clipping" do
    # 1. DC removal
    biased = Chime::AudioBuffer.sine(frames: 4410, sample_rate: 44100, channels: 1, frequency: 440.0, amplitude: 0.25_f32)
    biased.frames.times { |frame| biased.set_sample(frame, 0, biased.sample(frame, 0) + 0.3_f32) }
    clean = Chime::Transforms::Normalize.remove_dc(biased)
    Chime::Analyzer.analyze(clean).dc_offset.should be < 0.002

    # 2. Channel conversions
    stereo = Chime::Transforms::Channels.to_stereo(clean)
    stereo.channels.should eq(2)
    mono = Chime::Transforms::Channels.to_mono(stereo)
    mono.channels.should eq(1)

    # 3. Resample 48k -> 44.1k
    src_48k = Chime::AudioBuffer.sine(frames: 4800, sample_rate: 48000, channels: 2, frequency: 440.0, amplitude: 0.4_f32)
    res_44k = Chime::Transforms::Resample.call(src_48k, 44100)
    res_44k.sample_rate.should eq(44100)
    res_44k.frames.should eq(4410)

    # 4. Silence trimming
    sil_buf = Chime::AudioBuffer.zeros(frames: 44100, sample_rate: 44100, channels: 1)
    (22050...33075).each { |idx| sil_buf.set_sample(idx, 0, 0.4_f32) }
    trimmed = Chime::Transforms::Trim.trim_silence(sil_buf, threshold_db: -50.0, pad_ms: 5.0, fade_ms: 2.0)
    trimmed.frames.should be < 12000
    trimmed.frames.should be > 11000

    # 5. Loop crossfade shortens buffer by crossfade_frames and blends endpoints smoothly
    loop_src = Chime::AudioBuffer.sine(frames: 44100, sample_rate: 44100, channels: 2, frequency: 220.0, amplitude: 0.5_f32)
    looped = Chime::Transforms::Loop.crossfade_loop(loop_src, crossfade_ms: 100.0)
    looped.frames.should eq(44100 - 4410)

    # 6. LUFS normalization + ceiling limiter
    quiet = Chime::AudioBuffer.sine(frames: 44100, sample_rate: 44100, channels: 2, frequency: 440.0, amplitude: 0.05_f32)
    normed = Chime::Transforms::Normalize.normalize_lufs(quiet, target_lufs: -14.0, ceiling_dbfs: -1.0)
    n_metrics = Chime::Analyzer.analyze(normed)
    n_metrics.integrated_lufs.should be_close(-14.0, 0.5)
    n_metrics.peak_dbfs.should be <= -0.99
    n_metrics.clipping_samples.should eq(0)

    # 7. Disabling limiter via ceiling_db: nil allows gain past -1.0 dBFS without limiting
    unconstrained = Chime::Cooker.cook_buffer(
      quiet,
      Chime::CookOptions.new(target_lufs: -0.5, ceiling_db: nil)
    )
    Chime::Analyzer.analyze(unconstrained).peak_dbfs.should be > -0.5
  end

  it "limits 4x oversampled inter-sample true peaks and iteratively converges LUFS on transient SFX" do
    # 1. fs/4 45-degree sine has -3.01 dBFS sample peak but ~0.0 dBTP true peak
    frames = 2048
    isp_buf = Chime::AudioBuffer.zeros(frames: frames, sample_rate: 48000, channels: 1)
    frames.times do |idx|
      isp_buf.set_sample(idx, 0, Math.sin(Math::PI * 0.5 * idx.to_f64 + Math::PI * 0.25).to_f32)
    end

    sample_only = Chime::Transforms::Normalize.limit(isp_buf, ceiling_dbfs: -1.0, true_peak: false)
    Chime::Analyzer.analyze(sample_only).true_peak_dbtp.should be > -0.2

    tp_limited = Chime::Transforms::Normalize.limit(isp_buf, ceiling_dbfs: -1.0, true_peak: true)
    Chime::Analyzer.analyze(tp_limited).true_peak_dbtp.should be <= -0.99

    # 2. High-crest SFX (loud short impulse + quiet sustained body) benefits from iterative LUFS convergence
    sfx = Chime::AudioBuffer.zeros(frames: 48000, sample_rate: 48000, channels: 1)
    sfx.frames.times do |idx|
      body = 0.04 * Math.sin(Math::TAU * 440.0 * idx / 48000.0)
      spike = (idx >= 2400 && idx < 2880) ? 0.8 * Math.sin(Math::TAU * 1000.0 * idx / 48000.0) : 0.0
      sfx.set_sample(idx, 0, (body + spike).to_f32)
    end

    single_pass = Chime::Transforms::Normalize.normalize_lufs(sfx, target_lufs: -14.0, ceiling_dbfs: -1.0, max_iterations: 1)
    iterative = Chime::Transforms::Normalize.normalize_lufs(sfx, target_lufs: -14.0, ceiling_dbfs: -1.0)
    sp_lufs = Chime::Analyzer.analyze(single_pass).integrated_lufs
    it_lufs = Chime::Analyzer.analyze(iterative).integrated_lufs
    (it_lufs - (-14.0)).abs.should be < (sp_lufs - (-14.0)).abs
    it_lufs.should be_close(-14.0, 0.35)
    Chime::Analyzer.analyze(iterative).true_peak_dbtp.should be <= -0.99

    # 3. Unreachable LUFS target terminates cleanly without exceeding true-peak ceiling
    saturated = Chime::Transforms::Normalize.normalize_lufs(sfx, target_lufs: 0.0, ceiling_dbfs: -6.0)
    sat_metrics = Chime::Analyzer.analyze(saturated)
    sat_metrics.true_peak_dbtp.should be <= -5.99
    sat_metrics.clipping_samples.should eq(0)
  end
end
