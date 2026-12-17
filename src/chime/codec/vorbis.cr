require "digest/sha256"
require "./lib_vorbis"

module Chime
  module Codec
    # In-memory OGG Vorbis decoder, encoder, and inspector backed by `libogg`/`libvorbis`.
    module Vorbis
      private SEEK_SET = 0
      private SEEK_CUR = 1
      private SEEK_END = 2

      private class MemorySource
        getter bytes : Bytes
        property pos : Int64

        def initialize(@bytes : Bytes)
          @pos = 0_i64
        end
      end

      private CALLBACKS = LibVorbis::OvCallbacks.new(
        read_func: ->(ptr : Void*, size : LibC::SizeT, nmemb : LibC::SizeT, datasource : Void*) : LibC::SizeT {
          src = Box(MemorySource).unbox(datasource)
          req = size.to_i64 * nmemb.to_i64
          return LibC::SizeT.new(0) if req <= 0
          avail = src.bytes.size.to_i64 - src.pos
          to_copy = Math.min(req, Math.max(0_i64, avail))
          if to_copy > 0
            dst = Slice(UInt8).new(ptr.as(UInt8*), to_copy.to_i32)
            src.bytes[src.pos.to_i32, to_copy.to_i32].copy_to(dst)
            src.pos += to_copy
          end
          LibC::SizeT.new(to_copy // size.to_i64)
        },
        seek_func: ->(datasource : Void*, offset : Int64, whence : Int32) : Int32 {
          src = Box(MemorySource).unbox(datasource)
          new_pos = case whence
                    when SEEK_SET then offset
                    when SEEK_CUR then src.pos + offset
                    when SEEK_END then src.bytes.size.to_i64 + offset
                    else               return -1
                    end
          return -1 if new_pos < 0 || new_pos > src.bytes.size.to_i64
          src.pos = new_pos
          0
        },
        close_func: ->(_datasource : Void*) : Int32 {
          0
        },
        tell_func: ->(datasource : Void*) : LibC::Long {
          src = Box(MemorySource).unbox(datasource)
          LibC::Long.new(src.pos)
        }
      )

      def self.inspect(bytes : Bytes, filename : String? = nil) : AudioInfo
        src = MemorySource.new(bytes)
        boxed = Box.box(src)
        vf = LibVorbis::OggVorbisFile.new
        rc = LibVorbis.ov_open_callbacks(boxed, pointerof(vf), Pointer(UInt8).null, LibC::Long.new(0), CALLBACKS)
        raise FormatError.new("Failed to open OGG Vorbis stream#{filename ? " '#{filename}'" : ""} (err=#{rc})") if rc < 0

        begin
          vi_ptr = LibVorbis.ov_info(pointerof(vf), -1)
          raise FormatError.new("Missing Vorbis info header") if vi_ptr.null?
          vi = vi_ptr.value
          channels = vi.channels
          sample_rate = vi.rate.to_i32
          frames = LibVorbis.ov_pcm_total(pointerof(vf), -1)
          frames = 0_i64 if frames < 0
          duration = LibVorbis.ov_time_total(pointerof(vf), -1)
          duration = (sample_rate > 0 ? frames.to_f64 / sample_rate.to_f64 : 0.0) if duration < 0.0
          bitrate = LibVorbis.ov_bitrate(pointerof(vf), -1).to_i64
          bitrate = vi.bitrate_nominal.to_i64 if bitrate <= 0
          bitrate_opt = bitrate > 0 ? bitrate : nil
          decoded_ram = frames * channels.to_i64 * 2_i64
          tags = read_vorbis_tags(LibVorbis.ov_comment(pointerof(vf), -1))
          loop_region = LoopRegion.from_vorbis_tags(tags, frames)
          bpm, beat_count, bar_beats = extract_musical_tags(tags)
          chime_tags = ChimeTags.from_vorbis_tags(tags)

          AudioInfo.new(
            format: Format::OGG,
            channels: channels,
            sample_rate: sample_rate,
            bit_depth: 16,
            frames: frames,
            duration_sec: duration,
            file_size: bytes.size.to_i64,
            decoded_ram_bytes: decoded_ram,
            path: filename,
            bitrate_bps: bitrate_opt,
            loop_region: loop_region,
            bpm: bpm,
            beat_count: beat_count,
            bar_beats: bar_beats,
            chime_tags: chime_tags
          )
        ensure
          LibVorbis.ov_clear(pointerof(vf))
          _ = src
          _ = boxed
        end
      end

      def self.decode(bytes : Bytes) : AudioBuffer
        src = MemorySource.new(bytes)
        boxed = Box.box(src)
        vf = LibVorbis::OggVorbisFile.new
        rc = LibVorbis.ov_open_callbacks(boxed, pointerof(vf), Pointer(UInt8).null, LibC::Long.new(0), CALLBACKS)
        raise FormatError.new("Failed to open OGG Vorbis stream (err=#{rc})") if rc < 0

        begin
          vi_ptr = LibVorbis.ov_info(pointerof(vf), -1)
          raise FormatError.new("Missing Vorbis info header") if vi_ptr.null?
          vi = vi_ptr.value
          channels = vi.channels
          sample_rate = vi.rate.to_i32
          raise FormatError.new("Invalid Vorbis channels=#{channels} or rate=#{sample_rate}") if channels <= 0 || sample_rate <= 0

          total_frames = LibVorbis.ov_pcm_total(pointerof(vf), -1)
          cap_samples = if total_frames > 0
                          Math.min(total_frames * channels.to_i64, 16_777_216_i64).to_i32
                        else
                          sample_rate * channels
                        end
          pcm_out = Array(Float32).new(cap_samples)
          pcm_ptr = Pointer(Pointer(Float32)).null
          current_section = 0
          last_section = -1

          loop do
            n = LibVorbis.ov_read_float(pointerof(vf), pointerof(pcm_ptr), 4096, pointerof(current_section))
            break if n == 0
            if n < 0
              # OV_HOLE (-3) can occur transiently on stream boundaries; other negative values are errors.
              next if n == -3
              raise CodecError.new("Vorbis decode failed (err=#{n})")
            end

            if current_section != last_section
              if last_section != -1
                sec_vi_ptr = LibVorbis.ov_info(pointerof(vf), current_section)
                raise FormatError.new("Missing Vorbis info header in chained section") if sec_vi_ptr.null?
                sec_vi = sec_vi_ptr.value
                if sec_vi.channels != channels || sec_vi.rate.to_i32 != sample_rate
                  raise FormatError.new("Chained OGG Vorbis stream changed format from #{channels}ch/#{sample_rate}Hz to #{sec_vi.channels}ch/#{sec_vi.rate}Hz")
                end
              end
              last_section = current_section
            end

            frames_read = n.to_i32
            f_idx = 0
            while f_idx < frames_read
              ch = 0
              while ch < channels
                pcm_out << pcm_ptr[ch][f_idx]
                ch += 1
              end
              f_idx += 1
            end
          end

          slice = if pcm_out.size == cap_samples
                    Slice(Float32).new(pcm_out.to_unsafe, pcm_out.size)
                  else
                    out_slice = Slice(Float32).new(pcm_out.size)
                    pcm_out.to_unsafe.copy_to(out_slice.to_unsafe, pcm_out.size)
                    out_slice
                  end
          AudioBuffer.new(slice, channels, sample_rate)
        ensure
          LibVorbis.ov_clear(pointerof(vf))
          _ = src
          _ = boxed
        end
      end

      def self.encode(
        buffer : AudioBuffer,
        io : IO,
        quality : Float32 = 0.6_f32,
        serial : Int32? = nil,
        loop_region : LoopRegion? = nil,
        comments : Hash(String, String)? = nil,
        bpm : Float64? = nil,
        beat_count : Int32? = nil,
        bar_beats : Int32? = nil,
        chime_tags : Hash(String, String)? = nil,
      ) : Nil
        if quality < -0.1_f32 || quality > 1.0_f32
          raise ValidationError.new("OGG Vorbis quality must be in [-0.1, 1.0] (got #{quality})")
        end
        if b = bpm
          raise ValidationError.new("BPM must be > 0 (got #{b})") unless b.finite? && b > 0.0
        end
        if bc = beat_count
          raise ValidationError.new("beat_count must be > 0 (got #{bc})") unless bc > 0
        end
        if bb = bar_beats
          raise ValidationError.new("bar_beats must be >= 2 (got #{bb})") unless bb >= 2
        end

        merged_comments = if comments || chime_tags
                            m = comments ? comments.dup : {} of String => String
                            chime_tags.try { |tags_map| m.merge!(tags_map) }
                            m.empty? ? nil : m
                          end

        vi = LibVorbis::VorbisInfo.new
        LibVorbis.vorbis_info_init(pointerof(vi))
        begin
          rc = LibVorbis.vorbis_encode_init_vbr(
            pointerof(vi),
            LibC::Long.new(buffer.channels),
            LibC::Long.new(buffer.sample_rate),
            quality
          )
          raise CodecError.new("vorbis_encode_init_vbr failed (err=#{rc}) for #{buffer.channels}ch @ #{buffer.sample_rate}Hz") if rc != 0

          vc = LibVorbis::VorbisComment.new
          LibVorbis.vorbis_comment_init(pointerof(vc))
          begin
            LibVorbis.vorbis_comment_add_tag(pointerof(vc), "ENCODER", "chime")
            if lr = loop_region
              LibVorbis.vorbis_comment_add_tag(pointerof(vc), "LOOPSTART", lr.start_frame.to_s)
              LibVorbis.vorbis_comment_add_tag(pointerof(vc), "LOOPLENGTH", lr.length_frames.to_s)
            end
            if b = bpm
              b_str = (b - b.round).abs < 1e-6 ? b.round.to_i64.to_s : b.round(4).to_s
              LibVorbis.vorbis_comment_add_tag(pointerof(vc), "BPM", b_str)
            end
            if bc = beat_count
              LibVorbis.vorbis_comment_add_tag(pointerof(vc), "BEAT_COUNT", bc.to_s)
            end
            if bb = bar_beats
              LibVorbis.vorbis_comment_add_tag(pointerof(vc), "BAR_BEATS", bb.to_s)
            end
            if extra = merged_comments
              extra.keys.sort!.each do |key|
                LibVorbis.vorbis_comment_add_tag(pointerof(vc), key, extra[key])
              end
            end

            vd = LibVorbis::VorbisDspState.new
            rc = LibVorbis.vorbis_analysis_init(pointerof(vd), pointerof(vi))
            raise CodecError.new("vorbis_analysis_init failed (err=#{rc})") if rc != 0
            begin
              vb = LibVorbis::VorbisBlock.new
              rc = LibVorbis.vorbis_block_init(pointerof(vd), pointerof(vb))
              raise CodecError.new("vorbis_block_init failed (err=#{rc})") if rc != 0
              begin
                os = LibVorbis::OggStreamState.new
                stream_serial = serial || derive_serial(buffer, quality, loop_region, merged_comments, bpm, beat_count, bar_beats)
                rc = LibVorbis.ogg_stream_init(pointerof(os), stream_serial)
                raise CodecError.new("ogg_stream_init failed (err=#{rc})") if rc != 0
                begin
                  encode_packets(buffer, io, pointerof(vd), pointerof(vc), pointerof(vb), pointerof(os))
                ensure
                  LibVorbis.ogg_stream_clear(pointerof(os))
                end
              ensure
                LibVorbis.vorbis_block_clear(pointerof(vb))
              end
            ensure
              LibVorbis.vorbis_dsp_clear(pointerof(vd))
            end
          ensure
            LibVorbis.vorbis_comment_clear(pointerof(vc))
          end
        ensure
          LibVorbis.vorbis_info_clear(pointerof(vi))
        end
      end

      private def self.read_vorbis_tags(vc_ptr : LibVorbis::VorbisComment*) : Array(String)
        return [] of String if vc_ptr.null?
        vc = vc_ptr.value
        return [] of String if vc.comments <= 0 || vc.user_comments.null? || vc.comment_lengths.null?

        tags = Array(String).new(vc.comments)
        vc.comments.times do |idx|
          len = vc.comment_lengths[idx]
          next if len <= 0
          ptr = vc.user_comments[idx]
          next if ptr.null?
          tags << String.new(Slice(UInt8).new(ptr, len))
        end
        tags
      end

      private def self.extract_musical_tags(tags : Array(String)) : {Float64?, Int32?, Int32?}
        bpm : Float64? = nil
        beat_count : Int32? = nil
        bar_beats : Int32? = nil

        tags.each do |tag|
          if eq_idx = tag.index('=')
            key = tag[0...eq_idx].strip.upcase
            val = tag[(eq_idx + 1)..].strip
            case key
            when "BPM"
              if parsed = val.to_f64?
                bpm = parsed if parsed.finite? && parsed > 0.0
              end
            when "BEAT_COUNT", "BEATCOUNT"
              if parsed = val.to_i32?
                beat_count = parsed if parsed > 0
              end
            when "BAR_BEATS", "BARBEATS"
              if parsed = val.to_i32?
                bar_beats = parsed if parsed >= 2
              end
            end
          end
        end

        {bpm, beat_count, bar_beats}
      end

      private def self.derive_serial(
        buffer : AudioBuffer,
        quality : Float32,
        loop_region : LoopRegion? = nil,
        comments : Hash(String, String)? = nil,
        bpm : Float64? = nil,
        beat_count : Int32? = nil,
        bar_beats : Int32? = nil,
      ) : Int32
        digest = Digest::SHA256.new
        header = IO::Memory.new(36)
        header.write_bytes(buffer.channels, IO::ByteFormat::LittleEndian)
        header.write_bytes(buffer.sample_rate, IO::ByteFormat::LittleEndian)
        header.write_bytes(buffer.frames.to_i64, IO::ByteFormat::LittleEndian)
        header.write_bytes(quality, IO::ByteFormat::LittleEndian)
        if lr = loop_region
          header.write_bytes(1_u8, IO::ByteFormat::LittleEndian)
          header.write_bytes(lr.start_frame, IO::ByteFormat::LittleEndian)
          header.write_bytes(lr.end_frame, IO::ByteFormat::LittleEndian)
        else
          header.write_bytes(0_u8, IO::ByteFormat::LittleEndian)
        end
        digest.update(header.to_slice)
        if b = bpm
          digest.update("BPM=#{b}\0")
        end
        if bc = beat_count
          digest.update("BEAT_COUNT=#{bc}\0")
        end
        if bb = bar_beats
          digest.update("BAR_BEATS=#{bb}\0")
        end
        if extra = comments
          extra.keys.sort!.each do |key|
            digest.update(key)
            digest.update("=")
            digest.update(extra[key])
            digest.update("\0")
          end
        end
        unless buffer.samples.empty?
          raw_bytes = Slice(UInt8).new(buffer.samples.to_unsafe.as(UInt8*), buffer.samples.size * sizeof(Float32))
          digest.update(raw_bytes)
        end
        sum = digest.final
        (IO::ByteFormat::LittleEndian.decode(UInt32, sum[0, 4]) & 0x7FFF_FFFF_u32).to_i32
      end

      private def self.encode_packets(
        buffer : AudioBuffer,
        io : IO,
        vd : LibVorbis::VorbisDspState*,
        vc : LibVorbis::VorbisComment*,
        vb : LibVorbis::VorbisBlock*,
        os : LibVorbis::OggStreamState*,
      ) : Nil
        header = LibVorbis::OggPacket.new
        header_comm = LibVorbis::OggPacket.new
        header_code = LibVorbis::OggPacket.new
        rc = LibVorbis.vorbis_analysis_headerout(vd, vc, pointerof(header), pointerof(header_comm), pointerof(header_code))
        raise CodecError.new("vorbis_analysis_headerout failed (err=#{rc})") if rc != 0

        LibVorbis.ogg_stream_packetin(os, pointerof(header))
        LibVorbis.ogg_stream_packetin(os, pointerof(header_comm))
        LibVorbis.ogg_stream_packetin(os, pointerof(header_code))

        og = LibVorbis::OggPage.new
        op = LibVorbis::OggPacket.new

        while LibVorbis.ogg_stream_flush(os, pointerof(og)) != 0
          write_ogg_page(io, pointerof(og))
        end

        channels = buffer.channels
        total_frames = buffer.frames
        samples = buffer.samples
        offset = 0
        chunk_frames = 1024

        while offset < total_frames
          todo = Math.min(chunk_frames, total_frames - offset)
          buf_ptr = LibVorbis.vorbis_analysis_buffer(vd, todo)
          f_idx = 0
          while f_idx < todo
            base = (offset + f_idx) * channels
            ch = 0
            while ch < channels
              buf_ptr[ch][f_idx] = samples[base + ch]
              ch += 1
            end
            f_idx += 1
          end
          LibVorbis.vorbis_analysis_wrote(vd, todo)
          drain_vorbis_blocks(vd, vb, os, pointerof(op), pointerof(og), io)
          offset += todo
        end

        LibVorbis.vorbis_analysis_wrote(vd, 0)
        drain_vorbis_blocks(vd, vb, os, pointerof(op), pointerof(og), io)
      end

      private def self.drain_vorbis_blocks(
        vd : LibVorbis::VorbisDspState*,
        vb : LibVorbis::VorbisBlock*,
        os : LibVorbis::OggStreamState*,
        op : LibVorbis::OggPacket*,
        og : LibVorbis::OggPage*,
        io : IO,
      ) : Nil
        while LibVorbis.vorbis_analysis_blockout(vd, vb) == 1
          LibVorbis.vorbis_analysis(vb, Pointer(LibVorbis::OggPacket).null)
          LibVorbis.vorbis_bitrate_addblock(vb)

          while LibVorbis.vorbis_bitrate_flushpacket(vd, op) != 0
            LibVorbis.ogg_stream_packetin(os, op)
            loop do
              result = LibVorbis.ogg_stream_pageout(os, og)
              break if result == 0
              write_ogg_page(io, og)
              break if LibVorbis.ogg_page_eos(og) != 0
            end
          end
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
    end
  end
end
