require "./spec_helper"

private QOA_QUANT_FACTORS = [0.75, -0.75, 2.5, -2.5, 4.5, -4.5, 7.0, -7.0]

private def encode_test_qoa(buffer : Chime::AudioBuffer) : Bytes
  channels = buffer.channels
  sample_rate = buffer.sample_rate
  total_frames = buffer.frames
  dequant = Array(Array(Int32)).new(16) do |sf_idx|
    sf = ((sf_idx + 1).to_f64 ** 2.75).round.to_i32
    Array(Int32).new(8) do |q_idx|
      val = QOA_QUANT_FACTORS[q_idx] * sf
      val >= 0.0 ? (val + 0.5).floor.to_i32 : -((-val) + 0.5).floor.to_i32
    end
  end

  io = IO::Memory.new
  io.write("qoaf".to_slice)
  io.write_bytes(total_frames.to_u32, IO::ByteFormat::BigEndian)

  history = Array.new(channels) { [0, 0, 0, 0] }
  weights = Array.new(channels) { [0, 0, -8192, 16384] }

  frame_len = 5120
  frame_offset = 0
  while frame_offset < total_frames
    fsamples = Math.min(frame_len, total_frames - frame_offset)
    slices = (fsamples + 19) // 20
    fsize = 8 + channels * 16 + slices * channels * 8

    io.write_byte(channels.to_u8)
    io.write_byte(((sample_rate >> 16) & 0xFF).to_u8)
    io.write_byte(((sample_rate >> 8) & 0xFF).to_u8)
    io.write_byte((sample_rate & 0xFF).to_u8)
    io.write_bytes(fsamples.to_u16, IO::ByteFormat::BigEndian)
    io.write_bytes(fsize.to_u16, IO::ByteFormat::BigEndian)

    channels.times do |ch|
      4.times { |tap| io.write_bytes(history[ch][tap].to_i16, IO::ByteFormat::BigEndian) }
      4.times { |tap| io.write_bytes(weights[ch][tap].to_i16, IO::ByteFormat::BigEndian) }
    end

    slice_start = 0
    while slice_start < fsamples
      block_len = Math.min(20, fsamples - slice_start)
      channels.times do |ch|
        best_err = Int64::MAX
        best_packed = 0_u64
        best_hist = history[ch]
        best_wt = weights[ch]

        16.times do |sf_idx|
          h_try = history[ch].dup
          w_try = weights[ch].dup
          packed = sf_idx.to_u64 << 60
          err_acc = 0_i64

          block_len.times do |step|
            smp_idx = (frame_offset + slice_start + step) * channels + ch
            target = (buffer.samples[smp_idx].to_f64 * 32767.0).round.to_i32.clamp(-32768, 32767)
            pred = ((w_try[0] * h_try[0] + w_try[1] * h_try[1] + w_try[2] * h_try[2] + w_try[3] * h_try[3]) >> 13)

            best_q = 0
            best_q_err = Int64::MAX
            best_rec = 0
            best_deq = 0
            8.times do |q_idx|
              deq = dequant[sf_idx][q_idx]
              rec = (pred + deq).clamp(-32768, 32767)
              diff = (target - rec).to_i64
              sq = diff * diff
              if sq < best_q_err
                best_q_err = sq
                best_q = q_idx
                best_rec = rec
                best_deq = deq
              end
            end

            err_acc += best_q_err
            break if err_acc >= best_err
            packed |= (best_q.to_u64 << ((19 - step) * 3))

            delta = best_deq >> 4
            4.times { |tap| w_try[tap] += h_try[tap] < 0 ? -delta : delta }
            3.times { |tap| h_try[tap] = h_try[tap + 1] }
            h_try[3] = best_rec
          end

          if err_acc < best_err
            best_err = err_acc
            best_packed = packed
            best_hist = h_try
            best_wt = w_try
          end
        end

        history[ch] = best_hist
        weights[ch] = best_wt
        io.write_bytes(best_packed, IO::ByteFormat::BigEndian)
      end

      slice_start += 20
    end

    frame_offset += fsamples
  end

  io.to_slice
