require "./spec_helper"

describe "Chime loop workflow, seam analysis, chime tags, and Godot .import creation" do
  it "extracts --start / --duration / --end ranges in a single chime cook pass and validates bounds" do
    with_temp_dir do |dir|
      sr = 48000
      # 3.0s recording: 0..1s silence, 1..2s 220 Hz tone, 2..3s 880 Hz tone
      frames = sr * 3
      src_buf = Chime::AudioBuffer.zeros(frames: frames, sample_rate: sr, channels: 2)
      frames.times do |frame|
        t = frame.to_f64 / sr.to_f64
        val = if frame < sr
                0.0_f32
              elsif frame < sr * 2
                (0.4 * Math.sin(Math::TAU * 220.0 * t)).to_f32
              else
                (0.4 * Math.sin(Math::TAU * 880.0 * t)).to_f32
              end
        src_buf.set_sample(frame, 0, val)
        src_buf.set_sample(frame, 1, val)
      end

      raw_wav = File.join(dir, "engine_take.wav")
      Chime.write(raw_wav, src_buf, format: Chime::Format::WAV, bit_depth: 16)

      # Single-pass --start + --duration + DSP chain + --loop-crossfade + --loop-preroll
      out_ogg = File.join(dir, "engine_mid_loop.ogg")
      out_io = IO::Memory.new
      err_io = IO::Memory.new
      code = Chime::CLI.run([
        "cook", raw_wav, "-o", out_ogg,
        "--start", "1.0", "--duration", "1.0",
        "--highpass", "80", "--loop-crossfade", "50", "--loop-preroll", "100",
        "--target-lufs", "-14", "--json",
      ], out_io, err_io)
      code.should eq(0)

      cook_json = JSON.parse(out_io.to_s)
      dur = cook_json["info"]["duration_sec"].as_f
      # 1.0s minus 50ms crossfade = 0.95s
      dur.should be_close(0.95, 0.015)
      cook_json["metrics"]["integrated_lufs"].as_f.should be_close(-14.0, 0.6)
      cook_json["metrics"]["loop_seam"]["slope_click_db"].as_f.should be < -40.0

      # --start + --end without crossfade
      out_wav = File.join(dir, "engine_end_slice.wav")
      out_io2 = IO::Memory.new
      err_io2 = IO::Memory.new
      code2 = Chime::CLI.run([
        "cook", raw_wav, "-o", out_wav,
        "--format", "wav", "--start", "1.25", "--end", "2.0",
      ], out_io2, err_io2)
      code2.should eq(0)
      Chime.inspect_file(out_wav).duration_sec.should be_close(0.75, 0.005)

      # Validation errors
      bad_io = IO::Memory.new
      bad_err = IO::Memory.new
      Chime::CLI.run(["cook", raw_wav, "-o", out_wav, "--duration", "0.5", "--end", "2.0"], bad_io, bad_err).should eq(1)
      bad_err.to_s.should contain("Cannot specify both duration_sec and end_sec")

      bad_err.clear
      Chime::CLI.run(["cook", raw_wav, "-o", out_wav, "--start", "5.0"], bad_io, bad_err).should eq(1)
      bad_err.to_s.should contain("exceeds audio duration")

      bad_err.clear
      Chime::CLI.run(["cook", raw_wav, "-o", out_wav, "--start", "2.0", "--end", "1.5"], bad_io, bad_err).should eq(1)
      bad_err.to_s.should contain("must be > start_sec")

      # Manifest YAML support for start_sec / duration_sec
      manifest_yml = File.join(dir, "chime.yml")
      manifest_out = File.join(dir, "manifest_out")
      File.write(manifest_yml, <<-YAML)
        version: 1
        sets:
          - name: engine
            source: #{raw_wav}
            output: #{File.join(manifest_out, "engine_slice.wav")}
            format: wav
            start_sec: 1.0
            duration_sec: 0.5
        YAML
      m_out = IO::Memory.new
      m_err = IO::Memory.new
      Chime::CLI.run(["cook", manifest_yml], m_out, m_err).should eq(0)
      Chime.inspect_file(File.join(manifest_out, "engine_slice.wav")).duration_sec.should be_close(0.5, 0.005)
    end
  end

  it "computes detailed loop-seam metrics (jump, slope click, RMS mismatch) and checks them" do
    sr = 48000
    frames = sr # 1.0s

    # 1. Seamless integer-cycle sine
    seamless = Chime::AudioBuffer.sine(frames: frames, sample_rate: sr, channels: 1, frequency: 120.0, amplitude: 0.5_f32)
    s_seam = Chime::Analyzer.analyze_loop_seam(seamless)
    s_seam.amplitude_jump_db.should be < -35.0
    s_seam.slope_click_db.should be < -60.0
    s_seam.rms_mismatch_db.should be < 0.05

    # 2. Opposite-slope zero-crossing kink (both ends at 0.0, but slope flips at wrap)
    # 0.5 cycles inclusive of 1000 Hz -> starts at 0 going up, ends at 0 going down -> wraps into going up!
    half_cycles = Chime::AudioBuffer.zeros(frames: sr // 2000 + 1, sample_rate: sr, channels: 1)
    half_cycles.frames.times do |frame|
      t = frame.to_f64 / sr.to_f64
      half_cycles.set_sample(frame, 0, (0.5 * Math.sin(Math::TAU * 1000.0 * t)).to_f32)
    end
    kink_seam = Chime::Analyzer.analyze_loop_seam(half_cycles)
    kink_seam.amplitude_jump_db.should be < -80.0
    kink_seam.slope_click_db.should be > -25.0

    # 3. Loudness mismatch across end->start boundary (fades steadily from 0.1 up to 0.7)
    ramped = Chime::AudioBuffer.zeros(frames: frames, sample_rate: sr, channels: 1)
    frames.times do |frame|
      t = frame.to_f64 / sr.to_f64
      env = 0.1 + 0.6 * (frame.to_f64 / frames.to_f64)
      ramped.set_sample(frame, 0, (env * Math.sin(Math::TAU * 120.0 * t)).to_f32)
    end
    r_seam = Chime::Analyzer.analyze_loop_seam(ramped)
    r_seam.rms_mismatch_db.should be > 6.0

    with_temp_dir do |dir|
      loop_wav = File.join(dir, "ramped_loop.wav")
      Chime.write(loop_wav, ramped, format: Chime::Format::WAV)

      # inspect --metrics exposes loop_seam in text and JSON
      insp_out = IO::Memory.new
      insp_err = IO::Memory.new
      Chime::CLI.run(["inspect", loop_wav, "--metrics"], insp_out, insp_err).should eq(0)
      insp_out.to_s.should contain("loop_seam: click=")
      insp_out.to_s.should contain("rms_diff=")

      insp_json_io = IO::Memory.new
      Chime::CLI.run(["inspect", loop_wav, "--metrics", "--json"], insp_json_io, insp_err).should eq(0)
      parsed_insp = JSON.parse(insp_json_io.to_s)
      parsed_insp["metrics"]["loop_seam"]["rms_mismatch_db"].as_f.should be > 6.0

      # check --max-loop-seam-rms-db catches RMS mismatch and --max-loop-seam-db alias works
      chk_out = IO::Memory.new
      chk_err = IO::Memory.new
      Chime::CLI.run(["check", loop_wav, "--max-loop-seam-rms-db", "1.0", "--json"], chk_out, chk_err).should eq(2)
      chk_json = JSON.parse(chk_out.to_s)
      chk_json["issues"].as_a.map(&.["rule"].as_s).should contain("chime.loop_seam_rms")

      chk_out.clear
      Chime::CLI.run(["check", loop_wav, "--max-loop-seam-db", "-60", "--json"], chk_out, chk_err).should eq(2)
      chk_json2 = JSON.parse(chk_out.to_s)
      chk_json2["issues"].as_a.map(&.["rule"].as_s).should contain("chime.loop_seam")
    end
  end

  it "snaps loop boundaries to phase-aligned zero-crossings and finds steady loops with chime loop-find" do
    with_temp_dir do |dir|
      sr = 48000
      # Construct a 4.0s engine recording:
      # 0.0..1.0s: rev-up chirp (unsteady frequency + rising level)
      # 1.0..3.0s: steady 120 Hz + 240 Hz harmonic engine idle
      # 3.0..4.0s: rev-down tail (falling level)
      frames = sr * 4
      buf = Chime::AudioBuffer.zeros(frames: frames, sample_rate: sr, channels: 2)
      frames.times do |frame|
        t = frame.to_f64 / sr.to_f64
        val = if frame < sr
                u = frame.to_f64 / sr.to_f64
                env = 0.1 + 0.35 * u
                freq = 70.0 + 50.0 * u
                (env * Math.sin(Math::TAU * freq * t)).to_f32
              elsif frame < sr * 3
                (0.35 * Math.sin(Math::TAU * 120.0 * t) + 0.12 * Math.sin(Math::TAU * 240.0 * t)).to_f32
              else
                u = (frame - sr * 3).to_f64 / sr.to_f64
                env = 0.45 * (1.0 - 0.8 * u)
                (env * Math.sin(Math::TAU * (120.0 - 40.0 * u) * t)).to_f32
              end
        buf.set_sample(frame, 0, val)
        buf.set_sample(frame, 1, val)
      end

      raw_wav = File.join(dir, "engine_recording.wav")
      Chime.write(raw_wav, buf, format: Chime::Format::WAV, bit_depth: 24)

      # 1. Test --snap-zero-crossing in chime cook on an off-phase cut inside the steady region
      # 120 Hz period = 400 frames = 8.333ms. Picking start=1.002s & end=2.005s creates a bad discontinuity.
      unsnapped = Chime::Transforms::Trim.extract_range(buf, start_sec: 1.002, end_sec: 2.005)
      Chime::Analyzer.compute_loop_seam_db(unsnapped).should be > -20.0

      snapped_wav = File.join(dir, "engine_snapped_loop.wav")
      out_io = IO::Memory.new
      err_io = IO::Memory.new
      Chime::CLI.run([
        "cook", raw_wav, "-o", snapped_wav,
        "--format", "wav", "--bit-depth", "24",
        "--start", "1.002", "--end", "2.005",
        "--snap-zero-crossing", "--snap-window", "20",
        "--no-limiter",
      ], out_io, err_io).should eq(0)

      snapped_rep = Chime.analyze_file(snapped_wav)
      snapped_seam = snapped_rep.metrics.not_nil!.loop_seam
      snapped_seam.slope_click_db.should be < -45.0
      snapped_seam.amplitude_jump_db.should be < -35.0

      # 2. Test chime loop-find finding the steady middle segment and writing -o
      found_wav = File.join(dir, "best_loop.wav")
      find_out = IO::Memory.new
      find_err = IO::Memory.new
      Chime::CLI.run([
        "loop-find", raw_wav,
        "--min-duration", "0.8", "--max-duration", "1.5",
        "--top", "3", "-o", found_wav, "--json",
      ], find_out, find_err).should eq(0)

      find_json = JSON.parse(find_out.to_s)
      cands = find_json["candidates"].as_a
      cands.size.should be >= 1
      best = cands[0]
      best["start_sec"].as_f.should be >= 0.95
      best["end_sec"].as_f.should be <= 3.05
      best["correlation"].as_f.should be > 0.95
      best["loop_seam"]["slope_click_db"].as_f.should be < -40.0
      File.file?(found_wav).should be_true
      Chime.analyze_file(found_wav).metrics.not_nil!.loop_seam.slope_click_db.should be < -40.0
    end
  end

  it "embeds CHIME_* tags and respects --skip-crossfade-if-looped and --respect-chime-tags" do
    with_temp_dir do |dir|
      sr = 48000
      raw_buf = Chime::AudioBuffer.sine(frames: sr, sample_rate: sr, channels: 2, frequency: 180.0, amplitude: 0.4_f32)
      raw_wav = File.join(dir, "engine_raw_loop.wav")
      Chime.write(raw_wav, raw_buf, format: Chime::Format::WAV)

      # Stage 1: cook to pre-mastered WAV with 100ms loop crossfade -> 0.9s
      master_wav = File.join(dir, "engine_master_loop.wav")
      res1 = Chime::Cooker.cook_file(
        raw_wav,
        master_wav,
        Chime::CookOptions.new(
          format: Chime::Format::WAV,
          bit_depth: 24,
          loop_crossfade_ms: 100.0,
          target_lufs: -14.0,
          ceiling_db: -1.0
        )
      )
      res1.info.duration_sec.should be_close(0.9, 0.005)
      res1.info.chime_loop_cooked?.should be_true
      res1.info.chime_limited?.should be_true
      res1.info.chime_ceiling_db.not_nil!.should be_close(-1.0, 0.01)

      # Stage 2a: --skip-crossfade-if-looped skips re-crossfading (duration stays 0.9s, not 0.8s)
      ogg_skip_xfade = File.join(dir, "engine_skip_xfade.ogg")
      res2 = Chime::Cooker.cook_file(
        master_wav,
        ogg_skip_xfade,
        Chime::CookOptions.new(
          format: Chime::Format::OGG,
          loop_crossfade_ms: 100.0,
          skip_crossfade_if_looped: true
        )
      )
      res2.skipped_crossfade?.should be_true
      res2.skipped_limiting?.should be_false
      res2.info.duration_sec.should be_close(0.9, 0.01)
      res2.info.chime_loop_cooked?.should be_true

      # Stage 2b: --respect-chime-tags skips BOTH re-crossfading and re-limiting when already mastered
      ogg_respected = File.join(dir, "engine_respected.ogg")
      out_io = IO::Memory.new
      err_io = IO::Memory.new
      Chime::CLI.run([
        "cook", master_wav, "-o", ogg_respected,
        "--format", "ogg",
        "--loop-crossfade", "100",
        "--target-lufs", "-14",
        "--ceiling", "-1.0",
        "--respect-chime-tags",
        "--json",
      ], out_io, err_io).should eq(0)

      res3_json = JSON.parse(out_io.to_s)
      res3_json["skipped_crossfade"].as_bool.should be_true
      res3_json["skipped_limiting"].as_bool.should be_true
      res3_json["info"]["duration_sec"].as_f.should be_close(0.9, 0.01)
      res3_json["info"]["chime_tags"]["CHIME_LOOP_COOKED"].as_s.should eq("1")
      res3_json["info"]["chime_tags"]["CHIME_LIMITED"].as_s.should eq("1")

      # CLI inspect prints chime_tags
      insp_io = IO::Memory.new
      Chime::CLI.run(["inspect", ogg_respected], insp_io, err_io).should eq(0)
      insp_io.to_s.should contain("chime_tags=CHIME_CEILING_DB=-1 CHIME_LIMITED=1 CHIME_LOOP_COOKED=1")

      # Stage 2c: --start / --duration invalidates CHIME_LOOP_COOKED so new slice IS crossfaded
      ogg_resliced = File.join(dir, "engine_resliced.ogg")
      res4 = Chime::Cooker.cook_file(
        master_wav,
        ogg_resliced,
        Chime::CookOptions.new(
          format: Chime::Format::OGG,
          start_sec: 0.0,
          duration_sec: 0.6,
          loop_crossfade_ms: 100.0,
          respect_chime_tags: true
        )
      )
      res4.skipped_crossfade?.should be_false
      res4.info.duration_sec.should be_close(0.5, 0.015)

      # Stage 2d: --no-chime-tags omits tags
      untagged_wav = File.join(dir, "untagged.wav")
      res5 = Chime::Cooker.cook_file(
        raw_wav,
        untagged_wav,
        Chime::CookOptions.new(format: Chime::Format::WAV, write_chime_tags: false)
      )
      res5.info.chime_tags.should be_nil

      # Opus & AIFF tag round-trips
      tags = {"CHIME_LOOP_COOKED" => "1", "CHIME_LIMITED" => "1", "CHIME_CEILING_DB" => "-1"}
      aiff_path = File.join(dir, "tagged.aiff")
      Chime.write(aiff_path, raw_buf, format: Chime::Format::AIFF, chime_tags: tags)
      Chime.inspect_file(aiff_path).chime_tags.should eq(tags)

      if Chime::Codec::Opus.encode_supported?
        opus_path = File.join(dir, "tagged.opus")
        Chime.write(opus_path, raw_buf, format: Chime::Format::OPUS, chime_tags: tags)
        Chime.inspect_file(opus_path).chime_tags.should eq(tags)
      end
    end
  end

  it "generates missing Godot 4 .import sidecars with chime godot-imports --create-missing" do
    with_temp_dir do |dir|
      File.write(File.join(dir, "project.godot"), "config_version=5\n")
      audio_dir = File.join(dir, "audio")
      loops_dir = File.join(audio_dir, "loops")
      FileUtils.mkdir_p(loops_dir)

      tone = Chime::AudioBuffer.sine(frames: 22050, sample_rate: 44100, channels: 1, frequency: 440.0, amplitude: 0.4_f32)
      big_buf = Chime::AudioBuffer.sine(frames: 300_000, sample_rate: 44100, channels: 2, frequency: 110.0, amplitude: 0.3_f32)

      idle_ogg = File.join(loops_dir, "engine_idle_loop.ogg")
      click_wav = File.join(audio_dir, "ui_click.wav")
      amb_wav = File.join(loops_dir, "wind_loop.wav")
      music_mp3 = File.join(loops_dir, "theme_loop.mp3")

      Chime.write(idle_ogg, tone, format: Chime::Format::OGG, bpm: 120.0, beat_count: 1, bar_beats: 4)
      Chime.write(click_wav, tone, format: Chime::Format::WAV)
      Chime.write(amb_wav, big_buf, format: Chime::Format::WAV, loop_region: Chime::LoopRegion.new(500_i64, 290_000_i64))
      if Chime::Codec::MP3.encode_supported?
        Chime.write(music_mp3, tone, format: Chime::Format::MP3)
      end

      # 1. --create-missing --check fails without writing files
      chk_out = IO::Memory.new
      chk_err = IO::Memory.new
      Chime::CLI.run(["godot-imports", audio_dir, "--create-missing", "--check"], chk_out, chk_err).should eq(2)
      File.file?("#{idle_ogg}.import").should be_false

      # 2. --create-missing --dry-run reports would create without writing files
      dry_out = IO::Memory.new
      Chime::CLI.run(["godot-imports", audio_dir, "--create-missing", "--dry-run"], dry_out, chk_err).should eq(0)
      dry_out.to_s.should contain("would create")
      File.file?("#{idle_ogg}.import").should be_false

      # 3. --create-missing writes all missing .import sidecars with project.godot auto-detected res:// paths
      run_out = IO::Memory.new
      Chime::CLI.run(["godot-imports", audio_dir, "--create-missing", "--json"], run_out, chk_err).should eq(0)
      rep_json = JSON.parse(run_out.to_s)
      expected_count = Chime::Codec::MP3.encode_supported? ? 4 : 3
      rep_json["created_files"].as_i.should eq(expected_count)

      idle_imp = File.read("#{idle_ogg}.import")
      idle_imp.should contain("importer=\"oggvorbisstr\"")
      idle_imp.should contain("type=\"AudioStreamOggVorbis\"")
      idle_imp.should contain("source_file=\"res://audio/loops/engine_idle_loop.ogg\"")
      idle_imp.should contain("loop=true")
      idle_imp.should contain("bpm=120")
      idle_imp.should contain("beat_count=1")
      idle_imp.should contain("bar_beats=4")

      click_imp = File.read("#{click_wav}.import")
      click_imp.should contain("importer=\"wav\"")
      click_imp.should contain("type=\"AudioStreamWAV\"")
      click_imp.should contain("source_file=\"res://audio/ui_click.wav\"")
      click_imp.should contain("edit/loop_mode=0")
      click_imp.should contain("compress/mode=0")

      amb_imp = File.read("#{amb_wav}.import")
      amb_imp.should contain("source_file=\"res://audio/loops/wind_loop.wav\"")
      amb_imp.should contain("edit/loop_mode=2")
      amb_imp.should contain("edit/loop_begin=500")
      amb_imp.should contain("edit/loop_end=290000")
      amb_imp.should contain("compress/mode=2")

      if Chime::Codec::MP3.encode_supported?
        mp3_imp = File.read("#{music_mp3}.import")
        mp3_imp.should contain("importer=\"mp3\"")
        mp3_imp.should contain("type=\"AudioStreamMP3\"")
        mp3_imp.should contain("source_file=\"res://audio/loops/theme_loop.mp3\"")
        mp3_imp.should contain("loop=true")
      end

      # 4. Re-running --create-missing --check passes cleanly
      rechk_out = IO::Memory.new
      Chime::CLI.run(["godot-imports", audio_dir, "--create-missing", "--check"], rechk_out, chk_err).should eq(0)

      # 5. Checker with --target godot4 finds zero errors and zero warnings
      audit_rep = Chime::Checker.run([audio_dir], Chime::Checker::Config.new(target: Chime::Target::Godot4))
      audit_rep.issues.should be_empty
    end
  end
end
