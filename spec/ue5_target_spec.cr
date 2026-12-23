require "./spec_helper"

private def make_sine_buffer(sample_rate : Int32, duration_sec : Float64 = 0.1) : Chime::AudioBuffer
  frames = (sample_rate * duration_sec).to_i
  samples = Slice(Float32).new(frames) do |i|
    (Math.sin(2.0 * Math::PI * 440.0 * i.to_f64 / sample_rate.to_f64) * 0.25).to_f32
  end
  Chime::AudioBuffer.new(samples, channels: 1, sample_rate: sample_rate)
end

describe "Chime::Target::UE5" do
  it "parses, labels, and round-trips through JSON" do
    target = Chime::Target.parse("ue5")
    target.ue5?.should be_true
    target.godot4?.should be_false
    target.label.should eq("ue5")
    Chime::Target.parse("UE5").should eq(Chime::Target::UE5)

    json = target.to_json
    json.should eq(%("ue5"))
    Chime::Target.from_json(json).should eq(Chime::Target::UE5)
  end

  it "audits sample rate and lossy formats under Target::UE5" do
    with_temp_dir do |dir|
      wav48 = File.join(dir, "sfx_48k.wav")
      wav44 = File.join(dir, "sfx_44k.wav")
      ogg48 = File.join(dir, "sfx_48k.ogg")

      Chime.write(wav48, make_sine_buffer(48000), format: Chime::Format::WAV)
      Chime.write(wav44, make_sine_buffer(44100), format: Chime::Format::WAV)
      Chime.write(ogg48, make_sine_buffer(48000), format: Chime::Format::OGG)

      cfg = Chime::Checker::Config.new(target: Chime::Target::UE5, jobs: 1)

      r_ok = Chime::Checker.run([wav48], cfg)
      r_ok.passed?.should be_true
      r_ok.issues.should be_empty

      r_44 = Chime::Checker.run([wav44], cfg)
      r_44.passed?.should be_true
      r_44.issues.any? { |issue| issue.rule == "ue5.non_48khz_sample_rate" && issue.severity.warning? }.should be_true

      strict_cfg = Chime::Checker::Config.new(target: Chime::Target::UE5, strict: true, jobs: 1)
      Chime::Checker.run([wav44], strict_cfg).passed?.should be_false

      r_ogg = Chime::Checker.run([ogg48], cfg)
      r_ogg.issues.any? { |issue| issue.rule == "ue5.lossy_audio_source" && issue.severity.warning? }.should be_true
    end
  end
end
