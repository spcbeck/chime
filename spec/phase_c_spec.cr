require "./spec_helper"

private def build_synthetic_mp3(
  frame_count : Int32,
  with_id3 : Bool = false,
  with_xing : Bool = false,
  mpeg1 : Bool = true,
  stereo : Bool = true,
) : Bytes
  # MPEG1 Layer III 128kbps 44100Hz = 417 bytes/frame; MPEG2 Layer III 64kbps 22050Hz = 208 bytes/frame
  frame_bytes = mpeg1 ? 417 : 208
  hdr = if mpeg1
          b2 = 0x90_u8 # bitrate idx 9 (128k), sr idx 0 (44100), pad 0
          b3 = stereo ? 0x00_u8 : 0xC0_u8
          Bytes[0xFF_u8, 0xFB_u8, b2, b3]
        else
          b2 = 0x80_u8 # bitrate idx 8 (64k), sr idx 0 (22050), pad 0
          b3 = stereo ? 0x00_u8 : 0xC0_u8
          Bytes[0xFF_u8, 0xF3_u8, b2, b3]
        end

  io = IO::Memory.new
  if with_id3
    # Minimal 20-byte ID3v2.3 tag (10-byte header + 10 zero payload bytes)
    io.write("ID3".to_slice)
    io.write(Bytes[3_u8, 0_u8, 0_u8, 0_u8, 0_u8, 0_u8, 10_u8])
    io.write(Slice(UInt8).new(10, 0_u8))
  end

  frame_count.times do |idx|
    frame = Slice(UInt8).new(frame_bytes, 0_u8)
    hdr.copy_to(frame)
    if with_xing && idx == 0
      side_off = mpeg1 ? (stereo ? 36 : 21) : (stereo ? 21 : 13)
      "Xing".to_slice.copy_to(frame[side_off, 4])
      IO::ByteFormat::BigEndian.encode(1_u32, frame[side_off + 4, 4])
      IO::ByteFormat::BigEndian.encode((frame_count * 2).to_u32, frame[side_off + 8, 4])
    end
    io.write(frame)
  end

  io.to_slice
end

private def build_minimal_flac(sample_rate : Int32 = 44100, channels : Int32 = 1, bps : Int32 = 16, samples : Array(Int32) = [1000, -1000, 500, -500]) : Bytes
  frames_count = samples.size // channels
  io = IO::Memory.new
  io.write("fLaC".to_slice)

  # STREAMINFO block (is_last = 1, type = 0, len = 34)
  io.write_byte(0x80_u8)
  io.write_byte(0_u8)
  io.write_byte(0_u8)
  io.write_byte(34_u8)
  io.write_bytes(frames_count.to_u16, IO::ByteFormat::BigEndian) # min block
  io.write_bytes(frames_count.to_u16, IO::ByteFormat::BigEndian) # max block
  io.write(Bytes[0_u8, 0_u8, 0_u8])                              # min frame size
  io.write(Bytes[0_u8, 0_u8, 0_u8])                              # max frame size
  b10 = ((sample_rate >> 12) & 0xFF).to_u8
  b11 = ((sample_rate >> 4) & 0xFF).to_u8
  b12 = (((sample_rate & 0x0F) << 4) | (((channels - 1) & 0x07) << 1) | (((bps - 1) >> 4) & 0x01)).to_u8
  b13 = ((((bps - 1) & 0x0F) << 4) | ((frames_count >> 32) & 0x0F)).to_u8
  io.write(Bytes[b10, b11, b12, b13])
  io.write_bytes(frames_count.to_u32, IO::ByteFormat::BigEndian)
  io.write(Slice(UInt8).new(16, 0_u8)) # MD5

  # Frame header: sync 0xFFF8 (fixed blocksize)
  io.write_bytes(0xFFF8_u16, IO::ByteFormat::BigEndian)
  io.write_byte(0x60_u8) # bs_code=6 (8-bit block_size-1), sr_code=0 (from STREAMINFO)
  ch_code = ((channels - 1) << 4) | (bps == 16 ? 0x08 : 0x00)
  io.write_byte(ch_code.to_u8)
  io.write_byte(0_u8)                     # frame number = 0 (UTF-8)
  io.write_byte((frames_count - 1).to_u8) # extended block size
  io.write_byte(0_u8)                     # header CRC-8

  # VERBATIM subframe(s) (sf_type=1 => header byte 0x02)
  channels.times do |ch|
    io.write_byte(0x02_u8)
    frames_count.times do |f_idx|
      val = samples[f_idx * channels + ch].to_i16
      io.write_bytes(val, IO::ByteFormat::BigEndian)
    end
  end
  io.write_bytes(0_u16, IO::ByteFormat::BigEndian) # frame CRC-16
  io.to_slice
