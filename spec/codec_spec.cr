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

  it "round-trips 16-bit, 24-bit, and 32-bit float WAV and inspects headers" do
    buf = Chime::AudioBuffer.sine(frames: 4410, sample_rate: 44100, channels: 2, frequency: 440.0, amplitude: 0.5_f32)

    [16, 24, 32].each do |bits|
      raw = Chime.encode(buf, format: Chime::Format::WAV, bit_depth: bits)
      Chime::Format.detect(raw).should eq(Chime::Format::WAV)

      info = Chime::Codec.inspect(raw)
      info.format.should eq("wav")
      info.channels.should eq(2)
      info.sample_rate.should eq(44100)
      info.bit_depth.should eq(bits)
      info.frames.should eq(4410)
      info.duration_sec.should be_close(0.1, 0.001)

      decoded = Chime.decode(raw)
      decoded.channels.should eq(2)
      decoded.sample_rate.should eq(44100)
      decoded.frames.should eq(4410)
      decoded.sample(100, 0).should be_close(buf.sample(100, 0), 0.001_f32)
    end
  end

  it "encodes, inspects, and decodes OGG Vorbis in-memory via libvorbis" do
    buf = Chime::AudioBuffer.sine(frames: 22050, sample_rate: 44100, channels: 2, frequency: 440.0, amplitude: 0.4_f32)
    ogg_bytes = Chime.encode(buf, format: Chime::Format::OGG, quality: 0.6_f32)
    Chime::Format.detect(ogg_bytes).should eq(Chime::Format::OGG)

    info = Chime::Codec.inspect(ogg_bytes, filename: "tone.ogg")
    info.format.should eq("ogg")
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
