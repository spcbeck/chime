module Chime
  module Codec
    # Shared buffered PCM quantization, raw PCM decoding, deterministic TPDF dithering, and sample-count bounds checking.
    module PCM
      WRITE_CHUNK_BYTES = 24_576 # Divisible by 2, 3, 4, and 8 bytes/sample

      enum RawFormat
        F32LE
        S16LE

        def self.parse(str : String) : RawFormat
          case str.strip.downcase
          when "f32le" then F32LE
          when "s16le" then S16LE
          else
            raise ValidationError.new("Unsupported raw PCM format '#{str}' (expected f32le or s16le)")
          end
        end

        def label : String
          case self
          in F32LE then "f32le"
          in S16LE then "s16le"
          end
        end

        def bytes_per_sample : Int32
          case self
          in F32LE then 4
          in S16LE then 2
          end
        end
      end

      def self.decode_raw(bytes : Bytes, format : RawFormat, sample_rate : Int32, channels : Int32) : AudioBuffer
        raise ValidationError.new("input sample_rate must be >= 1 (got #{sample_rate})") if sample_rate < 1
        raise ValidationError.new("input channels must be >= 1 (got #{channels})") if channels < 1

        bps = format.bytes_per_sample
        frame_bytes = bps * channels
        unless bytes.size % frame_bytes == 0
          raise FormatError.new("Raw #{format.label} byte length #{bytes.size} is not aligned to #{channels}ch frames (#{frame_bytes} bytes/frame)")
        end

        frames = (bytes.size // frame_bytes).to_i64
        total_samples = checked_sample_count(frames, channels, "Raw PCM")
        samples = Slice(Float32).new(total_samples)

        case format
        in RawFormat::F32LE
          i = 0
          while i < total_samples
            val = IO::ByteFormat::LittleEndian.decode(Float32, bytes[i * 4, 4])
            samples[i] = val.finite? ? val : 0.0_f32
            i += 1
          end
        in RawFormat::S16LE
          i = 0
          while i < total_samples
            ival = IO::ByteFormat::LittleEndian.decode(Int16, bytes[i * 2, 2])
            samples[i] = ival.to_f32 / 32768.0_f32
            i += 1
          end
        end

        AudioBuffer.new(samples, channels, sample_rate)
      end

      def self.tpdf_seed(buffer : AudioBuffer) : UInt64
        ((buffer.channels.to_u64 << 48) ^ (buffer.sample_rate.to_u64 << 16) ^ buffer.frames.to_u64) | 0x9E37_79B9_7F4A_7C15_u64
      end

      def self.next_unit_float(state : UInt64) : {Float32, UInt64}
        x = state
        x ^= x << 13
        x ^= x >> 7
        x ^= x << 17
        x = 0x9E37_79B9_7F4A_7C15_u64 if x == 0_u64
        # Map top 24 bits to [0.0, 1.0)
        unit = ((x >> 40).to_f32) / 16777216.0_f32
        {unit, x}
      end

      def self.quantize_i16(smp : Float32) : Int16
        clamped = smp.clamp(-1.0_f32, 1.0_f32)
        (clamped * 32767.0_f32).round.clamp(-32768.0_f32, 32767.0_f32).to_i16
      end

      def self.checked_sample_count(frames : Int64, channels : Int32, context : String) : Int32
        if frames < 0 || channels < 1 || frames > Int32::MAX.to_i64 || frames * channels.to_i64 > Int32::MAX.to_i64
          raise FormatError.new("#{context} sample count exceeds supported limit (frames=#{frames}, channels=#{channels})")
        end
        (frames * channels.to_i64).to_i32
      end

      def self.write_samples(
        samples : Slice(Float32),
        io : IO,
        bit_depth : Int32,
        little_endian : Bool,
        dither : Bool = false,
        float_32 : Bool = false,
        seed : UInt64 = 0x9E37_79B9_7F4A_7C15_u64,
      ) : Nil
        return if samples.empty?

        buf = Bytes.new(WRITE_CHUNK_BYTES)
        pos = 0
        rng_state = seed

        case bit_depth
        when 16
          samples.each do |smp|
            if pos + 2 > WRITE_CHUNK_BYTES
              io.write(buf[0, pos])
              pos = 0
            end
            clamped = smp.clamp(-1.0_f32, 1.0_f32)
            ival = if dither
                     u1, rng_state = next_unit_float(rng_state)
                     u2, rng_state = next_unit_float(rng_state)
                     tpdf = u1 - u2
                     (clamped * 32767.0_f32 + tpdf).round.clamp(-32768.0_f32, 32767.0_f32).to_i16
                   else
                     (clamped * 32767.0_f32).round.clamp(-32768.0_f32, 32767.0_f32).to_i16
                   end
            uval = ival.to_u16!
            if little_endian
              buf[pos] = (uval & 0xFF_u16).to_u8
              buf[pos + 1] = ((uval >> 8) & 0xFF_u16).to_u8
            else
              buf[pos] = ((uval >> 8) & 0xFF_u16).to_u8
              buf[pos + 1] = (uval & 0xFF_u16).to_u8
            end
            pos += 2
          end
        when 24
          samples.each do |smp|
            if pos + 3 > WRITE_CHUNK_BYTES
              io.write(buf[0, pos])
              pos = 0
            end
            clamped = smp.clamp(-1.0_f32, 1.0_f32)
            ival = if dither
                     u1, rng_state = next_unit_float(rng_state)
                     u2, rng_state = next_unit_float(rng_state)
                     tpdf = (u1 - u2).to_f64
                     (clamped.to_f64 * 8388607.0 + tpdf).round.clamp(-8388608.0, 8388607.0).to_i32
                   else
                     (clamped * 8388607.0_f32).round.clamp(-8388608.0_f32, 8388607.0_f32).to_i32
                   end
            if little_endian
              buf[pos] = (ival & 0xFF).to_u8
              buf[pos + 1] = ((ival >> 8) & 0xFF).to_u8
              buf[pos + 2] = ((ival >> 16) & 0xFF).to_u8
            else
              buf[pos] = ((ival >> 16) & 0xFF).to_u8
              buf[pos + 1] = ((ival >> 8) & 0xFF).to_u8
              buf[pos + 2] = (ival & 0xFF).to_u8
            end
            pos += 3
          end
        when 32
          if float_32
            samples.each do |smp|
              if pos + 4 > WRITE_CHUNK_BYTES
                io.write(buf[0, pos])
                pos = 0
              end
              if little_endian
                IO::ByteFormat::LittleEndian.encode(smp, buf[pos, 4])
              else
                IO::ByteFormat::BigEndian.encode(smp, buf[pos, 4])
              end
              pos += 4
            end
          else
            samples.each do |smp|
              if pos + 4 > WRITE_CHUNK_BYTES
                io.write(buf[0, pos])
                pos = 0
              end
              clamped = smp.clamp(-1.0_f32, 1.0_f32)
              ival = (clamped.to_f64 * 2147483647.0).round.clamp(-2147483648.0, 2147483647.0).to_i32
              uval = ival.to_u32!
              if little_endian
                buf[pos] = (uval & 0xFF_u32).to_u8
                buf[pos + 1] = ((uval >> 8) & 0xFF_u32).to_u8
                buf[pos + 2] = ((uval >> 16) & 0xFF_u32).to_u8
                buf[pos + 3] = ((uval >> 24) & 0xFF_u32).to_u8
              else
                buf[pos] = ((uval >> 24) & 0xFF_u32).to_u8
                buf[pos + 1] = ((uval >> 16) & 0xFF_u32).to_u8
                buf[pos + 2] = ((uval >> 8) & 0xFF_u32).to_u8
                buf[pos + 3] = (uval & 0xFF_u32).to_u8
              end
              pos += 4
            end
          end
        else
          raise ValidationError.new("Unsupported PCM bit_depth #{bit_depth} (expected 16, 24, or 32)")
        end

        io.write(buf[0, pos]) if pos > 0
      end
    end
  end
end
