module Chime
  module Codec
    # Pure-Crystal MP3 frame/Xing/VBRI header inspector and `libmpg123` PCM decoder (opt out with `-Dwithout_mpg123`).
    module MP3
      private MPEG1_BITRATES = [0, 32, 40, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320, 0]
      private MPEG2_BITRATES = [0, 8, 16, 24, 32, 40, 48, 56, 64, 80, 96, 112, 128, 144, 160, 0]

      private SAMPLE_RATES_V1  = [44100, 48000, 32000]
      private SAMPLE_RATES_V2  = [22050, 24000, 16000]
      private SAMPLE_RATES_V25 = [11025, 12000, 8000]

      def self.decode_supported? : Bool
        {% unless flag?(:without_mpg123) %}
          true
        {% else %}
          false
        {% end %}
      end

      private record FrameHeader,
        mpeg1 : Bool,
        channels : Int32,
        sample_rate : Int32,
        bitrate_bps : Int64,
        samples_per_frame : Int32,
        frame_size : Int32,
        side_info_offset : Int32

      {% unless flag?(:without_mpg123) %}
        @[Link("mpg123")]
        lib LibMpg123
          alias Handle = Void*

          OK         =     0
          NEED_MORE  =   -10
          NEW_FORMAT =   -11
          DONE       =   -12
          ADD_FLAGS  =     2
          QUIET      =  0x20
          ENC_FLOAT  = 0x200

          fun mpg123_init : Int32
          fun mpg123_new(decoder : UInt8*, error : Int32*) : Handle
          fun mpg123_delete(mh : Handle) : Void
          fun mpg123_param(mh : Handle, type : Int32, value : LibC::Long, fvalue : Float64) : Int32
          fun mpg123_open_feed(mh : Handle) : Int32
          fun mpg123_close(mh : Handle) : Int32
          fun mpg123_format_none(mh : Handle) : Int32
          fun mpg123_format(mh : Handle, rate : LibC::Long, channels : Int32, encodings : Int32) : Int32
          fun mpg123_getformat(mh : Handle, rate : LibC::Long*, channels : Int32*, encoding : Int32*) : Int32
          fun mpg123_feed(mh : Handle, inbuf : UInt8*, size : LibC::SizeT) : Int32
          fun mpg123_read(mh : Handle, outmemory : UInt8*, outmemsize : LibC::SizeT, done : LibC::SizeT*) : Int32
        end

        @@mpg123_init_guard = Atomic(Int32).new(0)
        @@mpg123_init_done = Atomic(Int32).new(0)

        private def self.ensure_mpg123_init : Nil
          return if @@mpg123_init_done.get == 1
          while !@@mpg123_init_guard.compare_and_set(0, 1)[1]
            Fiber.yield
          end
          begin
            if @@mpg123_init_done.get == 0
              rc = LibMpg123.mpg123_init
              raise CodecError.new("mpg123_init failed (err=#{rc})") unless rc == LibMpg123::OK
              @@mpg123_init_done.set(1)
            end
          ensure
            @@mpg123_init_guard.set(0)
          end
        end
      {% end %}

      def self.inspect(bytes : Bytes, filename : String? = nil) : AudioInfo
        pos = skip_id3v2(bytes)
        first_pos, first = find_first_frame(bytes, pos)

        total_pcm_frames : Int64
        avg_bitrate : Int64

        if xing_frames = parse_xing_or_vbri(bytes, first_pos, first)
          total_pcm_frames = xing_frames.to_i64 * first.samples_per_frame.to_i64
          dur = first.sample_rate > 0 ? (total_pcm_frames.to_f64 / first.sample_rate.to_f64) : 0.0
          payload_bytes = Math.max(0_i64, bytes.size.to_i64 - first_pos.to_i64)
          avg_bitrate = dur > 0.0 ? ((payload_bytes.to_f64 * 8.0) / dur).round.to_i64 : first.bitrate_bps
        else
          frame_count = 0_i64
          bitrate_sum = 0_i64
          cur = first_pos
          while cur + 4 <= bytes.size
            if hdr = parse_frame_header(bytes, cur)
              frame_count += 1
              bitrate_sum += hdr.bitrate_bps
              cur += hdr.frame_size
            else
              break
            end
          end
          frame_count = 1_i64 if frame_count == 0
          total_pcm_frames = frame_count * first.samples_per_frame.to_i64
          avg_bitrate = bitrate_sum > 0 ? (bitrate_sum // frame_count) : first.bitrate_bps
        end

        duration_sec = first.sample_rate > 0 ? (total_pcm_frames.to_f64 / first.sample_rate.to_f64) : 0.0
        decoded_ram_bytes = total_pcm_frames * first.channels.to_i64 * 2_i64

        AudioInfo.new(
          format: Format::MP3,
          channels: first.channels,
          sample_rate: first.sample_rate,
          bit_depth: 16,
          frames: total_pcm_frames,
          duration_sec: duration_sec,
          file_size: bytes.size.to_i64,
          decoded_ram_bytes: decoded_ram_bytes,
          path: filename,
          bitrate_bps: avg_bitrate
        )
      end

      def self.decode(bytes : Bytes) : AudioBuffer
        {% unless flag?(:without_mpg123) %}
          ensure_mpg123_init
          err = 0
          mh = LibMpg123.mpg123_new(Pointer(UInt8).null, pointerof(err))
          raise CodecError.new("mpg123_new failed (err=#{err})") if mh.null?

          begin
            LibMpg123.mpg123_param(mh, LibMpg123::ADD_FLAGS, LibMpg123::QUIET, 0.0)
            LibMpg123.mpg123_format_none(mh)
            [8000, 11025, 12000, 16000, 22050, 24000, 32000, 44100, 48000].each do |rate|
              LibMpg123.mpg123_format(mh, LibC::Long.new(rate), 3, LibMpg123::ENC_FLOAT)
            end

            rc = LibMpg123.mpg123_open_feed(mh)
            raise CodecError.new("mpg123_open_feed failed (err=#{rc})") unless rc == LibMpg123::OK

            rc = LibMpg123.mpg123_feed(mh, bytes.to_unsafe, LibC::SizeT.new(bytes.size))
            raise CodecError.new("mpg123_feed failed (err=#{rc})") unless rc == LibMpg123::OK

            rate_c = LibC::Long.new(0)
            channels = 0
            encoding = 0
            has_format = false
            pcm_bytes = IO::Memory.new
            chunk = Slice(UInt8).new(16384)
            out_done = LibC::SizeT.new(0)

            loop do
              rc = LibMpg123.mpg123_read(mh, chunk.to_unsafe, LibC::SizeT.new(chunk.size), pointerof(out_done))
              if out_done > 0
                pcm_bytes.write(chunk[0, out_done.to_i32])
              end

              if rc == LibMpg123::NEW_FORMAT
                LibMpg123.mpg123_getformat(mh, pointerof(rate_c), pointerof(channels), pointerof(encoding))
                has_format = true
              elsif rc == LibMpg123::DONE || rc == LibMpg123::NEED_MORE
                break
              elsif rc != LibMpg123::OK
                raise CodecError.new("mpg123_read failed (err=#{rc})")
              end
            end

            unless has_format
              LibMpg123.mpg123_getformat(mh, pointerof(rate_c), pointerof(channels), pointerof(encoding))
            end

            sr = rate_c.to_i32
            raise FormatError.new("MP3 stream missing audio format") if sr <= 0 || channels <= 0

            raw = pcm_bytes.to_slice
            num_floats = raw.size // 4
            samples = Slice(Float32).new(num_floats)
            num_floats.times do |idx|
              samples[idx] = IO::ByteFormat::LittleEndian.decode(Float32, raw[idx * 4, 4])
            end

            AudioBuffer.new(samples, channels, sr)
          ensure
            LibMpg123.mpg123_close(mh)
            LibMpg123.mpg123_delete(mh)
          end
        {% else %}
          _ = bytes
          raise FormatError.new("MP3 PCM decoding disabled via -Dwithout_mpg123")
        {% end %}
      end

      private def self.skip_id3v2(bytes : Bytes) : Int32
        return 0 unless bytes.size >= 10 && bytes[0, 3] == "ID3".to_slice
        size = ((bytes[6].to_i32 & 0x7F) << 21) |
               ((bytes[7].to_i32 & 0x7F) << 14) |
               ((bytes[8].to_i32 & 0x7F) << 7) |
               (bytes[9].to_i32 & 0x7F)
        footer = (bytes[5] & 0x10_u8) != 0_u8 ? 10 : 0
        Math.min(bytes.size, 10 + size + footer)
      end

      private def self.find_first_frame(bytes : Bytes, start_pos : Int32) : {Int32, FrameHeader}
        pos = start_pos
        limit = Math.min(bytes.size - 4, start_pos + 65536)
        while pos <= limit
          if hdr = parse_frame_header(bytes, pos)
            return {pos, hdr}
          end
          pos += 1
        end
        raise FormatError.new("No valid MPEG Layer III frame found in MP3 stream")
      end

      private def self.parse_frame_header(bytes : Bytes, pos : Int32) : FrameHeader?
        return if pos + 4 > bytes.size
        b0 = bytes[pos]
        b1 = bytes[pos + 1]
        b2 = bytes[pos + 2]
        b3 = bytes[pos + 3]

        return unless b0 == 0xFF_u8 && (b1 & 0xE0_u8) == 0xE0_u8

        version_id = (b1 >> 3) & 0x03_u8
        layer_id = (b1 >> 1) & 0x03_u8
        bitrate_idx = ((b2 >> 4) & 0x0F_u8).to_i32
        sr_idx = ((b2 >> 2) & 0x03_u8).to_i32
        padding = ((b2 >> 1) & 0x01_u8).to_i32
        channel_mode = (b3 >> 6) & 0x03_u8

        return if version_id == 1_u8 || layer_id != 1_u8 || bitrate_idx == 0 || bitrate_idx == 15 || sr_idx == 3

        mpeg1 = version_id == 3_u8
        sample_rate = case version_id
                      when 3_u8 then SAMPLE_RATES_V1[sr_idx]
                      when 2_u8 then SAMPLE_RATES_V2[sr_idx]
                      else           SAMPLE_RATES_V25[sr_idx]
                      end

        bitrate_kbps = mpeg1 ? MPEG1_BITRATES[bitrate_idx] : MPEG2_BITRATES[bitrate_idx]
        bitrate_bps = bitrate_kbps.to_i64 * 1000_i64
        channels = channel_mode == 3_u8 ? 1 : 2
        samples_per_frame = mpeg1 ? 1152 : 576
        frame_size = ((samples_per_frame // 8) * bitrate_bps.to_i32) // sample_rate + padding
        return if frame_size < 4

        side_info_offset = if mpeg1
                             channels == 1 ? 21 : 36
                           else
                             channels == 1 ? 13 : 21
                           end

        FrameHeader.new(mpeg1, channels, sample_rate, bitrate_bps, samples_per_frame, frame_size, side_info_offset)
      end

      private def self.parse_xing_or_vbri(bytes : Bytes, frame_pos : Int32, hdr : FrameHeader) : UInt32?
        xing_pos = frame_pos + hdr.side_info_offset
        if xing_pos + 12 <= bytes.size
          tag = String.new(bytes[xing_pos, 4])
          if tag == "Xing" || tag == "Info"
            flags = IO::ByteFormat::BigEndian.decode(UInt32, bytes[xing_pos + 4, 4])
            if (flags & 0x01_u32) != 0_u32
              return IO::ByteFormat::BigEndian.decode(UInt32, bytes[xing_pos + 8, 4])
            end
          end
        end

        vbri_pos = frame_pos + 36
        if vbri_pos + 18 <= bytes.size && bytes[vbri_pos, 4] == "VBRI".to_slice
          return IO::ByteFormat::BigEndian.decode(UInt32, bytes[vbri_pos + 14, 4])
        end

        nil
      end
    end
  end
end
