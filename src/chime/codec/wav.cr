module Chime
  module Codec
    # Pure-Crystal RIFF/WAVE decoder, encoder, and header-only inspector.
    # Supports PCM (8/16/24/32-bit), IEEE Float32, and WAVE_FORMAT_EXTENSIBLE (0xFFFE).
    module WAV
      private FMT_ID  = "fmt ".to_slice
      private DATA_ID = "data".to_slice
      private SMPL_ID = "smpl".to_slice
      private LIST_ID = "LIST".to_slice
      private INFO_ID = "INFO".to_slice
      private ICMT_ID = "ICMT".to_slice

      private record FmtChunk,
        format_tag : UInt16,
        channels : Int32,
        sample_rate : Int32,
        byte_rate : UInt32,
        block_align : UInt16,
        bits_per_sample : Int32

      def self.inspect(bytes : Bytes, filename : String? = nil) : AudioInfo
        fmt, data_size, raw_loop, chime_tags = parse_headers(bytes)
        bytes_per_sample = Math.max(1, fmt.bits_per_sample // 8)
        frame_bytes = fmt.channels * bytes_per_sample
        frames = frame_bytes > 0 ? (data_size.to_i64 // frame_bytes.to_i64) : 0_i64
        duration_sec = fmt.sample_rate > 0 ? (frames.to_f64 / fmt.sample_rate.to_f64) : 0.0
        decoded_ram_bytes = frames * fmt.channels.to_i64 * bytes_per_sample.to_i64
        bitrate_bps = fmt.byte_rate.to_i64 * 8_i64
        loop_region = raw_loop.try(&.clamp(frames))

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
          loop_region: loop_region,
          chime_tags: chime_tags
        )
      end

      def self.decode(bytes : Bytes) : AudioBuffer
        fmt, data_offset, data_size, _, _ = parse_headers_with_offset(bytes)
        bytes_per_sample = fmt.bits_per_sample // 8
        raise FormatError.new("Unsupported WAV bit depth: #{fmt.bits_per_sample}") if bytes_per_sample < 1
        frame_bytes = fmt.channels * bytes_per_sample
        raise FormatError.new("Invalid WAV channel count: #{fmt.channels}") if frame_bytes < 1

        avail = Math.min(data_size, bytes.size - data_offset)
        frames = avail // frame_bytes
        total = PCM.checked_sample_count(frames.to_i64, fmt.channels, "WAV")
        samples = Slice(Float32).new(total)
        data = bytes[data_offset, frames * frame_bytes]

        case {fmt.format_tag, fmt.bits_per_sample}
        when {1_u16, 8}
          i = 0
          while i < total
            samples[i] = (data[i].to_i32 - 128).to_f32 / 128.0_f32
            i += 1
          end
        when {1_u16, 16}
          i = 0
          while i < total
            off = i * 2
            val = (data[off].to_u16 | (data[off + 1].to_u16 << 8)).to_i16!
            samples[i] = val.to_f32 / 32768.0_f32
            i += 1
          end
        when {1_u16, 24}
          i = 0
          while i < total
            off = i * 3
            raw = data[off].to_i32 | (data[off + 1].to_i32 << 8) | (data[off + 2].to_i32 << 16)
            raw -= 0x1000000 if (raw & 0x800000) != 0
            samples[i] = raw.to_f32 / 8388608.0_f32
            i += 1
          end
        when {1_u16, 32}
          i = 0
          while i < total
            off = i * 4
            raw = data[off].to_u32 | (data[off + 1].to_u32 << 8) | (data[off + 2].to_u32 << 16) | (data[off + 3].to_u32 << 24)
            val = raw.to_i32!
            samples[i] = (val.to_f64 / 2147483648.0).to_f32
            i += 1
          end
        when {3_u16, 32}
          i = 0
          while i < total
            samples[i] = IO::ByteFormat::LittleEndian.decode(Float32, data[i * 4, 4])
            i += 1
          end
        when {3_u16, 64}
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
        chime_tags : Hash(String, String)? = nil,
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
        list_chunk = build_list_info_chunk(chime_tags)
        has_trailing = !loop_region.nil? || !list_chunk.empty?
        pad_byte = (has_trailing && (data_bytes_i64 & 1_i64) == 1_i64) ? 1_i64 : 0_i64
        header_overhead = (bit_depth == 32 ? 48_i64 : 36_i64) + pad_byte + (loop_region ? 68_i64 : 0_i64) + list_chunk.size.to_i64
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

        PCM.write_samples(
          buffer.samples,
          io,
          bit_depth: bit_depth,
          little_endian: true,
          dither: dither,
          float_32: bit_depth == 32,
          seed: PCM.tpdf_seed(buffer)
        )

        io.write_byte(0_u8) if pad_byte == 1_i64
        if lr = loop_region
          write_smpl_chunk(io, buffer, lr)
        end
        io.write(list_chunk) unless list_chunk.empty?
      end

      private def self.build_list_info_chunk(chime_tags : Hash(String, String)?) : Bytes
        tags = chime_tags
        return Bytes.empty if tags.nil? || tags.empty?

        text = "#{ChimeTags.to_comment_text(tags)}\0"
        icmt_size = text.bytesize
        icmt_pad = (icmt_size & 1) == 1 ? 1 : 0
        list_body_size = 4 + 8 + icmt_size + icmt_pad

        io = IO::Memory.new(8 + list_body_size)
        io.write(LIST_ID)
        io.write_bytes(list_body_size.to_u32, IO::ByteFormat::LittleEndian)
        io.write(INFO_ID)
        io.write(ICMT_ID)
        io.write_bytes(icmt_size.to_u32, IO::ByteFormat::LittleEndian)
        io.write(text.to_slice)
        io.write_byte(0_u8) if icmt_pad == 1
        io.to_slice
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

      private def self.parse_headers(bytes : Bytes) : {FmtChunk, Int32, LoopRegion?, Hash(String, String)?}
        fmt, _, data_size, loop_region, chime_tags = parse_headers_with_offset(bytes)
        {fmt, data_size, loop_region, chime_tags}
      end

      private def self.parse_headers_with_offset(bytes : Bytes) : {FmtChunk, Int32, Int32, LoopRegion?, Hash(String, String)?}
        raise FormatError.new("Truncated WAV header") if bytes.size < 12
        unless bytes[0, 4] == "RIFF".to_slice && bytes[8, 4] == "WAVE".to_slice
          raise FormatError.new("Invalid RIFF/WAVE signature")
        end

        fmt : FmtChunk? = nil
        data_offset : Int32? = nil
        data_size = 0
        loop_region : LoopRegion? = nil
        chime_tags : Hash(String, String)? = nil

        pos = 12
        while pos + 8 <= bytes.size
          chunk_id = bytes[pos, 4]
          chunk_size = IO::ByteFormat::LittleEndian.decode(UInt32, bytes[pos + 4, 4]).to_i64
          pos += 8
          break if chunk_size < 0 || chunk_size > Int32::MAX.to_i64 || pos.to_i64 + chunk_size > bytes.size.to_i64

          case chunk_id
          when FMT_ID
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
          when DATA_ID
            data_offset = pos
            data_size = chunk_size.to_i32
          when SMPL_ID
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
          when LIST_ID
            if chunk_size >= 4 && bytes[pos, 4] == INFO_ID
              sub_pos = pos + 4
              list_end = pos + chunk_size.to_i32
              while sub_pos + 8 <= list_end
                sub_id = bytes[sub_pos, 4]
                sub_size = IO::ByteFormat::LittleEndian.decode(UInt32, bytes[sub_pos + 4, 4]).to_i64
                sub_pos += 8
                break if sub_size < 0 || sub_pos.to_i64 + sub_size > list_end.to_i64
                if sub_id == ICMT_ID && sub_size > 0
                  text = String.new(bytes[sub_pos, sub_size.to_i32])
                  if parsed_tags = ChimeTags.from_comment_text(text)
                    chime_tags ||= {} of String => String
                    chime_tags.try(&.merge!(parsed_tags))
                  end
                end
                sub_pos += sub_size.to_i32
                sub_pos += 1 if (sub_size & 1) == 1 && sub_pos < list_end
              end
            end
          end

          pos += chunk_size.to_i32
          pos += 1 if (chunk_size & 1) == 1 && pos < bytes.size
        end

        parsed_fmt = fmt || raise FormatError.new("WAV file missing 'fmt ' chunk")
        parsed_offset = data_offset || raise FormatError.new("WAV file missing 'data' chunk")
        {parsed_fmt, parsed_offset, data_size, loop_region, chime_tags}
      end
    end
  end
end
