module Chime
  # Portable SIMD DSP kernels using Crystal `@[TargetFeature]` dispatch:
  # - `x86_64`: runtime CPUID + XGETBV detection for `+avx2,+fma` with scalar fallback
  # - `aarch64`: mandatory ARMv8-A `+neon`
  module SIMD
    {% if flag?(:x86_64) %}
      AVX2_FMA = detect_avx2_fma

      private def self.detect_avx2_fma : Bool
        max_leaf = 0_u32
        ebx = 0_u32
        ecx = 0_u32
        edx = 0_u32
        asm("cpuid" : "={eax}"(max_leaf), "={ebx}"(ebx), "={ecx}"(ecx), "={edx}"(edx) : "{eax}"(0_u32), "{ecx}"(0_u32))
        return false if max_leaf < 7_u32

        eax = 0_u32
        asm("cpuid" : "={eax}"(eax), "={ebx}"(ebx), "={ecx}"(ecx), "={edx}"(edx) : "{eax}"(1_u32), "{ecx}"(0_u32))
        return false unless (ecx & 0x1800_1000_u32) == 0x1800_1000_u32

        xcr0_lo = 0_u32
        xcr0_hi = 0_u32
        asm("xgetbv" : "={eax}"(xcr0_lo), "={edx}"(xcr0_hi) : "{ecx}"(0_u32))
        return false unless (xcr0_lo & 0x6_u32) == 0x6_u32

        asm("cpuid" : "={eax}"(eax), "={ebx}"(ebx), "={ecx}"(ecx), "={edx}"(edx) : "{eax}"(7_u32), "{ecx}"(0_u32))
        (ebx & (1_u32 << 5)) != 0_u32
      end

      @[TargetFeature("+avx2,+fma")]
      private def self.scale_f32_avx2(dst : Pointer(Float32), src : Pointer(Float32), len : Int32, gain : Float32) : Nil
        i = 0
        while i < len
          dst[i] = src[i] * gain
          i += 1
        end
      end

      @[TargetFeature("+avx2,+fma")]
      private def self.scan_peak_and_clips_avx2(samples : Pointer(Float32), len : Int32, clip_threshold : Float32) : {Float64, Int64}
        peak_lin = 0.0_f32
        clip_count = 0_i64
        i = 0
        while i < len
          av = samples[i].abs
          peak_lin = av if av > peak_lin
          clip_count += 1 if av >= clip_threshold
          i += 1
        end
        {peak_lin.to_f64, clip_count}
      end

      @[TargetFeature("+avx2,+fma")]
      private def self.fir12_polyphase3_dot_avx2(
        samples : Pointer(Float32),
        base_idx : Int32,
        stride : Int32,
        t0 : Pointer(Float64),
        t1 : Pointer(Float64),
        t2 : Pointer(Float64),
      ) : {Float64, Float64, Float64}
        acc0 = 0.0
        acc1 = 0.0
        acc2 = 0.0
        tap = 0
        while tap < 12
          smp = samples[base_idx + tap * stride].to_f64
          acc0 += smp * t0[tap]
          acc1 += smp * t1[tap]
          acc2 += smp * t2[tap]
          tap += 1
        end
        {acc0, acc1, acc2}
      end
    {% elsif flag?(:aarch64) %}
      @[TargetFeature("+neon")]
      private def self.scale_f32_neon(dst : Pointer(Float32), src : Pointer(Float32), len : Int32, gain : Float32) : Nil
        i = 0
        while i < len
          dst[i] = src[i] * gain
          i += 1
        end
      end

      @[TargetFeature("+neon")]
      private def self.scan_peak_and_clips_neon(samples : Pointer(Float32), len : Int32, clip_threshold : Float32) : {Float64, Int64}
        peak_lin = 0.0_f32
        clip_count = 0_i64
        i = 0
        while i < len
          av = samples[i].abs
          peak_lin = av if av > peak_lin
          clip_count += 1 if av >= clip_threshold
          i += 1
        end
        {peak_lin.to_f64, clip_count}
      end

      @[TargetFeature("+neon")]
      private def self.fir12_polyphase3_dot_neon(
        samples : Pointer(Float32),
        base_idx : Int32,
        stride : Int32,
        t0 : Pointer(Float64),
        t1 : Pointer(Float64),
        t2 : Pointer(Float64),
      ) : {Float64, Float64, Float64}
        acc0 = 0.0
        acc1 = 0.0
        acc2 = 0.0
        tap = 0
        while tap < 12
          smp = samples[base_idx + tap * stride].to_f64
          acc0 += smp * t0[tap]
          acc1 += smp * t1[tap]
          acc2 += smp * t2[tap]
          tap += 1
        end
        {acc0, acc1, acc2}
      end
    {% end %}

    def self.backend : String
      {% if flag?(:x86_64) %}
        AVX2_FMA ? "avx2+fma" : "scalar"
      {% elsif flag?(:aarch64) %}
        "neon"
      {% else %}
        "scalar"
      {% end %}
    end

    def self.scale_f32(dst : Pointer(Float32), src : Pointer(Float32), len : Int32, gain : Float32) : Nil
      {% if flag?(:x86_64) %}
        if AVX2_FMA
          scale_f32_avx2(dst, src, len, gain)
          return
        end
      {% elsif flag?(:aarch64) %}
        scale_f32_neon(dst, src, len, gain)
        return
      {% end %}
      i = 0
      while i < len
        dst[i] = src[i] * gain
        i += 1
      end
    end

    def self.scan_peak_and_clips(samples : Pointer(Float32), len : Int32, clip_threshold : Float32) : {Float64, Int64}
      {% if flag?(:x86_64) %}
        if AVX2_FMA
          return scan_peak_and_clips_avx2(samples, len, clip_threshold)
        end
      {% elsif flag?(:aarch64) %}
        return scan_peak_and_clips_neon(samples, len, clip_threshold)
      {% end %}
      peak_lin = 0.0_f32
      clip_count = 0_i64
      i = 0
      while i < len
        av = samples[i].abs
        peak_lin = av if av > peak_lin
        clip_count += 1 if av >= clip_threshold
        i += 1
      end
      {peak_lin.to_f64, clip_count}
    end

    def self.fir12_polyphase3_dot(
      samples : Pointer(Float32),
      base_idx : Int32,
      stride : Int32,
      t0 : Pointer(Float64),
      t1 : Pointer(Float64),
      t2 : Pointer(Float64),
    ) : {Float64, Float64, Float64}
      {% if flag?(:x86_64) %}
        if AVX2_FMA
          return fir12_polyphase3_dot_avx2(samples, base_idx, stride, t0, t1, t2)
        end
      {% elsif flag?(:aarch64) %}
        return fir12_polyphase3_dot_neon(samples, base_idx, stride, t0, t1, t2)
      {% end %}
      acc0 = 0.0
      acc1 = 0.0
      acc2 = 0.0
      tap = 0
      while tap < 12
        smp = samples[base_idx + tap * stride].to_f64
        acc0 += smp * t0[tap]
        acc1 += smp * t1[tap]
        acc2 += smp * t2[tap]
        tap += 1
      end
      {acc0, acc1, acc2}
    end
  end
end
