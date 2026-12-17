module Chime
  module Transforms
    # Seamless equal-power loop crossfader wrapping tail audio into the head.
    module Loop
      def self.crossfade_loop(
        buffer : AudioBuffer,
        crossfade_ms : Float64 = 100.0,
        loop_start_frame : Int64 = 0_i64,
      ) : AudioBuffer
        raise ValidationError.new("crossfade_ms must be >= 0 (got #{crossfade_ms})") if crossfade_ms < 0.0
        raise ValidationError.new("loop_start_frame must be >= 0 (got #{loop_start_frame})") if loop_start_frame < 0
        frames = buffer.frames
        channels = buffer.channels
        return buffer.clone if frames < 4 || crossfade_ms == 0.0

        start_f = Math.min(loop_start_frame, frames.to_i64).to_i32
        body_frames = frames - start_f
        return buffer.clone if body_frames < 4

        xfade = ((crossfade_ms / 1000.0) * buffer.sample_rate.to_f64).round.to_i32
        xfade = Math.min(xfade, body_frames // 3)
        return buffer.clone if xfade < 2

        out_frames = frames - xfade
        src = buffer.samples
        dst = Slice(Float32).new(out_frames * channels)
        src[0, out_frames * channels].copy_to(dst)

        # Equal-power crossfade: body head[start_f...start_f+xfade] fades in while tail[out_frames...frames] fades out.
        i = 0
        while i < xfade
          t = i.to_f64 / (xfade - 1).to_f64
          theta = t * (Math::PI / 2.0)
          head_gain = Math.sin(theta).to_f32
          tail_gain = Math.cos(theta).to_f32

          head_base = (start_f + i) * channels
          tail_base = (out_frames + i) * channels
          ch = 0
          while ch < channels
            dst[head_base + ch] = src[head_base + ch] * head_gain + src[tail_base + ch] * tail_gain
            ch += 1
          end
          i += 1
        end

        AudioBuffer.new(dst, channels, buffer.sample_rate)
      end

      # Wraps tail frames before frame 0 (and optional head frames after the last frame)
      # before executing stateful DSP so seamless loops have steady filter/compressor/limiter state at sample 0.
      def self.with_preroll(
        buffer : AudioBuffer,
        preroll_ms : Float64,
        postroll_ms : Float64 = 0.0,
        & : AudioBuffer -> AudioBuffer
      ) : AudioBuffer
        raise ValidationError.new("loop_preroll_ms must be >= 0 (got #{preroll_ms})") if preroll_ms < 0.0
        raise ValidationError.new("postroll_ms must be >= 0 (got #{postroll_ms})") if postroll_ms < 0.0

        frames = buffer.frames
        channels = buffer.channels
        return yield buffer if frames == 0 || (preroll_ms == 0.0 && postroll_ms == 0.0)

        pre_frames = Math.max(0, ((preroll_ms / 1000.0) * buffer.sample_rate.to_f64).round.to_i32)
        post_frames = Math.max(0, ((postroll_ms / 1000.0) * buffer.sample_rate.to_f64).round.to_i32)
        return yield buffer if pre_frames == 0 && post_frames == 0

        total_frames = pre_frames + frames + post_frames
        src = buffer.samples
        wrapped = Slice(Float32).new(total_frames * channels)

        i = 0
        while i < pre_frames
          src_f = (frames - ((pre_frames - i) % frames)) % frames
          src[src_f * channels, channels].copy_to(wrapped[i * channels, channels])
          i += 1
        end

        src.copy_to(wrapped[pre_frames * channels, frames * channels])

        j = 0
        while j < post_frames
          src_f = j % frames
          src[src_f * channels, channels].copy_to(wrapped[(pre_frames + frames + j) * channels, channels])
          j += 1
        end

        processed = yield AudioBuffer.new(wrapped, channels, buffer.sample_rate)
        p_channels = processed.channels
        start_f = Math.min(pre_frames, processed.frames)
        keep_frames = Math.min(frames, processed.frames - start_f)
        out_slice = Slice(Float32).new(keep_frames * p_channels)
        processed.samples[start_f * p_channels, keep_frames * p_channels].copy_to(out_slice) if keep_frames > 0
        AudioBuffer.new(out_slice, p_channels, processed.sample_rate)
      end
    end
  end
end
