module Chime
  module Codec
    # Pure-Crystal QOA (Quite OK Audio) container parser and LMS decoder.
    module QOA
      private MAGIC          = "qoaf".to_slice
      private MAX_FRAME_LEN  = 256
      private SLICE_LEN      =  20
      private LMS_LEN        =   4
      private QUANT_DEQUANTS = [0.75, -0.75, 2.5, -2.5, 4.5, -4.5, 7.0, -7.0]

      private DEQUANT_TABLE = StaticArray(StaticArray(Int32, 8), 16).new do |scale_idx|
        sf = ((scale_idx + 1).to_f64 ** 2.75).round.to_i32
        StaticArray(Int32, 8).new do |quant_idx|
          scaled = QUANT_DEQUANTS[quant_idx] * sf
          scaled >= 0.0 ? (scaled + 0.5).floor.to_i32 : -((-scaled) + 0.5).floor.to_i32
        end
      end

      private record FrameHeader,
        channels : Int32,
        sample_rate : Int32,
        fsamples : Int32,
        fsize : Int32

      def self.inspect(bytes : Bytes, filename : String? = nil) : AudioInfo
        raise FormatError.new("Truncated QOA header#{filename ? " in '#{filename}'" : ""}") if bytes.size < 16
        unless bytes[0, 4] == MAGIC
          raise FormatError.new("Invalid QOA magic#{filename ? " in '#{filename}'" : ""}")
        end

        header_samples = IO::ByteFormat::BigEndian.decode(UInt32, bytes[4, 4]).to_i64
        first = parse_frame_header(bytes, 8, filename)

        frames = if header_samples > 0
                   header_samples
                 else
                   total = 0_i64
                   pos = 8
                   while pos + 8 <= bytes.size
                     fh = parse_frame_header(bytes, pos, filename)
                     break if fh.fsize <= 0 || pos + fh.fsize > bytes.size
                     total += fh.fsamples.to_i64
                     pos += fh.fsize
                   end
                   total
                 end

        sr = first.sample_rate
        ch = first.channels
        duration = sr > 0 ? frames.to_f64 / sr.to_f64 : 0.0
        bitrate_bps = duration > 0.0 ? ((bytes.size.to_f64 * 8.0) / duration).round.to_i64 : nil
        decoded_ram = frames * ch.to_i64 * 2_i64

        AudioInfo.new(
          format: Format::QOA,
          channels: ch,
          sample_rate: sr,
          bit_depth: 16,
          frames: frames,
          duration_sec: duration,
          bitrate_bps: bitrate_bps,
          file_size: bytes.size.to_i64,
          decoded_ram_bytes: decoded_ram,
          path: filename
        )
      end

      def self.decode(bytes : Bytes) : AudioBuffer
        raise FormatError.new("Truncated QOA file") if bytes.size < 16
        raise FormatError.new("Invalid QOA magic") unless bytes[0, 4] == MAGIC

        header_samples = IO::ByteFormat::BigEndian.decode(UInt32, bytes[4, 4]).to_i64
        first = parse_frame_header(bytes, 8, nil)
        channels = first.channels
        sample_rate = first.sample_rate

        pos = 8
        total_frames = 0_i64
        frames_list = [] of FrameHeader
        offsets = [] of Int32
        while pos + 8 <= bytes.size
          fh = parse_frame_header(bytes, pos, nil)
          if fh.channels != channels || fh.sample_rate != sample_rate
            raise FormatError.new("QOA streams with mid-file channel or sample-rate changes are unsupported")
          end
          if fh.fsize < 8 + channels * 16 || pos + fh.fsize > bytes.size
            raise FormatError.new("Truncated QOA frame at offset #{pos}")
          end
          frames_list << fh
          offsets << pos
          total_frames += fh.fsamples.to_i64
          pos += fh.fsize
        end

        out_frames = header_samples > 0 ? Math.min(header_samples, total_frames) : total_frames
        out_count = (out_frames * channels.to_i64).to_i32
        samples = Slice(Float32).new(out_count, 0.0_f32)
        history = Slice(Int32).new(channels * LMS_LEN, 0)
        weights = Slice(Int32).new(channels * LMS_LEN, 0)

        frame_cursor = 0
        frames_list.each_with_index do |frame_hdr, f_idx|
          f_off = offsets[f_idx] + 8
          channels.times do |ch_idx|
            h_off = f_off + ch_idx * 16
            LMS_LEN.times do |tap|
              history[ch_idx * LMS_LEN + tap] = IO::ByteFormat::BigEndian.decode(Int16, bytes[h_off + tap * 2, 2]).to_i32
              weights[ch_idx * LMS_LEN + tap] = IO::ByteFormat::BigEndian.decode(Int16, bytes[h_off + 8 + tap * 2, 2]).to_i32
            end
          end

          slice_off = f_off + channels * 16
          sample_idx = 0
          while sample_idx < frame_hdr.fsamples
            break if frame_cursor + sample_idx >= out_frames
            block_len = Math.min(SLICE_LEN, frame_hdr.fsamples - sample_idx)

            channels.times do |ch_idx|
              if slice_off + 8 > offsets[f_idx] + frame_hdr.fsize
                raise FormatError.new("Truncated QOA slice at offset #{slice_off}")
              end
              packed = IO::ByteFormat::BigEndian.decode(UInt64, bytes[slice_off, 8])
              slice_off += 8

              sf_quant = ((packed >> 60) & 0xF_u64).to_i32
              lms_base = ch_idx * LMS_LEN

              block_len.times do |step|
                out_frame = frame_cursor + sample_idx + step
                break if out_frame >= out_frames

                pred = 0
                LMS_LEN.times do |tap|
                  pred += weights[lms_base + tap] * history[lms_base + tap]
                end
                pred >>= 13

                shift = (19 - step) * 3
                quantized = ((packed >> shift) & 0x7_u64).to_i32
                dequantized = DEQUANT_TABLE[sf_quant][quantized]
                reconstructed = (pred + dequantized).clamp(-32768, 32767)

                delta = dequantized >> 4
                LMS_LEN.times do |tap|
                  weights[lms_base + tap] += history[lms_base + tap] < 0 ? -delta : delta
                end
                (LMS_LEN - 1).times do |tap|
                  history[lms_base + tap] = history[lms_base + tap + 1]
                end
                history[lms_base + 3] = reconstructed

                samples[out_frame * channels + ch_idx] = reconstructed.to_f32 / 32768.0_f32
              end
            end

            sample_idx += SLICE_LEN
          end

          frame_cursor += frame_hdr.fsamples
        end

        AudioBuffer.new(samples, channels, sample_rate)
      end

      private def self.parse_frame_header(bytes : Bytes, offset : Int32, filename : String?) : FrameHeader
        raise FormatError.new("Truncated QOA frame header#{filename ? " in '#{filename}'" : ""}") if offset + 8 > bytes.size
        channels = bytes[offset].to_i32
        sr = (bytes[offset + 1].to_i32 << 16) | (bytes[offset + 2].to_i32 << 8) | bytes[offset + 3].to_i32
        fsamples = IO::ByteFormat::BigEndian.decode(UInt16, bytes[offset + 4, 2]).to_i32
        fsize = IO::ByteFormat::BigEndian.decode(UInt16, bytes[offset + 6, 2]).to_i32
        if channels < 1 || channels > 8 || sr < 1 || fsamples < 1 || fsamples > MAX_FRAME_LEN * SLICE_LEN
          raise FormatError.new("Invalid QOA frame header (ch=#{channels}, sr=#{sr}, fsamples=#{fsamples})")
        end
        FrameHeader.new(channels: channels, sample_rate: sr, fsamples: fsamples, fsize: fsize)
      end
    end
  end
end
