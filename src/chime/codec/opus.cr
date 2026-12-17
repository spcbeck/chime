require "digest/sha256"
require "json"
require "./lib_vorbis"

module Chime
  module Codec
    # Ogg Opus codec (`libopus` + `libogg` with `-Dwithout_opus` compile-time fallback for pure-Crystal inspection).
    module Opus
      enum Profile
        Music
        Voice
        LowDelay

        def self.parse(str : String) : Profile
          case str.strip.downcase
          when "music", "audio"                  then Music
          when "voice", "voip"                   then Voice
          when "lowdelay", "low_delay", "low-ms" then LowDelay
          else
            raise ValidationError.new("Unsupported opus_profile '#{str}' (expected music, voice, or lowdelay)")
          end
        end

        def label : String
          case self
          in Music    then "music"
          in Voice    then "voice"
          in LowDelay then "lowdelay"
          end
        end

        def to_json(json : JSON::Builder) : Nil
          json.string(label)
        end

        def self.new(pull : JSON::PullParser) : self
          parse(pull.read_string)
        end
      end

      private NATIVE_SAMPLE_RATES = {8000, 12000, 16000, 24000, 48000}
      private DEFAULT_Q_KBPS      = 128_000
      private MIN_BITRATE_BPS     =   6_000
      private MAX_BITRATE_BPS     = 510_000

      {% unless flag?(:without_opus) %}
        @[Link("opus")]
        lib LibOpus
          OPUS_APPLICATION_VOIP                = 2048
          OPUS_APPLICATION_AUDIO               = 2049
          OPUS_APPLICATION_RESTRICTED_LOWDELAY = 2051

          OPUS_SIGNAL_VOICE = 3001
          OPUS_SIGNAL_MUSIC = 3002

          OPUS_SET_BITRATE_REQUEST    = 4002
          OPUS_SET_VBR_REQUEST        = 4006
          OPUS_SET_COMPLEXITY_REQUEST = 4010
          OPUS_SET_SIGNAL_REQUEST     = 4024
          OPUS_GET_LOOKAHEAD_REQUEST  = 4027
          OPUS_SET_QEXT_REQUEST       = 4056

          fun opus_encoder_create(fs : Int32, channels : Int32, application : Int32, error : Int32*) : Pointer(Void)
          fun opus_encoder_destroy(st : Pointer(Void)) : Void
          fun opus_encode_float(st : Pointer(Void), pcm : Float32*, frame_size : Int32, data : UInt8*, max_data_bytes : Int32) : Int32
          fun opus_encoder_ctl(st : Pointer(Void), request : Int32, ...) : Int32

          fun opus_decoder_create(fs : Int32, channels : Int32, error : Int32*) : Pointer(Void)
          fun opus_decoder_destroy(st : Pointer(Void)) : Void
          fun opus_decode_float(st : Pointer(Void), data : UInt8*, len : Int32, pcm : Float32*, frame_size : Int32, decode_fec : Int32) : Int32

          fun opus_strerror(error : Int32) : UInt8*
        end
      {% end %}

      def self.encode_supported? : Bool
        {% unless flag?(:without_opus) %}
          true
        {% else %}
          false
        {% end %}
      end

      def self.decode_supported? : Bool
        {% unless flag?(:without_opus) %}
          true
        {% else %}
          false
        {% end %}
      end

      @@qext_mutex = Sync::Mutex.new
      @@qext_checked : Bool = false
      @@qext_supported : Bool = false

      def self.qext_96k_supported? : Bool
        {% if flag?(:without_opus) %}
          return false
        {% else %}
          @@qext_mutex.synchronize do
            return @@qext_supported if @@qext_checked
            err = 0_i32
            dec = LibOpus.opus_decoder_create(96000_i32, 1_i32, pointerof(err))
            if err == 0 && !dec.null?
              LibOpus.opus_decoder_destroy(dec)
              @@qext_supported = true
            else
              @@qext_supported = false
            end
            @@qext_checked = true
            @@qext_supported
          end
        {% end %}
      end

      private record OpusHeadInfo,
        channels : Int32,
        pre_skip : Int32,
        input_sample_rate : UInt32

      private record OggStreamData,
        head : OpusHeadInfo,
        packets : Array(Bytes),
        final_granule : Int64,
        tags : Array(String)

      def self.inspect(bytes : Bytes, filename : String? = nil) : AudioInfo
        stream = parse_ogg_opus_stream(bytes, filename)
        head = stream.head
        total_48k = Math.max(0_i64, stream.final_granule - head.pre_skip.to_i64)
        sample_rate = (head.input_sample_rate == 96000_u32 && qext_96k_supported?) ? 96000 : 48000
        frames = sample_rate == 96000 ? total_48k * 2_i64 : total_48k
        duration = total_48k.to_f64 / 48000.0
        bitrate_bps = duration > 0.0 ? ((bytes.size.to_f64 * 8.0) / duration).round.to_i64 : nil
        decoded_ram = frames * head.channels.to_i64 * 2_i64
        loop_region = LoopRegion.from_vorbis_tags(stream.tags, frames)
        chime_tags = ChimeTags.from_vorbis_tags(stream.tags)

        AudioInfo.new(
          format: Format::OPUS,
          channels: head.channels,
          sample_rate: sample_rate,
          bit_depth: 16,
          frames: frames,
          duration_sec: duration,
          bitrate_bps: bitrate_bps,
          file_size: bytes.size.to_i64,
          decoded_ram_bytes: decoded_ram,
          path: filename,
          loop_region: loop_region,
          chime_tags: chime_tags
        )
      end

      def self.decode(bytes : Bytes) : AudioBuffer
        {% if flag?(:without_opus) %}
          raise FormatError.new("Opus decoding is disabled (chime compiled with -Dwithout_opus)")
        {% else %}
          stream = parse_ogg_opus_stream(bytes, nil)
          head = stream.head
          dec_sr = (head.input_sample_rate == 96000_u32 && qext_96k_supported?) ? 96000 : 48000

          err = 0_i32
          dec = LibOpus.opus_decoder_create(dec_sr, head.channels, pointerof(err))
          if err != 0 || dec.null?
            raise CodecError.new("opus_decoder_create failed (#{error_text(err)})")
          end

          begin
            max_frame_samples = (dec_sr // 1000) * 120
            pcm_buf = Slice(Float32).new(max_frame_samples * head.channels)
            decoded = [] of Float32

            stream.packets.each_with_index do |pkt, idx|
              next if idx < 2 # OpusHead, OpusTags
              next if pkt.empty?
              out_samples = LibOpus.opus_decode_float(
                dec,
                pkt.to_unsafe,
                pkt.size,
                pcm_buf.to_unsafe,
                max_frame_samples,
                0
              )
              if out_samples < 0
                raise CodecError.new("opus_decode_float failed at packet #{idx} (#{error_text(out_samples)})")
              end
              count = out_samples * head.channels
              decoded.concat(pcm_buf[0, count]) if count > 0
            end

            skip_48k = head.pre_skip.to_i64
            skip_dec = dec_sr == 96000 ? skip_48k * 2_i64 : skip_48k
            total_48k = Math.max(0_i64, stream.final_granule - skip_48k)
            target_frames = (dec_sr == 96000 ? total_48k * 2_i64 : total_48k).to_i32

            start_idx = Math.min(decoded.size, (skip_dec * head.channels.to_i64).to_i32)
            avail_frames = (decoded.size - start_idx) // head.channels
            final_frames = Math.min(target_frames, avail_frames)
            out_slice = Slice(Float32).new(final_frames * head.channels)
            unless out_slice.empty?
              decoded[start_idx, out_slice.size].each_with_index do |sample, s_idx|
                out_slice[s_idx] = sample
              end
            end

            AudioBuffer.new(out_slice, head.channels, dec_sr)
          ensure
            LibOpus.opus_decoder_destroy(dec)
          end
        {% end %}
      end

      def self.encode(
        buffer : AudioBuffer,
        io : IO,
        quality : Float32 = 0.6_f32,
        bitrate : Int32? = nil,
        profile : Profile = Profile::Music,
        loop_region : LoopRegion? = nil,
        chime_tags : Hash(String, String)? = nil,
      ) : Nil
        {% if flag?(:without_opus) %}
          raise ValidationError.new("Opus encoding is disabled (chime compiled with -Dwithout_opus)")
        {% else %}
          raise ValidationError.new("Opus supports 1 or 2 channels (got #{buffer.channels})") if buffer.channels < 1 || buffer.channels > 2

          enc, enc_sr, work_buf, enc_loop = prepare_encoder(buffer, profile, bitrate, quality, loop_region)
          begin
            frame_size = (enc_sr * 20) // 1000
            lookahead_enc = 0_i32
            LibOpus.opus_encoder_ctl(enc, LibOpus::OPUS_GET_LOOKAHEAD_REQUEST, pointerof(lookahead_enc))
            pre_skip_48k = ((lookahead_enc.to_i64 * 48000_i64 + enc_sr.to_i64 - 1_i64) // enc_sr.to_i64).clamp(0_i64, 65535_i64).to_i32

            orig_enc_frames = work_buf.frames.to_i64
            orig_48k_frames = ((orig_enc_frames * 48000_i64 + enc_sr.to_i64 - 1_i64) // enc_sr.to_i64)
            final_granule = pre_skip_48k.to_i64 + orig_48k_frames

            serial = derive_serial(work_buf, quality, bitrate, profile, enc_loop, chime_tags)
            os = LibVorbis::OggStreamState.new
            rc = LibVorbis.ogg_stream_init(pointerof(os), serial)
            raise CodecError.new("ogg_stream_init failed (err=#{rc})") if rc != 0

            begin
              og = LibVorbis::OggPage.new

              head_bytes = build_opus_head(work_buf.channels.to_u8, pre_skip_48k.to_u16, buffer.sample_rate.to_u32)
              submit_ogg_packet(pointerof(os), head_bytes, b_o_s: true, e_o_s: false, granule: 0_i64, packetno: 0_i64)
              flush_ogg_pages(pointerof(os), pointerof(og), io)

              tags_bytes = build_opus_tags(enc_loop, chime_tags)
              submit_ogg_packet(pointerof(os), tags_bytes, b_o_s: false, e_o_s: false, granule: 0_i64, packetno: 1_i64)
              flush_ogg_pages(pointerof(os), pointerof(og), io)

              total_enc_frames = orig_enc_frames + lookahead_enc.to_i64
              n_packets = Math.max(1_i64, (total_enc_frames + frame_size.to_i64 - 1_i64) // frame_size.to_i64)
              channels = work_buf.channels
              frame_pcm = Slice(Float32).new(frame_size * channels, 0.0_f32)
              packet_buf = Bytes.new(4000)

              n_packets.times do |pkt_idx|
                frame_start = (pkt_idx * frame_size.to_i64).to_i32
                frame_pcm.fill(0.0_f32)
                if frame_start < work_buf.frames
                  avail = Math.min(frame_size, work_buf.frames - frame_start)
                  src_slice = work_buf.samples[frame_start * channels, avail * channels]
                  src_slice.copy_to(frame_pcm[0, avail * channels])
                end

                encoded_len = LibOpus.opus_encode_float(enc, frame_pcm.to_unsafe, frame_size, packet_buf.to_unsafe, packet_buf.size)
                if encoded_len < 0
                  raise CodecError.new("opus_encode_float failed at packet #{pkt_idx} (#{error_text(encoded_len)})")
                end

                is_last = pkt_idx == n_packets - 1
                granule = is_last ? final_granule : Math.min(final_granule, (pkt_idx + 1) * 960_i64)
                submit_ogg_packet(
                  pointerof(os),
                  packet_buf[0, encoded_len],
                  b_o_s: false,
                  e_o_s: is_last,
                  granule: granule,
                  packetno: pkt_idx + 2_i64
                )

                if is_last
                  flush_ogg_pages(pointerof(os), pointerof(og), io)
                else
                  write_ogg_pages(pointerof(os), pointerof(og), io)
                end
              end
            ensure
              LibVorbis.ogg_stream_clear(pointerof(os))
            end
          ensure
            LibOpus.opus_encoder_destroy(enc)
          end
        {% end %}
      end

      {% unless flag?(:without_opus) %}
        private def self.prepare_encoder(
          buffer : AudioBuffer,
          profile : Profile,
          bitrate : Int32?,
          quality : Float32,
          loop_region : LoopRegion?,
        ) : {Pointer(Void), Int32, AudioBuffer, LoopRegion?}
          app, sig = case profile
                     in .music?     then {LibOpus::OPUS_APPLICATION_AUDIO, LibOpus::OPUS_SIGNAL_MUSIC}
                     in .voice?     then {LibOpus::OPUS_APPLICATION_VOIP, LibOpus::OPUS_SIGNAL_VOICE}
                     in .low_delay? then {LibOpus::OPUS_APPLICATION_RESTRICTED_LOWDELAY, LibOpus::OPUS_SIGNAL_MUSIC}
                     end

          enc = Pointer(Void).null
          enc_sr = buffer.sample_rate
          work_buf = buffer
          enc_loop = loop_region

          if enc_sr == 96000
            err = 0_i32
            probe = LibOpus.opus_encoder_create(96000, buffer.channels, app, pointerof(err))
            if err == 0 && !probe.null?
              qext_rc = LibOpus.opus_encoder_ctl(probe, LibOpus::OPUS_SET_QEXT_REQUEST, 1_i32)
              if qext_rc == 0
                enc = probe
              else
                LibOpus.opus_encoder_destroy(probe)
              end
            end
          end

          if enc.null?
            unless NATIVE_SAMPLE_RATES.includes?(enc_sr)
              target_sr = 48000
              work_buf = Transforms::Resample.call(buffer, target_sr)
              if lr = loop_region
                scale = target_sr.to_f64 / buffer.sample_rate.to_f64
                s_f = Math.min(work_buf.frames.to_i64, (lr.start_frame.to_f64 * scale).round.to_i64)
                e_f = Math.min(work_buf.frames.to_i64, (lr.end_frame.to_f64 * scale).round.to_i64)
                enc_loop = e_f >= s_f ? LoopRegion.new(s_f, e_f) : nil
              end
              enc_sr = target_sr
            end

            err = 0_i32
            enc = LibOpus.opus_encoder_create(enc_sr, work_buf.channels, app, pointerof(err))
            if err != 0 || enc.null?
              raise CodecError.new("opus_encoder_create failed at #{enc_sr}Hz #{work_buf.channels}ch (#{error_text(err)})")
            end
          end

          target_bps = resolve_target_bitrate(quality, bitrate, work_buf.channels, profile)
          LibOpus.opus_encoder_ctl(enc, LibOpus::OPUS_SET_BITRATE_REQUEST, target_bps)
          LibOpus.opus_encoder_ctl(enc, LibOpus::OPUS_SET_VBR_REQUEST, 1_i32)
          LibOpus.opus_encoder_ctl(enc, LibOpus::OPUS_SET_COMPLEXITY_REQUEST, 8_i32)
          LibOpus.opus_encoder_ctl(enc, LibOpus::OPUS_SET_SIGNAL_REQUEST, sig)

          {enc, enc_sr, work_buf, enc_loop}
        end

        private def self.resolve_target_bitrate(
          quality : Float32,
          bitrate : Int32?,
          channels : Int32,
          profile : Profile,
        ) : Int32
          if br = bitrate
            raw_bps = br <= 1000 ? br * 1000 : br
            return raw_bps.clamp(MIN_BITRATE_BPS, MAX_BITRATE_BPS)
          end
          q = quality.to_f64.clamp(-0.1, 1.0)
          t = (q + 0.1) / 1.1
          base = case profile
                 in .voice?     then (16_000.0 + t * 80_000.0).round.to_i32
                 in .low_delay? then (32_000.0 + t * 160_000.0).round.to_i32
                 in .music?     then ((channels == 1 ? 24_000.0 : 48_000.0) + t * (channels == 1 ? 104_000.0 : 208_000.0)).round.to_i32
                 end
          base.clamp(MIN_BITRATE_BPS, MAX_BITRATE_BPS)
        end

        private def self.error_text(code : Int32) : String
          ptr = LibOpus.opus_strerror(code)
          ptr.null? ? "err=#{code}" : String.new(ptr)
        end

        private def self.submit_ogg_packet(
          os : LibVorbis::OggStreamState*,
          data : Bytes,
          b_o_s : Bool,
          e_o_s : Bool,
          granule : Int64,
          packetno : Int64,
        ) : Nil
          op = LibVorbis::OggPacket.new
          op.packet = data.to_unsafe
          op.bytes = LibC::Long.new(data.size)
          op.b_o_s = LibC::Long.new(b_o_s ? 1 : 0)
          op.e_o_s = LibC::Long.new(e_o_s ? 1 : 0)
          op.granulepos = granule
          op.packetno = packetno
          LibVorbis.ogg_stream_packetin(os, pointerof(op))
        end

        private def self.write_ogg_pages(os : LibVorbis::OggStreamState*, og : LibVorbis::OggPage*, io : IO) : Nil
          while LibVorbis.ogg_stream_pageout(os, og) != 0
            write_ogg_page(io, og)
          end
        end

        private def self.flush_ogg_pages(os : LibVorbis::OggStreamState*, og : LibVorbis::OggPage*, io : IO) : Nil
          while LibVorbis.ogg_stream_flush(os, og) != 0
            write_ogg_page(io, og)
          end
        end

        private def self.write_ogg_page(io : IO, og : LibVorbis::OggPage*) : Nil
          hdr = og.value.header
          hdr_len = og.value.header_len.to_i32
          body = og.value.body
          body_len = og.value.body_len.to_i32
          io.write(Slice(UInt8).new(hdr, hdr_len)) if hdr_len > 0
          io.write(Slice(UInt8).new(body, body_len)) if body_len > 0
        end

        private def self.build_opus_head(channels : UInt8, pre_skip : UInt16, input_sample_rate : UInt32) : Bytes
          io = IO::Memory.new(19)
          io.write("OpusHead".to_slice)
          io.write_byte(1_u8) # version
          io.write_byte(channels)
          io.write_bytes(pre_skip, IO::ByteFormat::LittleEndian)
          io.write_bytes(input_sample_rate, IO::ByteFormat::LittleEndian)
          io.write_bytes(0_i16, IO::ByteFormat::LittleEndian) # output gain
          io.write_byte(0_u8)                                 # channel mapping family 0
          io.to_slice
        end

        private def self.build_opus_tags(
          loop_region : LoopRegion?,
          chime_tags : Hash(String, String)? = nil,
        ) : Bytes
          vendor = "chime #{Chime::VERSION}"
          comments = [] of String
          if lr = loop_region
            comments << "LOOPSTART=#{lr.start_frame}"
            comments << "LOOPLENGTH=#{lr.length_frames}"
          end
          if ct = chime_tags
            ct.keys.sort!.each do |key|
              comments << "#{key}=#{ct[key]}"
            end
          end

          io = IO::Memory.new
          io.write("OpusTags".to_slice)
          io.write_bytes(vendor.bytesize.to_u32, IO::ByteFormat::LittleEndian)
          io.write(vendor.to_slice)
          io.write_bytes(comments.size.to_u32, IO::ByteFormat::LittleEndian)
          comments.each do |tag|
            io.write_bytes(tag.bytesize.to_u32, IO::ByteFormat::LittleEndian)
            io.write(tag.to_slice)
          end
          io.to_slice
        end

        private def self.derive_serial(
          buffer : AudioBuffer,
          quality : Float32,
          bitrate : Int32?,
          profile : Profile,
          loop_region : LoopRegion?,
          chime_tags : Hash(String, String)? = nil,
        ) : Int32
          digest = Digest::SHA256.new
          header = IO::Memory.new(44)
          header.write_bytes(buffer.channels, IO::ByteFormat::LittleEndian)
          header.write_bytes(buffer.sample_rate, IO::ByteFormat::LittleEndian)
          header.write_bytes(buffer.frames.to_i64, IO::ByteFormat::LittleEndian)
          header.write_bytes(quality, IO::ByteFormat::LittleEndian)
          header.write_bytes(bitrate || -1, IO::ByteFormat::LittleEndian)
          header.write_bytes(profile.value, IO::ByteFormat::LittleEndian)
          if lr = loop_region
            header.write_bytes(1_u8, IO::ByteFormat::LittleEndian)
            header.write_bytes(lr.start_frame, IO::ByteFormat::LittleEndian)
            header.write_bytes(lr.end_frame, IO::ByteFormat::LittleEndian)
          else
            header.write_bytes(0_u8, IO::ByteFormat::LittleEndian)
          end
          digest.update(header.to_slice)
          if ct = chime_tags
            ct.keys.sort!.each do |key|
              digest.update(key)
              digest.update("=")
              digest.update(ct[key])
              digest.update("\0")
            end
          end
          unless buffer.samples.empty?
            raw = Slice(UInt8).new(buffer.samples.to_unsafe.as(UInt8*), buffer.samples.size * sizeof(Float32))
            digest.update(raw)
          end
          sum = digest.final
          (IO::ByteFormat::LittleEndian.decode(UInt32, sum[0, 4]) & 0x7FFF_FFFF_u32).to_i32
        end
      {% end %}

      private def self.parse_ogg_opus_stream(bytes : Bytes, filename : String?) : OggStreamData
        packets = [] of Bytes
        current_pkt = IO::Memory.new
        target_serial : Int32? = nil
        final_granule = 0_i64
        pos = 0

        while pos + 27 <= bytes.size
          unless bytes[pos, 4] == "OggS".to_slice
            raise FormatError.new("Invalid Ogg page header in Opus stream#{filename ? " '#{filename}'" : ""}")
          end

          granule = IO::ByteFormat::LittleEndian.decode(Int64, bytes[pos + 6, 8])
          serial = IO::ByteFormat::LittleEndian.decode(Int32, bytes[pos + 14, 4])
          nseg = bytes[pos + 26].to_i32
          header_end = pos + 27 + nseg
          raise FormatError.new("Truncated Ogg segment table") if header_end > bytes.size

          lacing = bytes[pos + 27, nseg]
          body_size = 0
          lacing.each { |seg| body_size += seg.to_i32 }
          page_end = header_end + body_size
          raise FormatError.new("Truncated Ogg page body") if page_end > bytes.size

          if target_serial.nil?
            target_serial = serial
          end

          if serial == target_serial
            final_granule = granule if granule >= 0
            seg_off = header_end
            lacing.each do |seg_len|
              len = seg_len.to_i32
              current_pkt.write(bytes[seg_off, len]) if len > 0
              seg_off += len
              if len < 255
                packets << current_pkt.to_slice.dup
                current_pkt.clear
              end
            end
          end

          pos = page_end
        end

        if current_pkt.size > 0
          packets << current_pkt.to_slice.dup
        end

        raise FormatError.new("Missing OpusHead packet#{filename ? " in '#{filename}'" : ""}") if packets.empty?
        head = parse_opus_head(packets[0], filename)
        tags = packets.size > 1 ? parse_opus_tags(packets[1]) : [] of String
        OggStreamData.new(head: head, packets: packets, final_granule: final_granule, tags: tags)
      end

      private def self.parse_opus_head(pkt : Bytes, filename : String?) : OpusHeadInfo
        if pkt.size < 19 || pkt[0, 8] != "OpusHead".to_slice
          raise FormatError.new("Invalid OpusHead header#{filename ? " in '#{filename}'" : ""}")
        end
        channels = pkt[9].to_i32
        raise FormatError.new("Invalid Opus channel count #{channels}") if channels < 1 || channels > 2
        pre_skip = IO::ByteFormat::LittleEndian.decode(UInt16, pkt[10, 2]).to_i32
        input_sr = IO::ByteFormat::LittleEndian.decode(UInt32, pkt[12, 4])
        OpusHeadInfo.new(channels: channels, pre_skip: pre_skip, input_sample_rate: input_sr)
      end

      private def self.parse_opus_tags(pkt : Bytes) : Array(String)
        tags = [] of String
        return tags if pkt.size < 16 || pkt[0, 8] != "OpusTags".to_slice
        vendor_len = IO::ByteFormat::LittleEndian.decode(UInt32, pkt[8, 4]).to_i64
        pos = 12_i64 + vendor_len
        return tags if pos + 4 > pkt.size
        count = IO::ByteFormat::LittleEndian.decode(UInt32, pkt[pos.to_i32, 4]).to_i32
        pos += 4
        count.times do
          break if pos + 4 > pkt.size
          len = IO::ByteFormat::LittleEndian.decode(UInt32, pkt[pos.to_i32, 4]).to_i64
          pos += 4
          break if len < 0 || pos + len > pkt.size
          tags << String.new(pkt[pos.to_i32, len.to_i32])
          pos += len
        end
        tags
      end
    end
  end
end
