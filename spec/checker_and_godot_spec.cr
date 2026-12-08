require "./spec_helper"

describe "Chime Cooker, Checker, Godot ImportAuditor, and CLI" do
  it "cooks WAV inputs into normalized, trimmed, loop-crossfaded OGG outputs" do
    with_temp_dir do |dir|
      raw_wav = File.join(dir, "engine_loop.wav")
      out_ogg = File.join(dir, "cooked", "engine_loop.ogg")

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
      result.info.format.should eq("ogg")
      result.info.sample_rate.should eq(44100)
      result.info.channels.should eq(1)
      result.metrics.peak_dbfs.should be <= -0.9
      result.metrics.integrated_lufs.should be_close(-16.0, 1.0)
    end
  end

  it "audits audio budgets and Godot 4 .ogg.import / .wav.import sidecars" do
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
        max_ram_bytes: 1_000_000_i64,
        target: "godot4"
      )
      report = Chime::Checker.run([dir], cfg)
      report.passed?.should be_false
      rules = report.issues.map(&.rule)
      rules.should contain("chime.require_mono")
      rules.should contain("chime.max_ram")
      rules.should contain("godot4.loop_disabled")
      rules.should contain("godot4.uncompressed_large_wav")
      rules.should contain("godot4.wav_force_8bit")
    end
  end

  it "runs CLI inspect, cook, and check subcommands" do
    with_temp_dir do |dir|
      raw_wav = File.join(dir, "ping.wav")
      out_ogg = File.join(dir, "ping.ogg")
      buf = Chime::AudioBuffer.sine(frames: 22050, sample_rate: 44100, channels: 1, frequency: 880.0, amplitude: 0.4_f32)
      Chime.write(raw_wav, buf, format: Chime::Format::WAV)

      stdout_io = IO::Memory.new
      stderr_io = IO::Memory.new

      Chime::CLI.run(["cook", raw_wav, "-o", out_ogg, "--format", "ogg", "--target-lufs", "-18", "--json"], stdout_io, stderr_io).should eq(0)
      File.file?(out_ogg).should be_true

      stdout_io.clear
      Chime::CLI.run(["inspect", out_ogg, "--metrics", "--json"], stdout_io, stderr_io).should eq(0)
      insp = JSON.parse(stdout_io.to_s)
      insp["info"]["format"].as_s.should eq("ogg")
      insp["metrics"]["integrated_lufs"].as_f.should be_close(-18.0, 1.0)

      stdout_io.clear
      Chime::CLI.run(["check", out_ogg, "--sample-rate", "44100", "--mono", "--forbid-clipping", "--json"], stdout_io, stderr_io).should eq(0)
    end
  end
end
