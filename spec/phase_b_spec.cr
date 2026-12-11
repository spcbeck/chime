require "./spec_helper"

describe "Chime Phase B (Loop Markers, DSP, Godot Enforcer/Randomizer, Deduplicator)" do
  it "round-trips WAV smpl loop markers, deterministic TPDF dither, and OGG LOOPSTART/LOOPLENGTH tags" do
    buf = Chime::AudioBuffer.sine(frames: 44100, sample_rate: 44100, channels: 2, frequency: 220.0, amplitude: 0.4_f32)
    loop_reg = Chime::LoopRegion.new(1000_i64, 40000_i64)

    # WAV smpl round-trip + deterministic dither
    wav1 = Chime.encode(buf, format: Chime::Format::WAV, bit_depth: 16, dither: true, loop_region: loop_reg)
    wav2 = Chime.encode(buf, format: Chime::Format::WAV, bit_depth: 16, dither: true, loop_region: loop_reg)
    wav1.should eq(wav2)

    wav_info = Chime::Codec.inspect(wav1)
    wav_lr = wav_info.loop_region.not_nil!
    wav_lr.start_frame.should eq(1000_i64)
    wav_lr.end_frame.should eq(40000_i64)

    # OGG Vorbis comment loop markers + determinism
    ogg1 = Chime.encode(buf, format: Chime::Format::OGG, quality: 0.6_f32, loop_region: loop_reg)
    ogg2 = Chime.encode(buf, format: Chime::Format::OGG, quality: 0.6_f32, loop_region: loop_reg)
    ogg1.should eq(ogg2)

    ogg_info = Chime::Codec.inspect(ogg1)
    ogg_lr = ogg_info.loop_region.not_nil!
    ogg_lr.start_frame.should eq(1000_i64)
    ogg_lr.end_frame.should eq(40000_i64)

    # Cooker preserves and rescales loop markers when sample rate changes
    with_temp_dir do |dir|
      src_wav = File.join(dir, "pad.wav")
      out_ogg = File.join(dir, "pad.ogg")
      buf_48k = Chime::AudioBuffer.sine(frames: 48000, sample_rate: 48000, channels: 1, frequency: 220.0, amplitude: 0.4_f32)
      Chime.write(src_wav, buf_48k, format: Chime::Format::WAV, loop_region: Chime::LoopRegion.new(4800_i64, 43200_i64))

      res = Chime::Cooker.cook_file(
        src_wav,
        out_ogg,
        Chime::CookOptions.new(format: Chime::Format::OGG, sample_rate: 24000)
      )
      res.info.loop_region.not_nil!.start_frame.should eq(2400_i64)
      res.info.loop_region.not_nil!.end_frame.should eq(21600_i64)
    end
  end

  it "applies highpass filter, raised-cosine fades, auto-mono collapse, and lookahead limiting" do
    # 1. High-pass attenuates 20 Hz rumble while preserving 1 kHz signal
    rumble = Chime::AudioBuffer.sine(frames: 48000, sample_rate: 48000, channels: 1, frequency: 20.0, amplitude: 0.5_f32)
    tone = Chime::AudioBuffer.sine(frames: 48000, sample_rate: 48000, channels: 1, frequency: 1000.0, amplitude: 0.5_f32)
    hp_rumble = Chime::Transforms::Filter.highpass(rumble, cutoff_hz: 80.0)
    hp_tone = Chime::Transforms::Filter.highpass(tone, cutoff_hz: 80.0)
    Chime::Analyzer.analyze(hp_rumble).rms_dbfs.should be < -25.0
    Chime::Analyzer.analyze(hp_tone).rms_dbfs.should be_close(-9.03, 0.5)

    # 2. Raised-cosine fade-in & fade-out start and end at zero
    faded = Chime::Transforms::Fade.apply(tone, fade_in_ms: 50.0, fade_out_ms: 50.0)
    faded.sample(0, 0).abs.should be < 1e-5_f32
    faded.sample(faded.frames - 1, 0).abs.should be < 1e-5_f32

    # 3. Fake stereo detection and auto-mono collapse vs true stereo preservation
    dual_mono = Chime::AudioBuffer.sine(frames: 4410, sample_rate: 44100, channels: 2, frequency: 440.0, amplitude: 0.4_f32)
    Chime::Transforms::Channels.fake_stereo?(dual_mono).should be_true
    Chime::Transforms::Channels.auto_mono(dual_mono).channels.should eq(1)

    true_stereo = Chime::AudioBuffer.zeros(frames: 4410, sample_rate: 44100, channels: 2)
    true_stereo.frames.times do |f_idx|
      true_stereo.set_sample(f_idx, 0, Math.sin(Math::TAU * 440.0 * f_idx / 44100.0).to_f32 * 0.4_f32)
      true_stereo.set_sample(f_idx, 1, Math.cos(Math::TAU * 660.0 * f_idx / 44100.0).to_f32 * 0.4_f32)
    end
    Chime::Transforms::Channels.fake_stereo?(true_stereo).should be_false
    Chime::Transforms::Channels.auto_mono(true_stereo).channels.should eq(2)

    # 4. Lookahead limiter caps hot transients cleanly
    hot = Chime::AudioBuffer.sine(frames: 4410, sample_rate: 44100, channels: 2, frequency: 440.0, amplitude: 1.5_f32)
    limited = Chime::Transforms::Normalize.limit(hot, ceiling_dbfs: -1.0, lookahead_ms: 5.0)
    l_metrics = Chime::Analyzer.analyze(limited)
    l_metrics.peak_dbfs.should be <= -0.99
    l_metrics.clipping_samples.should eq(0)
  end

  it "computes loop seam discontinuity, stereo correlation, LRA, and enforces new Checker rules" do
    with_temp_dir do |dir|
      # Seamless periodic loop vs abrupt discontinuity loop
      seamless_wav = File.join(dir, "good_loop.wav")
      seamless = Chime::AudioBuffer.sine(frames: 44100, sample_rate: 44100, channels: 1, frequency: 100.0, amplitude: 0.4_f32)
      Chime.write(seamless_wav, seamless, format: Chime::Format::WAV)
      Chime::Analyzer.analyze(seamless).loop_seam_db.should be < -40.0

      bad_loop_wav = File.join(dir, "bad_loop.wav")
      bad_loop = Chime::AudioBuffer.zeros(frames: 44100, sample_rate: 44100, channels: 1)
      bad_loop.set_sample(0, 0, 0.8_f32)
      bad_loop.set_sample(bad_loop.frames - 1, 0, -0.8_f32)
      Chime.write(bad_loop_wav, bad_loop, format: Chime::Format::WAV)
      Chime::Analyzer.analyze(bad_loop).loop_seam_db.should be > -6.0

      # Out-of-phase dual-channel WAV + excessive leading/trailing silence
      phase_wav = File.join(dir, "out_of_phase.wav")
      phase_buf = Chime::AudioBuffer.zeros(frames: 48000, sample_rate: 48000, channels: 2)
      (4800...24000).each do |f_idx|
        val = (Math.sin(Math::TAU * 440.0 * f_idx / 48000.0) * 0.4).to_f32
        phase_buf.set_sample(f_idx, 0, val)
        phase_buf.set_sample(f_idx, 1, -val)
      end
      Chime.write(phase_wav, phase_buf, format: Chime::Format::WAV)
      p_metrics = Chime::Analyzer.analyze(phase_buf)
      p_metrics.stereo_correlation.not_nil!.should be_close(-1.0, 0.01)

      # Dual-mono fake stereo
      fake_wav = File.join(dir, "fake_stereo.wav")
      Chime.write(fake_wav, Chime::AudioBuffer.sine(frames: 4410, sample_rate: 44100, channels: 2, frequency: 440.0, amplitude: 0.3_f32), format: Chime::Format::WAV)

      cfg = Chime::Checker::Config.new(
        max_leading_silence_ms: 20.0,
        max_trailing_silence_ms: 20.0,
        forbid_fake_stereo: true,
        min_stereo_correlation: 0.0,
        max_loop_seam_db: -30.0
      )
      report = Chime::Checker.run([dir], cfg)
      report.passed?.should be_false
      rules = report.issues.map(&.rule)
      rules.should contain("chime.loop_seam")
      rules.should contain("chime.max_leading_silence_ms")
      rules.should contain("chime.max_trailing_silence_ms")
      rules.should contain("chime.stereo_correlation")
      rules.should contain("chime.fake_stereo")
    end
  end

  it "audits and enforces Godot 4 .import sidecars and emits AudioStreamRandomizer .tres" do
    with_temp_dir do |dir|
      res_root = dir
      sfx_dir = File.join(dir, "sfx")
      FileUtils.mkdir_p(sfx_dir)

      # 1. Non-loop OGG with loop=true and wrong importer
      shot_ogg = File.join(sfx_dir, "laser_01.ogg")
      tone = Chime::AudioBuffer.sine(frames: 22050, sample_rate: 44100, channels: 1, frequency: 660.0, amplitude: 0.4_f32)
      Chime.write(shot_ogg, tone, format: Chime::Format::OGG)
      File.write("#{shot_ogg}.import", <<-IMPORT)
        [remap]
        importer="wav"

        [params]
        loop=true
        IMPORT

      # 2. Second variation for AudioStreamRandomizer
      shot2_ogg = File.join(sfx_dir, "laser_02.ogg")
      Chime.write(shot2_ogg, tone, format: Chime::Format::OGG)
      File.write("#{shot2_ogg}.import", <<-IMPORT)
        [remap]
        importer="oggvorbisstr"

        [params]
        loop=false
        IMPORT

      # 3. Large WAV with smpl loop marker, compress/mode=0, and double processing flags
      big_wav = File.join(sfx_dir, "ambience_bed.wav")
      big_buf = Chime::AudioBuffer.sine(frames: 300_000, sample_rate: 44100, channels: 2, frequency: 110.0, amplitude: 0.3_f32)
      Chime.write(big_wav, big_buf, format: Chime::Format::WAV, loop_region: Chime::LoopRegion.new(1000_i64, 290_000_i64))
      File.write("#{big_wav}.import", <<-IMPORT)
        [remap]
        importer="wav"

        [deps]
        source_file="res://sfx/ambience_bed.wav"

        [params]
        compress/mode=0
        edit/loop_mode=0
        edit/normalize=true
        force/8_bit=true
        IMPORT

      # Audit catches expanded Godot 4 issues
      audit_report = Chime::Checker.run([sfx_dir], Chime::Checker::Config.new(target: Chime::Target::Godot4))
      audit_rules = audit_report.issues.map(&.rule)
      audit_rules.should contain("godot4.audio_importer_mismatch")
      audit_rules.should contain("godot4.non_loop_enabled")
      audit_rules.should contain("godot4.wav_double_processing")
      audit_rules.should contain("godot4.loop_disabled")

      # Enforcer check mode fails, then fix mode updates [params] while preserving [remap] and [deps]
      check_rep = Chime::Godot::ImportEnforcer.run([sfx_dir], Chime::Godot::ImportEnforcer::Options.new(check: true))
      check_rep.passed?.should be_false
      check_rep.modified_files.should eq(2)

      fix_rep = Chime::Godot::ImportEnforcer.run([sfx_dir], Chime::Godot::ImportEnforcer::Options.new)
      fix_rep.modified_files.should eq(2)

      shot1_imp = File.read("#{shot_ogg}.import")
      shot1_imp.should contain("loop=false")
      shot1_imp.should contain("importer=\"wav\"") # [remap] untouched

      big_imp = File.read("#{big_wav}.import")
      big_imp.should contain("source_file=\"res://sfx/ambience_bed.wav\"")
      big_imp.should contain("compress/mode=2")
      big_imp.should contain("edit/loop_mode=2")
      big_imp.should contain("edit/loop_begin=1000")
      big_imp.should contain("edit/loop_end=290000")
      big_imp.should contain("edit/normalize=false")
      big_imp.should contain("force/8_bit=false")

      recheck = Chime::Godot::ImportEnforcer.run([sfx_dir], Chime::Godot::ImportEnforcer::Options.new(check: true))
      recheck.passed?.should be_true
      recheck.modified_files.should eq(0)

      # RandomizerEmitter groups laser_01 + laser_02 -> laser.tres
      tres_files = Chime::Godot::RandomizerEmitter.emit_for_directory(sfx_dir, res_root)
      tres_files.size.should eq(1)
      tres_content = File.read(tres_files[0])
      tres_content.should contain("[gd_resource type=\"AudioStreamRandomizer\" load_steps=3 format=3]")
      tres_content.should contain("path=\"res://sfx/laser_01.ogg\"")
      tres_content.should contain("path=\"res://sfx/laser_02.ogg\"")
      tres_content.should contain("streams_count = 2")
      tres_content.should contain("random_pitch = 1.1")
    end
  end

  it "detects exact PCM and cross-format acoustic duplicate audio files without false positives" do
    with_temp_dir do |dir|
      # Shaped 440 Hz chime (decays exponentially over 0.5s) in WAV + two OGG qualities
      frames = 22050
      chime_buf = Chime::AudioBuffer.zeros(frames: frames, sample_rate: 44100, channels: 1)
      frames.times do |idx|
        env = Math.exp(-5.0 * idx.to_f64 / frames.to_f64)
        chime_buf.set_sample(idx, 0, (Math.sin(Math::TAU * 440.0 * idx / 44100.0) * 0.5 * env).to_f32)
      end

      wav_a = File.join(dir, "coin_a.wav")
      wav_b = File.join(dir, "coin_b.wav")
      ogg_hi = File.join(dir, "coin_hi.ogg")
      ogg_lo = File.join(dir, "coin_lo.ogg")
      distinct = File.join(dir, "laser.wav")

      Chime.write(wav_a, chime_buf, format: Chime::Format::WAV, loop_region: Chime::LoopRegion.new(100_i64, 10000_i64))
      Chime.write(wav_b, chime_buf, format: Chime::Format::WAV) # Same PCM, different metadata
      Chime.write(ogg_hi, chime_buf, format: Chime::Format::OGG, quality: 0.7_f32)
      Chime.write(ogg_lo, chime_buf, format: Chime::Format::OGG, quality: 0.3_f32)

      # Distinct frequency (1200 Hz) with identical duration/envelope must NOT collide
      laser_buf = Chime::AudioBuffer.zeros(frames: frames, sample_rate: 44100, channels: 1)
      frames.times do |idx|
        env = Math.exp(-5.0 * idx.to_f64 / frames.to_f64)
        laser_buf.set_sample(idx, 0, (Math.sin(Math::TAU * 1200.0 * idx / 44100.0) * 0.5 * env).to_f32)
      end
      Chime.write(distinct, laser_buf, format: Chime::Format::WAV)

      exact_rep = Chime::Deduplicator.run([dir], mode: Chime::Deduplicator::Mode::ExactPCM)
      exact_rep.duplicate_groups.should eq(1)
      exact_rep.groups[0].occurrences.map { |occ| File.basename(occ.path) }.sort!.should eq(["coin_a.wav", "coin_b.wav"])

      acoustic_rep = Chime::Deduplicator.run([dir], mode: Chime::Deduplicator::Mode::Acoustic)
      acoustic_rep.duplicate_groups.should eq(1)
      names = acoustic_rep.groups[0].occurrences.map { |occ| File.basename(occ.path) }.sort!
      names.should eq(["coin_a.wav", "coin_b.wav", "coin_hi.ogg", "coin_lo.ogg"])

      # CLI commands: audit-dups (exit 2), godot-randomizer (exit 0), godot-imports (exit 0)
      out_io = IO::Memory.new
      err_io = IO::Memory.new
      Chime::CLI.run(["audit-dups", dir, "--mode", "acoustic", "--json"], out_io, err_io).should eq(2)
      JSON.parse(out_io.to_s)["duplicate_groups"].as_i.should eq(1)

      out_io.clear
      Chime::CLI.run(["godot-randomizer", dir, "--res-root", dir, "--json"], out_io, err_io).should eq(0)

      # Cross-format broadband/noisy SFX WAV <-> OGG acoustic deduplication at default threshold (0.985)
      noisy_dir = File.join(dir, "noisy_dup")
      FileUtils.mkdir_p(noisy_dir)
      sr48 = 48000
      n_frames = (sr48 * 2.5).to_i32
      rng = Random.new(42)
      make_noisy_sfx = ->(base_hz : Float64) do
        buf = Chime::AudioBuffer.zeros(frames: n_frames, sample_rate: sr48, channels: 2)
        lp_l = 0.0
        lp_r = 0.0
        n_frames.times do |frame|
          if frame < 4800 || frame >= n_frames - 4800
            buf.set_sample(frame, 0, 0.0_f32)
            buf.set_sample(frame, 1, 0.0_f32)
            next
          end
          t = frame.to_f64 / sr48
          env = Math.exp(-2.2 * (frame - 4800).to_f64 / (n_frames - 9600))
          lp_l = 0.85 * lp_l + 0.15 * (rng.rand * 2.0 - 1.0)
          lp_r = 0.85 * lp_r + 0.15 * (rng.rand * 2.0 - 1.0)
          sig_l = (0.4 * Math.sin(Math::TAU * base_hz * t) + 0.35 * lp_l) * env * 0.5
          sig_r = (0.4 * Math.sin(Math::TAU * base_hz * 1.002 * t + 0.25) + 0.35 * lp_r) * env * 0.5
          buf.set_sample(frame, 0, sig_l.to_f32)
          buf.set_sample(frame, 1, sig_r.to_f32)
        end
        buf
      end

      sfx_a = make_noisy_sfx.call(330.0)
      sfx_b = make_noisy_sfx.call(610.0)
      Chime.write(File.join(noisy_dir, "sfx_a.wav"), sfx_a, format: Chime::Format::WAV)
      Chime.write(File.join(noisy_dir, "sfx_a_copy.ogg"), sfx_a, format: Chime::Format::OGG, quality: 0.6_f32)
      Chime.write(File.join(noisy_dir, "sfx_b.wav"), sfx_b, format: Chime::Format::WAV)

      noisy_rep = Chime::Deduplicator.run([noisy_dir], mode: Chime::Deduplicator::Mode::Acoustic)
      noisy_rep.duplicate_groups.should eq(1)
      noisy_rep.groups[0].occurrences.map { |occ| File.basename(occ.path) }.sort!.should eq(["sfx_a.wav", "sfx_a_copy.ogg"])
    end
  end
end
