require "./spec_helper"

describe "Chime DSP transforms and signal analyzer" do
  it "computes peak, RMS, BS.1770-4 LUFS, DC offset, clipping, and silence" do
    # 1 second of 1 kHz sine at 0.5 amplitude (-6.02 dBFS peak, ~-9.03 dBFS RMS)
    sine = Chime::AudioBuffer.sine(frames: 48000, sample_rate: 48000, channels: 2, frequency: 1000.0, amplitude: 0.5_f32)
    metrics = Chime::Analyzer.analyze(sine)
    metrics.peak_dbfs.should be_close(-6.02, 0.1)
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
  end
end
