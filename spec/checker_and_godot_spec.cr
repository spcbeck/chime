require "./spec_helper"

describe "Chime Cooker, Checker, Godot ImportAuditor, and CLI" do
  it "cooks WAV inputs into deterministic normalized OGG outputs with post-encode verification" do
    with_temp_dir do |dir|
      raw_wav = File.join(dir, "engine_loop.wav")
      out_ogg = File.join(dir, "cooked", "engine_loop.ogg")
      out_ogg_copy = File.join(dir, "cooked", "engine_loop_copy.ogg")

      buf = Chime::AudioBuffer.zeros(frames: 48000, sample_rate: 48000, channels: 2)
      omega = Math::TAU * 110.0 / 48000.0
      (4800...43200).each do |frame|
        val = (Math.sin(omega * frame) * 0.1).to_f32
        buf.set_sample(frame, 0, val)
        buf.set_sample(frame, 1, val)
      end
      Chime.write(raw_wav, buf, format: Chime::Format::WAV, bit_depth: 16)

      opts = Chime::CookOptions.new(
        format: Chime::Format::OGG,
        quality: 0.6_f32,
        sample_rate: 44100,
        channels: 1,
        trim_silence: true,
        auto_loop_crossfade_ms: 50.0,
        target_lufs: -16.0,
        ceiling_db: -1.0
      )
      result = Chime::Cooker.cook_file(raw_wav, out_ogg, opts)
      File.file?(out_ogg).should be_true
      result.info.format.should eq(Chime::Format::OGG)
      result.info.sample_rate.should eq(44100)
      result.info.channels.should eq(1)
      result.metrics.peak_dbfs.should be <= -0.9
      result.metrics.integrated_lufs.should be_close(-16.0, 1.0)

      reanalyzed = Chime.analyze_file(out_ogg)
      result.metrics.peak_dbfs.should be_close(reanalyzed.metrics.not_nil!.peak_dbfs, 1e-6)
      result.metrics.true_peak_dbtp.should be_close(reanalyzed.metrics.not_nil!.true_peak_dbtp, 1e-6)

      # Deterministic encoding produces byte-for-byte identical OGG files
      Chime::Cooker.cook_file(raw_wav, out_ogg_copy, opts)
      File.read(out_ogg_copy).should eq(File.read(out_ogg))
    end
  end

  it "applies OGG post-encode auto-headroom so hot transient audio passes true-peak checks" do
    with_temp_dir do |dir|
      raw_wav = File.join(dir, "hot_isp.wav")
      out_ogg = File.join(dir, "hot_isp.ogg")

      buf = Chime::AudioBuffer.zeros(frames: 24000, sample_rate: 48000, channels: 1)
      buf.frames.times do |idx|
        env = idx < 12000 ? 0.9 : 0.25
        buf.set_sample(idx, 0, (env * Math.sin(Math::PI * 0.5 * idx.to_f64 + Math::PI * 0.25)).to_f32)
      end
      Chime.write(raw_wav, buf, format: Chime::Format::WAV, bit_depth: 16)

      res = Chime::Cooker.cook_file(
        raw_wav,
        out_ogg,
        Chime::CookOptions.new(format: Chime::Format::OGG, quality: 0.4_f32, target_lufs: -12.0, ceiling_db: -1.0)
      )
      res.metrics.true_peak_dbtp.should be <= -0.9
      res.metrics.clipping_samples.should eq(0)

      chk = Chime::Checker.run(
        [out_ogg],
        Chime::Checker::Config.new(max_peak_db: -0.9, max_true_peak_dbtp: -0.9, forbid_clipping: true)
      )
      chk.passed?.should be_true
    end
  end

  it "batch-cooks directories in parallel preserving relative subdirectories" do
    with_temp_dir do |dir|
      src_dir = File.join(dir, "raw")
      out_dir = File.join(dir, "cooked")
      FileUtils.mkdir_p(File.join(src_dir, "sfx"))
      FileUtils.mkdir_p(File.join(src_dir, "music"))

      tone = Chime::AudioBuffer.sine(frames: 22050, sample_rate: 44100, channels: 1, frequency: 440.0, amplitude: 0.3_f32)
      Chime.write(File.join(src_dir, "sfx", "hit.wav"), tone, format: Chime::Format::WAV)
      Chime.write(File.join(src_dir, "music", "theme.wav"), tone, format: Chime::Format::WAV)

      opts = Chime::CookOptions.new(format: Chime::Format::OGG, target_lufs: -18.0)
      results = Chime::Cooker.cook_directory(src_dir, out_dir, opts, jobs: 2)
      results.size.should eq(2)
      File.file?(File.join(out_dir, "sfx", "hit.ogg")).should be_true
      File.file?(File.join(out_dir, "music", "theme.ogg")).should be_true
    end
  end

  it "audits audio budgets, true peak limits, and Godot 4 .ogg.import / .wav.import sidecars" do
    with_temp_dir do |dir|
      # 1. Looping OGG with loop=false in .import and clipping sample
      loop_ogg = File.join(dir, "amb_engine_loop.ogg")
      hot = Chime::AudioBuffer.sine(frames: 22050, sample_rate: 44100, channels: 2, frequency: 440.0, amplitude: 1.0_f32)
      Chime.write(loop_ogg, hot, format: Chime::Format::OGG)
      File.write("#{loop_ogg}.import", <<-IMPORT)
        [remap]
        importer="oggvorbisstr"

        [params]
        loop=false
        IMPORT

      # 2. Large uncompressed WAV with force/8_bit=true
      large_wav = File.join(dir, "music_long.wav")
      long_buf = Chime::AudioBuffer.sine(frames: 300_000, sample_rate: 44100, channels: 2, frequency: 220.0, amplitude: 0.3_f32)
      Chime.write(large_wav, long_buf, format: Chime::Format::WAV, bit_depth: 16)
      File.write("#{large_wav}.import", <<-IMPORT)
        [remap]
        importer="wav"

        [params]
        compress/mode=0
        force/8_bit=true
        IMPORT

      cfg = Chime::Checker::Config.new(
        require_mono: true,
        forbid_clipping: true,
        max_true_peak_dbtp: -1.0,
        max_ram_bytes: 1_000_000_i64,
        target: Chime::Target::Godot4,
        jobs: 2
      )
      report = Chime::Checker.run([dir], cfg)
      report.passed?.should be_false
      rules = report.issues.map(&.rule)
      rules.should contain("chime.require_mono")
      rules.should contain("chime.max_ram")
      rules.should contain("chime.max_true_peak_dbtp")
      rules.should contain("godot4.loop_disabled")
      rules.should contain("godot4.uncompressed_large_wav")
      rules.should contain("godot4.wav_force_8bit")

      json = report.to_json
      parsed = Chime::Checker::Report.from_json(json)
      parsed.issues.first.severity.should be_a(Chime::Severity)
    end
  end

  it "runs CLI inspect (file & dir), cook, and check with proper exit codes" do
    with_temp_dir do |dir|
      raw_dir = File.join(dir, "raw")
      cooked_dir = File.join(dir, "cooked")
      FileUtils.mkdir_p(raw_dir)
      raw_wav = File.join(raw_dir, "ping.wav")
      out_ogg = File.join(cooked_dir, "ping.ogg")
      buf = Chime::AudioBuffer.sine(frames: 22050, sample_rate: 44100, channels: 1, frequency: 880.0, amplitude: 0.4_f32)
      Chime.write(raw_wav, buf, format: Chime::Format::WAV)

      stdout_io = IO::Memory.new
      stderr_io = IO::Memory.new

      Chime::CLI.run(["cook", raw_dir, "-o", cooked_dir, "--format", "ogg", "--target-lufs", "-18", "--jobs", "2", "--json"], stdout_io, stderr_io).should eq(0)
      File.file?(out_ogg).should be_true

      stdout_io.clear
      Chime::CLI.run(["inspect", cooked_dir, "--metrics", "--jobs", "2", "--json"], stdout_io, stderr_io).should eq(0)
      insp = JSON.parse(stdout_io.to_s)
      insp["info"]["format"].as_s.should eq("ogg")
      insp["metrics"]["integrated_lufs"].as_f.should be_close(-18.0, 1.0)
      insp["metrics"]["true_peak_dbtp"].as_f.should be < -1.0

      stdout_io.clear
      Chime::CLI.run(["check", cooked_dir, "--sample-rate", "44100", "--mono", "--max-true-peak", "-0.5", "--forbid-clipping", "--json"], stdout_io, stderr_io).should eq(0)

      stdout_io.clear
      Chime::CLI.run(["check", cooked_dir, "--sample-rate", "48000", "--json"], stdout_io, stderr_io).should eq(2)

      Chime::CLI.run(["unknown_cmd"], stdout_io, stderr_io).should eq(1)
    end
  end
end
