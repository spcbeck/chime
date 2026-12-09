require "./spec_helper"

private def encode_raw_f32le(buf : Chime::AudioBuffer) : Bytes
  io = IO::Memory.new
  buf.samples.each { |sample| io.write_bytes(sample, IO::ByteFormat::LittleEndian) }
  io.to_slice
end

private def encode_raw_s16le(buf : Chime::AudioBuffer) : Bytes
  io = IO::Memory.new
  buf.samples.each do |sample|
    ival = (sample.clamp(-1.0_f32, 1.0_f32) * 32767.0_f32).round.to_i16
    io.write_bytes(ival, IO::ByteFormat::LittleEndian)
  end
  io.to_slice
end

private def count_zero_crossings(buf : Chime::AudioBuffer) : Int32
  crossings = 0
  (1...buf.frames).each do |frame|
    prev = buf.sample(frame - 1, 0)
    cur = buf.sample(frame, 0)
    crossings += 1 if prev < 0.0_f32 && cur >= 0.0_f32
  end
  crossings
end

describe "Chime DSP Mastering, Slicer, Loop Globs, Budget Config, and Batch Randomizer Upgrades" do
  it "applies 2nd-order Butterworth lowpass and parametric peaking EQ with accurate frequency response" do
    sr = 48000
    low_tone = Chime::AudioBuffer.sine(frames: sr, sample_rate: sr, channels: 1, frequency: 400.0, amplitude: 0.5_f32)
    high_tone = Chime::AudioBuffer.sine(frames: sr, sample_rate: sr, channels: 1, frequency: 8000.0, amplitude: 0.5_f32)

    lp_low = Chime::Transforms::Filter.lowpass(low_tone, cutoff_hz: 1000.0)
    lp_high = Chime::Transforms::Filter.lowpass(high_tone, cutoff_hz: 1000.0)
    Chime::Analyzer.analyze(lp_low).rms_dbfs.should be_close(-9.03, 0.5)
    Chime::Analyzer.analyze(lp_high).rms_dbfs.should be < -35.0

    # Peaking EQ: +6 dB at 1 kHz boosts 1 kHz while leaving 100 Hz untouched
    mid_tone = Chime::AudioBuffer.sine(frames: sr, sample_rate: sr, channels: 1, frequency: 1000.0, amplitude: 0.25_f32)
    sub_tone = Chime::AudioBuffer.sine(frames: sr, sample_rate: sr, channels: 1, frequency: 100.0, amplitude: 0.25_f32)
    eq_band = Chime::EQBand.parse("1000:2.0:6.0")

    base_mid_rms = Chime::Analyzer.analyze(mid_tone).rms_dbfs
    boosted_mid_rms = Chime::Analyzer.analyze(Chime::Transforms::Filter.peaking_eq(mid_tone, eq_band)).rms_dbfs
    (boosted_mid_rms - base_mid_rms).should be_close(6.0, 0.4)

    base_sub_rms = Chime::Analyzer.analyze(sub_tone).rms_dbfs
    boosted_sub_rms = Chime::Analyzer.analyze(Chime::Transforms::Filter.peaking_eq(sub_tone, eq_band)).rms_dbfs
    (boosted_sub_rms - base_sub_rms).should be_close(0.0, 0.3)

    cut_mid_rms = Chime::Analyzer.analyze(Chime::Transforms::Filter.peaking_eq(mid_tone, Chime::EQBand.parse("1000:2.0:-6.0"))).rms_dbfs
    (cut_mid_rms - base_mid_rms).should be_close(-6.0, 0.4)
  end

  it "applies feed-forward RMS and Peak dynamic range compression with makeup gain" do
    sr = 48000
    # Quiet signal (-30 dBFS RMS) below threshold (-18 dB): unchanged gain (0 dB GR)
    quiet = Chime::AudioBuffer.sine(frames: sr, sample_rate: sr, channels: 2, frequency: 440.0, amplitude: 0.0447_f32)
    # Loud signal (-6 dBFS peak, -9.03 dBFS RMS) well above threshold (-18 dB)
    loud = Chime::AudioBuffer.sine(frames: sr, sample_rate: sr, channels: 2, frequency: 440.0, amplitude: 0.5_f32)

    rms_cfg = Chime::CompressorConfig.parse("-18:4:2:50:3")
    quiet_comp = Chime::Transforms::Compressor.call(quiet, rms_cfg)
    (Chime::Analyzer.analyze(quiet_comp).rms_dbfs - Chime::Analyzer.analyze(quiet).rms_dbfs).should be_close(3.0, 0.3)

    loud_comp = Chime::Transforms::Compressor.call(loud, rms_cfg)
    # Input RMS ~ -9.03 dB, threshold -18 dB -> over = 8.97 dB, 4:1 GR = 6.73 dB, +3 dB makeup -> -3.73 dB delta
    loud_delta = Chime::Analyzer.analyze(loud_comp).rms_dbfs - Chime::Analyzer.analyze(loud).rms_dbfs
    loud_delta.should be < -2.5
    loud_delta.should be > -5.0

    # Peak detector mode: after the 1 ms attack settles, steady-state peaks (-6 dBFS -> 12 dB over -18 dB @ 4:1 = -9 dB GR)
    peak_cfg = Chime::CompressorConfig.parse("-18:4:1:40:0", detector: Chime::CompressorDetector::Peak)
    peak_comp = Chime::Transforms::Compressor.call(loud, peak_cfg)
    steady_peak_lin = (4800...sr).max_of { |frame| peak_comp.sample(frame, 0).abs.to_f64 }
    steady_peak_db = Chime::Analyzer.linear_to_db(steady_peak_lin)
    (steady_peak_db - Chime::Analyzer.analyze(loud).peak_dbfs).should be < -7.5
    (Chime::Analyzer.analyze(peak_comp).rms_dbfs - Chime::Analyzer.analyze(loud).rms_dbfs).should be < -7.5
  end

  it "eliminates filter/compressor/limiter startup discontinuities on seamless loops using --loop-preroll" do
    sr = 48000
    frames = sr # Exactly 1.0s = integer cycles for 120 Hz, 240 Hz, 480 Hz
    loop_buf = Chime::AudioBuffer.zeros(frames: frames, sample_rate: sr, channels: 2)
    frames.times do |frame|
      t = frame.to_f64 / sr.to_f64
      # Add slight phase-shifted cosine component so sample 0 starts non-zero!
      l = (0.35 * Math.cos(Math::TAU * 120.0 * t) + 0.15 * Math.sin(Math::TAU * 360.0 * t)).to_f32
      r = (0.35 * Math.cos(Math::TAU * 120.0 * t + 0.3) + 0.15 * Math.sin(Math::TAU * 480.0 * t)).to_f32
      loop_buf.set_sample(frame, 0, l)
      loop_buf.set_sample(frame, 1, r)
    end
    # Verify raw source is seamless
    Chime::Analyzer.compute_loop_seam_db(loop_buf).should be < -60.0

    base_opts = Chime::CookOptions.new(
      format: Chime::Format::WAV,
      bit_depth: 32,
      highpass_hz: 200.0,
      lowpass_hz: 4000.0,
      eq_bands: [Chime::EQBand.parse("300:1.0:4.0")],
      compressor: Chime::CompressorConfig.parse("-18:4:5:80:4"),
      ceiling_db: -3.0,
      remove_dc: false
    )

    no_preroll = Chime::Cooker.cook_buffer(loop_buf, base_opts, is_loop: true)
    no_preroll.frames.should eq(frames)
    seam_without = Chime::Analyzer.compute_loop_seam_db(no_preroll)

    preroll_opts = base_opts
    preroll_opts.loop_preroll_ms = 200.0
    with_preroll = Chime::Cooker.cook_buffer(loop_buf, preroll_opts, is_loop: true)
    with_preroll.frames.should eq(frames)
    seam_with = Chime::Analyzer.compute_loop_seam_db(with_preroll)

    seam_without.should be > -30.0
    seam_with.should be < -50.0
  end

  it "supports built-in and custom presets with CLI flag overrides and chime.yml mastering fields" do
    with_temp_dir do |dir|
      raw_wav = File.join(dir, "comms.wav")
      out_ogg = File.join(dir, "comms.ogg")
      # 100 Hz + 1800 Hz + 8000 Hz mixture
      sr = 48000
      buf = Chime::AudioBuffer.zeros(frames: sr, sample_rate: sr, channels: 1)
      sr.times do |frame|
        t = frame.to_f64 / sr.to_f64
        v = (0.25 * Math.sin(Math::TAU * 100.0 * t) + 0.25 * Math.sin(Math::TAU * 1800.0 * t) + 0.25 * Math.sin(Math::TAU * 8000.0 * t)).to_f32
        buf.set_sample(frame, 0, v)
      end
      Chime.write(raw_wav, buf, format: Chime::Format::WAV)

      preset_cfg = File.join(dir, "presets.yml")
      File.write(preset_cfg, <<-YAML)
        presets:
          custom_comms:
            highpass_hz: 300
            lowpass_hz: 3200
            eq:
              - "1800:1.5:4.0"
            compress: "-20:4:5:80:2"
            compress_mode: peak
        YAML

      stdout_io = IO::Memory.new
      stderr_io = IO::Memory.new
      # Put --highpass BEFORE --preset to confirm CLI flags override preset regardless of order
      rc = Chime::CLI.run([
        "cook", raw_wav, "-o", out_ogg,
        "--highpass", "250",
        "--preset", "custom_comms",
        "--config", preset_cfg,
        "--target-lufs", "-16",
        "--json",
      ], stdout_io, stderr_io)
      rc.should eq(0)
      parsed = JSON.parse(stdout_io.to_s)
      parsed["info"]["format"].as_s.should eq("ogg")
      parsed["metrics"]["integrated_lufs"].as_f.should be_close(-16.0, 1.0)

      # Built-in presets resolve cleanly
      Chime::Presets.resolve("radio_clean").highpass_hz.should eq(300.0)
      Chime::Presets.resolve("radio_gritty").lowpass_hz.should eq(2800.0)
      Chime::Presets.resolve("sfx_punch").resolved_eq_bands.size.should eq(2)

      # Manifest chime.yml with preset + loop_preroll_ms + eq + compress
      raw_dir = File.join(dir, "raw_bank")
      out_dir = File.join(dir, "cooked_bank")
      FileUtils.mkdir_p(raw_dir)
      Chime.write(File.join(raw_dir, "radio_01.wav"), buf, format: Chime::Format::WAV)
      manifest_path = File.join(dir, "chime.yml")
      File.write(manifest_path, <<-YAML)
        version: 1
        presets:
          my_radio:
            highpass_hz: 300
            lowpass_hz: 3400
            compress: "-20:4:5:80:2"
        sets:
          - name: radio
            source: raw_bank
            output: cooked_bank
            preset: my_radio
            loop_preroll_ms: 50
            target_lufs: -16.0
        YAML
      rep = Chime::Manifest.load(manifest_path).cook(manifest_path)
      rep.files_cooked.should eq(1)
      File.file?(File.join(out_dir, "radio_01.ogg")).should be_true
    end
  end

  it "decodes raw f32le and s16le PCM from stdin ('-') in chime cook" do
    with_temp_dir do |dir|
      sr = 48000
      stereo = Chime::AudioBuffer.zeros(frames: 24000, sample_rate: sr, channels: 2)
      24000.times do |frame|
        stereo.set_sample(frame, 0, (0.3 * Math.sin(Math::TAU * 440.0 * frame / sr)).to_f32)
        stereo.set_sample(frame, 1, (0.3 * Math.cos(Math::TAU * 660.0 * frame / sr)).to_f32)
      end

      f32_bytes = encode_raw_f32le(stereo)
      out_ogg = File.join(dir, "synth.ogg")
      stdout_io = IO::Memory.new
      stderr_io = IO::Memory.new
      rc = Chime::CLI.run([
        "cook", "-", "-o", out_ogg,
        "--input-format", "f32le",
        "--input-rate", "48000",
        "--input-channels", "2",
        "--target-lufs", "-16",
        "--json",
      ], stdout_io, stderr_io, IO::Memory.new(f32_bytes))
      rc.should eq(0)
      File.file?(out_ogg).should be_true
      j = JSON.parse(stdout_io.to_s)
      j["info"]["format"].as_s.should eq("ogg")
      j["info"]["sample_rate"].as_i.should eq(48000)
      j["info"]["channels"].as_i.should eq(2)
      j["metrics"]["integrated_lufs"].as_f.should be_close(-16.0, 1.0)

      # s16le mono -> WAV
      mono = Chime::AudioBuffer.sine(frames: 16000, sample_rate: 16000, channels: 1, frequency: 330.0, amplitude: 0.4_f32)
      s16_bytes = encode_raw_s16le(mono)
      out_wav = File.join(dir, "voice.wav")
      stdout_io.clear
      rc2 = Chime::CLI.run([
        "cook", "-", "-o", out_wav,
        "--format", "wav",
        "--input-format", "s16le",
        "--input-rate", "16000",
        "--input-channels", "1",
        "--preset", "radio_clean",
        "--json",
      ], stdout_io, stderr_io, IO::Memory.new(s16_bytes))
      rc2.should eq(0)
      File.file?(out_wav).should be_true
      Chime.inspect_file(out_wav).channels.should eq(1)

      # Error on missing --input-rate or misaligned raw PCM bytes
      Chime::CLI.run(["cook", "-", "-o", out_wav, "--input-format", "f32le"], stdout_io, stderr_io, IO::Memory.new(f32_bytes)).should eq(1)
      Chime::CLI.run(["cook", "-", "-o", out_wav, "--input-format", "f32le", "--input-rate", "48000", "--input-channels", "2"], stdout_io, stderr_io, IO::Memory.new(Bytes[1_u8, 2_u8, 3_u8])).should eq(1)
    end
  end

  it "snaps backward to transient onset in chime slice and pitch-shifts cleanly" do
    sr = 48000
    # Build 1.5s buffer with an earlier transient at 0.20s and a target gunshot transient starting at 0.800s (peak at 0.818s)
    buf = Chime::AudioBuffer.zeros(frames: (sr * 1.5).to_i, sample_rate: sr, channels: 1)
    # Hit 1 at 0.20s..0.30s
    (9600...14400).each do |frame|
      env = Math.exp(-30.0 * (frame - 9600).to_f64 / sr.to_f64)
      buf.set_sample(frame, 0, (0.5 * env * Math.sin(Math::TAU * 300.0 * frame / sr)).to_f32)
    end
    # Hit 2 starts cleanly at 0.800s (frame 38400), ramps to peak at ~0.818s, then decays
    onset_frame = (0.800 * sr).to_i # 38400
    (onset_frame...(sr * 1.4).to_i).each do |frame|
      dt = (frame - onset_frame).to_f64 / sr.to_f64
      env = (dt / 0.018) * Math.exp(1.0 - dt / 0.018)
      buf.set_sample(frame, 0, (0.8 * env * Math.sin(Math::TAU * 440.0 * dt)).to_f32)
    end

    # Ask slice around --at 0.825 with --window 80 ms (covers [0.785, 0.865], peak at ~0.818, snaps back to ~0.800)
    res = Chime::Transforms::Slicer.extract(
      buf,
      at_sec: 0.825,
      window_ms: 80.0,
      duration_ms: 250.0,
      fade_in_ms: 2.0,
      fade_out_ms: 10.0
    )
    res.onset_sec.should be_close(0.800, 0.002)
    res.peak_sec.should be_close(0.818, 0.003)
    res.buffer.frames.should eq((0.250 * sr).round.to_i)
    res.buffer.sample(0, 0).abs.should be < 1e-4_f32
    res.buffer.sample(res.buffer.frames - 1, 0).abs.should be < 1e-4_f32

    # Pitch shift +12 semitones doubles frequency and halves duration; -12 halves frequency and doubles duration
    tone = Chime::AudioBuffer.sine(frames: sr, sample_rate: sr, channels: 1, frequency: 440.0, amplitude: 0.5_f32)
    up = Chime::Transforms::Pitch.shift(tone, 12.0)
    down = Chime::Transforms::Pitch.shift(tone, -12.0)
    up.frames.should eq(sr // 2)
    down.frames.should eq(sr * 2)
    count_zero_crossings(up).should be_close(440, 4)
    count_zero_crossings(down).should be_close(440, 4)

    # CLI chime slice with --pitch-semitones
    with_temp_dir do |dir|
      take_wav = File.join(dir, "take.wav")
      stem_wav = File.join(dir, "stem.wav")
      Chime.write(take_wav, buf, format: Chime::Format::WAV)

      out_io = IO::Memory.new
      err_io = IO::Memory.new
      rc = Chime::CLI.run([
        "slice", take_wav, "-o", stem_wav,
        "--at", "0.825",
        "--window", "80",
        "--duration", "200",
        "--fade-in", "2",
        "--fade-out", "10",
        "--pitch-semitones", "12",
        "--json",
      ], out_io, err_io)
      rc.should eq(0)
      File.file?(stem_wav).should be_true
      j = JSON.parse(out_io.to_s)
      j["onset_sec"].as_f.should be_close(0.800, 0.002)
      j["duration_sec"].as_f.should be_close(0.100, 0.002)
    end
  end

  it "enforces convention-aware loop=true/false and edit/loop_mode=2/0 in godot-imports and check" do
    with_temp_dir do |dir|
      amb_dir = File.join(dir, "ambience")
      sfx_dir = File.join(dir, "sfx")
      FileUtils.mkdir_p(amb_dir)
      FileUtils.mkdir_p(sfx_dir)

      tone = Chime::AudioBuffer.sine(frames: 44100, sample_rate: 44100, channels: 1, frequency: 220.0, amplitude: 0.3_f32)

      # Custom loop glob matches ambience/* even without _loop suffix
      amb_ogg = File.join(amb_dir, "wind.ogg")
      amb_wav = File.join(amb_dir, "hum.wav")
      shot_ogg = File.join(sfx_dir, "shot.ogg")
      shot_wav = File.join(sfx_dir, "click.wav")

      Chime.write(amb_ogg, tone, format: Chime::Format::OGG)
      Chime.write(amb_wav, tone, format: Chime::Format::WAV)
      Chime.write(shot_ogg, tone, format: Chime::Format::OGG)
      Chime.write(shot_wav, tone, format: Chime::Format::WAV)

      File.write("#{amb_ogg}.import", "[remap]\nimporter=\"oggvorbisstr\"\n\n[params]\nloop=false\n")
      File.write("#{amb_wav}.import", "[remap]\nimporter=\"wav\"\n\n[params]\nedit/loop_mode=0\n")
      File.write("#{shot_ogg}.import", "[remap]\nimporter=\"oggvorbisstr\"\n\n[params]\nloop=true\n")
      File.write("#{shot_wav}.import", "[remap]\nimporter=\"wav\"\n\n[params]\nedit/loop_mode=2\n")

      out_io = IO::Memory.new
      err_io = IO::Memory.new

      # Check fails with --loop-glob "ambience/*"
      Chime::CLI.run(["godot-imports", dir, "--check", "--loop-glob", "ambience/*", "--json"], out_io, err_io).should eq(2)
      JSON.parse(out_io.to_s)["modified_files"].as_i.should eq(4)

      # check --target godot4 catches all 4 loop mismatches
      out_io.clear
      Chime::CLI.run(["check", dir, "--target", "godot4", "--loop-glob", "ambience/*", "--strict", "--json"], out_io, err_io).should eq(2)
      rules = JSON.parse(out_io.to_s)["issues"].as_a.map(&.["rule"].as_s)
      rules.count("godot4.loop_disabled").should eq(2)
      rules.count("godot4.non_loop_enabled").should eq(2)

      # Fix via godot-imports and re-verify
      out_io.clear
      Chime::CLI.run(["godot-imports", dir, "--loop-glob", "ambience/*", "--json"], out_io, err_io).should eq(0)
      File.read("#{amb_ogg}.import").should contain("loop=true")
      File.read("#{amb_wav}.import").should contain("edit/loop_mode=2")
      File.read("#{shot_ogg}.import").should contain("loop=false")
      File.read("#{shot_wav}.import").should contain("edit/loop_mode=0")

      out_io.clear
      Chime::CLI.run(["check", dir, "--target", "godot4", "--loop-glob", "ambience/*", "--strict", "--json"], out_io, err_io).should eq(0)
    end
  end

  it "validates distinct per-glob audio budgets in a single pass with chime check --config" do
    with_temp_dir do |dir|
      sfx_dir = File.join(dir, "sfx")
      voice_dir = File.join(dir, "voice")
      amb_dir = File.join(dir, "ambience")
      [sfx_dir, voice_dir, amb_dir].each { |path| FileUtils.mkdir_p(path) }

      # Valid files for each bus
      sfx_buf = Chime::AudioBuffer.sine(frames: 22050, sample_rate: 44100, channels: 1, frequency: 440.0, amplitude: 0.4_f32)
      voice_buf = Chime::AudioBuffer.sine(frames: 16000, sample_rate: 16000, channels: 1, frequency: 300.0, amplitude: 0.25_f32)
      amb_buf = Chime::AudioBuffer.zeros(frames: 48000, sample_rate: 48000, channels: 2)
      48000.times do |frame|
        amb_buf.set_sample(frame, 0, (0.2 * Math.sin(Math::TAU * 100.0 * frame / 48000.0)).to_f32)
        amb_buf.set_sample(frame, 1, (0.2 * Math.cos(Math::TAU * 150.0 * frame / 48000.0)).to_f32)
      end

      Chime.write(File.join(sfx_dir, "hit.wav"), sfx_buf, format: Chime::Format::WAV)
      Chime.write(File.join(voice_dir, "line_01.ogg"), voice_buf, format: Chime::Format::OGG)
      Chime.write(File.join(amb_dir, "wind_loop.wav"), amb_buf, format: Chime::Format::WAV)

      cfg_path = File.join(dir, "budgets.yml")
      File.write(cfg_path, <<-YAML)
        defaults:
          forbid_clipping: true
          max_peak_db: -1.0
        rules:
          - name: sfx
            glob: "sfx/**"
            sample_rate: 44100
            require_mono: true
            max_leading_silence_ms: 10
          - name: voice
            glob: "voice/**"
            sample_rate: 16000
            channels: 1
            min_rms_db: -25
            max_rms_db: -8
          - name: ambience_loops
            glob: "ambience/**"
            sample_rate: 48000
            channels: 2
            max_loop_seam_db: -40
            loop_globs:
              - "*_loop.*"
        YAML

      out_io = IO::Memory.new
      err_io = IO::Memory.new
      Chime::CLI.run(["check", dir, "--config", cfg_path, "--json"], out_io, err_io).should eq(0)
      rep = JSON.parse(out_io.to_s)
      rep["files_checked"].as_i.should eq(3)
      rep["passed"].as_bool.should be_true

      # Introduce a bad loop seam in ambience and wrong sample rate in voice
      bad_amb = Chime::AudioBuffer.zeros(frames: 48000, sample_rate: 48000, channels: 2)
      bad_amb.set_sample(0, 0, 0.7_f32)
      bad_amb.set_sample(47999, 0, -0.7_f32)
      Chime.write(File.join(amb_dir, "bad_loop.wav"), bad_amb, format: Chime::Format::WAV)
      Chime.write(File.join(voice_dir, "bad_sr.ogg"), sfx_buf, format: Chime::Format::OGG) # 44100 Hz instead of 16000

      out_io.clear
      Chime::CLI.run(["check", dir, "--config", cfg_path, "--json"], out_io, err_io).should eq(2)
      fail_rules = JSON.parse(out_io.to_s)["issues"].as_a.map(&.["rule"].as_s)
      fail_rules.should contain("chime.loop_seam")
      fail_rules.should contain("chime.sample_rate")
    end
  end

  it "emits Godot 4 AudioStreamRandomizer .tres resources in batch/manifest mode with incremental mtime preservation" do
    with_temp_dir do |dir|
      res_root = dir
      weapons_dir = File.join(dir, "assets", "weapons")
      steps_dir = File.join(dir, "assets", "steps")
      FileUtils.mkdir_p(weapons_dir)
      FileUtils.mkdir_p(steps_dir)

      tone = Chime::AudioBuffer.sine(frames: 4410, sample_rate: 44100, channels: 1, frequency: 440.0, amplitude: 0.3_f32)
      %w[rifle_a.ogg rifle_b.ogg rifle_c.ogg].each { |fname| Chime.write(File.join(weapons_dir, fname), tone, format: Chime::Format::OGG) }
      %w[step_01.ogg step_02.ogg].each { |fname| Chime.write(File.join(steps_dir, fname), tone, format: Chime::Format::OGG) }

      out_io = IO::Memory.new
      err_io = IO::Memory.new

      # 1. Directory mode with --group-suffix-regex and --output-suffix
      rc = Chime::CLI.run([
        "godot-randomizer", weapons_dir,
        "--res-root", res_root,
        "--group-suffix-regex", "_([a-z])$",
        "--output-suffix", "_randomizer",
        "--json",
      ], out_io, err_io)
      rc.should eq(0)
      rifle_tres = File.join(weapons_dir, "rifle_randomizer.tres")
      File.file?(rifle_tres).should be_true
      rifle_txt = File.read(rifle_tres)
      rifle_txt.should contain("res://assets/weapons/rifle_a.ogg")
      rifle_txt.should contain("res://assets/weapons/rifle_c.ogg")
      rifle_txt.should contain("streams_count = 3")

      # 2. Manifest mode (YAML) with explicit glob + weights and scans
      manifest_path = File.join(dir, "randomizers.yml")
      File.write(manifest_path, <<-YAML)
        res_root: .
        defaults:
          playback_mode: random_no_repeats
          random_pitch: 1.15
        randomizers:
          - output: assets/weapons/rifle_weighted.tres
            glob: "assets/weapons/rifle_*.ogg"
            weights: [1.0, 2.0, 0.5]
            playback_mode: random
        scans:
          - dir: assets/steps
            output_suffix: _randomizer
        YAML

      out_io.clear
      Chime::CLI.run(["godot-randomizer", "--manifest", manifest_path, "--json"], out_io, err_io).should eq(0)
      rep1 = JSON.parse(out_io.to_s)
      rep1["total"].as_i.should eq(2)
      rep1["written"].as_i.should eq(2)
      rep1["unchanged"].as_i.should eq(0)

      weighted_tres = File.join(weapons_dir, "rifle_weighted.tres")
      steps_tres = File.join(steps_dir, "step_randomizer.tres")
      File.file?(weighted_tres).should be_true
      File.file?(steps_tres).should be_true
      File.read(weighted_tres).should contain("stream_1/weight = 2.0")
      File.read(weighted_tres).should contain("playback_mode = 1")
      File.read(steps_tres).should contain("random_pitch = 1.15")

      # Second run should detect 0 changes and preserve file mtimes
      mtime_before = File.info(weighted_tres).modification_time
      sleep 20.milliseconds
      out_io.clear
      Chime::CLI.run(["godot-randomizer", manifest_path, "--json"], out_io, err_io).should eq(0)
      rep2 = JSON.parse(out_io.to_s)
      rep2["total"].as_i.should eq(2)
      rep2["written"].as_i.should eq(0)
      rep2["unchanged"].as_i.should eq(2)
      File.info(weighted_tres).modification_time.should eq(mtime_before)
    end
  end
end
