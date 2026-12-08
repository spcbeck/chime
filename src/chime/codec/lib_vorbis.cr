module Chime
  module Codec
    @[Link("vorbisfile")]
    @[Link("vorbisenc")]
    @[Link("vorbis")]
    @[Link("ogg")]
    lib LibVorbis
      struct OggPage
        header : UInt8*
        header_len : LibC::Long
        body : UInt8*
        body_len : LibC::Long
      end

      struct OggPacket
        packet : UInt8*
        bytes : LibC::Long
        b_o_s : LibC::Long
        e_o_s : LibC::Long
        granulepos : Int64
        packetno : Int64
      end

      struct OggSyncState
        data : UInt8*
        storage : Int32
        fill : Int32
        returned : Int32
        unsynced : Int32
        headerbytes : Int32
        bodybytes : Int32
      end

      struct OggStreamState
        body_data : UInt8*
        body_storage : LibC::Long
        body_fill : LibC::Long
        body_returned : LibC::Long
        lacing_vals : Int32*
        granule_vals : Int64*
        lacing_storage : LibC::Long
        lacing_fill : LibC::Long
        lacing_packet : LibC::Long
        lacing_returned : LibC::Long
        header : UInt8[282]
        header_fill : Int32
        e_o_s : Int32
        b_o_s : Int32
        serialno : LibC::Long
        pageno : LibC::Long
        packetno : Int64
        granulepos : Int64
      end

      struct OggpackBuffer
        endbyte : LibC::Long
        endbit : Int32
        buffer : UInt8*
        ptr : UInt8*
        storage : LibC::Long
      end

      struct VorbisInfo
        version : Int32
        channels : Int32
        rate : LibC::Long
        bitrate_upper : LibC::Long
        bitrate_nominal : LibC::Long
        bitrate_lower : LibC::Long
        bitrate_window : LibC::Long
        codec_setup : Void*
      end

      struct VorbisComment
        user_comments : UInt8**
        comment_lengths : Int32*
        comments : Int32
        vendor : UInt8*
      end

      struct VorbisDspState
        analysisp : Int32
        vi : VorbisInfo*
        pcm : Float32**
        pcmret : Float32**
        pcm_storage : Int32
        pcm_current : Int32
        pcm_returned : Int32
        preextrapolate : Int32
        eofflag : Int32
        l_w : LibC::Long
        w : LibC::Long
        n_w : LibC::Long
        center_w : LibC::Long
        granulepos : Int64
        sequence : Int64
        glue_bits : Int64
        time_bits : Int64
        floor_bits : Int64
        res_bits : Int64
        backend_state : Void*
      end

      struct VorbisBlock
        pcm : Float32**
        opb : OggpackBuffer
        l_w : LibC::Long
        w : LibC::Long
        n_w : LibC::Long
        pcmend : Int32
        mode : Int32
        eofflag : Int32
        granulepos : Int64
        sequence : Int64
        vd : VorbisDspState*
        localstore : Void*
        localtop : LibC::Long
        localalloc : LibC::Long
        totaluse : LibC::Long
        reap : Void*
        glue_bits : LibC::Long
        time_bits : LibC::Long
        floor_bits : LibC::Long
        res_bits : LibC::Long
        internal : Void*
      end

      struct OvCallbacks
        read_func : (Void*, LibC::SizeT, LibC::SizeT, Void* -> LibC::SizeT)
        seek_func : (Void*, Int64, Int32 -> Int32)
        close_func : (Void* -> Int32)
        tell_func : (Void* -> LibC::Long)
      end

      struct OggVorbisFile
        datasource : Void*
        seekable : Int32
        offset : Int64
        end_pos : Int64
        oy : OggSyncState
        links : Int32
        offsets : Int64*
        dataoffsets : Int64*
        serialnos : LibC::Long*
        pcmlengths : Int64*
        vi : VorbisInfo*
        vc : VorbisComment*
        pcm_offset : Int64
        ready_state : Int32
        current_serialno : LibC::Long
        current_link : Int32
        bittrack : Float64
        samptrack : Float64
        os : OggStreamState
        vd : VorbisDspState
        vb : VorbisBlock
        callbacks : OvCallbacks
      end

      # vorbisfile decoding & inspection
      fun ov_open_callbacks(datasource : Void*, vf : OggVorbisFile*, initial : UInt8*, ibytes : LibC::Long, callbacks : OvCallbacks) : Int32
      fun ov_clear(vf : OggVorbisFile*) : Int32
      fun ov_info(vf : OggVorbisFile*, link : Int32) : VorbisInfo*
      fun ov_comment(vf : OggVorbisFile*, link : Int32) : VorbisComment*
      fun ov_pcm_total(vf : OggVorbisFile*, i : Int32) : Int64
      fun ov_time_total(vf : OggVorbisFile*, i : Int32) : Float64
      fun ov_bitrate(vf : OggVorbisFile*, i : Int32) : LibC::Long
      fun ov_read_float(vf : OggVorbisFile*, pcm_channels : Float32***, samples : Int32, bitstream : Int32*) : LibC::Long

      # libvorbis / libvorbisenc encoding
      fun vorbis_info_init(vi : VorbisInfo*) : Void
      fun vorbis_info_clear(vi : VorbisInfo*) : Void
      fun vorbis_comment_init(vc : VorbisComment*) : Void
      fun vorbis_comment_add_tag(vc : VorbisComment*, tag : UInt8*, contents : UInt8*) : Void
      fun vorbis_comment_clear(vc : VorbisComment*) : Void
      fun vorbis_encode_init_vbr(vi : VorbisInfo*, channels : LibC::Long, rate : LibC::Long, base_quality : Float32) : Int32
      fun vorbis_analysis_init(v : VorbisDspState*, vi : VorbisInfo*) : Int32
      fun vorbis_block_init(v : VorbisDspState*, vb : VorbisBlock*) : Int32
      fun vorbis_analysis_headerout(v : VorbisDspState*, vc : VorbisComment*, op : OggPacket*, op_comm : OggPacket*, op_code : OggPacket*) : Int32
      fun vorbis_analysis_buffer(v : VorbisDspState*, vals : Int32) : Float32**
      fun vorbis_analysis_wrote(v : VorbisDspState*, vals : Int32) : Int32
      fun vorbis_analysis_blockout(v : VorbisDspState*, vb : VorbisBlock*) : Int32
      fun vorbis_analysis(vb : VorbisBlock*, op : OggPacket*) : Int32
      fun vorbis_bitrate_addblock(vb : VorbisBlock*) : Int32
      fun vorbis_bitrate_flushpacket(vd : VorbisDspState*, op : OggPacket*) : Int32
      fun vorbis_block_clear(vb : VorbisBlock*) : Int32
      fun vorbis_dsp_clear(v : VorbisDspState*) : Void

      # libogg stream framing
      fun ogg_stream_init(os : OggStreamState*, serialno : Int32) : Int32
      fun ogg_stream_packetin(os : OggStreamState*, op : OggPacket*) : Int32
      fun ogg_stream_flush(os : OggStreamState*, og : OggPage*) : Int32
      fun ogg_stream_pageout(os : OggStreamState*, og : OggPage*) : Int32
      fun ogg_stream_clear(os : OggStreamState*) : Int32
      fun ogg_page_eos(og : OggPage*) : Int32
    end
  end
end
