module Chime
  module Codec
    # Pure-Crystal RFC 9639 FLAC inspector and full frame decoder (zero external libraries).
    module FLAC
      private BLOCK_SIZE_TABLE = {
        1 => 192,
        2 => 576, 3 => 1152, 4 => 2304, 5 => 4608,
        8 => 256, 9 => 512, 10 => 1024, 11 => 2048,
        12 => 4096, 13 => 8192, 14 => 16384, 15 => 32768,
      }

      private SAMPLE_RATE_TABLE = {
        1 => 88200, 2 => 176400, 3 => 192000, 4 => 8000,
        5 => 16000, 6 => 22050, 7 => 24000, 8 => 32000,
        9 => 44100, 10 => 48000, 11 => 96000,
      }

      private BPS_TABLE = {
        1 => 8, 2 => 12, 4 => 16, 5 => 20, 6 => 24, 7 => 32,
      }

      private record StreamInfo,
        min_block_size : Int32,
        max_block_size : Int32,
        sample_rate : Int32,
        channels : Int32,
        bits_per_sample : Int32,
        total_samples : Int64

      class BitReader
        getter byte_pos : Int32
        getter bit_count : Int32

        def initialize(@bytes : Bytes, @byte_pos : Int32 = 0)
          @bit_buf = 0_u64
          @bit_count = 0
        end

        def eof? : Bool
          @byte_pos >= @bytes.size && @bit_count == 0
        end

        def read_bits_u64(n : Int32) : UInt64
          return 0_u64 if n == 0
          while @bit_count < n
            raise FormatError.new("Unexpected EOF in FLAC bitstream") if @byte_pos >= @bytes.size
            @bit_buf = (@bit_buf << 8) | @bytes[@byte_pos].to_u64
            @byte_pos += 1
            @bit_count += 8
          end
          shift = @bit_count - n
          mask = n == 64 ? UInt64::MAX : ((1_u64 << n) - 1_u64)
          val = (@bit_buf >> shift) & mask
          @bit_count = shift
          @bit_buf &= shift == 0 ? 0_u64 : ((1_u64 << shift) - 1_u64)
          val
        end

        def read_bits(n : Int32) : UInt32
          read_bits_u64(n).to_u32
        end

        def read_bits_i64(n : Int32) : Int64
          return 0_i64 if n == 0
          raw = read_bits_u64(n)
          return raw.to_i64! if n >= 64
          raw_i = raw.to_i64
          sign_bit = 1_i64 << (n - 1)
          (raw_i & sign_bit) != 0 ? (raw_i - (1_i64 << n)) : raw_i
        end

        def read_unary_zeros : Int32
          zeros = 0
          loop do
            while @bit_count > 0
              top_mask = 1_u64 << (@bit_count - 1)
              if (@bit_buf & top_mask) != 0_u64
                @bit_count -= 1
                @bit_buf &= @bit_count == 0 ? 0_u64 : ((1_u64 << @bit_count) - 1_u64)
                return zeros
              end
              @bit_count -= 1
              zeros += 1
            end
            raise FormatError.new("Unexpected EOF in FLAC unary code") if @byte_pos >= @bytes.size
            @bit_buf = @bytes[@byte_pos].to_u64
            @byte_pos += 1
            @bit_count = 8
          end
        end

        def align_to_byte : Nil
          rem = @bit_count & 7
          if rem > 0
            @bit_count -= rem
            @bit_buf &= @bit_count == 0 ? 0_u64 : ((1_u64 << @bit_count) - 1_u64)
          end
        end

        def read_utf8_uint64 : UInt64
          first = read_bits(8).to_u64
          return first if (first & 0x80_u64) == 0_u64

          extra = if (first & 0xE0_u64) == 0xC0_u64
                    1
                  elsif (first & 0xF0_u64) == 0xE0_u64
                    2
                  elsif (first & 0xF8_u64) == 0xF0_u64
                    3
                  elsif (first & 0xFC_u64) == 0xF8_u64
                    4
                  elsif (first & 0xFE_u64) == 0xFC_u64
                    5
                  elsif first == 0xFE_u64
                    6
                  else
                    raise FormatError.new("Invalid UTF-8 frame/sample number in FLAC header")
                  end

          val = first & ((1_u64 << (6 - extra)) - 1_u64)
          extra.times do
            cont = read_bits(8).to_u64
            raise FormatError.new("Invalid UTF-8 continuation byte in FLAC header") unless (cont & 0xC0_u64) == 0x80_u64
            val = (val << 6) | (cont & 0x3F_u64)
          end
          val
        end
      end

      def self.inspect(bytes : Bytes, filename : String? = nil) : AudioInfo
        info, loop_region, _ = parse_metadata(bytes)
        bytes_per_sample = Math.max(1, (info.bits_per_sample + 7) // 8)
        frames = info.total_samples
        duration_sec = info.sample_rate > 0 ? (frames.to_f64 / info.sample_rate.to_f64) : 0.0
        decoded_ram_bytes = frames * info.channels.to_i64 * bytes_per_sample.to_i64
        bitrate_bps = duration_sec > 0.0 ? ((bytes.size.to_f64 * 8.0) / duration_sec).round.to_i64 : nil
        clamped_loop = clamp_loop_region(loop_region, frames)

        AudioInfo.new(
          format: Format::FLAC,
          channels: info.channels,
          sample_rate: info.sample_rate,
          bit_depth: info.bits_per_sample,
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
        stream_info, _, audio_offset = parse_metadata(bytes)
        reader = BitReader.new(bytes, audio_offset)

        cap_samples = if stream_info.total_samples > 0
                        Math.min(stream_info.total_samples * stream_info.channels.to_i64, 16_777_216_i64).to_i32
                      else
                        stream_info.sample_rate * stream_info.channels
                      end
        pcm_out = Array(Float32).new(cap_samples)

        max_ch = 8
        max_block = Math.max(65535, stream_info.max_block_size)
        ch_bufs = Array(Array(Int64)).new(max_ch) { Array(Int64).new(max_block, 0_i64) }

        until reader.eof?
          sync = reader.read_bits(15)
          raise FormatError.new("Invalid FLAC frame sync (got 0x#{sync.to_s(16)})") unless sync == 0x7FFC_u32
          _blocking = reader.read_bits(1)

          bs_code = reader.read_bits(4).to_i32
          sr_code = reader.read_bits(4).to_i32
          ch_assign = reader.read_bits(4).to_i32
          bps_code = reader.read_bits(3).to_i32
          reserved = reader.read_bits(1)
          raise FormatError.new("Invalid FLAC frame header reserved bit") unless reserved == 0_u32

          _frame_or_sample_num = reader.read_utf8_uint64

          block_size = case bs_code
                       when 0 then raise FormatError.new("Reserved FLAC block size code 0")
                       when 6 then reader.read_bits(8).to_i32 + 1
                       when 7 then reader.read_bits(16).to_i32 + 1
                       else        BLOCK_SIZE_TABLE[bs_code]
                       end

          _sample_rate = case sr_code
                         when  0 then stream_info.sample_rate
                         when 12 then reader.read_bits(8).to_i32 * 1000
                         when 13 then reader.read_bits(16).to_i32
                         when 14 then reader.read_bits(16).to_i32 * 10
                         when 15 then raise FormatError.new("Forbidden FLAC sample rate code 15")
                         else         SAMPLE_RATE_TABLE[sr_code]
                         end

          bps = bps_code == 0 ? stream_info.bits_per_sample : (BPS_TABLE[bps_code]? || raise FormatError.new("Reserved FLAC bit depth code #{bps_code}"))
          frame_channels = ch_assign >= 8 ? 2 : (ch_assign + 1)
          if frame_channels != stream_info.channels || ch_assign > 10
            raise FormatError.new("Unsupported FLAC channel assignment #{ch_assign} for #{stream_info.channels}ch stream")
          end

          _hdr_crc8 = reader.read_bits(8)

          frame_channels.times do |ch|
            sub_bps = bps
            if (ch_assign == 8 && ch == 1) || (ch_assign == 9 && ch == 0) || (ch_assign == 10 && ch == 1)
              sub_bps += 1
            end
            buf = ch_bufs[ch]
            buf.clear
            block_size.times { buf << 0_i64 } if buf.size < block_size
            decode_subframe(reader, block_size, sub_bps, buf)
          end

          # Channel decorrelation
          case ch_assign
          when 8 # left + side
            left = ch_bufs[0]
            side = ch_bufs[1]
            block_size.times { |idx| side[idx] = left[idx] - side[idx] }
          when 9 # side + right
            side = ch_bufs[0]
            right = ch_bufs[1]
            block_size.times { |idx| side[idx] = side[idx] + right[idx] }
          when 10 # mid + side
            mid_buf = ch_bufs[0]
            side_buf = ch_bufs[1]
            block_size.times do |idx|
              s = side_buf[idx]
              m = (mid_buf[idx] << 1) | (s & 1_i64)
              mid_buf[idx] = (m + s) >> 1
              side_buf[idx] = (m - s) >> 1
            end
          end

          reader.align_to_byte
          _frame_crc16 = reader.read_bits(16)

          scale = 1.0 / (1_i64 << (bps - 1)).to_f64
          f_idx = 0
          while f_idx < block_size
            ch = 0
            while ch < frame_channels
              pcm_out << (ch_bufs[ch][f_idx].to_f64 * scale).to_f32
              ch += 1
            end
            f_idx += 1
          end
        end

        slice = Slice(Float32).new(pcm_out.size)
        pcm_out.to_unsafe.copy_to(slice.to_unsafe, pcm_out.size)
        AudioBuffer.new(slice, stream_info.channels, stream_info.sample_rate)
      end

      private def self.decode_subframe(reader : BitReader, block_size : Int32, bps : Int32, out_buf : Array(Int64)) : Nil
        pad_zero = reader.read_bits(1)
        raise FormatError.new("Invalid FLAC subframe padding bit") unless pad_zero == 0_u32

        sf_type = reader.read_bits(6).to_i32
        has_wasted = reader.read_bits(1)
        wasted = has_wasted == 1_u32 ? (1 + reader.read_unary_zeros) : 0
        eff_bps = bps - wasted
        raise FormatError.new("Invalid FLAC wasted bit count (#{wasted} >= #{bps})") if eff_bps <= 0

        if sf_type == 0
          val = reader.read_bits_i64(eff_bps)
          block_size.times { |idx| out_buf[idx] = val }
        elsif sf_type == 1
          block_size.times { |idx| out_buf[idx] = reader.read_bits_i64(eff_bps) }
        elsif sf_type >= 8 && sf_type <= 12
          order = sf_type - 8
          raise FormatError.new("FLAC FIXED order #{order} exceeds block_size #{block_size}") if order > block_size
          order.times { |idx| out_buf[idx] = reader.read_bits_i64(eff_bps) }
          decode_residual(reader, block_size, order, out_buf)
          reconstruct_fixed(order, block_size, out_buf)
        elsif sf_type >= 32
          order = sf_type - 31
          raise FormatError.new("FLAC LPC order #{order} exceeds block_size #{block_size}") if order > block_size
          order.times { |idx| out_buf[idx] = reader.read_bits_i64(eff_bps) }
          qlp_prec = reader.read_bits(4).to_i32 + 1
          raise FormatError.new("Invalid FLAC LPC coefficient precision 16") if qlp_prec == 16
          qlp_shift = reader.read_bits_i64(5).to_i32
          raise FormatError.new("Negative FLAC LPC shift #{qlp_shift}") if qlp_shift < 0
          coeffs = Array(Int64).new(order) { reader.read_bits_i64(qlp_prec) }
          decode_residual(reader, block_size, order, out_buf)
          reconstruct_lpc(order, block_size, qlp_shift, coeffs, out_buf)
        else
          raise FormatError.new("Unsupported FLAC subframe type #{sf_type}")
        end

        if wasted > 0
          block_size.times { |idx| out_buf[idx] <<= wasted }
        end
      end

      private def self.decode_residual(reader : BitReader, block_size : Int32, order : Int32, out_buf : Array(Int64)) : Nil
        method = reader.read_bits(2).to_i32
        raise FormatError.new("Unsupported FLAC residual coding method #{method}") unless method == 0 || method == 1

        param_bits = method == 0 ? 4 : 5
        esc_param = method == 0 ? 15 : 31
        part_order = reader.read_bits(4).to_i32
        num_parts = 1 << part_order
        raise FormatError.new("Invalid FLAC partition order #{part_order}") if (block_size % num_parts) != 0

        part_base_samples = block_size >> part_order
        out_idx = order

        num_parts.times do |part|
          n_samples = part == 0 ? (part_base_samples - order) : part_base_samples
          raise FormatError.new("Invalid FLAC partition sample count #{n_samples}") if n_samples < 0

          param = reader.read_bits(param_bits).to_i32
          if param == esc_param
            raw_bps = reader.read_bits(5).to_i32
            if raw_bps == 0
              n_samples.times do
                out_buf[out_idx] = 0_i64
                out_idx += 1
              end
            else
              n_samples.times do
                out_buf[out_idx] = reader.read_bits_i64(raw_bps)
                out_idx += 1
              end
            end
          else
            n_samples.times do
              q = reader.read_unary_zeros.to_i64
              r = param > 0 ? reader.read_bits(param).to_i64 : 0_i64
              u = (q << param) | r
              out_buf[out_idx] = (u >> 1) ^ -(u & 1_i64)
              out_idx += 1
            end
          end
        end
      end

      private def self.reconstruct_fixed(order : Int32, block_size : Int32, out_buf : Array(Int64)) : Nil
        case order
        when 0
          # residual is the sample
        when 1
          (1...block_size).each { |idx| out_buf[idx] += out_buf[idx - 1] }
        when 2
          (2...block_size).each { |idx| out_buf[idx] += (out_buf[idx - 1] << 1) - out_buf[idx - 2] }
        when 3
          (3...block_size).each { |idx| out_buf[idx] += 3_i64 * (out_buf[idx - 1] - out_buf[idx - 2]) + out_buf[idx - 3] }
        when 4
          (4...block_size).each do |idx|
            out_buf[idx] += (out_buf[idx - 1] << 2) - 6_i64 * out_buf[idx - 2] + (out_buf[idx - 3] << 2) - out_buf[idx - 4]
          end
        end
      end

      private def self.reconstruct_lpc(
        order : Int32,
        block_size : Int32,
        shift : Int32,
        coeffs : Array(Int64),
        out_buf : Array(Int64),
      ) : Nil
        idx = order
        while idx < block_size
          sum = 0_i64
          c_idx = 0
          while c_idx < order
            sum += coeffs[c_idx] * out_buf[idx - c_idx - 1]
            c_idx += 1
          end
          out_buf[idx] += (sum >> shift)
          idx += 1
        end
      end

      private def self.clamp_loop_region(raw : LoopRegion?, frames : Int64) : LoopRegion?
        return unless lr = raw
        start_f = Math.min(lr.start_frame, frames)
        end_f = Math.min(lr.end_frame, frames)
        return if end_f < start_f
        LoopRegion.new(start_f, end_f)
      end

      private def self.parse_metadata(bytes : Bytes) : {StreamInfo, LoopRegion?, Int32}
        pos = skip_id3v2(bytes)
        if pos + 4 > bytes.size || bytes[pos, 4] != "fLaC".to_slice
          raise FormatError.new("Invalid FLAC signature (missing 'fLaC')")
        end
        pos += 4

        stream_info : StreamInfo? = nil
        loop_region : LoopRegion? = nil

        loop do
          raise FormatError.new("Truncated FLAC metadata block header") if pos + 4 > bytes.size
          hdr = bytes[pos]
          is_last = (hdr & 0x80_u8) != 0_u8
          block_type = (hdr & 0x7F_u8).to_i32
          block_len = (bytes[pos + 1].to_i32 << 16) | (bytes[pos + 2].to_i32 << 8) | bytes[pos + 3].to_i32
          pos += 4
          raise FormatError.new("Truncated FLAC metadata block body") if pos + block_len > bytes.size

          case block_type
          when 0 # STREAMINFO
            raise FormatError.new("Invalid FLAC STREAMINFO size #{block_len}") if block_len < 34
            min_bs = IO::ByteFormat::BigEndian.decode(UInt16, bytes[pos, 2]).to_i32
            max_bs = IO::ByteFormat::BigEndian.decode(UInt16, bytes[pos + 2, 2]).to_i32
            b10 = bytes[pos + 10].to_i64
            b11 = bytes[pos + 11].to_i64
            b12 = bytes[pos + 12].to_i64
            b13 = bytes[pos + 13].to_i64
            sample_rate = ((b10 << 12) | (b11 << 4) | (b12 >> 4)).to_i32
            channels = (((b12 >> 1) & 0x07_i64) + 1).to_i32
            bps = ((((b12 & 0x01_i64) << 4) | (b13 >> 4)) + 1).to_i32
            total_samples = ((b13 & 0x0F_i64) << 32) |
                            IO::ByteFormat::BigEndian.decode(UInt32, bytes[pos + 14, 4]).to_i64
            raise FormatError.new("Invalid FLAC sample_rate=#{sample_rate} or channels=#{channels}") if sample_rate <= 0 || channels <= 0
            stream_info = StreamInfo.new(min_bs, max_bs, sample_rate, channels, bps, total_samples)
          when 4 # VORBIS_COMMENT
            loop_region = parse_vorbis_comment_loop(bytes[pos, block_len]) || loop_region
          end

          pos += block_len
          break if is_last
        end

        parsed = stream_info || raise FormatError.new("FLAC file missing STREAMINFO block")
        {parsed, loop_region, pos}
      end

      private def self.parse_vorbis_comment_loop(data : Bytes) : LoopRegion?
        return if data.size < 8
        vendor_len = IO::ByteFormat::LittleEndian.decode(UInt32, data[0, 4]).to_i64
        pos = 4_i64 + vendor_len
        return if pos + 4 > data.size
        count = IO::ByteFormat::LittleEndian.decode(UInt32, data[pos.to_i32, 4]).to_i32
        pos += 4

        loop_start : Int64? = nil
        loop_length : Int64? = nil
        loop_end : Int64? = nil

        count.times do
          break if pos + 4 > data.size
          len = IO::ByteFormat::LittleEndian.decode(UInt32, data[pos.to_i32, 4]).to_i64
          pos += 4
          break if len < 0 || pos + len > data.size
          tag = String.new(data[pos.to_i32, len.to_i32])
          pos += len
          if eq_idx = tag.index('=')
            key = tag[0...eq_idx].strip.upcase
            val = tag[(eq_idx + 1)..].strip
            case key
            when "LOOPSTART"  then loop_start = val.to_i64?
            when "LOOPLENGTH" then loop_length = val.to_i64?
            when "LOOPEND"    then loop_end = val.to_i64?
            end
          end
        end

        start_f = loop_start
        return unless start_f && start_f >= 0
        end_f = if len_f = loop_length
                  start_f + len_f
                elsif e_f = loop_end
                  e_f
                end
        return unless end_f && end_f >= start_f
        LoopRegion.new(start_f, end_f)
      end

      private def self.skip_id3v2(bytes : Bytes) : Int32
        return 0 unless bytes.size >= 10 && bytes[0, 3] == "ID3".to_slice
        size = ((bytes[6].to_i32 & 0x7F) << 21) |
               ((bytes[7].to_i32 & 0x7F) << 14) |
               ((bytes[8].to_i32 & 0x7F) << 7) |
               (bytes[9].to_i32 & 0x7F)
        footer = (bytes[5] & 0x10_u8) != 0_u8 ? 10 : 0
        10 + size + footer
      end
    end
  end
end