end

describe "Chime Phase C (AIFF, FLAC, MP3, .mp3.import, chime.yml)" do
  it "round-trips 16/24/32-bit AIFF with MARK/INST loops and decodes AIFC sowt/fl32" do
    buf = Chime::AudioBuffer.sine(frames: 4410, sample_rate: 44100, channels: 2, frequency: 440.0, amplitude: 0.5_f32)
    lr = Chime::LoopRegion.new(200_i64, 4000_i64)

    [16, 24, 32].each do |bits|
      raw = Chime.encode(buf, format: Chime::Format::AIFF, bit_depth: bits, loop_region: lr)
      Chime::Format.detect(raw).should eq(Chime::Format::AIFF)

      info = Chime::Codec.inspect(raw, filename: "tone.aiff")
      info.format.should eq(Chime::Format::AIFF)
      info.channels.should eq(2)
      info.sample_rate.should eq(44100)
      info.bit_depth.should eq(bits)
      info.frames.should eq(4410)
      info.decoded_ram_bytes.should eq(4410_i64 * 2_i64 * (bits // 8).to_i64)
      info.loop_region.not_nil!.start_frame.should eq(200_i64)
      info.loop_region.not_nil!.end_frame.should eq(4000_i64)

      decoded = Chime.decode(raw)
      decoded.sample(100, 0).should be_close(buf.sample(100, 0), 0.001_f32)
    end

    # Synthetic AIFC 'fl32' big-endian float (mono, 2 frames)
    aifc = IO::Memory.new
    aifc.write("FORM".to_slice)
    aifc.write_bytes(66_u32, IO::ByteFormat::BigEndian)
    aifc.write("AIFC".to_slice)
    aifc.write("COMM".to_slice)
    aifc.write_bytes(22_u32, IO::ByteFormat::BigEndian)
    aifc.write_bytes(1_i16, IO::ByteFormat::BigEndian)
    aifc.write_bytes(2_u32, IO::ByteFormat::BigEndian)
    aifc.write_bytes(32_i16, IO::ByteFormat::BigEndian)
    aifc.write(Bytes[0x40_u8, 0x0E_u8, 0xAC_u8, 0x44_u8, 0_u8, 0_u8, 0_u8, 0_u8, 0_u8, 0_u8]) # 44100 Hz
    aifc.write("fl32".to_slice)
    aifc.write("SSND".to_slice)
    aifc.write_bytes(16_u32, IO::ByteFormat::BigEndian)
    aifc.write_bytes(0_u32, IO::ByteFormat::BigEndian)
    aifc.write_bytes(0_u32, IO::ByteFormat::BigEndian)
    aifc.write_bytes(0.25_f32, IO::ByteFormat::BigEndian)
    aifc.write_bytes(-0.5_f32, IO::ByteFormat::BigEndian)

    fl32_buf = Chime.decode(aifc.to_slice)
    fl32_buf.sample(0, 0).should be_close(0.25_f32, 1e-6_f32)
    fl32_buf.sample(1, 0).should be_close(-0.5_f32, 1e-6_f32)

    # Cooking AIFF -> OGG preserves loop markers
    with_temp_dir do |dir|
      in_aiff = File.join(dir, "pad.aiff")
      out_ogg = File.join(dir, "pad.ogg")
      Chime.write(in_aiff, buf, format: Chime::Format::AIFF, loop_region: lr)
      res = Chime::Cooker.cook_file(in_aiff, out_ogg)
      res.info.format.should eq(Chime::Format::OGG)
      res.info.loop_region.not_nil!.start_frame.should eq(200_i64)
    end
  end

  it "inspects and decodes pure-Crystal FLAC frames (and real flac CLI fixtures when available)" do
    raw_flac = build_minimal_flac(sample_rate: 44100, channels: 1, bps: 16, samples: [16384, -16384, 8192, -8192])
    Chime::Format.detect(raw_flac).should eq(Chime::Format::FLAC)

    f_info = Chime::Codec.inspect(raw_flac)
    f_info.format.should eq(Chime::Format::FLAC)
    f_info.sample_rate.should eq(44100)
    f_info.channels.should eq(1)
    f_info.bit_depth.should eq(16)
    f_info.frames.should eq(4_i64)

    f_buf = Chime.decode(raw_flac)
    f_buf.frames.should eq(4)
    f_buf.sample(0, 0).should be_close(0.5_f32, 1e-4_f32)
    f_buf.sample(1, 0).should be_close(-0.5_f32, 1e-4_f32)

    if flac_bin = Process.find_executable("flac")
      with_temp_dir do |dir|
        # Complex stereo + mono waveforms exercising FIXED, LPC, mid-side stereo, and Rice/Rice2 partitions
        stereo_buf = Chime::AudioBuffer.zeros(frames: 8192, sample_rate: 48000, channels: 2)
        stereo_buf.frames.times do |idx|
          left = (0.4 * Math.sin(Math::TAU * 440.0 * idx / 48000.0) + 0.15 * Math.sin(Math::TAU * 1320.0 * idx / 48000.0)).to_f32
          right = (0.3 * Math.cos(Math::TAU * 550.0 * idx / 48000.0) + 0.1 * Math.sin(Math::TAU * 220.0 * idx / 48000.0)).to_f32
          stereo_buf.set_sample(idx, 0, left)
          stereo_buf.set_sample(idx, 1, right)
        end

        [16, 24].each do |bits|
          src_wav = File.join(dir, "src_#{bits}.wav")
          Chime.write(src_wav, stereo_buf, format: Chime::Format::WAV, bit_depth: bits)
          ref_buf = Chime.read(src_wav)

          ["-0", "-5", "-8"].each do |level|
            flac_path = File.join(dir, "out_#{bits}_#{level.lstrip('-')}.flac")
            status = Process.run(
              flac_bin,
              ["--silent", "--force", level, "--tag=LOOPSTART=400", "--tag=LOOPLENGTH=4000", "-o", flac_path, src_wav]
            )
            status.success?.should be_true

            info = Chime.inspect_file(flac_path)
            info.format.should eq(Chime::Format::FLAC)
            info.channels.should eq(2)
            info.sample_rate.should eq(48000)
            info.bit_depth.should eq(bits)
            info.frames.should eq(8192_i64)
            info.loop_region.not_nil!.start_frame.should eq(400_i64)
            info.loop_region.not_nil!.end_frame.should eq(4400_i64)

            dec = Chime.read(flac_path)
            dec.frames.should eq(ref_buf.frames)
            dec.samples.size.times do |idx|
              (dec.samples[idx] - ref_buf.samples[idx]).abs.should be < 1e-5_f32
            end
          end
        end
      end
    end
  end

  it "inspects MP3 headers (CBR + ID3v2 + Xing), audits/enforces .mp3.import, and decodes/transcodes MP3 via mpg123" do
    cbr = build_synthetic_mp3(frame_count: 10, with_id3: false, with_xing: false)
    Chime::Format.detect(cbr).should eq(Chime::Format::MP3)
    cbr_info = Chime::Codec.inspect(cbr, filename: "cbr.mp3")
    cbr_info.format.should eq(Chime::Format::MP3)
    cbr_info.channels.should eq(2)
    cbr_info.sample_rate.should eq(44100)
    cbr_info.frames.should eq(11520_i64)

    vbr = build_synthetic_mp3(frame_count: 5, with_id3: true, with_xing: true, mpeg1: true, stereo: false)
    vbr_info = Chime::Codec.inspect(vbr, filename: "vbr.mp3")
    vbr_info.channels.should eq(1)
    vbr_info.frames.should eq(10_i64 * 1152_i64)

    with_temp_dir do |dir|
      mp3_path = File.join(dir, "music_loop.mp3")
      File.write(mp3_path, cbr)
      File.write("#{mp3_path}.import", <<-IMPORT)
        [remap]
        importer="wav"

        [params]
        loop=false
        IMPORT

      audit_rep = Chime::Checker.run([dir], Chime::Checker::Config.new(target: Chime::Target::Godot4))
      rules = audit_rep.issues.map(&.rule)
      rules.should contain("godot4.audio_importer_mismatch")
      rules.should contain("godot4.loop_disabled")

      enf_rep = Chime::Godot::ImportEnforcer.run([dir])
      enf_rep.modified_files.should eq(1)
      File.read("#{mp3_path}.import").should contain("loop=true")
    end

    {% unless flag?(:without_mpg123) %}
      expect_raises(Chime::FormatError) { Chime.decode("ID3_NOT_AN_MP3_STREAM".to_slice, format: Chime::Format::MP3) }

      if lame_bin = Process.find_executable("lame")
        with_temp_dir do |dir|
          wav_in = File.join(dir, "tone.wav")
          mp3_out = File.join(dir, "tone.mp3")
          ogg_out = File.join(dir, "tone.ogg")
          tone = Chime::AudioBuffer.sine(frames: 22050, sample_rate: 44100, channels: 2, frequency: 440.0, amplitude: 0.4_f32)
          Chime.write(wav_in, tone, format: Chime::Format::WAV)
          Process.run(lame_bin, ["--silent", wav_in, mp3_out]).success?.should be_true
          dec = Chime.read(mp3_out)
          dec.sample_rate.should eq(44100)
          dec.channels.should eq(2)
          Chime::Analyzer.analyze(dec).rms_dbfs.should be_close(-11.0, 2.0)

          cooked = Chime::Cooker.cook_file(
            mp3_out,
            ogg_out,
            Chime::CookOptions.new(format: Chime::Format::OGG, target_lufs: -16.0)
          )
          cooked.info.format.should eq(Chime::Format::OGG)
          cooked.metrics.integrated_lufs.should be_close(-16.0, 1.0)
        end
      end
    {% else %}
      expect_raises(Chime::FormatError, /without_mpg123/) { Chime.decode(cbr, format: Chime::Format::MP3) }
    {% end %}
  end

  it "loads, cooks, and checks standalone chime.yml manifests via API and CLI" do
    with_temp_dir do |dir|
      raw_sfx = File.join(dir, "raw", "sfx")
      FileUtils.mkdir_p(raw_sfx)
      tone = Chime::AudioBuffer.sine(frames: 22050, sample_rate: 44100, channels: 2, frequency: 440.0, amplitude: 0.3_f32)
      Chime.write(File.join(raw_sfx, "step_01.wav"), tone, format: Chime::Format::WAV)
      Chime.write(File.join(raw_sfx, "step_02.wav"), tone, format: Chime::Format::WAV)

      manifest_path = File.join(dir, "chime.yml")
      File.write(manifest_path, <<-YAML)
        version: 1
        target: godot4
        res_root: ./game
        defaults:
          format: ogg
          quality: 0.6
          sample_rate: 44100
          target_lufs: -16.0
          ceiling_db: -1.0
          budgets:
            forbid_clipping: true
        sets:
          - name: footsteps
            source: raw/sfx
            output: game/assets/audio/sfx
            auto_mono: true
            emit_randomizer: true
            budgets:
              require_mono: true
        YAML

      out_io = IO::Memory.new
      err_io = IO::Memory.new
      Chime::CLI.run(["cook", manifest_path, "--json"], out_io, err_io).should eq(0)
      cook_json = JSON.parse(out_io.to_s)
      cook_json["sets_cooked"].as_i.should eq(1)
      cook_json["files_cooked"].as_i.should eq(2)
      cook_json["randomizers_emitted"].as_i.should eq(1)

      tres_path = File.join(dir, "game", "assets", "audio", "sfx", "step.tres")
      File.file?(tres_path).should be_true
      File.read(tres_path).should contain("res://assets/audio/sfx/step_01.ogg")

      out_io.clear
      Chime::CLI.run(["check", manifest_path, "--json"], out_io, err_io).should eq(0)
      JSON.parse(out_io.to_s)["passed"].as_bool.should be_true
    end
  end

  it "sign-extends 33-bit FLAC bitstreams, uses interior loop_region seams, separates randomizer subdirs, honors per-set strict, and expands acoustic buckets" do
    # 1. 33-bit signed bitstream read (-1 in 33-bit two's complement = 0x1_FFFF_FFFF)
    bytes33 = Bytes[0xFF_u8, 0xFF_u8, 0xFF_u8, 0xFF_u8, 0x80_u8]
    reader = Chime::Codec::FLAC::BitReader.new(bytes33)
    reader.read_bits_i64(33).should eq(-1_i64)

    # 2. Interior loop_region seam check (smooth loop region despite harsh file boundaries)
    frames = 200
    samples = Slice(Float32).new(frames, 0.0_f32)
    # File boundaries: sample[0] = -0.8, sample[199] = +0.8 (harsh jump at file ends)
    samples[0] = -0.8_f32
    samples[199] = 0.8_f32
    # Interior loop [50, 150) has a clean continuous 0.0 signal
    buf = Chime::AudioBuffer.new(samples, 1, 44100)
    Chime::Analyzer.compute_loop_seam_db(buf).should be > -10.0
    Chime::Analyzer.compute_loop_seam_db(buf, Chime::LoopRegion.new(50_i64, 150_i64)).should eq(Chime::Analyzer::FLOOR_DB)

    with_temp_dir do |dir|
      # 3. RandomizerEmitter keeps wood/step_* and stone/step_* separate and skips .flac
      wood_dir = File.join(dir, "sfx", "wood")
      stone_dir = File.join(dir, "sfx", "stone")
      FileUtils.mkdir_p(wood_dir)
      FileUtils.mkdir_p(stone_dir)
      tone = Chime::AudioBuffer.sine(frames: 4410, sample_rate: 44100, channels: 1, frequency: 330.0, amplitude: 0.3_f32)
      Chime.write(File.join(wood_dir, "step_01.ogg"), tone, format: Chime::Format::OGG)
      Chime.write(File.join(wood_dir, "step_02.ogg"), tone, format: Chime::Format::OGG)
      Chime.write(File.join(stone_dir, "step_01.ogg"), tone, format: Chime::Format::OGG)
      Chime.write(File.join(stone_dir, "step_02.ogg"), tone, format: Chime::Format::OGG)
      File.write(File.join(stone_dir, "skip_01.flac"), "stub")
      File.write(File.join(stone_dir, "skip_02.flac"), "stub")

      emitted = Chime::Godot::RandomizerEmitter.emit_for_directory(File.join(dir, "sfx"), dir)
      emitted.map(&.sub(dir + "/", "")).should eq(["sfx/stone/step.tres", "sfx/wood/step.tres"])

      # 4. Manifest#check honors per-set budgets.strict overrides
      strict_wav = File.join(dir, "warn_set", "bad_loop.ogg")
      FileUtils.mkdir_p(File.dirname(strict_wav))
      Chime.write(strict_wav, tone, format: Chime::Format::OGG)
      File.write("#{strict_wav}.import", "[remap]\nimporter=\"oggvorbisstr\"\n\n[params]\nloop=false\n")
      m_path = File.join(dir, "chime_strict.yml")
      File.write(m_path, <<-YAML)
        version: 1
        target: godot4
        res_root: .
        sets:
          - name: warn_set
            source: warn_set
            output: warn_set
            budgets:
              strict: true
        YAML
      m = Chime::Manifest.load(m_path)
      m.check(m_path).passed?.should be_false

      # 5. Deduplicator acoustic bucket range for >10s files within 2% duration tolerance
      long_a = Chime::AudioBuffer.sine(frames: 8000 * 18, sample_rate: 8000, channels: 1, frequency: 220.0, amplitude: 0.3_f32)
      long_b = Chime::AudioBuffer.sine(frames: (8000 * 18.25).to_i, sample_rate: 8000, channels: 1, frequency: 220.0, amplitude: 0.3_f32)
      dedup_dir = File.join(dir, "dedup")
      FileUtils.mkdir_p(dedup_dir)
      Chime.write(File.join(dedup_dir, "a.wav"), long_a, format: Chime::Format::WAV)
      Chime.write(File.join(dedup_dir, "b.wav"), long_b, format: Chime::Format::WAV)
      drep = Chime::Deduplicator.run([dedup_dir], mode: Chime::Deduplicator::Mode::Acoustic, similarity_threshold: 0.95, min_bytes: 0)
      drep.duplicate_groups.should eq(1)
    end
  end
end
