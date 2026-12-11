require "./spec_helper"

describe Chime::SIMD do
  it "reports an active SIMD backend" do
    backend = Chime::SIMD.backend
    backend.should_not be_empty
    {% if flag?(:aarch64) %}
      backend.should eq("neon")
    {% end %}
  end

  it "matches scalar reference for scale_f32 across empty, odd, and multi-sample buffers" do
    [0, 1, 7, 19, 257].each do |len|
      src = Slice(Float32).new(len) { |i| ((i % 25) - 12).to_f32 * 0.05_f32 }
      dst = Slice(Float32).new(len, 0.0_f32)
      gain = 0.70710677_f32

      Chime::SIMD.scale_f32(dst.to_unsafe, src.to_unsafe, len, gain)

      len.times do |i|
        dst[i].should be_close(src[i] * gain, 1e-6_f32)
      end
    end
  end

  it "matches scalar peak and clipping sample scan across edge cases" do
    [0, 1, 7, 19, 257].each do |len|
      samples = Slice(Float32).new(len) do |i|
        case i % 9
        when 0 then 1.0_f32
        when 4 then -0.9999_f32
        when 7 then -0.9998_f32
        else        ((i % 11) - 5).to_f32 * 0.125_f32
        end
      end

      expected_peak = 0.0
      expected_clips = 0_i64
      len.times do |i|
        av = samples[i].abs
        expected_peak = av.to_f64 if av.to_f64 > expected_peak
        expected_clips += 1 if av >= Chime::Analyzer::CLIP_THRESHOLD
      end

      peak, clips = Chime::SIMD.scan_peak_and_clips(samples.to_unsafe, len, Chime::Analyzer::CLIP_THRESHOLD)
      peak.should be_close(expected_peak, 1e-6)
      clips.should eq(expected_clips)
    end
  end

  it "matches scalar 12-tap polyphase FIR dot product for mono and stereo strides" do
    [1, 2].each do |stride|
      samples = Slice(Float32).new(40 * stride) { |i| Math.sin(i * 0.23).to_f32 * 0.85_f32 }
      t0 = StaticArray(Float64, 12).new { |k| (k + 1) * 0.05 }
      t1 = StaticArray(Float64, 12).new { |k| (12 - k) * 0.04 }
      t2 = StaticArray(Float64, 12).new { |k| ((k % 3) - 1) * 0.1 }

      base_idx = 5 * stride + (stride > 1 ? 1 : 0)
      exp0 = 0.0
      exp1 = 0.0
      exp2 = 0.0
      12.times do |tap|
        smp = samples[base_idx + tap * stride].to_f64
        exp0 += smp * t0[tap]
        exp1 += smp * t1[tap]
        exp2 += smp * t2[tap]
      end

      a0, a1, a2 = Chime::SIMD.fir12_polyphase3_dot(
        samples.to_unsafe,
        base_idx,
        stride,
        t0.to_unsafe,
        t1.to_unsafe,
        t2.to_unsafe
      )
      a0.should be_close(exp0, 1e-12)
      a1.should be_close(exp1, 1e-12)
      a2.should be_close(exp2, 1e-12)
    end
  end
end
