require "digest/sha256"
require "file_utils"
require "json"
require "option_parser"
require "../src/chime"

module ChimeBench
  struct ToolInfo
    include JSON::Serializable

    getter name : String
    getter path : String?
    getter version : String?
    getter? available : Bool

    def initialize(@name : String, @path : String?, @version : String?, @available : Bool)
    end
  end

  struct BenchEntry
    include JSON::Serializable

    getter scenario : String
    getter label : String
    getter tool : String
    getter parallelism : String
    getter threads : Int32
    getter files : Int32
    getter total_audio_sec : Float64
    getter runs_ms : Array(Float64)
    getter median_ms : Float64
    getter min_ms : Float64
    getter max_ms : Float64
    getter files_per_sec : Float64
    getter realtime_x : Float64
    getter notes : String
    getter verified_ok : Bool

    def initialize(
      @scenario : String,
      @label : String,
      @tool : String,
      @parallelism : String,
      @threads : Int32,
      @files : Int32,
      @total_audio_sec : Float64,
      @runs_ms : Array(Float64),
      @median_ms : Float64,
      @min_ms : Float64,
      @max_ms : Float64,
      @files_per_sec : Float64,
      @realtime_x : Float64,
      @notes : String = "",
      @verified_ok : Bool = true,
    )
    end
  end

  struct AccuracySample
    include JSON::Serializable

    getter tool : String
    getter files_checked : Int32
    getter mean_lufs : Float64
    getter min_lufs : Float64
    getter max_lufs : Float64
    getter max_abs_lufs_err : Float64
    getter max_true_peak_dbtp : Float64
    getter clipping_files : Int32

    def initialize(
      @tool : String,
      @files_checked : Int32,
      @mean_lufs : Float64,
      @min_lufs : Float64,
      @max_lufs : Float64,
      @max_abs_lufs_err : Float64,
      @max_true_peak_dbtp : Float64,
      @clipping_files : Int32,
    )
    end
  end

  struct BenchReport
    include JSON::Serializable

    getter generated_at : String
    getter machine : String
    getter cpu_cores : Int32
    getter chime_version : String
    getter file_count : Int32
    getter total_wav_audio_sec : Float64
    getter timed_runs : Int32
    getter tools : Array(ToolInfo)
    getter results : Array(BenchEntry)
    getter accuracy_b3b : Array(AccuracySample)

    def initialize(
      @generated_at : String,
      @machine : String,
      @cpu_cores : Int32,
      @chime_version : String,
      @file_count : Int32,
      @total_wav_audio_sec : Float64,
      @timed_runs : Int32,
      @tools : Array(ToolInfo),
      @results : Array(BenchEntry),
      @accuracy_b3b : Array(AccuracySample),
    )
    end
  end

  class Runner
    BENCH_DIR    = __DIR__
    REPO_ROOT    = File.expand_path("..", __DIR__)
    FIXTURES_DIR = File.join(BENCH_DIR, ".fixtures")
    OUT_DIR      = File.join(BENCH_DIR, ".out")

    getter count : Int32
    getter runs : Int32
    getter jobs : Int32
    getter regenerate : Bool
    getter json_path : String?
    getter only : Set(String)?

    getter chime_bin : String
    getter tool_paths : Hash(String, String?)
    getter? ffmpeg_has_libvorbis : Bool = false
    getter results : Array(BenchEntry) = [] of BenchEntry
    getter accuracy_b3b : Array(AccuracySample) = [] of AccuracySample

    def initialize(
      @count : Int32,
      @runs : Int32,
      @jobs : Int32,
      @regenerate : Bool,
      @json_path : String?,
      @only : Set(String)?,
    )
      local_chime = File.join(REPO_ROOT, "bin", "chime")
      @chime_bin = File::Info.executable?(local_chime) ? local_chime : (Process.find_executable("chime") || raise("chime binary not found; run 'shards build --release -Dexecution_context'"))

      @tool_paths = {
        "chime"            => @chime_bin,
        "ffmpeg"           => find_exec("ffmpeg"),
        "ffprobe"          => find_exec("ffprobe"),
        "sox"              => find_exec("sox"),
        "soxi"             => find_exec("soxi"),
        "rsgain"           => find_exec("rsgain"),
        "mediainfo"        => find_exec("mediainfo"),
        "czkawka_cli"      => find_exec("czkawka_cli"),
        "ffmpeg-normalize" => find_exec("ffmpeg-normalize", [File.expand_path("~/.local/bin/ffmpeg-normalize")]),
        "oggenc"           => find_exec("oggenc"),
        "lame"             => find_exec("lame"),
        "flac"             => find_exec("flac"),
      }

      if ff = @tool_paths["ffmpeg"]
        _, enc_out, _ = run_cmd(ff, ["-hide_banner", "-encoders"])
        @ffmpeg_has_libvorbis = enc_out.lines.any?(&.includes?("libvorbis"))
      end
    end

    private def find_exec(name : String, extra_paths : Array(String) = [] of String) : String?
      if p = Process.find_executable(name)
        return p
      end
      extra_paths.each do |candidate|
        return candidate if File::Info.executable?(candidate)
      end
      nil
    end

    private def run_cmd(exe : String, args : Array(String), allowed_codes : Array(Int32) = [0], chdir : String? = nil) : {Int32, String, String}
      stdout = IO::Memory.new
      stderr = IO::Memory.new
      status = Process.run(exe, args, output: stdout, error: stderr, chdir: chdir)
      unless allowed_codes.includes?(status.exit_code)
        raise "Command failed (#{status.exit_code}): #{exe} #{args.join(" ")}\nstderr: #{stderr.to_s}"
      end
      {status.exit_code, stdout.to_s, stderr.to_s}
    end

    private def run_cmd_parallel(items : Array(T), jobs : Int32, &block : T -> Nil) : Nil forall T
      if jobs <= 1 || items.size <= 1
        items.each { |item| block.call(item) }
        return
      end

      worker_count = Math.min(jobs, items.size)
      queue = Channel(T?).new(items.size + worker_count)
      items.each { |item| queue.send(item) }
      worker_count.times { queue.send(nil) }

      done = Channel(Exception?).new(worker_count)
      worker_count.times do
        spawn do
          err : Exception? = nil
          loop do
            item = queue.receive
            break if item.nil?
            begin
              block.call(item)
            rescue ex
              err ||= ex
            end
          end
          done.send(err)
        end
      end

      first_err : Exception? = nil
      worker_count.times do
        if ex = done.receive
          first_err ||= ex
        end
      end
      raise first_err if first_err
    end

    private def should_run?(scenario : String) : Bool
      filter = @only
      return true unless filter
      s = scenario.upcase
      filter.any? { |f| s == f || s.starts_with?(f) }
    end

    private def tool_version(name : String) : String?
      path = @tool_paths[name]?
      return nil unless path
      begin
        case name
        when "chime"
          _, stdout_str, _ = run_cmd(path, ["--version"])
          stdout_str.lines.first?.try(&.strip)
        when "ffmpeg", "ffprobe"
          _, stdout_str, _ = run_cmd(path, ["-version"])
          stdout_str.lines.first?.try(&.strip)
        when "sox", "soxi"
          _, stdout_str, _ = run_cmd(path, ["--version"])
          stdout_str.lines.first?.try(&.strip)
        when "rsgain"
          _, stdout_str, _ = run_cmd(path, ["--version"])
          stdout_str.lines.first?.try(&.strip)
        when "mediainfo"
          _, stdout_str, _ = run_cmd(path, ["--Version"])
          stdout_str.lines.reject(&.empty?).join(" ").strip
        when "czkawka_cli"
          _, stdout_str, _ = run_cmd(path, ["--version"])
          stdout_str.lines.first?.try(&.strip)
        when "ffmpeg-normalize"
          _, stdout_str, _ = run_cmd(path, ["--version"])
          stdout_str.lines.first?.try(&.strip)
        when "oggenc", "flac"
          _, stdout_str, _ = run_cmd(path, ["--version"])
          stdout_str.lines.first?.try(&.strip)
        when "lame"
          _, stdout_str, _ = run_cmd(path, ["--version"])
          stdout_str.lines.first?.try(&.strip)
        else
          nil
        end
      rescue
        nil
      end
    end

    def run_all : Nil
      puts "=== Chime Cross-Ecosystem Benchmark Suite ==="
      puts "chime binary : #{@chime_bin}"
      puts "CPU cores    : #{System.cpu_count} (benchmark --jobs #{@jobs})"
      puts "Corpus size  : #{@count} files | Warmup: 1 | Timed runs: #{@runs}"
      puts

      wav_dir, mixed_dir, dups_dir, wav_audio_sec = ensure_fixtures

      if should_run?("B1")
        run_b1(mixed_dir, wav_audio_sec)
      end
      if should_run?("B2")
        run_b2(wav_dir, wav_audio_sec)
      end
      if should_run?("B3a")
        run_b3a(wav_dir, wav_audio_sec)
      end
      if should_run?("B3b")
        run_b3b(wav_dir, wav_audio_sec)
      end
      if should_run?("B4a")
        run_b4a(wav_dir, wav_audio_sec)
      end
      if should_run?("B4b")
        run_b4b(wav_dir, wav_audio_sec)
      end
      if should_run?("B5")
        run_b5(dups_dir, wav_audio_sec)
      end
      if should_run?("B6")
        run_b6(wav_dir, wav_audio_sec)
      end

      if jp = @json_path
        report = build_report(wav_audio_sec)
        Chime.write_atomic_text(jp, report.to_pretty_json)
        puts "\nSaved JSON results to #{jp}"
      end
    end

    private def ensure_fixtures : {String, String, String, Float64}
      wav_dir = File.join(FIXTURES_DIR, "corpus_wav")
      mixed_dir = File.join(FIXTURES_DIR, "corpus_mixed")
      dups_dir = File.join(FIXTURES_DIR, "corpus_dups")
      meta_path = File.join(FIXTURES_DIR, "manifest.json")

      if !@regenerate && File.file?(meta_path) && Dir.exists?(wav_dir) && Dir.exists?(mixed_dir) && Dir.exists?(dups_dir)
        wav_files = Dir.glob(File.join(wav_dir, "*.wav"))
        mixed_files = Dir.glob(File.join(mixed_dir, "*.*"))
        dup_files = Dir.glob(File.join(dups_dir, "*.*"))
        if wav_files.size == @count && mixed_files.size == @count && dup_files.size == @count
          data = JSON.parse(File.read(meta_path))
          if data["count"].as_i == @count
            sec = data["wav_audio_sec"].as_f
            puts "Reusing existing deterministic fixtures (#{@count} files/corpus, #{sec.round(2)}s WAV audio)"
            return {wav_dir, mixed_dir, dups_dir, sec}
          end
        end
      end

      puts "Generating deterministic fixtures (#{@count} files per corpus)..."
      FileUtils.rm_rf(FIXTURES_DIR)
      FileUtils.mkdir_p(wav_dir)
      FileUtils.mkdir_p(mixed_dir)
      FileUtils.mkdir_p(dups_dir)

      rng = Random.new(0xC41AE_2026_u64)
      sample_rate = 48_000
      buffers = Array(Chime::AudioBuffer).new(@count)
      total_wav_sec = 0.0

      @count.times do |idx|
        dur_sec = 2.5 + (idx % 7) * 0.5
        total_wav_sec += dur_sec
        channels = (idx % 10 < 7) ? 2 : 1
        fake_stereo = channels == 2 && (idx % 5 == 0)
        is_loop = (idx % 8 == 0)
        buf = synthesize_buffer(rng, sample_rate, channels, dur_sec, idx, fake_stereo: fake_stereo, is_loop: is_loop)
        buffers << buf

        stem = is_loop ? "sfx_#{sprintf("%03d", idx)}_loop" : "sfx_#{sprintf("%03d", idx)}"
        wav_path = File.join(wav_dir, "#{stem}.wav")
        Chime.write(wav_path, buf, format: Chime::Format::WAV, bit_depth: 16)
      end

      flac_exe = @tool_paths["flac"]

      @count.times do |idx|
        buf = buffers[idx]
        stem = sprintf("mix_%03d", idx)
        case idx % 4
        when 0
          Chime.write(File.join(mixed_dir, "#{stem}.wav"), buf, format: Chime::Format::WAV, bit_depth: 16)
        when 1
          Chime.write(File.join(mixed_dir, "#{stem}.ogg"), buf, format: Chime::Format::OGG, quality: 0.6_f32)
        when 2
          Chime.write(File.join(mixed_dir, "#{stem}.mp3"), buf, format: Chime::Format::MP3, bitrate: 192)
        when 3
          tmp_wav = File.join(mixed_dir, "#{stem}.tmp.wav")
          out_flac = File.join(mixed_dir, "#{stem}.flac")
          Chime.write(tmp_wav, buf, format: Chime::Format::WAV, bit_depth: 16)
          if flac_exe
            run_cmd(flac_exe, ["--silent", "-f", "-o", out_flac, tmp_wav])
            File.delete(tmp_wav)
          else
            File.rename(tmp_wav, File.join(mixed_dir, "#{stem}.wav"))
          end
        end
      end

      exact_dups = Math.max(1, (@count * 0.15).to_i)
      acoustic_dups = Math.max(1, (@count * 0.15).to_i)
      if exact_dups + acoustic_dups >= @count
        exact_dups = 1
        acoustic_dups = 1
      end
      unique_count = @count - exact_dups - acoustic_dups

      unique_paths = Array(String).new(unique_count)
      unique_count.times do |idx|
        buf = buffers[idx]
        stem = sprintf("uniq_%03d", idx)
        path = case idx % 3
               when 0
                 p = File.join(dups_dir, "#{stem}.wav")
                 Chime.write(p, buf, format: Chime::Format::WAV, bit_depth: 16)
                 p
               when 1
                 p = File.join(dups_dir, "#{stem}.ogg")
                 Chime.write(p, buf, format: Chime::Format::OGG, quality: 0.6_f32)
                 p
               else
                 p = File.join(dups_dir, "#{stem}.mp3")
                 Chime.write(p, buf, format: Chime::Format::MP3, bitrate: 192)
                 p
               end
        unique_paths << path
      end

      exact_dups.times do |k|
        src = unique_paths[k % unique_count]
        ext = File.extname(src)
        dst = File.join(dups_dir, sprintf("dup_exact_%02d%s", k, ext))
        FileUtils.cp(src, dst)
      end

      acoustic_dups.times do |k|
        src_idx = (exact_dups + k) % unique_count
        buf = buffers[src_idx]
        src_ext = File.extname(unique_paths[src_idx])
        target_fmt, target_ext = src_ext == ".ogg" ? {Chime::Format::MP3, ".mp3"} : {Chime::Format::OGG, ".ogg"}
        dst = File.join(dups_dir, sprintf("dup_acoustic_%02d%s", k, target_ext))
        if target_fmt.ogg?
          Chime.write(dst, buf, format: Chime::Format::OGG, quality: 0.6_f32)
        else
          Chime.write(dst, buf, format: Chime::Format::MP3, bitrate: 192)
        end
      end

      Chime.write_atomic_text(meta_path, {count: @count, wav_audio_sec: total_wav_sec}.to_json)
      puts "Generated fixtures (#{total_wav_sec.round(2)}s WAV audio)."
      {wav_dir, mixed_dir, dups_dir, total_wav_sec}
    end

    private def synthesize_buffer(
      rng : Random,
      sample_rate : Int32,
      channels : Int32,
      dur_sec : Float64,
      idx : Int32,
      fake_stereo : Bool,
      is_loop : Bool,
    ) : Chime::AudioBuffer
      frames = (sample_rate * dur_sec).round.to_i
      samples = Slice(Float32).new(frames * channels, 0.0_f32)

      base_freq = 110.0 + (idx % 12) * 37.0 + rng.rand * 15.0
      gain = 0.28 + (idx % 5) * 0.14
      lead_sil = is_loop ? 0 : (sample_rate * 0.12).to_i
      tail_sil = is_loop ? 0 : (sample_rate * 0.12).to_i
      active_end = frames - tail_sil

      lp_l = 0.0
      lp_r = 0.0
      two_pi = 2.0 * Math::PI

      frames.times do |frame|
        t = frame.to_f64 / sample_rate
        if frame < lead_sil || frame >= active_end
          noise_l = (rng.rand - 0.5) * 2e-5
          noise_r = fake_stereo ? noise_l : (rng.rand - 0.5) * 2e-5
          if channels == 1
            samples[frame] = noise_l.to_f32
          else
            samples[frame * 2] = noise_l.to_f32
            samples[frame * 2 + 1] = noise_r.to_f32
          end
          next
        end

        env = if is_loop
                0.85 + 0.15 * Math.sin(two_pi * 2.0 * frame / frames)
              else
                rel = (frame - lead_sil).to_f64 / Math.max(1, active_end - lead_sil)
                att = Math.min(1.0, (frame - lead_sil).to_f64 / (sample_rate * 0.015))
                dec = Math.exp(-2.2 * rel)
                att * dec
              end

        tone = Math.sin(two_pi * base_freq * t) +
               0.5 * Math.sin(two_pi * base_freq * 2.01 * t + 0.4) +
               0.25 * Math.sin(two_pi * base_freq * 3.03 * t + 1.1)

        lp_l = 0.85 * lp_l + 0.15 * (rng.rand * 2.0 - 1.0)
        sig_l = (tone * 0.42 + lp_l * 0.35) * env * gain

        if channels == 1
          samples[frame] = sig_l.clamp(-0.98, 0.98).to_f32
        elsif fake_stereo
          val = sig_l.clamp(-0.98, 0.98).to_f32
          samples[frame * 2] = val
          samples[frame * 2 + 1] = val
        else
          lp_r = 0.85 * lp_r + 0.15 * (rng.rand * 2.0 - 1.0)
          tone_r = Math.sin(two_pi * base_freq * 1.002 * t + 0.25) +
                   0.5 * Math.sin(two_pi * base_freq * 2.02 * t + 0.9) +
                   0.25 * Math.sin(two_pi * base_freq * 2.98 * t + 1.7)
          sig_r = (tone_r * 0.42 + lp_r * 0.35) * env * gain
          samples[frame * 2] = sig_l.clamp(-0.98, 0.98).to_f32
          samples[frame * 2 + 1] = sig_r.clamp(-0.98, 0.98).to_f32
        end
      end

      Chime::AudioBuffer.new(samples, channels, sample_rate)
    end

    private def measure(
      scenario : String,
      label : String,
      tool : String,
      parallelism : String,
      threads : Int32,
      files : Int32,
      total_audio_sec : Float64,
      notes : String = "",
      &block : -> Bool
    ) : BenchEntry
      print "  [#{scenario}] #{label} (#{threads}T) ... "
      STDOUT.flush

      # Warmup pass
      ok = block.call

      runs_ms = Array(Float64).new(@runs)
      @runs.times do
        t0 = Time.instant
        run_ok = block.call
        elapsed_ms = (Time.instant - t0).total_milliseconds
        ok &&= run_ok
        runs_ms << elapsed_ms
      end

      sorted = runs_ms.sort
      median_ms = sorted[sorted.size // 2]
      min_ms = sorted.first
      max_ms = sorted.last
      files_per_sec = median_ms > 0 ? files / (median_ms / 1000.0) : 0.0
      realtime_x = median_ms > 0 ? total_audio_sec / (median_ms / 1000.0) : 0.0

      puts "#{median_ms.round(1)} ms (min #{min_ms.round(1)}, max #{max_ms.round(1)} | #{files_per_sec.round(1)} files/s, #{realtime_x.round(1)}x RT)#{ok ? "" : " [WARN: verify failed]"}"

      entry = BenchEntry.new(
        scenario: scenario,
        label: label,
        tool: tool,
        parallelism: parallelism,
        threads: threads,
        files: files,
        total_audio_sec: total_audio_sec,
        runs_ms: runs_ms,
        median_ms: median_ms,
        min_ms: min_ms,
        max_ms: max_ms,
        files_per_sec: files_per_sec,
        realtime_x: realtime_x,
        notes: notes,
        verified_ok: ok
      )
      @results << entry
      entry
    end

    private def run_b1(mixed_dir : String, wav_audio_sec : Float64) : Nil
      puts "\n--- B1: Container Metadata Inspection (#{@count} mixed WAV/OGG/FLAC/MP3) ---"
      files = Dir.glob(File.join(mixed_dir, "*.*")).sort

      [1, @jobs].uniq.each do |t|
        measure("B1", "chime inspect --json", "chime", "native", t, files.size, wav_audio_sec, "Pure-Crystal/C header inspect") do
          _, stdout_str, _ = run_cmd(@chime_bin, ["inspect", mixed_dir, "--json", "--jobs", t.to_s])
          JSON.parse(stdout_str).as_a.size == files.size
        end
      end

      if mi = @tool_paths["mediainfo"]
        measure("B1", "mediainfo --Output=JSON (batch)", "mediainfo", "single-process", 1, files.size, wav_audio_sec, "Single invocation over all files") do
          _, stdout_str, _ = run_cmd(mi, ["--Output=JSON"] + files)
          parsed = JSON.parse(stdout_str)
          if arr = parsed.as_a?
            arr.size == files.size
          elsif h = parsed.as_h?
            h.has_key?("media")
          else
            false
          end
        end
      end

      if fp = @tool_paths["ffprobe"]
        [1, @jobs].uniq.each do |t|
          par_label = t == 1 ? "single-process" : "harness-fanout"
          measure("B1", "ffprobe json", "ffprobe", par_label, t, files.size, wav_audio_sec, "1 process per file") do
            run_cmd_parallel(files, t) do |file|
              run_cmd(fp, ["-v", "quiet", "-print_format", "json", "-show_format", "-show_streams", file])
            end
            true
          end
        end
      end

      if si = @tool_paths["soxi"]
        [1, @jobs].uniq.each do |t|
          par_label = t == 1 ? "single-process" : "harness-fanout"
          measure("B1", "soxi", "sox", par_label, t, files.size, wav_audio_sec, "1 process per file") do
            run_cmd_parallel(files, t) do |file|
              run_cmd(si, [file])
            end
            true
          end
        end
      end
    end

    private def run_b2(wav_dir : String, wav_audio_sec : Float64) : Nil
      puts "\n--- B2: BS.1770-4 LUFS + True-Peak Analysis (#{@count} WAV files) ---"
      files = Dir.glob(File.join(wav_dir, "*.wav")).sort

      [1, @jobs].uniq.each do |t|
        measure("B2", "chime inspect --metrics --json", "chime", "native", t, files.size, wav_audio_sec, "LUFS + 4x TP + LRA + RMS + DC + silence + stereo + loop seam") do
          _, stdout_str, _ = run_cmd(@chime_bin, ["inspect", wav_dir, "--metrics", "--json", "--jobs", t.to_s])
          JSON.parse(stdout_str).as_a.size == files.size
        end
      end

      if rg = @tool_paths["rsgain"]
        measure("B2", "rsgain custom -s s -t (scan-only)", "rsgain", "single-process", 1, files.size, wav_audio_sec, "libebur128 scan-only, no tag writes") do
          _, stdout_str, _ = run_cmd(rg, ["custom", "-s", "s", "-t", "-q", "-O"] + files)
          !stdout_str.empty?
        end

        preset_path = File.join(OUT_DIR, "rsgain_scan.ini")
        Chime.write_atomic_text(preset_path, <<-INI)
          [Global]
          TagMode=s
          Album=false
          TargetLoudness=-23
          ClipMode=p
          MaxPeakLevel=-1.0
          TruePeak=true
          PreserveMtimes=true
          INI

        [1, @jobs].uniq.each do |t|
          measure("B2", "rsgain easy -m #{t} (scan-only preset)", "rsgain", "native", t, files.size, wav_audio_sec, "Native C++ thread pool via TagMode=s preset") do
            run_cmd(rg, ["easy", "-m", t.to_s, "-q", "-p", preset_path, wav_dir])
            true
          end
        end
      end

      if ff = @tool_paths["ffmpeg"]
        [1, @jobs].uniq.each do |t|
          par_label = t == 1 ? "single-process" : "harness-fanout"
          measure("B2", "ffmpeg ebur128=peak=true", "ffmpeg", par_label, t, files.size, wav_audio_sec, "1 process per file, null sink") do
            run_cmd_parallel(files, t) do |file|
              run_cmd(ff, ["-nostdin", "-hide_banner", "-i", file, "-af", "ebur128=peak=true", "-f", "null", "-"])
            end
            true
          end
        end
      end
    end

    private def run_b3a(wav_dir : String, wav_audio_sec : Float64) : Nil
      puts "\n--- B3a: Batch DSP + Peak Norm -> OGG q=0.6 (#{@count} WAV -> 44.1 kHz OGG) ---"
      files = Dir.glob(File.join(wav_dir, "*.wav")).sort

      [1, @jobs].uniq.each do |t|
        out_dir = File.join(OUT_DIR, "b3a_chime_#{t}")
        measure("B3a", "chime cook (HPF+44.1k+trim+peak -1dB)", "chime", "native", t, files.size, wav_audio_sec, "no-verify, no-auto-headroom") do
          FileUtils.rm_rf(out_dir)
          run_cmd(@chime_bin, [
            "cook", wav_dir, "-o", out_dir,
            "--format", "ogg", "--quality", "0.6",
            "--sample-rate", "44100", "--highpass", "40",
            "--trim-silence", "--target-peak", "-1.0",
            "--no-limiter", "--no-verify", "--no-auto-headroom",
            "--jobs", t.to_s,
          ])
          Dir.glob(File.join(out_dir, "*.ogg")).size == files.size
        end
      end

      if sx = @tool_paths["sox"]
        [1, @jobs].uniq.each do |t|
          out_dir = File.join(OUT_DIR, "b3a_sox_#{t}")
          par_label = t == 1 ? "single-process" : "harness-fanout"
          measure("B3a", "sox (HPF+rate 44.1k+silence trim+norm -1)", "sox", par_label, t, files.size, wav_audio_sec, "1 process per file, Vorbis -C 6") do
            FileUtils.rm_rf(out_dir)
            FileUtils.mkdir_p(out_dir)
            run_cmd_parallel(files, t) do |file|
              dst = File.join(out_dir, "#{File.basename(file, ".wav")}.ogg")
              run_cmd(sx, [
                file, "-C", "6", dst,
                "highpass", "40", "rate", "44100",
                "silence", "1", "0.01", "-60d", "reverse",
                "silence", "1", "0.01", "-60d", "reverse",
                "norm", "-1",
              ])
            end
            Dir.glob(File.join(out_dir, "*.ogg")).size == files.size
          end
        end
      end

      if ff = @tool_paths["ffmpeg"]
        if @ffmpeg_has_libvorbis
          [1, @jobs].uniq.each do |t|
            out_dir = File.join(OUT_DIR, "b3a_ffmpeg_#{t}")
            par_label = t == 1 ? "single-process" : "harness-fanout"
            measure("B3a", "ffmpeg (HPF+44.1k+silenceremove, no peak norm)", "ffmpeg", par_label, t, files.size, wav_audio_sec, "1-pass libvorbis -q:a 6 (single-pass ffmpeg omits peak norm)") do
              FileUtils.rm_rf(out_dir)
              FileUtils.mkdir_p(out_dir)
              run_cmd_parallel(files, t) do |file|
                dst = File.join(out_dir, "#{File.basename(file, ".wav")}.ogg")
                run_cmd(ff, [
                  "-nostdin", "-hide_banner", "-loglevel", "error", "-y",
                  "-i", file,
                  "-af", "highpass=f=40,aresample=44100,silenceremove=start_periods=1:start_threshold=-60dB:stop_periods=-1:stop_threshold=-60dB",
                  "-c:a", "libvorbis", "-q:a", "6", dst,
                ])
              end
              Dir.glob(File.join(out_dir, "*.ogg")).size == files.size
            end
          end
        else
          puts "  [B3a] skipping ffmpeg OGG: installed ffmpeg lacks libvorbis encoder"
        end
      end
    end

    private def run_b3b(wav_dir : String, wav_audio_sec : Float64) : Nil
      puts "\n--- B3b: Full LUFS Mastering Chain (#{@count} WAV -> -16 LUFS / -1 dBTP) ---"
      files = Dir.glob(File.join(wav_dir, "*.wav")).sort

      # Apples-to-apples MP3 192 kbps CBR (libmp3lame) across chime, ffmpeg, and ffmpeg-normalize
      [1, @jobs].uniq.each do |t|
        out_mp3_def = File.join(OUT_DIR, "b3b_chime_mp3_default_#{t}")
        measure("B3b", "chime cook -> MP3 192k (default: 4xTP + verify + auto-headroom)", "chime", "native", t, files.size, wav_audio_sec, "Full default mastering + post-encode MP3 verification") do
          FileUtils.rm_rf(out_mp3_def)
          run_cmd(@chime_bin, [
            "cook", wav_dir, "-o", out_mp3_def,
            "--format", "mp3", "--bitrate", "192",
            "--sample-rate", "44100", "--highpass", "40",
            "--target-lufs", "-16", "--ceiling", "-1.0",
            "--jobs", t.to_s,
          ])
          Dir.glob(File.join(out_mp3_def, "*.mp3")).size == files.size
        end

        out_mp3_fast = File.join(OUT_DIR, "b3b_chime_mp3_noverify_#{t}")
        measure("B3b", "chime cook -> MP3 192k (--no-verify --no-auto-headroom)", "chime", "native", t, files.size, wav_audio_sec, "4xTP limit, no post-encode readback") do
          FileUtils.rm_rf(out_mp3_fast)
          run_cmd(@chime_bin, [
            "cook", wav_dir, "-o", out_mp3_fast,
            "--format", "mp3", "--bitrate", "192",
            "--sample-rate", "44100", "--highpass", "40",
            "--target-lufs", "-16", "--ceiling", "-1.0",
            "--no-verify", "--no-auto-headroom",
            "--jobs", t.to_s,
          ])
          Dir.glob(File.join(out_mp3_fast, "*.mp3")).size == files.size
        end

        out_ogg_def = File.join(OUT_DIR, "b3b_chime_ogg_default_#{t}")
        measure("B3b", "chime cook -> OGG q=0.6 (default: 4xTP + verify + auto-headroom)", "chime", "native", t, files.size, wav_audio_sec, "Godot 4 primary format, full default mastering + verify") do
          FileUtils.rm_rf(out_ogg_def)
          run_cmd(@chime_bin, [
            "cook", wav_dir, "-o", out_ogg_def,
            "--format", "ogg", "--quality", "0.6",
            "--sample-rate", "44100", "--highpass", "40",
            "--target-lufs", "-16", "--ceiling", "-1.0",
            "--jobs", t.to_s,
          ])
          Dir.glob(File.join(out_ogg_def, "*.ogg")).size == files.size
        end

        out_ogg_fast = File.join(OUT_DIR, "b3b_chime_ogg_noverify_#{t}")
        measure("B3b", "chime cook -> OGG q=0.6 (--no-verify --no-auto-headroom)", "chime", "native", t, files.size, wav_audio_sec, "Godot 4 primary format, no post-encode readback") do
          FileUtils.rm_rf(out_ogg_fast)
          run_cmd(@chime_bin, [
            "cook", wav_dir, "-o", out_ogg_fast,
            "--format", "ogg", "--quality", "0.6",
            "--sample-rate", "44100", "--highpass", "40",
            "--target-lufs", "-16", "--ceiling", "-1.0",
            "--no-verify", "--no-auto-headroom",
            "--jobs", t.to_s,
          ])
          Dir.glob(File.join(out_ogg_fast, "*.ogg")).size == files.size
        end
      end

      if ff = @tool_paths["ffmpeg"]
        [1, @jobs].uniq.each do |t|
          out_dir = File.join(OUT_DIR, "b3b_ffmpeg_mp3_#{t}")
          par_label = t == 1 ? "single-process" : "harness-fanout"
          measure("B3b", "ffmpeg -> MP3 192k (2-pass loudnorm I=-16 TP=-1 + HPF + 44.1k)", "ffmpeg", par_label, t, files.size, wav_audio_sec, "2 ffmpeg invocations/file (linear=true)") do
            FileUtils.rm_rf(out_dir)
            FileUtils.mkdir_p(out_dir)
            run_cmd_parallel(files, t) do |file|
              _, _, err1 = run_cmd(ff, [
                "-nostdin", "-hide_banner", "-i", file,
                "-af", "highpass=f=40,aresample=44100,loudnorm=I=-16:TP=-1:LRA=11:print_format=json",
                "-f", "null", "-",
              ])
              stats = extract_loudnorm_json(err1)
              dst = File.join(out_dir, "#{File.basename(file, ".wav")}.mp3")
              ln = "loudnorm=I=-16:TP=-1:LRA=11:measured_I=#{stats["input_i"]}:measured_TP=#{stats["input_tp"]}:measured_LRA=#{stats["input_lra"]}:measured_thresh=#{stats["input_thresh"]}:offset=#{stats["target_offset"]}:linear=true"
              run_cmd(ff, [
                "-nostdin", "-hide_banner", "-loglevel", "error", "-y",
                "-i", file,
                "-af", "highpass=f=40,aresample=44100,#{ln}",
                "-ar", "44100", "-c:a", "libmp3lame", "-b:a", "192k", dst,
              ])
            end
            Dir.glob(File.join(out_dir, "*.mp3")).size == files.size
          end
        end
      end

      if ffn = @tool_paths["ffmpeg-normalize"]
        out_seq = File.join(OUT_DIR, "b3b_ffnorm_mp3_1")
        measure("B3b", "ffmpeg-normalize -> MP3 192k (single-process batch)", "ffmpeg-normalize", "single-process", 1, files.size, wav_audio_sec, "Python CLI invoking 2-pass ffmpeg loudnorm sequentially") do
          FileUtils.rm_rf(out_seq)
          FileUtils.mkdir_p(out_seq)
          run_cmd(ffn, files + [
            "-of", out_seq, "-ext", "mp3",
            "-nt", "ebu", "-t", "-16", "-tp", "-1", "-lrt", "11",
            "-ar", "44100", "-prf", "highpass=f=40",
            "-c:a", "libmp3lame", "-b:a", "192k",
            "-f", "--no-progress", "-q",
          ])
          Dir.glob(File.join(out_seq, "*.mp3")).size == files.size
        end

        out_par = File.join(OUT_DIR, "b3b_ffnorm_mp3_#{@jobs}")
        measure("B3b", "ffmpeg-normalize -> MP3 192k (harness-parallel)", "ffmpeg-normalize", "harness-fanout", @jobs, files.size, wav_audio_sec, "Parallelized across #{@jobs} Python worker processes") do
          FileUtils.rm_rf(out_par)
          FileUtils.mkdir_p(out_par)
          run_cmd_parallel(files, @jobs) do |file|
            dst = File.join(out_par, "#{File.basename(file, ".wav")}.mp3")
            run_cmd(ffn, [
              file, "-o", dst,
              "-nt", "ebu", "-t", "-16", "-tp", "-1", "-lrt", "11",
              "-ar", "44100", "-prf", "highpass=f=40",
              "-c:a", "libmp3lame", "-b:a", "192k",
              "-f", "--no-progress", "-q",
            ])
          end
          Dir.glob(File.join(out_par, "*.mp3")).size == files.size
        end
      end

      # Accuracy spot-check across the B3b output directories using Chime::Inspector
      puts "\n  [B3b Accuracy Check against target -16.0 LUFS / -1.0 dBTP ceiling]"
      [
        {"chime MP3 (default)", File.join(OUT_DIR, "b3b_chime_mp3_default_#{@jobs}")},
        {"chime MP3 (--no-verify --no-auto-headroom)", File.join(OUT_DIR, "b3b_chime_mp3_noverify_#{@jobs}")},
        {"chime OGG (default)", File.join(OUT_DIR, "b3b_chime_ogg_default_#{@jobs}")},
        {"ffmpeg MP3 (2-pass loudnorm)", File.join(OUT_DIR, "b3b_ffmpeg_mp3_#{@jobs}")},
        {"ffmpeg-normalize MP3", File.join(OUT_DIR, "b3b_ffnorm_mp3_#{@jobs}")},
      ].each do |label, dir|
        next unless Dir.exists?(dir)
        sample = measure_accuracy(label, dir, target_lufs: -16.0)
        @accuracy_b3b << sample
        puts "    #{label}: mean=#{sample.mean_lufs.round(2)} LUFS [#{sample.min_lufs.round(2)}..#{sample.max_lufs.round(2)}], max|err|=#{sample.max_abs_lufs_err.round(2)} LU, maxTP=#{sample.max_true_peak_dbtp.round(2)} dBTP, clips=#{sample.clipping_files}"
      end
    end

    private def extract_loudnorm_json(stderr_text : String) : Hash(String, String)
      idx = stderr_text.rindex("{")
      end_idx = stderr_text.rindex("}")
      raise "Could not locate loudnorm JSON in ffmpeg stderr:\n#{stderr_text}" unless idx && end_idx && end_idx > idx
      parsed = JSON.parse(stderr_text[idx..end_idx])
      {
        "input_i"       => parsed["input_i"].as_s,
        "input_tp"      => parsed["input_tp"].as_s,
        "input_lra"     => parsed["input_lra"].as_s,
        "input_thresh"  => parsed["input_thresh"].as_s,
        "target_offset" => parsed["target_offset"].as_s,
      }
    end

    private def measure_accuracy(tool : String, dir : String, target_lufs : Float64) : AccuracySample
      reports = Chime::Inspector.inspect_paths([dir], with_metrics: true, jobs: @jobs)
      lufs_vals = [] of Float64
      max_tp = -120.0
      clips = 0

      reports.each do |rep|
        if m = rep.metrics
          lufs_vals << m.integrated_lufs
          max_tp = m.true_peak_dbtp if m.true_peak_dbtp > max_tp
          clips += 1 if m.clipping_samples > 0
        end
      end

      mean_lufs = lufs_vals.empty? ? -120.0 : lufs_vals.sum / lufs_vals.size
      min_lufs = lufs_vals.min? || -120.0
      max_lufs = lufs_vals.max? || -120.0
      max_err = lufs_vals.map { |v| (v - target_lufs).abs }.max? || 0.0

      AccuracySample.new(
        tool: tool,
        files_checked: lufs_vals.size,
        mean_lufs: mean_lufs,
        min_lufs: min_lufs,
        max_lufs: max_lufs,
        max_abs_lufs_err: max_err,
        max_true_peak_dbtp: max_tp,
        clipping_files: clips
      )
    end

    private def run_b4a(wav_dir : String, wav_audio_sec : Float64) : Nil
      puts "\n--- B4a: Pure Codec Throughput: WAV -> OGG Vorbis q=0.6 / q=6 (#{@count} files) ---"
      files = Dir.glob(File.join(wav_dir, "*.wav")).sort

      [1, @jobs].uniq.each do |t|
        out_dir = File.join(OUT_DIR, "b4a_chime_#{t}")
        measure("B4a", "chime cook (raw OGG q=0.6)", "chime", "native", t, files.size, wav_audio_sec, "no-dc-removal, no-limiter, no-verify, no-auto-headroom") do
          FileUtils.rm_rf(out_dir)
          run_cmd(@chime_bin, [
            "cook", wav_dir, "-o", out_dir,
            "--format", "ogg", "--quality", "0.6",
            "--no-dc-removal", "--no-limiter", "--no-verify", "--no-auto-headroom",
            "--jobs", t.to_s,
          ])
          Dir.glob(File.join(out_dir, "*.ogg")).size == files.size
        end
      end

      if og = @tool_paths["oggenc"]
        [1, @jobs].uniq.each do |t|
          out_dir = File.join(OUT_DIR, "b4a_oggenc_#{t}")
          par_label = t == 1 ? "single-process" : "harness-fanout"
          measure("B4a", "oggenc -Q -q 6", "oggenc", par_label, t, files.size, wav_audio_sec, "Reference vorbis-tools encoder") do
            FileUtils.rm_rf(out_dir)
            FileUtils.mkdir_p(out_dir)
            run_cmd_parallel(files, t) do |file|
              dst = File.join(out_dir, "#{File.basename(file, ".wav")}.ogg")
              run_cmd(og, ["-Q", "-q", "6", "-o", dst, file])
            end
            Dir.glob(File.join(out_dir, "*.ogg")).size == files.size
          end
        end
      end

      if sx = @tool_paths["sox"]
        [1, @jobs].uniq.each do |t|
          out_dir = File.join(OUT_DIR, "b4a_sox_#{t}")
          par_label = t == 1 ? "single-process" : "harness-fanout"
          measure("B4a", "sox -C 6", "sox", par_label, t, files.size, wav_audio_sec, "SoX libvorbis q=6") do
            FileUtils.rm_rf(out_dir)
            FileUtils.mkdir_p(out_dir)
            run_cmd_parallel(files, t) do |file|
              dst = File.join(out_dir, "#{File.basename(file, ".wav")}.ogg")
              run_cmd(sx, [file, "-C", "6", dst])
            end
            Dir.glob(File.join(out_dir, "*.ogg")).size == files.size
          end
        end
      end

      if (ff = @tool_paths["ffmpeg"]) && @ffmpeg_has_libvorbis
        [1, @jobs].uniq.each do |t|
          out_dir = File.join(OUT_DIR, "b4a_ffmpeg_#{t}")
          par_label = t == 1 ? "single-process" : "harness-fanout"
          measure("B4a", "ffmpeg -c:a libvorbis -q:a 6", "ffmpeg", par_label, t, files.size, wav_audio_sec, "1 process per file") do
            FileUtils.rm_rf(out_dir)
            FileUtils.mkdir_p(out_dir)
            run_cmd_parallel(files, t) do |file|
              dst = File.join(out_dir, "#{File.basename(file, ".wav")}.ogg")
              run_cmd(ff, ["-nostdin", "-hide_banner", "-loglevel", "error", "-y", "-i", file, "-c:a", "libvorbis", "-q:a", "6", dst])
            end
            Dir.glob(File.join(out_dir, "*.ogg")).size == files.size
          end
        end
      elsif @tool_paths["ffmpeg"]
        puts "  [B4a] skipping ffmpeg OGG: installed ffmpeg lacks libvorbis encoder (see B4b for libmp3lame)"
      end
    end

    private def run_b4b(wav_dir : String, wav_audio_sec : Float64) : Nil
      puts "\n--- B4b: Pure Codec Throughput: WAV -> MP3 192 kbps CBR (#{@count} files) ---"
      files = Dir.glob(File.join(wav_dir, "*.wav")).sort

      [1, @jobs].uniq.each do |t|
        out_dir = File.join(OUT_DIR, "b4b_chime_#{t}")
        measure("B4b", "chime cook (raw MP3 192k, default -q 3)", "chime", "native", t, files.size, wav_audio_sec, "no-dc-removal, no-limiter, no-verify, no-auto-headroom; includes Analyzer.analyze") do
          FileUtils.rm_rf(out_dir)
          run_cmd(@chime_bin, [
            "cook", wav_dir, "-o", out_dir,
            "--format", "mp3", "--bitrate", "192",
            "--no-dc-removal", "--no-limiter", "--no-verify", "--no-auto-headroom",
            "--jobs", t.to_s,
          ])
          Dir.glob(File.join(out_dir, "*.mp3")).size == files.size
        end

        out_dir_q2 = File.join(OUT_DIR, "b4b_chime_q2_#{t}")
        measure("B4b", "chime cook (raw MP3 192k, --mp3-quality 2)", "chime", "native", t, files.size, wav_audio_sec, "no-dc-removal, no-limiter, no-verify, no-auto-headroom; includes Analyzer.analyze") do
          FileUtils.rm_rf(out_dir_q2)
          run_cmd(@chime_bin, [
            "cook", wav_dir, "-o", out_dir_q2,
            "--format", "mp3", "--bitrate", "192", "--mp3-quality", "2",
            "--no-dc-removal", "--no-limiter", "--no-verify", "--no-auto-headroom",
            "--jobs", t.to_s,
          ])
          Dir.glob(File.join(out_dir_q2, "*.mp3")).size == files.size
        end
      end

      if lm = @tool_paths["lame"]
        [1, @jobs].uniq.each do |t|
          out_dir_q2 = File.join(OUT_DIR, "b4b_lame_q2_#{t}")
          par_label = t == 1 ? "single-process" : "harness-fanout"
          measure("B4b", "lame --silent -q 2 -b 192", "lame", par_label, t, files.size, wav_audio_sec, "LAME CLI matched to chime's quality=2") do
            FileUtils.rm_rf(out_dir_q2)
            FileUtils.mkdir_p(out_dir_q2)
            run_cmd_parallel(files, t) do |file|
              dst = File.join(out_dir_q2, "#{File.basename(file, ".wav")}.mp3")
              run_cmd(lm, ["--silent", "-q", "2", "-b", "192", file, dst])
            end
            Dir.glob(File.join(out_dir_q2, "*.mp3")).size == files.size
          end

          out_dir = File.join(OUT_DIR, "b4b_lame_#{t}")
          measure("B4b", "lame --silent -b 192 (default -q 3)", "lame", par_label, t, files.size, wav_audio_sec, "Reference LAME CLI default quality") do
            FileUtils.rm_rf(out_dir)
            FileUtils.mkdir_p(out_dir)
            run_cmd_parallel(files, t) do |file|
              dst = File.join(out_dir, "#{File.basename(file, ".wav")}.mp3")
              run_cmd(lm, ["--silent", "-b", "192", file, dst])
            end
            Dir.glob(File.join(out_dir, "*.mp3")).size == files.size
          end
        end
      end

      if ff = @tool_paths["ffmpeg"]
        [1, @jobs].uniq.each do |t|
          out_dir = File.join(OUT_DIR, "b4b_ffmpeg_#{t}")
          par_label = t == 1 ? "single-process" : "harness-fanout"
          measure("B4b", "ffmpeg -c:a libmp3lame -b:a 192k", "ffmpeg", par_label, t, files.size, wav_audio_sec, "1 process per file") do
            FileUtils.rm_rf(out_dir)
            FileUtils.mkdir_p(out_dir)
            run_cmd_parallel(files, t) do |file|
              dst = File.join(out_dir, "#{File.basename(file, ".wav")}.mp3")
              run_cmd(ff, ["-nostdin", "-hide_banner", "-loglevel", "error", "-y", "-i", file, "-c:a", "libmp3lame", "-b:a", "192k", dst])
            end
            Dir.glob(File.join(out_dir, "*.mp3")).size == files.size
          end
        end
      end
    end

    private def run_b5(dups_dir : String, wav_audio_sec : Float64) : Nil
      puts "\n--- B5: Duplicate & Acoustic Similarity Detection (#{@count} mixed files) ---"
      files = Dir.glob(File.join(dups_dir, "*.*")).sort

      [1, @jobs].uniq.each do |t|
        exact_groups = 0
        measure("B5", "chime audit-dups --mode exact", "chime", "native", t, files.size, wav_audio_sec, "Exact decoded PCM SHA-256 (finds byte-identical + lossless PCM duplicates)") do
          _, stdout_str, _ = run_cmd(@chime_bin, ["audit-dups", dups_dir, "--mode", "exact", "--json", "--jobs", t.to_s], allowed_codes: [0, 2])
          parsed = JSON.parse(stdout_str)
          exact_groups = parsed["duplicate_groups"].as_i
          exact_groups > 0
        end
        puts "    -> chime exact detected #{exact_groups} group(s)"

        acoustic_groups = 0
        measure("B5", "chime audit-dups --mode acoustic", "chime", "native", t, files.size, wav_audio_sec, "Cross-format RMS/ZCR acoustic signature matching") do
          _, stdout_str, _ = run_cmd(@chime_bin, ["audit-dups", dups_dir, "--mode", "acoustic", "--json", "--jobs", t.to_s], allowed_codes: [0, 2])
          parsed = JSON.parse(stdout_str)
          acoustic_groups = parsed["duplicate_groups"].as_i
          acoustic_groups >= 2
        end
        puts "    -> chime acoustic detected #{acoustic_groups} group(s)"
      end

      if cz = @tool_paths["czkawka_cli"]
        [1, @jobs].uniq.each do |t|
          dup_json = File.join(OUT_DIR, "cz_dup_#{t}.json")
          dup_groups = 0
          measure("B5", "czkawka_cli dup (BLAKE3 byte-exact)", "czkawka_cli", "native", t, files.size, wav_audio_sec, "File-level BLAKE3 hash (misses cross-format dups), cache disabled") do
            File.delete(dup_json) if File.file?(dup_json)
            run_cmd(cz, ["dup", "-d", dups_dir, "-T", t.to_s, "-m", "1", "-H", "-W", "-N", "-M", "-C", dup_json], allowed_codes: [0, 11])
            if File.file?(dup_json)
              parsed = JSON.parse(File.read(dup_json))
              dup_groups = parsed.as_h?.try(&.values.sum(&.as_a.size)) || 0
              dup_groups > 0
            else
              false
            end
          end
          puts "    -> czkawka_cli dup detected #{dup_groups} group(s)"

          music_json = File.join(OUT_DIR, "cz_music_#{t}.json")
          music_groups = 0
          measure("B5", "czkawka_cli music -s CONTENT (-l 1.5)", "czkawka_cli", "native", t, files.size, wav_audio_sec, "Chromaprint music similarity, cache disabled") do
            File.delete(music_json) if File.file?(music_json)
            run_cmd(cz, ["music", "-d", dups_dir, "-s", "CONTENT", "-x", "wav,ogg,mp3,flac", "-l", "1.5", "-T", t.to_s, "-m", "1", "-H", "-W", "-N", "-M", "-C", music_json], allowed_codes: [0, 11])
            if File.file?(music_json)
              parsed = JSON.parse(File.read(music_json))
              music_groups = parsed.as_a?.try(&.size) || 0
              true
            else
              false
            end
          end
          puts "    -> czkawka_cli music detected #{music_groups} group(s)"
        end
      end
    end

    private def run_b6(wav_dir : String, wav_audio_sec : Float64) : Nil
      puts "\n--- B6: End-to-End Game-Audio Pipeline (chime.yml Manifest + Godot 4 Check) ---"
      files = Dir.glob(File.join(wav_dir, "*.wav")).sort
      b6_dir = File.join(OUT_DIR, "b6_pipeline")
      manifest_path = File.join(b6_dir, "chime.yml")
      cooked_dir = File.join(b6_dir, "game", "assets", "audio", "sfx")

      setup_b6 = -> do
        FileUtils.rm_rf(b6_dir)
        FileUtils.mkdir_p(b6_dir)
        FileUtils.mkdir_p(File.join(b6_dir, "game"))
        Chime.write_atomic_text(manifest_path, <<-YAML)
          version: 1
          target: godot4
          res_root: ./game
          defaults:
            format: ogg
            quality: 0.6
            sample_rate: 44100
            highpass_hz: 40.0
            target_lufs: -16.0
            ceiling_db: -1.0
            auto_mono: true
            trim_silence: true
            auto_loop_crossfade_ms: 80.0
            budgets:
              sample_rate: 44100
              max_true_peak_dbtp: -0.5
              min_lufs: -17.5
              max_lufs: -14.5
              forbid_clipping: true
              forbid_fake_stereo: true
          sets:
            - name: sfx
              source: #{wav_dir}
              output: ./game/assets/audio/sfx
              emit_randomizer: true
              group_suffix_regex: '_(\\d+)$'
              output_suffix: _randomizer
          YAML
      end

      measure("B6", "chime cook chime.yml", "chime", "native", @jobs, files.size, wav_audio_sec, "DSP + auto-mono + loop xfade + LUFS + 4xTP + verify + randomizer") do
        setup_b6.call
        run_cmd(@chime_bin, ["cook", manifest_path, "--jobs", @jobs.to_s])
        Dir.glob(File.join(cooked_dir, "*.ogg")).size == files.size
      end

      # Enforce .import sidecars once before benchmarking chime check
      setup_b6.call
      run_cmd(@chime_bin, ["cook", manifest_path, "--jobs", @jobs.to_s])
      run_cmd(@chime_bin, ["godot-imports", cooked_dir, "--loop-glob", "*_loop.*"])

      measure("B6", "chime check chime.yml --strict", "chime", "native", @jobs, files.size, wav_audio_sec, "Full signal metrics + budget rules + Godot 4 .import audit") do
        run_cmd(@chime_bin, ["check", manifest_path, "--strict", "--jobs", @jobs.to_s])
        true
      end
    end

    private def build_report(wav_audio_sec : Float64) : BenchReport
      tools = @tool_paths.map do |name, path|
        ToolInfo.new(name: name, path: path, version: tool_version(name), available: !path.nil?)
      end
      _, machine_out, _ = run_cmd("sysctl", ["-n", "machdep.cpu.brand_string"])
      BenchReport.new(
        generated_at: Time.utc.to_s("%Y-%m-%dT%H:%M:%SZ"),
        machine: machine_out.strip,
        cpu_cores: System.cpu_count.to_i32,
        chime_version: Chime::VERSION,
        file_count: @count,
        total_wav_audio_sec: wav_audio_sec,
        timed_runs: @runs,
        tools: tools,
        results: @results,
        accuracy_b3b: @accuracy_b3b
      )
    end
  end
end

count = 40
runs = 3
jobs = System.cpu_count.to_i32
regenerate = false
json_path : String? = nil
only : Set(String)? = nil

OptionParser.parse do |opts|
  opts.banner = "Usage: chime-bench [options]"
  opts.on("--count N", "Files per corpus (default: 40)") { |v| count = v.to_i32 }
  opts.on("--runs N", "Timed runs per entry after 1 warmup (default: 3)") { |v| runs = v.to_i32 }
  opts.on("--jobs N", "Worker threads/processes for parallel runs (default: #{jobs})") { |v| jobs = v.to_i32 }
  opts.on("--regenerate", "Regenerate audio fixtures") { regenerate = true }
  opts.on("--json PATH", "Write structured JSON results to PATH") { |v| json_path = v }
  opts.on("--only SCENARIOS", "Comma-separated scenario filter (e.g. B1,B2,B3a)") do |v|
    only = v.split(',').map(&.strip.upcase).reject(&.empty?).to_set
  end
  opts.on("-h", "--help", "Show help") { puts opts; exit 0 }
end

ChimeBench::Runner.new(
  count: count,
  runs: runs,
  jobs: jobs,
  regenerate: regenerate,
  json_path: json_path,
  only: only
).run_all
