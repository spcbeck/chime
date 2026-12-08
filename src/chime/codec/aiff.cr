module Chime
  module Codec
    # Pure-Crystal IFF/AIFF & AIFF-C inspector, decoder, and encoder.
    # Supports 8/16/24/32-bit big-endian PCM (`NONE`), little-endian PCM (`sowt`),
    # 32-bit big-endian IEEE float (`fl32`/`FL32`), and `MARK`/`INST` loop markers.
    module AIFF
      private record CommChunk,
        channels : Int32,
        frames : Int64,
        sample_size : Int32,
        sample_rate : Int32,
        compression : String

      def self.inspect(bytes : Bytes, filename : String? = nil) : AudioInfo
        comm, _, _, loop_region = parse_chunks(bytes)
        bytes_per_sample = Math.max(1, (comm.sample_size + 7) // 8)
        frames = comm.frames
        duration_sec = comm.sample_rate > 0 ? (frames.to_f64 / comm.sample_rate.to_f64) : 0.0
        decoded_ram_bytes = frames * comm.channels.to_i64 * bytes_per_sample.to_i64
        bitrate_bps = comm.sample_rate.to_i64 * comm.channels.to_i64 * comm.sample_size.to_i64
        clamped_loop = clamp_loop_region(loop_region, frames)

        AudioInfo.new(
          format: Format::AIFF,
          channels: comm.channels,
          sample_rate: comm.sample_rate,
          bit_depth: comm.sample_size,
          frames: frames,
          duration_sec: duration_sec,
          file_size: bytes.size.to_i64,
          decoded_ram_bytes: decoded_ram_bytes,
          path: filename,
          bitrate_bps: bitrate_bps,
          loop_region: clamped_loop
        )
      end

      def self.decode(bytes : Bytes) : AudioBuffer
        comm, ssnd_offset, ssnd_size, _ = parse_chunks(bytes)
        bytes_per_sample = (comm.sample_size + 7) // 8
        raise FormatError.new("Unsupported AIFF bit depth: #{comm.sample_size}") if bytes_per_sample < 1
        frame_bytes = comm.channels * bytes_per_sample
        raise FormatError.new("Invalid AIFF channel count: #{comm.channels}") if frame_bytes < 1

        avail = Math.min(ssnd_size, bytes.size - ssnd_offset)
        avail_frames = avail // frame_bytes
        frames = Math.min(comm.frames.to_i32, avail_frames)
        total = frames * comm.channels
        samples = Slice(Float32).new(total)
        data = bytes[ssnd_offset, total * bytes_per_sample]

        case {comm.compression, comm.sample_size}
        when {"NONE", 8}
          i = 0
          while i < total
            samples[i] = data[i].to_i8.to_f32 / 128.0_f32
            i += 1
          end
        when {"NONE", 16}
          i = 0
          while i < total
            val = IO::ByteFormat::BigEndian.decode(Int16, data[i * 2, 2])
            samples[i] = val.to_f32 / 32768.0_f32
            i += 1
          end
        when {"sowt", 16}
          i = 0
          while i < total
            val = IO::ByteFormat::LittleEndian.decode(Int16, data[i * 2, 2])
            samples[i] = val.to_f32 / 32768.0_f32
            i += 1
          end
        when {"NONE", 24}
          i = 0
          while i < total
            off = i * 3
            raw = (data[off].to_i32 << 16) | (data[off + 1].to_i32 << 8) | data[off + 2].to_i32
            raw -= 0x1000000 if (raw & 0x800000) != 0
            samples[i] = raw.to_f32 / 8388608.0_f32
            i += 1
          end
        when {"sowt", 24}
          i = 0
          while i < total
            off = i * 3
            raw = data[off].to_i32 | (data[off + 1].to_i32 << 8) | (data[off + 2].to_i32 << 16)
            raw -= 0x1000000 if (raw & 0x800000) != 0
            samples[i] = raw.to_f32 / 8388608.0_f32
            i += 1
          end
        when {"NONE", 32}
          i = 0
          while i < total
            val = IO::ByteFormat::BigEndian.decode(Int32, data[i * 4, 4])
            samples[i] = (val.to_f64 / 2147483648.0).to_f32
            i += 1
          end
        when {"sowt", 32}
          i = 0
          while i < total
            val = IO::ByteFormat::LittleEndian.decode(Int32, data[i * 4, 4])
            samples[i] = (val.to_f64 / 2147483648.0).to_f32
            i += 1
          end
        when {"fl32", 32}, {"FL32", 32}
          i = 0
          while i < total
            samples[i] = IO::ByteFormat::BigEndian.decode(Float32, data[i * 4, 4])
            i += 1
          end
        else
          raise FormatError.new("Unsupported AIFF compression='#{comm.compression}' bits=#{comm.sample_size}")
        end

        AudioBuffer.new(samples, comm.channels, comm.sample_rate)
      end

      def self.encode(
        buffer : AudioBuffer,
        io : IO,
        bit_depth : Int32 = 16,
        dither : Bool = false,
        loop_region : LoopRegion? = nil,
      ) : Nil
        unless bit_depth.in?(16, 24, 32)
          raise ValidationError.new("Unsupported AIFF bit_depth #{bit_depth} (expected 16, 24, or 32)")
        end

        bytes_per_sample = bit_depth // 8
        pcm_bytes_i64 = buffer.samples.size.to_i64 * bytes_per_sample.to_i64
        ssnd_chunk_size_i64 = 8_i64 + pcm_bytes_i64
        ssnd_pad = (ssnd_chunk_size_i64 & 1_i64) == 1_i64 ? 1_i64 : 0_i64
        # FORM body: "AIFF"(4) + COMM(8+18=26) + SSND(8 + 8 + pcm + pad) + optional MARK(8+22=30) + INST(8+20=28)
        loop_overhead = loop_region ? 58_i64 : 0_i64
        form_size_i64 = 4_i64 + 26_i64 + 8_i64 + ssnd_chunk_size_i64 + ssnd_pad + loop_overhead
        if form_size_i64 > UInt32::MAX.to_i64
          raise ValidationError.new("AIFF payload (#{form_size_i64} bytes) exceeds 4 GiB FORM limit")
        end

        io.write("FORM".to_slice)
        io.write_bytes(form_size_i64.to_u32, IO::ByteFormat::BigEndian)
        io.write("AIFF".to_slice)

        # COMM chunk (18 bytes)
        io.write("COMM".to_slice)
        io.write_bytes(18_u32, IO::ByteFormat::BigEndian)
        io.write_bytes(buffer.channels.to_i16, IO::ByteFormat::BigEndian)
        io.write_bytes(buffer.frames.to_u32, IO::ByteFormat::BigEndian)
        io.write_bytes(bit_depth.to_i16, IO::ByteFormat::BigEndian)
        write_extended_80(io, buffer.sample_rate)

        # Optional MARK + INST loop chunks
        if lr = loop_region
          write_mark_and_inst(io, buffer, lr)
        end

        # SSND chunk
        io.write("SSND".to_slice)
        io.write_bytes(ssnd_chunk_size_i64.to_u32, IO::ByteFormat::BigEndian)
        io.write_bytes(0_u32, IO::ByteFormat::BigEndian) # offset
        io.write_bytes(0_u32, IO::ByteFormat::BigEndian) # blockSize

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
              io.write_bytes(ival, IO::ByteFormat::BigEndian)
            end
          else
            samples.each do |smp|
              clamped = smp.clamp(-1.0_f32, 1.0_f32)
              ival = (clamped * 32767.0_f32).round.clamp(-32768.0_f32, 32767.0_f32).to_i16
              io.write_bytes(ival, IO::ByteFormat::BigEndian)
            end
          end
        when 24
          samples.each do |smp|
            clamped = smp.clamp(-1.0_f32, 1.0_f32)
            ival = (clamped * 8388607.0_f32).round.clamp(-8388608.0_f32, 8388607.0_f32).to_i32
            io.write_byte(((ival >> 16) & 0xFF).to_u8)
            io.write_byte(((ival >> 8) & 0xFF).to_u8)
            io.write_byte((ival & 0xFF).to_u8)
          end
        when 32
          samples.each do |smp|
            clamped = smp.clamp(-1.0_f32, 1.0_f32)
            ival = (clamped.to_f64 * 2147483647.0).round.clamp(-2147483648.0, 2147483647.0).to_i32
            io.write_bytes(ival, IO::ByteFormat::BigEndian)
          end
        end

        io.write_byte(0_u8) if ssnd_pad == 1_i64
      end

      private def self.write_mark_and_inst(io : IO, buffer : AudioBuffer, lr : LoopRegion) : Nil
        frames = buffer.frames.to_i64
        start_f = Math.min(lr.start_frame, frames)
        end_f = Math.min(lr.end_frame, frames)

        # MARK chunk: 2 + (2+4+4) + (2+4+4) = 22 bytes
        io.write("MARK".to_slice)
        io.write_bytes(22_u32, IO::ByteFormat::BigEndian)
        io.write_bytes(2_u16, IO::ByteFormat::BigEndian)
        io.write_bytes(1_i16, IO::ByteFormat::BigEndian)
        io.write_bytes(start_f.to_u32, IO::ByteFormat::BigEndian)
        io.write(Bytes[3_u8, 'b'.ord.to_u8, 'e'.ord.to_u8, 'g'.ord.to_u8])
        io.write_bytes(2_i16, IO::ByteFormat::BigEndian)
        io.write_bytes(end_f.to_u32, IO::ByteFormat::BigEndian)
        io.write(Bytes[3_u8, 'e'.ord.to_u8, 'n'.ord.to_u8, 'd'.ord.to_u8])

        # INST chunk: 20 bytes
        io.write("INST".to_slice)
        io.write_bytes(20_u32, IO::ByteFormat::BigEndian)
        io.write_byte(60_u8) # baseNote
        io.write_byte(0_u8)  # detune
        io.write_byte(0_u8)  # lowNote
        io.write_byte(127_u8)
        io.write_byte(1_u8) # lowVelocity
        io.write_byte(127_u8)
        io.write_bytes(0_i16, IO::ByteFormat::BigEndian) # gain
        io.write_bytes(1_i16, IO::ByteFormat::BigEndian) # sustainLoop playMode = forward
        io.write_bytes(1_i16, IO::ByteFormat::BigEndian) # beginLoop markerId = 1
        io.write_bytes(2_i16, IO::ByteFormat::BigEndian) # endLoop markerId = 2
        io.write_bytes(0_i16, IO::ByteFormat::BigEndian) # releaseLoop playMode = none
        io.write_bytes(0_i16, IO::ByteFormat::BigEndian)
        io.write_bytes(0_i16, IO::ByteFormat::BigEndian)
      end

      private def self.decode_extended_80(bytes : Bytes) : Int32
        expon = ((bytes[0].to_u16 & 0x7F_u16) << 8) | bytes[1].to_u16
        hi_mant = IO::ByteFormat::BigEndian.decode(UInt32, bytes[2, 4])
        lo_mant = IO::ByteFormat::BigEndian.decode(UInt32, bytes[6, 4])
        return 0 if expon == 0_u16 && hi_mant == 0_u32 && lo_mant == 0_u32

        sign = (bytes[0] & 0x80_u8) != 0_u8 ? -1.0 : 1.0
        exp_val = expon.to_i32 - 16383
        val = hi_mant.to_f64 * Math.ldexp(1.0, exp_val - 31) + lo_mant.to_f64 * Math.ldexp(1.0, exp_val - 63)
        (sign * val).round.to_i32
      end

      private def self.write_extended_80(io : IO, sample_rate : Int32) : Nil
        frac, exp = Math.frexp(sample_rate.to_f64)
        expon = (16383 + exp - 1).to_u16
        scaled = frac * 4294967296.0
        hi_mant = scaled.floor.to_u32
        lo_mant = ((scaled - hi_mant.to_f64) * 4294967296.0).round.to_u32

        io.write_bytes(expon, IO::ByteFormat::BigEndian)
        io.write_bytes(hi_mant, IO::ByteFormat::BigEndian)
        io.write_bytes(lo_mant, IO::ByteFormat::BigEndian)
      end

      private def self.next_unit_float(state : UInt64) : {Float32, UInt64}
        x = state
        x ^= x << 13
        x ^= x >> 7
        x ^= x << 17
        x = 0x9E37_79B9_7F4A_7C15_u64 if x == 0_u64
        unit = ((x >> 40).to_f32) / 16777216.0_f32
        {unit, x}
      end

      private def self.clamp_loop_region(raw : LoopRegion?, frames : Int64) : LoopRegion?
        return unless lr = raw
        start_f = Math.min(lr.start_frame, frames)
        end_f = Math.min(lr.end_frame, frames)
        return if end_f < start_f
        LoopRegion.new(start_f, end_f)
      end

      private def self.parse_chunks(bytes : Bytes) : {CommChunk, Int32, Int32, LoopRegion?}
        raise FormatError.new("Truncated AIFF header") if bytes.size < 12
        unless bytes[0, 4] == "FORM".to_slice
          raise FormatError.new("Invalid AIFF FORM signature")
        end
        form_type = String.new(bytes[8, 4])
        unless form_type == "AIFF" || form_type == "AIFC"
          raise FormatError.new("Unsupported FORM type '#{form_type}' (expected AIFF or AIFC)")
        end
        is_aifc = form_type == "AIFC"

        comm : CommChunk? = nil
        ssnd_offset : Int32? = nil
        ssnd_size = 0
        markers = {} of Int16 => Int64
        sustain_ids : {Int16, Int16}? = nil

        pos = 12
        while pos + 8 <= bytes.size
          chunk_id = String.new(bytes[pos, 4])
          chunk_size = IO::ByteFormat::BigEndian.decode(UInt32, bytes[pos + 4, 4]).to_i64
          pos += 8
          break if chunk_size < 0 || chunk_size > Int32::MAX.to_i64 || pos.to_i64 + chunk_size > bytes.size.to_i64

          case chunk_id
          when "COMM"
            raise FormatError.new("Truncated AIFF COMM chunk") if chunk_size < 18
            channels = IO::ByteFormat::BigEndian.decode(Int16, bytes[pos, 2]).to_i32
            frames = IO::ByteFormat::BigEndian.decode(UInt32, bytes[pos + 2, 4]).to_i64
            sample_size = IO::ByteFormat::BigEndian.decode(Int16, bytes[pos + 6, 2]).to_i32
            sample_rate = decode_extended_80(bytes[pos + 8, 10])
            compression = if is_aifc && chunk_size >= 22
                            String.new(bytes[pos + 18, 4])
                          else
                            "NONE"
                          end
            if channels <= 0 || sample_rate <= 0
              raise FormatError.new("Invalid AIFF channels (#{channels}) or sample_rate (#{sample_rate})")
            end
            comm = CommChunk.new(channels, frames, sample_size, sample_rate, compression)
          when "SSND"
            if chunk_size >= 8
              offset = IO::ByteFormat::BigEndian.decode(UInt32, bytes[pos, 4]).to_i32
              ssnd_offset = pos + 8 + offset
              ssnd_size = Math.max(0, chunk_size.to_i32 - 8 - offset)
            end
          when "MARK"
            if chunk_size >= 2
              num_markers = IO::ByteFormat::BigEndian.decode(UInt16, bytes[pos, 2]).to_i32
              m_pos = pos + 2
              m_end = pos + chunk_size.to_i32
              num_markers.times do
                break if m_pos + 7 > m_end
                m_id = IO::ByteFormat::BigEndian.decode(Int16, bytes[m_pos, 2])
                m_frame = IO::ByteFormat::BigEndian.decode(UInt32, bytes[m_pos + 2, 4]).to_i64
                p_len = bytes[m_pos + 6].to_i32
                markers[m_id] = m_frame
                total_name = 1 + p_len
                total_name += 1 if (total_name & 1) == 1
                m_pos += 6 + total_name
              end
            end
          when "INST"
            if chunk_size >= 14
              play_mode = IO::ByteFormat::BigEndian.decode(Int16, bytes[pos + 8, 2])
              if play_mode > 0
                beg_id = IO::ByteFormat::BigEndian.decode(Int16, bytes[pos + 10, 2])
                end_id = IO::ByteFormat::BigEndian.decode(Int16, bytes[pos + 12, 2])
                sustain_ids = {beg_id, end_id}
              end
            end
          end

          pos += chunk_size.to_i32
          pos += 1 if (chunk_size & 1) == 1 && pos < bytes.size
        end

        parsed_comm = comm || raise FormatError.new("AIFF file missing 'COMM' chunk")
        parsed_ssnd = ssnd_offset || (parsed_comm.frames == 0 ? bytes.size : raise FormatError.new("AIFF file missing 'SSND' chunk"))

        loop_region = if ids = sustain_ids
                        if (beg_f = markers[ids[0]]?) && (end_f = markers[ids[1]]?)
                          end_f >= beg_f && beg_f >= 0 ? LoopRegion.new(beg_f, end_f) : nil
                        end
                      end

        {parsed_comm, parsed_ssnd, ssnd_size, loop_region}
      end
    end
  end
end
