require "./spec_helper"

describe "Chime codecs (WAV & OGG Vorbis)" do
  it "matches libogg/libvorbis ABI struct sizes" do
    sizeof(Chime::Codec::LibVorbis::OggPage).should eq(32)
    sizeof(Chime::Codec::LibVorbis::OggPacket).should eq(48)
    sizeof(Chime::Codec::LibVorbis::OggSyncState).should eq(32)
    sizeof(Chime::Codec::LibVorbis::OggStreamState).should eq(408)
    sizeof(Chime::Codec::LibVorbis::OggpackBuffer).should eq(40)
    sizeof(Chime::Codec::LibVorbis::VorbisInfo).should eq(56)
    sizeof(Chime::Codec::LibVorbis::VorbisComment).should eq(32)
    sizeof(Chime::Codec::LibVorbis::VorbisDspState).should eq(144)
    sizeof(Chime::Codec::LibVorbis::VorbisBlock).should eq(192)
    sizeof(Chime::Codec::LibVorbis::OvCallbacks).should eq(32)
    sizeof(Chime::Codec::LibVorbis::OggVorbisFile).should eq(944)
  end

  it "round-trips 16-bit, 24-bit, and 32-bit float WAV with accurate RAM size and fact chunk" do
    buf = Chime::AudioBuffer.sine(frames: 4410, sample_rate: 44100, channels: 2, frequency: 440.0, amplitude: 0.5_f32)

    [16, 24, 32].each do |bits|
      raw = Chime.encode(buf, format: Chime::Format::WAV, bit_depth: bits)
      Chime::Format.detect(raw).should eq(Chime::Format::WAV)

      if bits == 32
        String.new(raw).includes?("fact").should be_true
      end

      info = Chime::Codec.inspect(raw)
      info.format.should eq(Chime::Format::WAV)
      info.channels.should eq(2)
      info.sample_rate.should eq(44100)
      info.bit_depth.should eq(bits)
      info.frames.should eq(4410)
      info.duration_sec.should be_close(0.1, 0.001)
      info.decoded_ram_bytes.should eq(4410_i64 * 2_i64 * (bits // 8).to_i64)

      decoded = Chime.decode(raw)
      decoded.channels.should eq(2)
      decoded.sample_rate.should eq(44100)
      decoded.frames.should eq(4410)
      decoded.sample(100, 0).should be_close(buf.sample(100, 0), 0.001_f32)
    end
  end

  it "decodes 8-bit PCM and 64-bit IEEE float WAV" do
    # Build minimal 8-bit PCM WAV (mono, 4 frames)
    io8 = IO::Memory.new
    io8.write("RIFF".to_slice)
    io8.write_bytes(40_u32, IO::ByteFormat::LittleEndian)
    io8.write("WAVEfmt ".to_slice)
    io8.write_bytes(16_u32, IO::ByteFormat::LittleEndian)
    io8.write_bytes(1_u16, IO::ByteFormat::LittleEndian)
    io8.write_bytes(1_u16, IO::ByteFormat::LittleEndian)
    io8.write_bytes(8000_u32, IO::ByteFormat::LittleEndian)
    io8.write_bytes(8000_u32, IO::ByteFormat::LittleEndian)
    io8.write_bytes(1_u16, IO::ByteFormat::LittleEndian)
    io8.write_bytes(8_u16, IO::ByteFormat::LittleEndian)
    io8.write("data".to_slice)
    io8.write_bytes(4_u32, IO::ByteFormat::LittleEndian)
    io8.write(Bytes[128_u8, 255_u8, 0_u8, 192_u8])

    buf8 = Chime.decode(io8.to_slice)
    buf8.frames.should eq(4)
    buf8.sample(0, 0).should be_close(0.0_f32, 0.01_f32)
    buf8.sample(1, 0).should be_close(127.0_f32 / 128.0_f32, 0.01_f32)
    buf8.sample(2, 0).should be_close(-1.0_f32, 0.01_f32)

    # Build minimal 64-bit float WAV (mono, 2 frames)
    io64 = IO::Memory.new
    io64.write("RIFF".to_slice)
    io64.write_bytes(52_u32, IO::ByteFormat::LittleEndian)
    io64.write("WAVEfmt ".to_slice)
    io64.write_bytes(16_u32, IO::ByteFormat::LittleEndian)
    io64.write_bytes(3_u16, IO::ByteFormat::LittleEndian)
    io64.write_bytes(1_u16, IO::ByteFormat::LittleEndian)
    io64.write_bytes(44100_u32, IO::ByteFormat::LittleEndian)
    io64.write_bytes(352800_u32, IO::ByteFormat::LittleEndian)
    io64.write_bytes(8_u16, IO::ByteFormat::LittleEndian)
    io64.write_bytes(64_u16, IO::ByteFormat::LittleEndian)
    io64.write("data".to_slice)
    io64.write_bytes(16_u32, IO::ByteFormat::LittleEndian)
    io64.write_bytes(0.25_f64, IO::ByteFormat::LittleEndian)
    io64.write_bytes(-0.75_f64, IO::ByteFormat::LittleEndian)

    info64 = Chime::Codec.inspect(io64.to_slice)
    info64.decoded_ram_bytes.should eq(16_i64)
    buf64 = Chime.decode(io64.to_slice)
    buf64.frames.should eq(2)
    buf64.sample(0, 0).should be_close(0.25_f32, 1e-6_f32)
    buf64.sample(1, 0).should be_close(-0.75_f32, 1e-6_f32)
  end

  it "raises FormatError on malformed WAV/OGG headers" do
    expect_raises(Chime::FormatError) { Chime.decode(Bytes[1, 2, 3, 4], format: Chime::Format::WAV) }
    expect_raises(Chime::FormatError) { Chime.decode("NOT_RIFF_DATA".to_slice) }
    expect_raises(Chime::FormatError) { Chime.decode("OggS_corrupted".to_slice, format: Chime::Format::OGG) }
  end

  it "encodes, inspects, and decodes OGG Vorbis deterministically via libvorbis" do
    buf = Chime::AudioBuffer.sine(frames: 22050, sample_rate: 44100, channels: 2, frequency: 440.0, amplitude: 0.4_f32)
    ogg_bytes = Chime.encode(buf, format: Chime::Format::OGG, quality: 0.6_f32)
    ogg_repeat = Chime.encode(buf, format: Chime::Format::OGG, quality: 0.6_f32)
    ogg_repeat.should eq(ogg_bytes)
    Chime::Format.detect(ogg_bytes).should eq(Chime::Format::OGG)

    info = Chime::Codec.inspect(ogg_bytes, filename: "tone.ogg")
    info.format.should eq(Chime::Format::OGG)
    info.channels.should eq(2)
    info.sample_rate.should eq(44100)
    info.frames.should eq(22050)
    info.duration_sec.should be_close(0.5, 0.01)

    decoded = Chime.decode(ogg_bytes)
    decoded.channels.should eq(2)
    decoded.sample_rate.should eq(44100)
    decoded.frames.should eq(22050)

    metrics = Chime::Analyzer.analyze(decoded)
    metrics.peak_dbfs.should be_close(-7.96, 1.0)
  end
end
