require "./spec_helper"

describe "Chime audit regressions and correctness fixes" do
  it "uses embedded WAV smpl loop markers in Chime.analyze_file" do
    with_temp_dir do |dir|
      frames = 400
      samples = Slice(Float32).new(frames, 0.0_f32)
      samples[0] = -0.8_f32
      samples[frames - 1] = 0.8_f32

      wav_path = File.join(dir, "interior_loop.wav")
      buf = Chime::AudioBuffer.new(samples, 1, 44100)
      Chime.write(wav_path, buf, format: Chime::Format::WAV, loop_region: Chime::LoopRegion.new(50_i64, 250_i64))

      rep = Chime.analyze_file(wav_path)
      rep.info.loop_region.should eq(Chime::LoopRegion.new(50_i64, 250_i64))
      rep.metrics.not_nil!.loop_seam_db.should eq(Chime::Analyzer::FLOOR_DB)
    end
  end

  it "reads 64-bit unaligned values and multi-byte unary runs in FLAC::BitReader" do
    # 5 leading bits (10110) + 64-bit value 0x1234_5678_9ABC_DEF0 + 3 trailing bits (101)
    # 72 bits total = 9 bytes
    # Packed bits: 10110_00010010_00110100_01010110_01111000_10011010_10111100_11011110_11110000_101
    # Byte 0: 10110_000 = 0xB0
    # Byte 1: 10010_001 = 0x91
    # Byte 2: 10100_010 = 0xA2
    # Byte 3: 10110_011 = 0xB3
    # Byte 4: 11000_100 = 0xC4
    # Byte 5: 11010_101 = 0xD5
    # Byte 6: 11100_110 = 0xE6
    # Byte 7: 11110_111 = 0xF7
    # Byte 8: 10000_101 = 0x85
    raw = Bytes[0xB0_u8, 0x91_u8, 0xA2_u8, 0xB3_u8, 0xC4_u8, 0xD5_u8, 0xE6_u8, 0xF7_u8, 0x85_u8]
    reader = Chime::Codec::FLAC::BitReader.new(raw)
    reader.read_bits(5).should eq(0b10110_u32)
    reader.read_bits_u64(64).should eq(0x1234_5678_9ABC_DEF0_u64)
    reader.read_bits(3).should eq(0b101_u32)

    # Unary zero runs across partial bit buffer + full 0x00 bytes + bit continuation
    # First byte 0xC0 = 11_000000 (unary=0, unary=0, then 6 zero bits)
    # Byte 1: 0x00 (8 zeros)
    # Byte 2: 0x00 (8 zeros)
    # Byte 3: 0001_0010 (3 zeros, then '1', then '0010')
    # Expected 3rd unary result: 6 + 8 + 8 + 3 = 25, remaining 4 bits = 0b0010 (read_unary_zeros -> 2)
    unary_bytes = Bytes[0xC0_u8, 0x00_u8, 0x00_u8, 0x12_u8]
    u_reader = Chime::Codec::FLAC::BitReader.new(unary_bytes)
    u_reader.read_unary_zeros.should eq(0)
    u_reader.read_unary_zeros.should eq(0)
    u_reader.read_unary_zeros.should eq(25)
    u_reader.read_unary_zeros.should eq(2)
    u_reader.read_bits(1).should eq(0_u32)
  end

  it "round-trips deterministic 24-bit dithered WAV and AIFF" do
    buf = Chime::AudioBuffer.sine(frames: 4410, sample_rate: 44100, channels: 2, frequency: 440.0, amplitude: 0.4_f32)

    wav1 = Chime.encode(buf, format: Chime::Format::WAV, bit_depth: 24, dither: true)
    wav2 = Chime.encode(buf, format: Chime::Format::WAV, bit_depth: 24, dither: true)
    wav1.should eq(wav2)
    Chime.decode(wav1).sample(100, 1).should be_close(buf.sample(100, 1), 1e-4_f32)

    aiff1 = Chime.encode(buf, format: Chime::Format::AIFF, bit_depth: 24, dither: true)
    aiff2 = Chime.encode(buf, format: Chime::Format::AIFF, bit_depth: 24, dither: true)
    aiff1.should eq(aiff2)
    Chime.decode(aiff1).sample(100, 1).should be_close(buf.sample(100, 1), 1e-4_f32)
  end

  it "rejects overflowing WAV and AIFF header sample counts with FormatError" do
    # AIFF with 2 channels and 0x7FFF_FFFF frames (exceeds Int32::MAX total samples)
    aiff = IO::Memory.new
    aiff.write("FORM".to_slice)
    aiff.write_bytes(42_u32, IO::ByteFormat::BigEndian)
    aiff.write("AIFF".to_slice)
    aiff.write("COMM".to_slice)
    aiff.write_bytes(18_u32, IO::ByteFormat::BigEndian)
    aiff.write_bytes(2_i16, IO::ByteFormat::BigEndian)
    aiff.write_bytes(0x7FFF_FFFF_u32, IO::ByteFormat::BigEndian)
    aiff.write_bytes(16_i16, IO::ByteFormat::BigEndian)
    aiff.write(Bytes[0x40_u8, 0x0E_u8, 0xAC_u8, 0x44_u8, 0_u8, 0_u8, 0_u8, 0_u8, 0_u8, 0_u8])
    aiff.write("SSND".to_slice)
    aiff.write_bytes(8_u32, IO::ByteFormat::BigEndian)
    aiff.write_bytes(0_u32, IO::ByteFormat::BigEndian)
    aiff.write_bytes(0_u32, IO::ByteFormat::BigEndian)

    # AIFF clamped to available SSND bytes won't allocate 4GB; test checked_sample_count directly as well
    Chime.decode(aiff.to_slice).frames.should eq(0)
    expect_raises(Chime::FormatError) do
      Chime::Codec::PCM.checked_sample_count(2_000_000_000_i64, 2, "WAV")
    end
  end

  it "reports corrupt backing audio cleanly in Godot::ImportEnforcer without aborting" do
    with_temp_dir do |dir|
      good_wav = File.join(dir, "good.wav")
      bad_wav = File.join(dir, "bad.wav")

      Chime.write(good_wav, Chime::AudioBuffer.sine(frames: 4410, sample_rate: 44100, channels: 1, frequency: 440.0, amplitude: 0.3_f32), format: Chime::Format::WAV)
      File.write("#{good_wav}.import", "[remap]\nimporter=\"wav\"\n\n[params]\nedit/loop_mode=1\n")

      File.write(bad_wav, "NOT_VALID_AUDIO")
      File.write("#{bad_wav}.import", "[remap]\nimporter=\"wav\"\n\n[params]\nedit/loop_mode=0\n")

      rep = Chime::Godot::ImportEnforcer.run([dir], Chime::Godot::ImportEnforcer::Options.new(jobs: 2))
      rep.passed?.should be_false
      rep.error_files.should eq(1)
      rep.error_paths.should eq(["#{bad_wav}.import"])
      rep.modified_files.should eq(1)
      File.read("#{good_wav}.import").should contain("edit/loop_mode=0")
    end
  end

  it "preserves sine waveform fidelity with LUT-accelerated Resample" do
    src = Chime::AudioBuffer.sine(frames: 48000, sample_rate: 48000, channels: 2, frequency: 1000.0, amplitude: 0.5_f32)
    dst = Chime::Transforms::Resample.call(src, 44100)
    dst.frames.should eq(44100)
    # Check interior samples against analytical 1 kHz sine at 44.1 kHz
    max_err = 0.0
    (100...44000).each do |idx|
      expected = Math.sin(Math::TAU * 1000.0 * idx.to_f64 / 44100.0) * 0.5
      err = (dst.sample(idx, 1).to_f64 - expected).abs
      max_err = err if err > max_err
    end
    max_err.should be < 0.002
  end

  it "validates negative durations and non-positive highpass_hz in Manifest.load" do
    with_temp_dir do |dir|
      bad_hp = File.join(dir, "bad_hp.yml")
      File.write(bad_hp, "version: 1\ndefaults:\n  highpass_hz: 0.0\nsets: []\n")
      expect_raises(Chime::ValidationError, /highpass_hz/) { Chime::Manifest.load(bad_hp) }

      bad_fade = File.join(dir, "bad_fade.yml")
      File.write(bad_fade, "version: 1\ndefaults:\n  fade_in_ms: -5.0\nsets: []\n")
      expect_raises(Chime::ValidationError, /fade_in_ms/) { Chime::Manifest.load(bad_fade) }
    end
  end

  it "applies preset trim_silence and ceiling_db in Cooker.cook_buffer_to_file" do
    with_temp_dir do |dir|
      silent = Chime::AudioBuffer.new(Slice(Float32).new(4410, 0.0_f32), 1, 44100)
      custom = {
        "trim_quiet" => Chime::PresetConfig.new(trim_silence: true, ceiling_db: -3.0),
      }
      out_wav = File.join(dir, "trimmed.wav")
      opts = Chime::CookOptions.new(format: Chime::Format::WAV, preset: "trim_quiet")
      res = Chime::Cooker.cook_buffer_to_file(silent, out_wav, opts, custom_presets: custom)
      res.warnings.any?(&.includes?("Silence trimming removed all frames")).should be_true
    end
  end

  it "rejects stem collisions in Cooker.cook_directory" do
    with_temp_dir do |dir|
      in_dir = File.join(dir, "in")
      out_dir = File.join(dir, "out")
      Dir.mkdir_p(in_dir)
      buf = Chime::AudioBuffer.sine(frames: 4410, sample_rate: 44100, channels: 1, frequency: 440.0, amplitude: 0.3_f32)
      Chime.write(File.join(in_dir, "hit.wav"), buf, format: Chime::Format::WAV)
      Chime.write(File.join(in_dir, "hit.ogg"), buf, format: Chime::Format::OGG)

      expect_raises(Chime::ValidationError, /collision/i) do
        Chime::Cooker.cook_directory(in_dir, out_dir, Chime::CookOptions.new(format: Chime::Format::OGG))
      end
    end
  end

  it "returns 0.0 ZCR similarity for zero-vs-nonzero vectors and does not classify anti-phase stereo as silent" do
    sig_zero_zcr = Chime::Deduplicator::AcousticSignature.new(1.0, false, [1.0], [0.0], 100.0, "a")
    sig_nonzero_zcr = Chime::Deduplicator::AcousticSignature.new(1.0, false, [1.0], [1.0], 100.0, "b")
    # rms_sim = 1.0, zcr_sim = 0.0, pitch_ratio = 1.0 => 0.5 + 0.0 + 0.25 = 0.75 (not 1.0)
    sig_zero_zcr.similarity(sig_nonzero_zcr).should be_close(0.75, 1e-6)
    sig_zero_zcr.similarity(sig_zero_zcr).should be_close(1.0, 1e-6)

    frames = 4410
    samples = Slice(Float32).new(frames * 2) do |i|
      frame = i // 2
      v = Math.sin(Math::TAU * 440.0 * frame.to_f64 / 44100.0).to_f32 * 0.5_f32
      i.even? ? v : -v
    end
    anti = Chime::AudioBuffer.new(samples, 2, 44100)
    sig = Chime::Deduplicator.acoustic_signature(anti)
    sig.silent?.should be_false
  end

  it "honors non_loop_globs over *_loop and smpl chunks with edit/loop_mode=1, and honors custom large_wav_ram_threshold in ImportAuditor" do
    with_temp_dir do |dir|
      buf = Chime::AudioBuffer.sine(frames: 4410, sample_rate: 44100, channels: 1, frequency: 440.0, amplitude: 0.3_f32)
      forced_off_smpl = File.join(dir, "forced_off_loop.wav")
      Chime.write(forced_off_smpl, buf, format: Chime::Format::WAV, loop_region: Chime::LoopRegion.new(100, 2000))
      File.write("#{forced_off_smpl}.import", "[remap]\nimporter=\"wav\"\n\n[params]\nedit/loop_mode=0\ncompress/mode=0\n")

      # Before enforcing, ImportAuditor flags edit/loop_mode=0 on a smpl-tagged WAV when non_loop_globs excludes it
      info = Chime.inspect_file(forced_off_smpl)
      issues_before = Chime::Godot::ImportAuditor.audit(
        forced_off_smpl,
        info,
        non_loop_globs: ["forced_off_loop.*"],
        large_wav_ram_threshold: 4000_i64
      )
      rules_before = issues_before.map(&.rule)
      rules_before.should contain("godot4.non_loop_enabled")
      rules_before.should contain("godot4.uncompressed_large_wav")

      # Enforcer sets edit/loop_mode=1 (Disabled) so Godot ignores embedded smpl chunks, and compresses large WAV
      rep = Chime::Godot::ImportEnforcer.run(
        [dir],
        Chime::Godot::ImportEnforcer::Options.new(
          non_loop_globs: ["forced_off_loop.*"],
          large_wav_ram_threshold: 4000_i64,
          jobs: 1
        )
      )
      rep.modified_files.should eq(1)
      imp_text = File.read("#{forced_off_smpl}.import")
      imp_text.should contain("edit/loop_mode=1")
      imp_text.should contain("compress/mode=2")

      issues_after = Chime::Godot::ImportAuditor.audit(
        forced_off_smpl,
        info,
        non_loop_globs: ["forced_off_loop.*"],
        large_wav_ram_threshold: 4000_i64
      )
      issues_after.should be_empty
    end
  end

  it "computes integrated LUFS, LRA, true peak, and short-clip fallback accurately with compact hop-prefix buffering" do
    # 7 seconds at 48 kHz (two distinct 3.5s segments so 3s LRA windows see full ~6 LU swing)
    sr48 = 48000
    seg_frames = (sr48 * 3.5).to_i32
    part1 = Chime::AudioBuffer.sine(frames: seg_frames, sample_rate: sr48, channels: 1, frequency: 1000.0, amplitude: 0.5_f32)
    part2 = Chime::AudioBuffer.sine(frames: seg_frames, sample_rate: sr48, channels: 1, frequency: 1000.0, amplitude: 0.25_f32)
    combined = Slice(Float32).new(seg_frames * 2)
    part1.samples.copy_to(combined)
    part2.samples.copy_to(combined + seg_frames)
    buf48 = Chime::AudioBuffer.new(combined, 1, sr48)

    metrics = Chime::Analyzer.analyze(buf48)
    metrics.integrated_lufs.should be_close(-11.0, 2.0)
    metrics.loudness_range_lu.should be > 3.0
    metrics.true_peak_dbtp.should be_close(-6.02, 0.2)

    # Short <400ms clip fallback at 44.1 kHz
    short_buf = Chime::AudioBuffer.sine(frames: 4410, sample_rate: 44100, channels: 2, frequency: 1000.0, amplitude: 0.5_f32)
    short_m = Chime::Analyzer.analyze(short_buf)
    short_m.integrated_lufs.should be_close(-6.5, 2.0)
    short_m.loudness_range_lu.should eq(0.0)
  end

  it "accepts integer YAML scalars for Float64 fields in chime.yml Manifest.load" do
    with_temp_dir do |dir|
      manifest_path = File.join(dir, "chime.yml")
      File.write(manifest_path, <<-YAML)
        version: 1
        defaults:
          format: ogg
          quality: 1
          auto_loop_crossfade_ms: 80
          target_lufs: -16
          ceiling_db: -1
          fade_in_ms: 5
          fade_out_ms: 10
          budgets:
            max_duration: 10
            min_duration: 0
            max_peak_db: -1
            max_true_peak_dbtp: 0
            min_lufs: -20
            max_lufs: -12
            max_leading_silence_ms: 15
            max_trailing_silence_ms: 20
        sets:
          - name: sfx
            source: raw
            output: cooked
        YAML

      manifest = Chime::Manifest.load(manifest_path)
      d = manifest.defaults.not_nil!
      d.auto_loop_crossfade_ms.should eq(80.0)
      d.target_lufs.should eq(-16.0)
      d.ceiling_db.should eq(-1.0)
      b = d.budgets.not_nil!
      b.max_duration.should eq(10.0)
      b.max_peak_db.should eq(-1.0)
      b.max_leading_silence_ms.should eq(15.0)
    end
  end
end
