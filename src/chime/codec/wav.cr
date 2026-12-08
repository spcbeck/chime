module Chime
  module Codec
    # Pure-Crystal RIFF/WAVE decoder, encoder, and header-only inspector.
    # Supports PCM (8/16/24/32-bit), IEEE Float32, and WAVE_FORMAT_EXTENSIBLE (0xFFFE).
    module WAV
      private record FmtChunk,
        format_tag : UInt16,
        channels : Int32,
        sample_rate : Int32,
        byte_rate : UInt32,
        block_align : UInt16,
        bits_per_sample : Int32

      def self.inspect(bytes : Bytes, filename : String? = nil) : AudioInfo
        fmt, data_size, raw_loop = parse_headers(bytes)
        bytes_per_sample = Math.max(1, fmt.bits_per_sample // 8)
        frame_bytes = fmt.channels * bytes_per_sample
        frames = frame_bytes > 0 ? (data_size.to_i64 // frame_bytes.to_i64) : 0_i64
        duration_sec = fmt.sample_rate > 0 ? (frames.to_f64 / fmt.sample_rate.to_f64) : 0.0
        decoded_ram_bytes = frames * fmt.channels.to_i64 * bytes_per_sample.to_i64
        bitrate_bps = fmt.byte_rate.to_i64 * 8_i64
        loop_region = clamp_loop_region(raw_loop, frames)

        AudioInfo.new(
          format: Format::WAV,
          channels: fmt.channels,
          sample_rate: fmt.sample_rate,
          bit_depth: fmt.bits_per_sample,
          frames: frames,
          duration_sec: duration_sec,
          file_size: bytes.size.to_i64,
          decoded_ram_bytes: decoded_ram_bytes,
          path: filename,
          bitrate_bps: bitrate_bps,
          loop_region: loop_region
        )
      end

      def self.decode(bytes : Bytes) : AudioBuffer
        fmt, data_offset, data_size, _ = parse_headers_with_offset(bytes)
        bytes_per_sample = fmt.bits_per_sample // 8
        raise FormatError.new("Unsupported WAV bit depth: #{fmt.bits_per_sample}") if bytes_per_sample < 1
        frame_bytes = fmt.channels * bytes_per_sample
        raise FormatError.new("Invalid WAV channel count: #{fmt.channels}") if frame_bytes < 1

        avail = Math.min(data_size, bytes.size - data_offset)
        frames = avail // frame_bytes
        samples = Slice(Float32).new(frames * fmt.channels)
        data = bytes[data_offset, frames * frame_bytes]

        case {fmt.format_tag, fmt.bits_per_sample}
        when {1_u16, 8}
          total = frames * fmt.channels
          i = 0
          while i < total
            samples[i] = (data[i].to_i32 - 128).to_f32 / 128.0_f32
            i += 1
          end
        when {1_u16, 16}
          total = frames * fmt.channels
          i = 0
          while i < total
            val = IO::ByteFormat::LittleEndian.decode(Int16, data[i * 2, 2])
            samples[i] = val.to_f32 / 32768.0_f32
            i += 1
          end
        when {1_u16, 24}
          total = frames * fmt.channels
          i = 0
          while i < total
            off = i * 3
            raw = data[off].to_i32 | (data[off + 1].to_i32 << 8) | (data[off + 2].to_i32 << 16)
            raw -= 0x1000000 if (raw & 0x800000) != 0
            samples[i] = raw.to_f32 / 8388608.0_f32
            i += 1
          end
        when {1_u16, 32}
          total = frames * fmt.channels
          i = 0
          while i < total
            val = IO::ByteFormat::LittleEndian.decode(Int32, data[i * 4, 4])
            samples[i] = (val.to_f64 / 2147483648.0).to_f32
            i += 1
          end
        when {3_u16, 32}
          total = frames * fmt.channels
          i = 0
          while i < total
            samples[i] = IO::ByteFormat::LittleEndian.decode(Float32, data[i * 4, 4])
            i += 1
          end
        when {3_u16, 64}
          total = frames * fmt.channels
          i = 0
          while i < total
            samples[i] = IO::ByteFormat::LittleEndian.decode(Float64, data[i * 8, 8]).to_f32
            i += 1
          end
        else
          raise FormatError.new("Unsupported WAV encoding tag=#{fmt.format_tag} bits=#{fmt.bits_per_sample}")
        end

        AudioBuffer.new(samples, fmt.channels, fmt.sample_rate)
      end

      def self.encode(
        buffer : AudioBuffer,
        io : IO,
        bit_depth : Int32 = 16,
        dither : Bool = false,
        loop_region : LoopRegion? = nil,
      ) : Nil
        unless bit_depth.in?(16, 24, 32)
          raise ValidationError.new("Unsupported WAV bit_depth #{bit_depth} (expected 16, 24, or 32)")
        end

        format_tag = bit_depth == 32 ? 3_u16 : 1_u16
        channels = buffer.channels.to_u16
        sample_rate = buffer.sample_rate.to_u32
        bytes_per_sample = (bit_depth // 8).to_u16
        block_align = channels * bytes_per_sample
        byte_rate = sample_rate * block_align.to_u32
        data_bytes_i64 = buffer.samples.size.to_i64 * bytes_per_sample.to_i64
        pad_byte = (loop_region && (data_bytes_i64 & 1_i64) == 1_i64) ? 1_i64 : 0_i64
        header_overhead = (bit_depth == 32 ? 48_i64 : 36_i64) + (loop_region ? 68_i64 + pad_byte : 0_i64)
        if data_bytes_i64 > UInt32::MAX.to_i64 - header_overhead
          raise ValidationError.new("WAV payload (#{data_bytes_i64} bytes) exceeds 4 GiB RIFF limit")
        end
        data_bytes = data_bytes_i64.to_u32
        riff_size = header_overhead.to_u32 + data_bytes

        io.write("RIFF".to_slice)
        io.write_bytes(riff_size, IO::ByteFormat::LittleEndian)
        io.write("WAVE".to_slice)

        io.write("fmt ".to_slice)
        io.write_bytes(16_u32, IO::ByteFormat::LittleEndian)
        io.write_bytes(format_tag, IO::ByteFormat::LittleEndian)
        io.write_bytes(channels, IO::ByteFormat::LittleEndian)
        io.write_bytes(sample_rate, IO::ByteFormat::LittleEndian)
        io.write_bytes(byte_rate, IO::ByteFormat::LittleEndian)
        io.write_bytes(block_align, IO::ByteFormat::LittleEndian)
        io.write_bytes(bit_depth.to_u16, IO::ByteFormat::LittleEndian)

        if bit_depth == 32
          io.write("fact".to_slice)
          io.write_bytes(4_u32, IO::ByteFormat::LittleEndian)
          io.write_bytes(buffer.frames.to_u32, IO::ByteFormat::LittleEndian)
        end

        io.write("data".to_slice)
        io.write_bytes(data_bytes, IO::ByteFormat::LittleEndian)

        samples = buffer.samples
        case bit_depth
        when 16
          if dither
            rng_state = ((buffer.channels.to_u64 << 48) ^ (buffer.sample_rate.to_u64 << 16) ^ buffer.frames.to_u64) | 0x9E37_79B9_7F4A_7C15_u64
            samples.each do |smp|
              clamped = smp.clamp(-1.0_f32, 1.0_f32)
              u1, rng_state = next_unit_float(rng_state)
              u2, rng_state = next_unit_float(rng_state)
              tpdf = u1 - u2
              ival = (clamped * 32767.0_f32 + tpdf).round.clamp(-32768.0_f32, 32767.0_f32).to_i16
              io.write_bytes(ival, IO::ByteFormat::LittleEndian)
            end
          else
            samples.each do |smp|
              clamped = smp.clamp(-1.0_f32, 1.0_f32)
              ival = (clamped * 32767.0_f32).round.clamp(-32768.0_f32, 32767.0_f32).to_i16
              io.write_bytes(ival, IO::ByteFormat::LittleEndian)
            end
          end
        when 24
          samples.each do |smp|
            clamped = smp.clamp(-1.0_f32, 1.0_f32)
            ival = (clamped * 8388607.0_f32).round.clamp(-8388608.0_f32, 8388607.0_f32).to_i32
            io.write_byte((ival & 0xFF).to_u8)
            io.write_byte(((ival >> 8) & 0xFF).to_u8)
            io.write_byte(((ival >> 16) & 0xFF).to_u8)
          end
        when 32
          samples.each do |smp|
            io.write_bytes(smp, IO::ByteFormat::LittleEndian)
          end
        end

        if lr = loop_region
          io.write_byte(0_u8) if pad_byte == 1_i64
          write_smpl_chunk(io, buffer, lr)
        end
      end

      private def self.next_unit_float(state : UInt64) : {Float32, UInt64}
        x = state
        x ^= x << 13
        x ^= x >> 7
        x ^= x << 17
        x = 0x9E37_79B9_7F4A_7C15_u64 if x == 0_u64
        # Map top 24 bits to [0.0, 1.0)
        unit = ((x >> 40).to_f32) / 16777216.0_f32
        {unit, x}
      end

      private def self.write_smpl_chunk(io : IO, buffer : AudioBuffer, lr : LoopRegion) : Nil
        frames = buffer.frames.to_i64
        start_f = Math.min(lr.start_frame, frames)
        end_excl = Math.min(lr.end_frame, frames)
        end_incl = end_excl > start_f ? (end_excl - 1_i64) : start_f
        sample_period_ns = buffer.sample_rate > 0 ? (1_000_000_000_u64 // buffer.sample_rate.to_u64).to_u32 : 0_u32

        io.write("smpl".to_slice)
        io.write_bytes(60_u32, IO::ByteFormat::LittleEndian)
        io.write_bytes(0_u32, IO::ByteFormat::LittleEndian) # manufacturer
        io.write_bytes(0_u32, IO::ByteFormat::LittleEndian) # product
        io.write_bytes(sample_period_ns, IO::ByteFormat::LittleEndian)
        io.write_bytes(60_u32, IO::ByteFormat::LittleEndian) # MIDI unity note
        io.write_bytes(0_u32, IO::ByteFormat::LittleEndian)  # MIDI pitch fraction
        io.write_bytes(0_u32, IO::ByteFormat::LittleEndian)  # SMPTE format
        io.write_bytes(0_u32, IO::ByteFormat::LittleEndian)  # SMPTE offset
        io.write_bytes(1_u32, IO::ByteFormat::LittleEndian)  # cSampleLoops
        io.write_bytes(0_u32, IO::ByteFormat::LittleEndian)  # cbSamplerData

        io.write_bytes(0_u32, IO::ByteFormat::LittleEndian) # dwIdentifier
        io.write_bytes(0_u32, IO::ByteFormat::LittleEndian) # dwType (forward)
        io.write_bytes(start_f.to_u32, IO::ByteFormat::LittleEndian)
        io.write_bytes(end_incl.to_u32, IO::ByteFormat::LittleEndian)
        io.write_bytes(0_u32, IO::ByteFormat::LittleEndian) # dwFraction
        io.write_bytes(0_u32, IO::ByteFormat::LittleEndian) # dwPlayCount (infinite)
      end

      private def self.clamp_loop_region(raw : LoopRegion?, frames : Int64) : LoopRegion?
        return unless lr = raw
        start_f = Math.min(lr.start_frame, frames)
        end_f = Math.min(lr.end_frame, frames)
        return if end_f < start_f
        LoopRegion.new(start_f, end_f)
      end

      private def self.parse_headers(bytes : Bytes) : {FmtChunk, Int32, LoopRegion?}
        fmt, _, data_size, loop_region = parse_headers_with_offset(bytes)
        {fmt, data_size, loop_region}
      end

      private def self.parse_headers_with_offset(bytes : Bytes) : {FmtChunk, Int32, Int32, LoopRegion?}
        raise FormatError.new("Truncated WAV header") if bytes.size < 12
        unless bytes[0, 4] == "RIFF".to_slice && bytes[8, 4] == "WAVE".to_slice
          raise FormatError.new("Invalid RIFF/WAVE signature")
        end

        fmt : FmtChunk? = nil
        data_offset : Int32? = nil
        data_size = 0
        loop_region : LoopRegion? = nil

        pos = 12
        while pos + 8 <= bytes.size
          chunk_id = String.new(bytes[pos, 4])
          chunk_size = IO::ByteFormat::LittleEndian.decode(UInt32, bytes[pos + 4, 4]).to_i64
          pos += 8
          break if chunk_size < 0 || chunk_size > Int32::MAX.to_i64 || pos.to_i64 + chunk_size > bytes.size.to_i64

          case chunk_id
          when "fmt "
            raise FormatError.new("Truncated WAV fmt chunk") if chunk_size < 16
            raw_tag = IO::ByteFormat::LittleEndian.decode(UInt16, bytes[pos, 2])
            channels = IO::ByteFormat::LittleEndian.decode(UInt16, bytes[pos + 2, 2]).to_i32
            sample_rate = IO::ByteFormat::LittleEndian.decode(UInt32, bytes[pos + 4, 4]).to_i32
            byte_rate = IO::ByteFormat::LittleEndian.decode(UInt32, bytes[pos + 8, 4])
            block_align = IO::ByteFormat::LittleEndian.decode(UInt16, bytes[pos + 12, 2])
            bits = IO::ByteFormat::LittleEndian.decode(UInt16, bytes[pos + 14, 2]).to_i32

            eff_tag = if raw_tag == 0xFFFE_u16 && chunk_size >= 40
                        IO::ByteFormat::LittleEndian.decode(UInt16, bytes[pos + 24, 2])
                      else
                        raw_tag
                      end

            raise FormatError.new("Invalid WAV channels (#{channels}) or sample_rate (#{sample_rate})") if channels <= 0 || sample_rate <= 0
            fmt = FmtChunk.new(eff_tag, channels, sample_rate, byte_rate, block_align, bits)
          when "data"
            data_offset = pos
            data_size = chunk_size.to_i32
          when "smpl"
            if chunk_size >= 60
              num_loops = IO::ByteFormat::LittleEndian.decode(UInt32, bytes[pos + 28, 4])
              if num_loops >= 1_u32
                dw_start = IO::ByteFormat::LittleEndian.decode(UInt32, bytes[pos + 44, 4]).to_i64
                dw_end = IO::ByteFormat::LittleEndian.decode(UInt32, bytes[pos + 48, 4]).to_i64
                end_frame = dw_end + 1_i64
                if dw_start >= 0 && end_frame >= dw_start
                  loop_region = LoopRegion.new(dw_start, end_frame)
                end
              end
            end
          end

          pos += chunk_size.to_i32
          pos += 1 if (chunk_size & 1) == 1 && pos < bytes.size
        end

        parsed_fmt = fmt || raise FormatError.new("WAV file missing 'fmt ' chunk")
        parsed_offset = data_offset || raise FormatError.new("WAV file missing 'data' chunk")
        {parsed_fmt, parsed_offset, data_size, loop_region}
      end
    end
  end
end