end

describe "Phase 4: Opus codec, QOA decoder, and Godot AudioStreamInteractive" do
  it "round-trips Ogg Opus across music, voice, lowdelay profiles, bitrates, 96 kHz, and loop markers" do
    buf_48k = Chime::AudioBuffer.sine(24000, 48000, 2, 440.0, 0.5_f32)
    loop_reg = Chime::LoopRegion.new(4800_i64, 19200_i64)

    [
      Chime::Codec::Opus::Profile::Music,
      Chime::Codec::Opus::Profile::Voice,
      Chime::Codec::Opus::Profile::LowDelay,
    ].each do |profile|
      encoded = Chime.encode(
        buf_48k,
        format: Chime::Format::OPUS,
        quality: 0.7_f32,
        bitrate: 96,
        loop_region: loop_reg,
        opus_profile: profile
      )
      Chime::Format.detect(encoded).should eq(Chime::Format::OPUS)

      info = Chime::Codec.inspect(encoded, filename: "tone.opus")
      info.format.should eq(Chime::Format::OPUS)
      info.channels.should eq(2)
      info.frames.should eq(24000_i64)
      info.loop_region.should eq(loop_reg)

      decoded = Chime::Codec.decode(encoded, format: Chime::Format::OPUS)
      decoded.channels.should eq(2)
      decoded.sample_rate.should eq(48000)
      decoded.frames.should eq(24000)
      peak = decoded.samples.max_of(&.abs)
      peak.should be > 0.35_f32
    end

    # 96 kHz audio works seamlessly (uses native 96 kHz QEXT if built into libopus, otherwise resamples cleanly to 48 kHz)
    buf_96k = Chime::AudioBuffer.sine(19200, 96000, 1, 880.0, 0.4_f32)
    enc_96k = Chime.encode(buf_96k, format: Chime::Format::OPUS)
    info_96k = Chime::Codec.inspect(enc_96k)
    info_96k.duration_sec.should be_close(0.2, 0.01)
    dec_96k = Chime::Codec.decode(enc_96k)
    dec_96k.frames.should be > 0
  end

  it "cooks WAV to Opus via Cooker and CLI --format opus --opus-profile voice" do
    with_temp_dir do |dir|
      src_wav = File.join(dir, "voice_line.wav")
      out_opus = File.join(dir, "voice_line.opus")
      buf = Chime::AudioBuffer.sine(16000, 44100, 1, 330.0, 0.4_f32)
      File.open(src_wav, "wb") { |file| Chime::Codec::WAV.encode(buf, file) }

      opts = Chime::CookOptions.new(
        format: Chime::Format::OPUS,
        opus_profile: Chime::Codec::Opus::Profile::Voice,
        bitrate: 48
      )
      res = Chime::Cooker.cook_file(src_wav, out_opus, opts)
      res.info.format.should eq(Chime::Format::OPUS)
      res.info.sample_rate.should eq(48000)
      File.file?(out_opus).should be_true

      cli_out = File.join(dir, "cli_music.opus")
      stdout_io = IO::Memory.new
      Chime::CLI.run(["cook", src_wav, "-o", cli_out, "--format", "opus", "--opus-profile", "music", "--json"], stdout_io).should eq(0)
      File.file?(cli_out).should be_true
    end
  end

  it "parses, decodes, checks, and acoustically deduplicates pure-Crystal QOA files" do
    with_temp_dir do |dir|
      buf = Chime::AudioBuffer.sine(8820, 44100, 2, 440.0, 0.5_f32)
      qoa_bytes = encode_test_qoa(buf)
      qoa_path = File.join(dir, "clip_a.qoa")
      wav_path = File.join(dir, "clip_b.wav")
      File.write(qoa_path, qoa_bytes)
      File.open(wav_path, "wb") { |file| Chime::Codec::WAV.encode(buf, file) }

      Chime::Format.detect(qoa_bytes).should eq(Chime::Format::QOA)
      info = Chime::Codec.inspect(qoa_bytes, filename: qoa_path)
      info.format.should eq(Chime::Format::QOA)
      info.channels.should eq(2)
      info.sample_rate.should eq(44100)
      info.frames.should eq(8820_i64)
      info.duration_sec.should be_close(0.2, 0.001)

      decoded = Chime::Codec.decode(qoa_bytes, format: Chime::Format::QOA)
      decoded.frames.should eq(8820)
      decoded.sample_rate.should eq(44100)
      max_diff = 0.0_f32
      buf.samples.size.times do |idx|
        diff = (buf.samples[idx] - decoded.samples[idx]).abs
        max_diff = diff if diff > max_diff
      end
      max_diff.should be < 0.02_f32

      chk = Chime::Checker.run([qoa_path], Chime::Checker::Config.new(expected_sample_rate: 44100, expected_channels: 2))
      chk.passed?.should be_true

      dedup = Chime::Deduplicator.run([qoa_path, wav_path], mode: Chime::Deduplicator::Mode::Acoustic)
      dedup.duplicate_groups.should eq(1)
    end
  end

  it "emits deterministic Godot 4 AudioStreamInteractive .tres resources via API and CLI" do
    with_temp_dir do |dir|
      res_root = File.join(dir, "game")
      audio_dir = File.join(res_root, "audio")
      FileUtils.mkdir_p(audio_dir)

      explore_ogg = File.join(audio_dir, "explore.ogg")
      combat_ogg = File.join(audio_dir, "combat.ogg")
      stinger_ogg = File.join(audio_dir, "stinger.ogg")
      tone = Chime::AudioBuffer.sine(4800, 48000, 1, 220.0, 0.3_f32)
      [explore_ogg, combat_ogg, stinger_ogg].each do |path|
        File.open(path, "wb") { |file| Chime::Codec::Vorbis.encode(tone, file) }
      end

      manifest_path = File.join(audio_dir, "music.interactive.yml")
      File.write(manifest_path, <<-YAML)
          res_root: #{res_root}
          output: #{File.join(audio_dir, "music_interactive.tres")}
          initial_clip: explore
          clips:
            - name: explore
              stream: explore.ogg
              auto_advance: disabled
            - name: combat
              stream: combat.ogg
              auto_advance: enabled
              next_clip: explore
            - name: stinger
              stream: stinger.ogg
          transitions:
            - from: explore
              to: combat
              from_time: next_beat
              to_time: start
              fade_mode: cross
              fade_beats: 2.0
              filler_clip: stinger
            - from: any
              to: explore
              from_time: end
              to_time: same_position
              fade_mode: automatic
              fade_beats: 1.5
              hold_previous: true
        YAML

      stdout_io = IO::Memory.new
      Chime::CLI.run(["godot-interactive", manifest_path, "--json"], stdout_io).should eq(0)
      rep = JSON.parse(stdout_io.to_s)
      rep["total"].as_i.should eq(1)
      rep["written"].as_i.should eq(1)

      tres_path = File.join(audio_dir, "music_interactive.tres")
      File.file?(tres_path).should be_true
      tres = File.read(tres_path)
      tres.should contain("[gd_resource type=\"AudioStreamInteractive\" load_steps=4 format=3]")
      tres.should contain("clip_count = 3")
      tres.should contain("initial_clip = 0")
      tres.should contain("clip_0/name = &\"explore\"")
      tres.should contain("clip_1/next_clip = 0")
      tres.should contain("Vector2i(0, 1):")
      tres.should contain("\"fade_mode\": 3")
      tres.should contain("\"use_filler_clip\": true")
      tres.should contain("Vector2i(-1, 0):")
      tres.should contain("\"hold_previous\": true")

      # Second invocation is a no-op write (idempotent)
      stdout_io.clear
      Chime::CLI.run(["godot-interactive", manifest_path, "--json"], stdout_io).should eq(0)
      JSON.parse(stdout_io.to_s)["unchanged"].as_i.should eq(1)
    end
  end

  it "supports previous_position transitions, ext_resource deduplication, BPM/loop import sync, intro+loop crossfade, and beat-sync manifest auditing" do
    with_temp_dir do |dir|
      res_root = File.join(dir, "game")
      audio_dir = File.join(res_root, "audio")
      FileUtils.mkdir_p(audio_dir)

      # 1. Cook an intro + loop WAV (1s intro + 2s body + 0.25s tail = 3.25s @ 44.1kHz, 120 BPM => 4-beat body = 2.0s)
      sr = 44100
      intro_loop_wav = File.join(dir, "raw_intro_loop.wav")
      raw_buf = Chime::AudioBuffer.sine((sr * 3.25).round.to_i32, sr, 2, 220.0, 0.35_f32)
      Chime.write(
        intro_loop_wav,
        raw_buf,
        format: Chime::Format::WAV,
        loop_region: Chime::LoopRegion.new(sr.to_i64, raw_buf.frames.to_i64)
      )

      explore_ogg = File.join(audio_dir, "explore_loop.ogg")
      combat_ogg = File.join(audio_dir, "combat_loop.ogg")
      sting_ogg = File.join(audio_dir, "combat_sting.ogg")

      cook_res = Chime::Cooker.cook_file(
        intro_loop_wav,
        explore_ogg,
        Chime::CookOptions.new(
          format: Chime::Format::OGG,
          loop_crossfade_ms: 250.0,
          target_lufs: -16.0,
          bpm: 120.0,
          bar_beats: 4
        )
      )
      cook_res.info.bpm.should eq(120.0)
      cook_res.info.beat_count.should eq(4) # 2.0s loop body @ 120 BPM = 4 beats
      cook_res.info.bar_beats.should eq(4)
      lr = cook_res.info.loop_region.not_nil!
      lr.start_frame.should eq(sr.to_i64)
      lr.end_frame.should eq(cook_res.info.frames)

      # Combat loop at 120 BPM (2.0s exact = 4 beats)
      combat_wav = File.join(dir, "raw_combat.wav")
      Chime.write(combat_wav, Chime::AudioBuffer.sine(sr * 2, sr, 2, 330.0, 0.3_f32), format: Chime::Format::WAV)
      stdout_io = IO::Memory.new
      Chime::CLI.run(["cook", combat_wav, "-o", combat_ogg, "--format", "ogg", "--bpm", "120", "--bar-beats", "4", "--json"], stdout_io).should eq(0)

      # Short non-looping filler stinger without BPM
      Chime.write(sting_ogg, Chime::AudioBuffer.sine(sr // 2, sr, 2, 660.0, 0.25_f32), format: Chime::Format::OGG)

      # Create initial Godot .import sidecars with bpm=0 (default Godot import)
      [explore_ogg, combat_ogg, sting_ogg].each do |path|
        File.write("#{path}.import", <<-IMPORT)
          [remap]
          importer="oggvorbisstr"

          [params]
          loop=false
          loop_offset=0
          bpm=0
          beat_count=0
          bar_beats=4
          IMPORT
      end

      manifest_path = File.join(audio_dir, "music.interactive.yml")
      File.write(manifest_path, <<-YAML)
          res_root: #{res_root}
          output: #{File.join(audio_dir, "music_interactive.tres")}
          initial_clip: explore
          clips:
            - name: explore
              stream: explore_loop.ogg
              bpm: 120
              bar_beats: 4
            - name: explore_alt
              stream: explore_loop.ogg
              bpm: 120
            - name: combat
              stream: combat_loop.ogg
              bpm: 120
              bar_beats: 4
            - name: sting
              stream: combat_sting.ogg
          transitions:
            - from: explore
              to: combat
              from_time: next_bar
              to_time: start
              fade_mode: cross
              fade_beats: 2.0
              filler_clip: sting
              hold_previous: true
            - from: combat
              to: explore
              from_time: next_beat
              to_time: previous_position
              fade_mode: cross
              fade_beats: 2.0
            - from: any
              to: any
              from_time: next_beat
              to_time: start
              fade_mode: cross
              fade_beats: 1.0
        YAML

      # Before godot-imports sync, --check catches bpm=0 in .ogg.import
      stdout_io.clear
      Chime::CLI.run(["godot-interactive", manifest_path, "--check", "--json"], stdout_io).should eq(2)
      check_json = JSON.parse(stdout_io.to_s)
      check_json["passed"].as_bool.should be_false
      rules = check_json["issues"].as_a.map(&.["rule"].as_s)
      rules.should contain("chime.interactive.missing_bpm")

      # ImportAuditor also detects beat_metadata_mismatch and loop_offset_mismatch before sync
      audit_issues = Chime::Godot::ImportAuditor.audit(explore_ogg, Chime.inspect_file(explore_ogg))
      audit_rules = audit_issues.map(&.rule)
      audit_rules.should contain("godot4.loop_disabled")
      audit_rules.should contain("godot4.loop_offset_mismatch")
      audit_rules.should contain("godot4.beat_metadata_mismatch")

      # Run godot-imports to sync loop, loop_offset, bpm, beat_count, bar_beats
      enf_rep = Chime::Godot::ImportEnforcer.run([audio_dir])
      enf_rep.passed?.should be_true
      explore_imp = File.read("#{explore_ogg}.import")
      explore_imp.should contain("loop=true")
      explore_imp.should contain("loop_offset=1")
      explore_imp.should contain("bpm=120")
      explore_imp.should contain("beat_count=4")
      explore_imp.should contain("bar_beats=4")

      # Now interactive --check --strict passes cleanly (and filler-only sting needs no BPM),
      # including when --res-root is passed as a relative path from CWD while the manifest sits in a subdirectory.
      subdir = File.join(res_root, "tools", "audio")
      FileUtils.mkdir_p(subdir)
      sub_manifest = File.join(subdir, "sub.interactive.yml")
      File.write(sub_manifest, <<-YAML)
          initial_clip: explore
          clips:
            - name: explore
              stream: res://audio/explore_loop.ogg
              bpm: 120
            - name: combat
              stream: res://audio/combat_loop.ogg
              bpm: 120
          transitions:
            - from: explore
              to: combat
              from_time: next_beat
              to_time: start
              fade_beats: 1.0
        YAML
      Dir.cd(res_root) do
        stdout_io.clear
        Chime::CLI.run(["godot-interactive", sub_manifest, "--res-root", ".", "--check", "--strict", "--json"], stdout_io).should eq(0)
      end

      stdout_io.clear
      Chime::CLI.run(["godot-interactive", manifest_path, "--check", "--strict", "--json"], stdout_io).should eq(0)

      # Emit .tres and verify deduplicated ext_resources + previous_position (to_time=2)
      stdout_io.clear
      Chime::CLI.run(["godot-interactive", manifest_path, "--json"], stdout_io).should eq(0)
      tres = File.read(File.join(audio_dir, "music_interactive.tres"))
      tres.should contain("[gd_resource type=\"AudioStreamInteractive\" load_steps=4 format=3]")
      tres.should contain("clip_count = 4")
      tres.should contain("\"to_time\": 2")
      tres.scan("res://audio/explore_loop.ogg").size.should eq(1)

      # Rejects auto_advance=enabled without next_clip and duplicate transitions
      bad_manifest = File.join(audio_dir, "bad.interactive.yml")
      File.write(bad_manifest, <<-YAML)
          res_root: #{res_root}
          clips:
            - name: a
              stream: combat_loop.ogg
              auto_advance: enabled
        YAML
      expect_raises(Chime::ValidationError, /next_clip/) do
        Chime::Godot::InteractiveEmitter.emit_from_manifest(bad_manifest)
      end

      dup_manifest = File.join(audio_dir, "dup.interactive.yml")
      File.write(dup_manifest, <<-YAML)
          res_root: #{res_root}
          clips:
            - name: a
              stream: combat_loop.ogg
            - name: b
              stream: explore_loop.ogg
          transitions:
            - from: a
              to: b
              fade_beats: 1.0
            - from: a
              to: b
              fade_beats: 2.0
        YAML
      expect_raises(Chime::ValidationError, /Duplicate transition/) do
        Chime::Godot::InteractiveEmitter.emit_from_manifest(dup_manifest)
      end
    end
  end
end
