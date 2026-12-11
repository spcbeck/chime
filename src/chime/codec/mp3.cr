require "random/secure"

module Chime
  module Codec
    # Pure-Crystal MP3 frame/Xing/VBRI/LAME header inspector, `libmpg123` PCM decoder (opt out with `-Dwithout_mpg123`),
    # and `libmp3lame` encoder (opt out with `-Dwithout_lame`, falling back to `lame`/`ffmpeg` CLI).
    module MP3
      DEFAULT_LAME_QUALITY = 3

      private MPEG1_BITRATES = [0, 32, 40, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320, 0]
      private MPEG2_BITRATES = [0, 8, 16, 24, 32, 40, 48, 56, 64, 80, 96, 112, 128, 144, 160, 0]

      private MPEG1_VALID_BITRATES = [32, 40, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320]
      private MPEG2_VALID_BITRATES = [8, 16, 24, 32, 40, 48, 56, 64, 80, 96, 112, 128, 144, 160]
      private MPEG_SAMPLE_RATES    = {8000, 11025, 12000, 16000, 22050, 24000, 32000, 44100, 48000}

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

      def self.encode_supported? : Bool
        {% unless flag?(:without_lame) %}
          true
        {% else %}
          !Process.find_executable("lame").nil? || !Process.find_executable("ffmpeg").nil?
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

      private record XingInfo,
        frames : UInt32,
        encoder_delay : Int32,
        encoder_padding : Int32,
        has_gapless : Bool

      {% unless flag?(:without_lame) %}
        @[Link("mp3lame")]
        lib LibMp3Lame
          alias Handle = Void*
          alias ReportCallback = (LibC::Char*, Void*) -> Nil

          VBR_OFF      = 0
          VBR_MTRH     = 4
          STEREO       = 0
          JOINT_STEREO = 1
          MONO         = 3

          fun lame_init : Handle
          fun lame_close(gfp : Handle) : Int32
          fun lame_set_num_samples(gfp : Handle, samples : LibC::ULong) : Int32
          fun lame_set_in_samplerate(gfp : Handle, sr : Int32) : Int32
          fun lame_set_out_samplerate(gfp : Handle, sr : Int32) : Int32
          fun lame_set_num_channels(gfp : Handle, ch : Int32) : Int32
          fun lame_set_mode(gfp : Handle, mode : Int32) : Int32
          fun lame_set_quality(gfp : Handle, q : Int32) : Int32
          fun lame_set_VBR(gfp : Handle, mode : Int32) : Int32
          fun lame_set_VBR_quality(gfp : Handle, q : Float32) : Int32
          fun lame_set_brate(gfp : Handle, brate : Int32) : Int32
          fun lame_set_bWriteVbrTag(gfp : Handle, flag : Int32) : Int32
          fun lame_set_findReplayGain(gfp : Handle, flag : Int32) : Int32
          fun lame_set_errorf(gfp : Handle, fn : ReportCallback) : Int32
          fun lame_set_debugf(gfp : Handle, fn : ReportCallback) : Int32
          fun lame_set_msgf(gfp : Handle, fn : ReportCallback) : Int32
          fun lame_init_params(gfp : Handle) : Int32
          fun lame_encode_buffer_ieee_float(gfp : Handle, pcm_l : Float32*, pcm_r : Float32*, nsamples : Int32, mp3buf : UInt8*, mp3buf_size : Int32) : Int32
          fun lame_encode_buffer_interleaved_ieee_float(gfp : Handle, pcm : Float32*, nsamples : Int32, mp3buf : UInt8*, mp3buf_size : Int32) : Int32
          fun lame_encode_flush(gfp : Handle, mp3buf : UInt8*, size : Int32) : Int32
          fun lame_get_lametag_frame(gfp : Handle, buffer : UInt8*, size : LibC::SizeT) : LibC::SizeT
        end

        private SILENT_REPORT = ->(_fmt : LibC::Char*, _ap : Void*) { }
      {% end %}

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

        @@mpg123_mutex = Sync::Mutex.new
        @@mpg123_initialized = false

        private def self.ensure_mpg123_init : Nil
          return if @@mpg123_initialized
          rc = LibMpg123.mpg123_init
          raise CodecError.new("mpg123_init failed (err=#{rc})") unless rc == LibMpg123::OK
          @@mpg123_initialized = true
        end
      {% end %}

      def self.inspect(bytes : Bytes, filename : String? = nil) : AudioInfo
        pos = Format.id3v2_payload_offset(bytes)
        first_pos, first = find_first_frame(bytes, pos)

        total_pcm_frames : Int64
        avg_bitrate : Int64

        if xing = parse_xing_or_vbri(bytes, first_pos, first)
          raw_pcm_frames = xing.frames.to_i64 * first.samples_per_frame.to_i64
          total_pcm_frames = if xing.has_gapless
                               Math.max(0_i64, raw_pcm_frames - xing.encoder_delay.to_i64 - xing.encoder_padding.to_i64)
                             else
                               raw_pcm_frames
                             end
          dur = first.sample_rate > 0 ? (total_pcm_frames.to_f64 / first.sample_rate.to_f64) : 0.0
          payload_offset = xing.has_gapless && bytes.size > first_pos + first.frame_size ? (first_pos + first.frame_size) : first_pos
          payload_bytes = Math.max(0_i64, bytes.size.to_i64 - payload_offset.to_i64)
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

      # Returns extra decoder silence padding (in ms) for MP3 files that lack LAME/Lavc gapless
      # encoder-delay/padding metadata; returns `0.0` when gapless metadata is present.
      def self.uncompensated_padding_ms(bytes : Bytes) : Float64
        pos = Format.id3v2_payload_offset(bytes)
        first_pos, first = find_first_frame(bytes, pos)
        if xing = parse_xing_or_vbri(bytes, first_pos, first)
          return 0.0 if xing.has_gapless
        end
        return 0.0 if first.sample_rate <= 0
        (first.samples_per_frame.to_f64 / first.sample_rate.to_f64) * 1000.0
      rescue FormatError
        0.0
      end

      def self.encode(
        buffer : AudioBuffer,
        io : IO,
        quality : Float32 = 0.6_f32,
        bitrate : Int32? = nil,
        mp3_quality : Int32 = DEFAULT_LAME_QUALITY,
      ) : Nil
        if quality < -0.1_f32 || quality > 1.0_f32
          raise ValidationError.new("MP3 quality must be in [-0.1, 1.0] (got #{quality})")
        end
        if mp3_quality < 0 || mp3_quality > 9
          raise ValidationError.new("MP3 algorithm quality must be in [0, 9] (got #{mp3_quality})")
        end
        if br = bitrate
          if br < 8 || br > 320
            raise ValidationError.new("MP3 bitrate must be in [8, 320] kbps (got #{br})")
          end
        end
        unless buffer.channels.in?(1, 2)
          raise ValidationError.new("MP3 encoding supports 1 or 2 channels (got #{buffer.channels})")
        end
        if buffer.sample_rate <= 0
          raise ValidationError.new("MP3 sample_rate must be > 0 (got #{buffer.sample_rate})")
        end

        {% unless flag?(:without_lame) %}
          encode_with_libmp3lame(buffer, io, quality, bitrate, mp3_quality)
        {% else %}
          encode_with_cli(buffer, io, quality, bitrate, mp3_quality)
        {% end %}
      end

      private def self.quality_to_vbr(quality : Float32) : Float32
        ((1.0_f32 - quality.clamp(0.0_f32, 1.0_f32)) * 9.0_f32).clamp(0.0_f32, 9.0_f32)
      end

      private def self.nearest_mpeg_bitrate(kbps : Int32, sample_rate : Int32) : Int32
        table = sample_rate >= 32000 ? MPEG1_VALID_BITRATES : MPEG2_VALID_BITRATES
        table.min_by { |cand| (cand - kbps).abs }
      end

      {% unless flag?(:without_lame) %}
        private def self.encode_with_libmp3lame(
          buffer : AudioBuffer,
          io : IO,
          quality : Float32,
          bitrate : Int32?,
          mp3_quality : Int32,
        ) : Nil
          gfp = LibMp3Lame.lame_init
          raise CodecError.new("lame_init failed") if gfp.null?

          begin
            LibMp3Lame.lame_set_errorf(gfp, SILENT_REPORT)
            LibMp3Lame.lame_set_debugf(gfp, SILENT_REPORT)
            LibMp3Lame.lame_set_msgf(gfp, SILENT_REPORT)

            LibMp3Lame.lame_set_num_samples(gfp, LibC::ULong.new(buffer.frames))
            LibMp3Lame.lame_set_in_samplerate(gfp, buffer.sample_rate)
            out_sr = MPEG_SAMPLE_RATES.includes?(buffer.sample_rate) ? buffer.sample_rate : 0
            LibMp3Lame.lame_set_out_samplerate(gfp, out_sr)
            LibMp3Lame.lame_set_num_channels(gfp, buffer.channels)
            LibMp3Lame.lame_set_mode(gfp, buffer.channels == 1 ? LibMp3Lame::MONO : LibMp3Lame::JOINT_STEREO)
            LibMp3Lame.lame_set_quality(gfp, mp3_quality)
            LibMp3Lame.lame_set_bWriteVbrTag(gfp, 1)
            LibMp3Lame.lame_set_findReplayGain(gfp, 0)

            if br = bitrate
              LibMp3Lame.lame_set_VBR(gfp, LibMp3Lame::VBR_OFF)
              LibMp3Lame.lame_set_brate(gfp, nearest_mpeg_bitrate(br, buffer.sample_rate))
            else
              LibMp3Lame.lame_set_VBR(gfp, LibMp3Lame::VBR_MTRH)
              LibMp3Lame.lame_set_VBR_quality(gfp, quality_to_vbr(quality))
            end

            rc = LibMp3Lame.lame_init_params(gfp)
            raise CodecError.new("lame_init_params failed (err=#{rc}) for #{buffer.channels}ch @ #{buffer.sample_rate}Hz") if rc < 0

            mem = IO::Memory.new
            chunk = 4096
            mp3buf = Bytes.new((1.25 * chunk + 7200).to_i32)
            samples_ptr = buffer.samples.to_unsafe
            total_frames = buffer.frames
            offset = 0

            while offset < total_frames
              todo = Math.min(chunk, total_frames - offset)
              encoded = if buffer.channels == 1
                          LibMp3Lame.lame_encode_buffer_ieee_float(
                            gfp,
                            samples_ptr + offset,
                            Pointer(Float32).null,
                            todo,
                            mp3buf.to_unsafe,
                            mp3buf.size
                          )
                        else
                          LibMp3Lame.lame_encode_buffer_interleaved_ieee_float(
                            gfp,
                            samples_ptr + (offset * 2),
                            todo,
                            mp3buf.to_unsafe,
                            mp3buf.size
                          )
                        end
              raise CodecError.new("lame_encode_buffer failed (err=#{encoded})") if encoded < 0
              mem.write(mp3buf[0, encoded]) if encoded > 0
              offset += todo
            end

            flushed = LibMp3Lame.lame_encode_flush(gfp, mp3buf.to_unsafe, mp3buf.size)
            raise CodecError.new("lame_encode_flush failed (err=#{flushed})") if flushed < 0
            mem.write(mp3buf[0, flushed]) if flushed > 0

            raw = mem.to_slice
            tag_size = LibMp3Lame.lame_get_lametag_frame(gfp, Pointer(UInt8).null, LibC::SizeT.new(0)).to_i32
            if tag_size > 0 && raw.size >= 4
              tag = Bytes.new(tag_size)
              written = LibMp3Lame.lame_get_lametag_frame(gfp, tag.to_unsafe, LibC::SizeT.new(tag_size)).to_i32
              if written > 0 && written <= tag_size
                if first_hdr = parse_frame_header(raw, 0)
                  if first_hdr.frame_size == written
                    tag[0, written].copy_to(raw[0, written])
                    io.write(raw)
                    return
                  elsif first_hdr.frame_size <= raw.size
                    io.write(tag[0, written])
                    io.write(raw[first_hdr.frame_size..])
                    return
                  end
                end
              end
            end

            io.write(raw)
          ensure
            LibMp3Lame.lame_close(gfp)
          end
        end
      {% else %}
        private def self.encode_with_cli(
          buffer : AudioBuffer,
          io : IO,
          quality : Float32,
          bitrate : Int32?,
          mp3_quality : Int32,
        ) : Nil
          lame_bin = Process.find_executable("lame")
          ffmpeg_bin = lame_bin ? nil : Process.find_executable("ffmpeg")
          unless lame_bin || ffmpeg_bin
            raise CodecError.new("MP3 encoding unavailable: built with -Dwithout_lame and neither 'lame' nor 'ffmpeg' was found on PATH")
          end

          token = Random::Secure.hex(8)
          tmp_wav = File.join(Dir.tempdir, "chime-mp3-#{token}.wav")
          tmp_mp3 = File.join(Dir.tempdir, "chime-mp3-#{token}.mp3")

          begin
            File.open(tmp_wav, "wb") do |wav_io|
              WAV.encode(buffer, wav_io, bit_depth: 24)
            end

            args = [] of String
            bin = if lbin = lame_bin
                    args << "--silent"
                    args << "-q" << mp3_quality.to_s
                    if br = bitrate
                      args << "-b" << nearest_mpeg_bitrate(br, buffer.sample_rate).to_s
                    else
                      args << "-V" << quality_to_vbr(quality).round(1).to_s
                    end
                    if MPEG_SAMPLE_RATES.includes?(buffer.sample_rate)
                      args << "--resample" << (buffer.sample_rate.to_f64 / 1000.0).to_s
                    end
                    args << "-m" << (buffer.channels == 1 ? "m" : "j")
                    args << tmp_wav << tmp_mp3
                    lbin
                  else
                    fbin = ffmpeg_bin
                    raise CodecError.new("MP3 encoder binary missing") unless fbin
                    args << "-y" << "-v" << "error" << "-i" << tmp_wav
                    args << "-c:a" << "libmp3lame" << "-compression_level" << mp3_quality.to_s << "-write_xing" << "1" << "-id3v2_version" << "0"
                    if br = bitrate
                      args << "-b:a" << "#{nearest_mpeg_bitrate(br, buffer.sample_rate)}k"
                    else
                      args << "-q:a" << quality_to_vbr(quality).round(1).to_s
                    end
                    if MPEG_SAMPLE_RATES.includes?(buffer.sample_rate)
                      args << "-ar" << buffer.sample_rate.to_s
                    end
                    args << "-ac" << buffer.channels.to_s
                    args << tmp_mp3
                    fbin
                  end

            err_io = IO::Memory.new
            status = Process.run(bin, args, error: err_io)
            unless status.success?
              msg = err_io.to_s.strip
              raise CodecError.new("MP3 encoder '#{File.basename(bin)}' failed (exit=#{status.exit_code})#{msg.empty? ? "" : ": #{msg}"}")
            end

            File.open(tmp_mp3, "rb") { |mp3_io| IO.copy(mp3_io, io) }
          ensure
            File.delete(tmp_wav) if File.file?(tmp_wav)
            File.delete(tmp_mp3) if File.file?(tmp_mp3)
          end
        end
      {% end %}

      def self.decode(bytes : Bytes) : AudioBuffer
        {% unless flag?(:without_mpg123) %}
          err = 0
          mh = @@mpg123_mutex.synchronize do
            ensure_mpg123_init
            LibMpg123.mpg123_new(Pointer(UInt8).null, pointerof(err))
          end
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
            prev_rate = 0
            prev_channels = 0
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
                cur_rate = rate_c.to_i32
                if has_format && (channels != prev_channels || cur_rate != prev_rate)
                  raise FormatError.new("MP3 stream changed format mid-stream from #{prev_channels}ch/#{prev_rate}Hz to #{channels}ch/#{cur_rate}Hz")
                end
                prev_channels = channels
                prev_rate = cur_rate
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
            if num_floats > 0
              raw.to_unsafe.as(Float32*).copy_to(samples.to_unsafe, num_floats)
            end

            AudioBuffer.new(samples, channels, sr)
          ensure
            @@mpg123_mutex.synchronize do
              LibMpg123.mpg123_close(mh)
              LibMpg123.mpg123_delete(mh)
            end
          end
        {% else %}
          _ = bytes
          raise FormatError.new("MP3 PCM decoding disabled via -Dwithout_mpg123")
        {% end %}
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

      private def self.parse_xing_or_vbri(bytes : Bytes, frame_pos : Int32, hdr : FrameHeader) : XingInfo?
        xing_pos = frame_pos + hdr.side_info_offset
        if xing_pos + 12 <= bytes.size
          tag = String.new(bytes[xing_pos, 4])
          if tag == "Xing" || tag == "Info"
            flags = IO::ByteFormat::BigEndian.decode(UInt32, bytes[xing_pos + 4, 4])
            if (flags & 0x01_u32) != 0_u32
              frames = IO::ByteFormat::BigEndian.decode(UInt32, bytes[xing_pos + 8, 4])
              cursor = xing_pos + 12
              cursor += 4 if (flags & 0x02_u32) != 0_u32
              cursor += 100 if (flags & 0x04_u32) != 0_u32
              cursor += 4 if (flags & 0x08_u32) != 0_u32

              frame_end = Math.min(bytes.size, frame_pos + hdr.frame_size)
              if cursor + 24 <= frame_end
                magic = bytes[cursor, 4]
                if magic == "LAME".to_slice || magic == "Lavc".to_slice || magic == "Lavf".to_slice
                  b0 = bytes[cursor + 21].to_i32
                  b1 = bytes[cursor + 22].to_i32
                  b2 = bytes[cursor + 23].to_i32
                  delay = (b0 << 4) | (b1 >> 4)
                  pad = ((b1 & 0x0F) << 8) | b2
                  return XingInfo.new(frames, delay, pad, true)
                end
              end

              return XingInfo.new(frames, 0, 0, false)
            end
          end
        end

        vbri_pos = frame_pos + 36
        if vbri_pos + 18 <= bytes.size && bytes[vbri_pos, 4] == "VBRI".to_slice
          frames = IO::ByteFormat::BigEndian.decode(UInt32, bytes[vbri_pos + 14, 4])
          return XingInfo.new(frames, 0, 0, false)
        end

        nil
      end
    end
  end
end
