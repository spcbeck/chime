require "./spec_helper"

describe "Chime MP3 encoding, gapless inspection, Cooker, Checker, and CLI" do
  it "validates MP3 encoding parameters and Format#writable? / #lossy?" do
    Chime::Format::MP3.writable?.should be_true
    Chime::Format::MP3.lossy?.should be_true
    Chime::Format::OGG.lossy?.should be_true
    Chime::Format::WAV.lossy?.should be_false
    Chime::Format::FLAC.writable?.should be_false

    buf = Chime::AudioBuffer.sine(frames: 4410, sample_rate: 44100, channels: 1, frequency: 440.0, amplitude: 0.4_f32)
    expect_raises(Chime::ValidationError) { Chime.encode(buf, format: Chime::Format::MP3, quality: -0.2_f32) }
    expect_raises(Chime::ValidationError) { Chime.encode(buf, format: Chime::Format::MP3, quality: 1.2_f32) }
    expect_raises(Chime::ValidationError) { Chime.encode(buf, format: Chime::Format::MP3, bitrate: 4) }
    expect_raises(Chime::ValidationError) { Chime.encode(buf, format: Chime::Format::MP3, bitrate: 400) }

    ch3 = Chime::AudioBuffer.zeros(frames: 100, sample_rate: 44100, channels: 3)
    expect_raises(Chime::ValidationError) { Chime.encode(ch3, format: Chime::Format::MP3) }
  end

  it "round-trips VBR and CBR MP3 across sample rates and channels with gapless frame counts" do
    next unless Chime::Codec::MP3.encode_supported?

    # 1. Determinism, VBR quality, and sample-rate preservation even at low quality (0.2)
    [{44100, 1}, {48000, 2}, {22050, 1}].each do |(sample_rate, ch)|
      frames = sample_rate
      buf = Chime::AudioBuffer.sine(frames: frames, sample_rate: sample_rate, channels: ch, frequency: 440.0, amplitude: 0.4_f32)

      vbr1 = Chime.encode(buf, format: Chime::Format::MP3, quality: 0.2_f32)
      vbr2 = Chime.encode(buf, format: Chime::Format::MP3, quality: 0.2_f32)
      vbr1.should eq(vbr2)
      Chime::Format.detect(vbr1).should eq(Chime::Format::MP3)

      info = Chime::Codec.inspect(vbr1, filename: "tone.mp3")
      info.format.should eq(Chime::Format::MP3)
      info.sample_rate.should eq(sample_rate)
      info.channels.should eq(ch)
      info.frames.should eq(frames.to_i64)
      info.duration_sec.should be_close(1.0, 0.01)
      info.decoded_ram_bytes.should eq(frames.to_i64 * ch.to_i64 * 2_i64)

      {% unless flag?(:without_mpg123) %}
        dec = Chime.decode(vbr1, format: Chime::Format::MP3)
        dec.sample_rate.should eq(sample_rate)
        dec.channels.should eq(ch)
        dec.frames.should eq(frames)
      {% end %}
    end

    # 2. CBR bitrate mode
    stereo = Chime::AudioBuffer.sine(frames: 44100, sample_rate: 44100, channels: 2, frequency: 440.0, amplitude: 0.4_f32)
    cbr = Chime.encode(stereo, format: Chime::Format::MP3, bitrate: 192)
    cbr_info = Chime::Codec.inspect(cbr, filename: "cbr.mp3")
    cbr_info.sample_rate.should eq(44100)
    cbr_info.channels.should eq(2)
    cbr_info.frames.should eq(44100_i64)
    cbr_info.bitrate_bps.not_nil!.should be_close(192_000, 15_000)

    # 3. 0-frame and short-frame (10 frames) edge cases
    empty = Chime::AudioBuffer.zeros(frames: 0, sample_rate: 44100, channels: 1)
    empty_mp3 = Chime.encode(empty, format: Chime::Format::MP3)
    empty_info = Chime::Codec.inspect(empty_mp3)
    empty_info.frames.should eq(0_i64)
    empty_info.duration_sec.should eq(0.0)

    tiny = Chime::AudioBuffer.sine(frames: 10, sample_rate: 44100, channels: 1, frequency: 440.0, amplitude: 0.4_f32)
    tiny_mp3 = Chime.encode(tiny, format: Chime::Format::MP3)
    Chime::Codec.inspect(tiny_mp3).frames.should eq(10_i64)
    {% unless flag?(:without_mpg123) %}
      Chime.decode(empty_mp3, format: Chime::Format::MP3).frames.should eq(0)
      Chime.decode(tiny_mp3, format: Chime::Format::MP3).frames.should eq(10)
    {% end %}
  end

  it "cooks WAV and MP3 into normalized mono MP3 (-16 LUFS, -1 dBTP) and passes Checker" do
    next unless Chime::Codec::MP3.encode_supported?

    with_temp_dir do |dir|
      sr = 44100
      raw_wav = File.join(dir, "voice_raw.wav")
      out_mp3 = File.join(dir, "cooked", "voice.mp3")
      remaster_mp3 = File.join(dir, "cooked", "voice_remastered.mp3")

      # 1.5s stereo dual-mono voice-like signal with 200ms leading & 300ms trailing silence
      buf = Chime::AudioBuffer.zeros(frames: (1.5 * sr).to_i32, sample_rate: sr, channels: 2)
      ((0.2 * sr).to_i32...(1.2 * sr).to_i32).each do |frame|
        t = frame.to_f64 / sr.to_f64
        v = (0.12 * Math.sin(Math::TAU * 220.0 * t) + 0.08 * Math.sin(Math::TAU * 660.0 * t)).to_f32
        buf.set_sample(frame, 0, v)
        buf.set_sample(frame, 1, v)
      end
      Chime.write(raw_wav, buf, format: Chime::Format::WAV, bit_depth: 16)

      opts = Chime::CookOptions.new(
        format: Chime::Format::MP3,
        quality: 0.6_f32,
        sample_rate: 44100,
        channels: 1,
        trim_silence: true,
        trim_pad_ms: 10.0,
        trim_fade_ms: 5.0,
        target_lufs: -16.0,
        ceiling_db: -1.0,
        verify_encoded: true
      )

      res = Chime::Cooker.cook_file(raw_wav, out_mp3, opts)
      File.file?(out_mp3).should be_true
      res.info.format.should eq(Chime::Format::MP3)
      res.info.channels.should eq(1)
      res.info.sample_rate.should eq(44100)
      res.metrics.integrated_lufs.should be_close(-16.0, 1.0)
      res.metrics.peak_dbfs.should be <= -0.9
      res.metrics.true_peak_dbtp.should be <= -0.9
      res.metrics.clipping_samples.should eq(0)

      {% unless flag?(:without_mpg123) %}
        res.warnings.should be_empty

        chk = Chime::Checker.run(
          [out_mp3],
          Chime::Checker::Config.new(
            expected_sample_rate: 44100,
            require_mono: true,
            max_peak_db: -0.9,
            max_true_peak_dbtp: -0.9,
            min_lufs: -17.0,
            max_lufs: -15.0,
            forbid_clipping: true,
            max_leading_silence_ms: 15.0,
            max_trailing_silence_ms: 15.0
          )
        )
        chk.passed?.should be_true

        # Re-master MP3 -> MP3
        res2 = Chime::Cooker.cook_file(out_mp3, remaster_mp3, opts)
        res2.info.format.should eq(Chime::Format::MP3)
        res2.info.channels.should eq(1)
        res2.metrics.integrated_lufs.should be_close(-16.0, 1.0)

        chk2 = Chime::Checker.run(
          [remaster_mp3],
          Chime::Checker::Config.new(
            expected_sample_rate: 44100,
            require_mono: true,
            max_true_peak_dbtp: -0.9,
            min_lufs: -17.0,
            max_lufs: -15.0,
            forbid_clipping: true,
            max_leading_silence_ms: 15.0,
            max_trailing_silence_ms: 15.0
          )
        )
        chk2.passed?.should be_true
      {% else %}
        res.warnings.any?(&.includes?("-Dwithout_mpg123")).should be_true
      {% end %}
    end
  end

  it "applies MP3 post-encode auto-headroom so hot transient audio passes true-peak checks" do
    next unless Chime::Codec::MP3.encode_supported?

    {% unless flag?(:without_mpg123) %}
      with_temp_dir do |dir|
        raw_wav = File.join(dir, "hot_isp.wav")
        out_mp3 = File.join(dir, "hot_isp.mp3")

        buf = Chime::AudioBuffer.zeros(frames: 24000, sample_rate: 48000, channels: 1)
        buf.frames.times do |idx|
          env = idx < 12000 ? 0.9 : 0.25
          buf.set_sample(idx, 0, (env * Math.sin(Math::PI * 0.5 * idx.to_f64 + Math::PI * 0.25)).to_f32)
        end
        Chime.write(raw_wav, buf, format: Chime::Format::WAV, bit_depth: 16)

        res = Chime::Cooker.cook_file(
          raw_wav,
          out_mp3,
          Chime::CookOptions.new(format: Chime::Format::MP3, quality: 0.4_f32, target_lufs: -12.0, ceiling_db: -1.0)
        )
        res.metrics.true_peak_dbtp.should be <= -0.9
        res.metrics.clipping_samples.should eq(0)

        chk = Chime::Checker.run(
          [out_mp3],
          Chime::Checker::Config.new(max_peak_db: -0.9, max_true_peak_dbtp: -0.9, forbid_clipping: true)
        )
        chk.passed?.should be_true
      end
    {% end %}
  end

  it "accounts for non-gapless MP3 frame padding in Checker without hiding real silence" do
    {% unless flag?(:without_mpg123) %}
      if lame_bin = Process.find_executable("lame")
        with_temp_dir do |dir|
          sr = 44100
          trimmed_wav = File.join(dir, "trimmed.wav")
          trimmed_mp3 = File.join(dir, "trimmed_notag.mp3")
          sil_wav = File.join(dir, "untrimmed.wav")
          sil_mp3 = File.join(dir, "untrimmed_notag.mp3")

          # 1. Clean trimmed buffer (10ms pad -> ~10ms silence) encoded WITHOUT Xing/LAME tag (-t)
          clean = Chime::AudioBuffer.zeros(frames: sr, sample_rate: sr, channels: 1)
          (441...(sr - 441)).each do |idx|
            clean.set_sample(idx, 0, (Math.sin(Math::TAU * 440.0 * idx / sr) * 0.3).to_f32)
          end
          Chime.write(trimmed_wav, clean, format: Chime::Format::WAV)
          Process.run(lame_bin, ["--silent", "-t", "-b", "192", trimmed_wav, trimmed_mp3]).success?.should be_true

          # 2. Untrimmed buffer (200ms leading + 200ms trailing silence) encoded WITHOUT Xing/LAME tag (-t)
          padded = Chime::AudioBuffer.zeros(frames: sr, sample_rate: sr, channels: 1)
          ((0.2 * sr).to_i32...(0.8 * sr).to_i32).each do |idx|
            padded.set_sample(idx, 0, (Math.sin(Math::TAU * 440.0 * idx / sr) * 0.3).to_f32)
          end
          Chime.write(sil_wav, padded, format: Chime::Format::WAV)
          Process.run(lame_bin, ["--silent", "-t", "-b", "192", sil_wav, sil_mp3]).success?.should be_true

          cfg = Chime::Checker::Config.new(max_leading_silence_ms: 15.0, max_trailing_silence_ms: 15.0)
          Chime::Checker.run([trimmed_mp3], cfg).passed?.should be_true

          bad = Chime::Checker.run([sil_mp3], cfg)
          bad.passed?.should be_false
          rules = bad.issues.map(&.rule)
          rules.should contain("chime.max_leading_silence_ms")
          rules.should contain("chime.max_trailing_silence_ms")
        end
      end
    {% end %}
  end

  it "supports MP3 in CLI cook/inspect/check, Deduplicator, and chime.yml manifests" do
    next unless Chime::Codec::MP3.encode_supported?

    with_temp_dir do |dir|
      raw_dir = File.join(dir, "raw")
      cooked_dir = File.join(dir, "cooked")
      FileUtils.mkdir_p(raw_dir)
      raw_wav = File.join(raw_dir, "bgm.wav")
      out_mp3 = File.join(cooked_dir, "bgm.mp3")

      # Shaped 440Hz tone so acoustic deduplication matches WAV + cooked MP3
      frames = 22050
      tone = Chime::AudioBuffer.zeros(frames: frames, sample_rate: 44100, channels: 2)
      frames.times do |idx|
        env = Math.exp(-3.0 * idx.to_f64 / frames.to_f64)
        val = (Math.sin(Math::TAU * 440.0 * idx / 44100.0) * 0.4 * env).to_f32
        tone.set_sample(idx, 0, val)
        tone.set_sample(idx, 1, val)
      end
      Chime.write(raw_wav, tone, format: Chime::Format::WAV)

      out_io = IO::Memory.new
      err_io = IO::Memory.new

      Chime::CLI.run(
        ["cook", raw_wav, "-o", out_mp3, "--format", "mp3", "--mono", "--bitrate", "192", "--target-lufs", "-16", "--ceiling", "-1.0", "--json"],
        out_io,
        err_io
      ).should eq(0)
      File.file?(out_mp3).should be_true
      cook_json = JSON.parse(out_io.to_s)
      cook_json["info"]["format"].as_s.should eq("mp3")
      cook_json["info"]["channels"].as_i.should eq(1)

      {% unless flag?(:without_mpg123) %}
        out_io.clear
        Chime::CLI.run(["inspect", out_mp3, "--metrics", "--json"], out_io, err_io).should eq(0)
        insp = JSON.parse(out_io.to_s)
        insp["info"]["format"].as_s.should eq("mp3")
        insp["metrics"]["integrated_lufs"].as_f.should be_close(-16.0, 1.0)
        insp["metrics"]["true_peak_dbtp"].as_f.should be <= -0.9

        out_io.clear
        Chime::CLI.run(
          ["check", out_mp3, "--sample-rate", "44100", "--mono", "--max-true-peak", "-0.9", "--forbid-clipping", "--json"],
          out_io,
          err_io
        ).should eq(0)

        # Deduplicator detects WAV and cooked MP3 as acoustic duplicates
        dup_dir = File.join(dir, "dup_check")
        FileUtils.mkdir_p(dup_dir)
        FileUtils.cp(raw_wav, File.join(dup_dir, "bgm.wav"))
        FileUtils.cp(out_mp3, File.join(dup_dir, "bgm.mp3"))
        drep = Chime::Deduplicator.run([dup_dir], mode: Chime::Deduplicator::Mode::Acoustic, min_bytes: 0)
        drep.duplicate_groups.should eq(1)
        drep.groups[0].occurrences.map(&.format).sort_by(&.label).should eq([Chime::Format::MP3, Chime::Format::WAV])
      {% end %}

      # Manifest chime.yml with format: mp3 and bitrate: 192
      manifest_dir = File.join(dir, "web_game")
      manifest_raw = File.join(manifest_dir, "raw")
      FileUtils.mkdir_p(manifest_raw)
      FileUtils.cp(raw_wav, File.join(manifest_raw, "bgm.wav"))
      manifest_path = File.join(manifest_dir, "chime.yml")
      File.write(manifest_path, <<-YAML)
        version: 1
        defaults:
          format: mp3
          bitrate: 192
          sample_rate: 44100
          target_lufs: -16.0
          ceiling_db: -1.0
          budgets:
            forbid_clipping: true
        sets:
          - name: music
            source: raw
            output: cooked
            mono: true
            budgets:
              require_mono: true
        YAML

      out_io.clear
      Chime::CLI.run(["cook", manifest_path, "--json"], out_io, err_io).should eq(0)
      m_cook = JSON.parse(out_io.to_s)
      m_cook["files_cooked"].as_i.should eq(1)
      File.file?(File.join(manifest_dir, "cooked", "bgm.mp3")).should be_true

      out_io.clear
      Chime::CLI.run(["check", manifest_path, "--json"], out_io, err_io).should eq(0)
      JSON.parse(out_io.to_s)["passed"].as_bool.should be_true
    end
  end

  {% unless flag?(:without_mpg123) %}
    it "decodes MP3 streams safely across parallel workers" do
      buf = Chime::AudioBuffer.sine(frames: 44100, sample_rate: 44100, channels: 2, frequency: 440.0, amplitude: 0.3_f32)
      mp3_bytes = Chime.encode(buf, format: Chime::Format::MP3, bitrate: 192)
      items = Array(Bytes).new(24, mp3_bytes)
      decoded = Chime::Parallel.map(items, jobs: 8) do |bytes|
        Chime::Codec::MP3.decode(bytes).frames
      end
      decoded.size.should eq(24)
      decoded.each { |frames| frames.should be_close(44100, 2500) }
    end
  {% end %}

  it "defaults MP3 algorithm quality to 3 and supports --mp3-quality in encode, CLI, and chime.yml" do
    Chime::Codec::MP3::DEFAULT_LAME_QUALITY.should eq(3)
    Chime::CookOptions.new.mp3_quality.should eq(3)

    buf = Chime::AudioBuffer.sine(frames: 22050, sample_rate: 44100, channels: 1, frequency: 440.0, amplitude: 0.3_f32)
    expect_raises(Chime::ValidationError, /MP3 algorithm quality/) do
      Chime.encode(buf, format: Chime::Format::MP3, bitrate: 128, mp3_quality: -1)
    end
    expect_raises(Chime::ValidationError, /MP3 algorithm quality/) do
      Chime.encode(buf, format: Chime::Format::MP3, bitrate: 128, mp3_quality: 10)
    end

    mp3_q2 = Chime.encode(buf, format: Chime::Format::MP3, bitrate: 192, mp3_quality: 2)
    Chime::Codec.inspect(mp3_q2, filename: "q2.mp3").format.should eq(Chime::Format::MP3)

    with_temp_dir do |dir|
      raw_wav = File.join(dir, "tone.wav")
      out_mp3 = File.join(dir, "tone_q2.mp3")
      Chime.write(raw_wav, buf, format: Chime::Format::WAV)

      out_io = IO::Memory.new
      err_io = IO::Memory.new
      Chime::CLI.run(
        ["cook", raw_wav, "-o", out_mp3, "--format", "mp3", "--bitrate", "192", "--mp3-quality", "2", "--no-verify"],
        out_io,
        err_io
      ).should eq(0)
      File.file?(out_mp3).should be_true

      raw_dir = File.join(dir, "raw")
      cooked_dir = File.join(dir, "cooked")
      FileUtils.mkdir_p(raw_dir)
      FileUtils.cp(raw_wav, File.join(raw_dir, "tone.wav"))
      manifest_path = File.join(dir, "chime.yml")
      File.write(manifest_path, <<-YAML)
        version: 1
        defaults:
          format: mp3
          bitrate: 192
          mp3_quality: 2
          verify_encoded: false
        sets:
          - name: sfx
            source: raw
            output: cooked
        YAML

      rep = Chime::Manifest.load(manifest_path).cook(manifest_path)
      rep.files_cooked.should eq(1)
      File.file?(File.join(cooked_dir, "tone.mp3")).should be_true
    end
  end
end
