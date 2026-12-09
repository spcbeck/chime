module Chime
  # Interleaved 32-bit float PCM audio buffer (`samples.size == frames * channels`).
  class AudioBuffer
    getter samples : Slice(Float32)
    getter channels : Int32
    getter sample_rate : Int32
    getter frames : Int32

    def initialize(@samples : Slice(Float32), @channels : Int32, @sample_rate : Int32)
      raise ValidationError.new("channels must be >= 1 (got #{@channels})") if @channels < 1
      raise ValidationError.new("sample_rate must be >= 1 (got #{@sample_rate})") if @sample_rate < 1
      unless @samples.size % @channels == 0
        raise ValidationError.new("sample slice size #{@samples.size} is not divisible by channels #{@channels}")
      end
      @frames = @samples.size // @channels
    end

    def self.zeros(frames : Int32, channels : Int32, sample_rate : Int32) : AudioBuffer
      raise ValidationError.new("frames must be >= 0 (got #{frames})") if frames < 0
      raise ValidationError.new("channels must be >= 1 (got #{channels})") if channels < 1
      if frames.to_i64 * channels.to_i64 > Int32::MAX.to_i64
        raise ValidationError.new("buffer sample count exceeds Int32::MAX (frames=#{frames}, channels=#{channels})")
      end
      new(Slice(Float32).new(frames * channels, 0.0_f32), channels, sample_rate)
    end

    def self.sine(
      frames : Int32,
      sample_rate : Int32,
      channels : Int32,
      frequency : Float64,
      amplitude : Float32 = 0.5_f32,
    ) : AudioBuffer
      buf = zeros(frames, channels, sample_rate)
      pix = buf.samples
      omega = Math::TAU * frequency / sample_rate.to_f64
      frames.times do |f_idx|
        val = (Math.sin(omega * f_idx.to_f64) * amplitude.to_f64).to_f32
        base = f_idx * channels
        channels.times do |ch|
          pix[base + ch] = val
        end
      end
      buf
    end

    def duration : Float64
      return 0.0 if @sample_rate <= 0
      @frames.to_f64 / @sample_rate.to_f64
    end

    def sample(frame : Int32, channel : Int32) : Float32
      @samples[frame * @channels + channel]
    end

    def set_sample(frame : Int32, channel : Int32, value : Float32) : Nil
      @samples[frame * @channels + channel] = value
    end

    def decoded_pcm_bytes(bit_depth : Int32 = 16) : Int64
      @frames.to_i64 * @channels.to_i64 * (bit_depth // 8).to_i64
    end

    def clone : AudioBuffer
      copy = Slice(Float32).new(@samples.size)
      @samples.copy_to(copy)
      AudioBuffer.new(copy, @channels, @sample_rate)
    end
  end
end
