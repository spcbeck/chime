require "json"
require "option_parser"
require "../chime"

module Chime
  module CLI
    def self.run(args : Array(String), stdout : IO = STDOUT, stderr : IO = STDERR, stdin : IO = STDIN) : Int32
      if args.empty? || args[0].in?("-h", "--help")
        print_help(stdout)
        return 0
      end

      if args[0].in?("-v", "--version")
        stdout.puts "chime #{Chime::VERSION}"
        return 0
      end

      cmd = args[0]
      rest = args[1..]

      case cmd
      when "inspect"           then handle_inspect(rest, stdout)
      when "cook"              then handle_cook(rest, stdout, stdin)
      when "slice"             then handle_slice(rest, stdout)
      when "loop-find"         then handle_loop_find(rest, stdout)
      when "check"             then handle_check(rest, stdout)
      when "godot-imports"     then handle_godot_imports(rest, stdout)
      when "godot-randomizer"  then handle_godot_randomizer(rest, stdout)
      when "godot-interactive" then handle_godot_interactive(rest, stdout)
      when "audit-dups"        then handle_audit_dups(rest, stdout)
      else
        stderr.puts "Unknown command '#{cmd}'. Run 'chime --help' for usage."
        1
      end
    rescue ex : Chime::Error | OptionParser::Exception | ArgumentError
      stderr.puts "Error: #{ex.message}"
      1
    end

    private def self.print_help(io : IO) : Nil
      io.puts <<-HELP
        chime #{Chime::VERSION} — audio pipeline & Godot 4 validator

        Commands:
          inspect           Inspect container metadata and optional PCM signal metrics
          cook              Process and encode WAV/OGG/AIFF/MP3/Opus audio with time-range slicing, DSP, presets, loop pre-roll, and chime tags
          slice             Extract onset-snapped audio stems with fades and optional pitch shifting
          loop-find         Scan audio for steady, phase-aligned, zero-crossing loop boundaries
          check             Validate audio budgets (CLI or per-glob --config) and Godot 4 .import sidecars
          godot-imports     Enforce, audit, or generate Godot 4 .ogg.import / .wav.import / .mp3.import sidecars
          godot-randomizer  Emit Godot 4 AudioStreamRandomizer .tres files (directory scan or manifest batch mode)
          godot-interactive Emit Godot 4 AudioStreamInteractive .tres files from YAML/JSON clip and transition manifests
          audit-dups        Detect exact PCM and acoustically equivalent duplicate audio files
        HELP
    end

    private def self.handle_inspect(args : Array(String), stdout : IO) : Int32
      with_metrics = false
      json_output = false
      help_requested = false
      jobs = Parallel.default_jobs
      paths = [] of String

      parser = OptionParser.new do |opts|
        opts.banner = "Usage: chime inspect <paths...> [--metrics] [--jobs N] [--json]"
        opts.on("--metrics", "Decode PCM and compute peak, true peak, RMS, LUFS, LRA, DC, silence, and loop seam") { with_metrics = true }
        opts.on("--jobs N", "Parallel worker jobs (default: #{Parallel.default_jobs})") { |v| jobs = v.to_i32 }
        opts.on("--json", "Emit JSON output") { json_output = true }
        opts.on("-h", "--help", "Show help") { help_requested = true; stdout.puts opts }
        opts.unknown_args { |unknown| paths.concat(unknown) }
      end
      parser.parse(args)
      return 0 if help_requested
      raise ValidationError.new("chime inspect requires at least one file or directory path") if paths.empty?

      reports = Inspector.inspect_paths(paths, with_metrics: with_metrics, jobs: jobs)

      if json_output
        stdout.puts(reports.size == 1 ? reports[0].to_pretty_json : reports.to_pretty_json)
      else
        reports.each do |rep|
          info = rep.info
          loop_str = info.loop_region.try { |region| " loop=[#{region.start_frame},#{region.end_frame})" } || ""
          stdout.puts "#{info.path || "<buffer>"}: #{info.format.label.upcase} #{info.sample_rate}Hz #{info.channels}ch #{info.duration_sec.round(3)}s (#{info.file_size} B disk, #{info.decoded_ram_bytes} B PCM#{loop_str})"
          if m = rep.metrics
            stdout.puts "  peak=#{m.peak_dbfs.round(2)} dBFS  tp=#{m.true_peak_dbtp.round(2)} dBTP  rms=#{m.rms_dbfs.round(2)} dBFS  lufs=#{m.integrated_lufs.round(2)}  lra=#{m.loudness_range_lu.round(2)} LU  dc=#{m.dc_offset.round(4)}  clips=#{m.clipping_samples}"
            seam = m.loop_seam
            stdout.puts "  loop_seam: click=#{seam.slope_click_db.round(2)} dBFS  jump=#{seam.amplitude_jump_db.round(2)} dBFS  rms_diff=#{seam.rms_mismatch_db.round(2)} dB (#{seam.window_ms.round(1)}ms)"
          end
          if info.bpm || info.beat_count || info.bar_beats
            stdout.puts "  bpm=#{info.bpm || "-"}  beat_count=#{info.beat_count || "-"}  bar_beats=#{info.bar_beats || "-"}"
          end
          if tags = info.chime_tags
            unless tags.empty?
              tag_str = tags.keys.sort!.map { |key| "#{key}=#{tags[key]}" }.join(" ")
              stdout.puts "  chime_tags=#{tag_str}"
            end
          end
        end
      end
      0
    end

    private def self.handle_cook(args : Array(String), stdout : IO, stdin : IO = STDIN) : Int32
      out_path : String? = nil
      opts_cfg = CookOptions.new
      cli_set = Set(Symbol).new
      cli_eq_bands = [] of EQBand
      loop_globs = [] of String
      non_loop_globs = [] of String
      compress_spec : String? = nil
      compress_mode : CompressorDetector? = nil
      preset_name : String? = nil
      config_path : String? = nil
      input_format : Codec::PCM::RawFormat? = nil
      input_rate : Int32? = nil
      input_channels : Int32? = nil
      json_output = false
      help_requested = false
      jobs = Parallel.default_jobs
      inputs = [] of String

      parser = OptionParser.new do |opts|
        opts.banner = "Usage: chime cook <input_or_manifest_or_-> [-o <output>] [options]"
        opts.on("-o PATH", "--output PATH", "Output file or directory path") { |v| out_path = v }
        opts.on("--format FMT", "Output format: ogg, wav, aiff, mp3, or opus") { |v| opts_cfg.format = Format.parse(v) }
        opts.on("--quality Q", "Lossy VBR quality [-0.1..1.0] (Vorbis, Opus, or MP3 VBR)") { |v| opts_cfg.quality = v.to_f32 }
        opts.on("--bitrate KBPS", "Target CBR bitrate in kbps (8..320 MP3, 6..510 Opus; overrides VBR quality)") { |v| opts_cfg.bitrate = v.to_i32 }
        opts.on("--mp3-quality N", "LAME MP3 algorithm quality [0..9], lower=slower/higher quality (default: #{Codec::MP3::DEFAULT_LAME_QUALITY})") { |v| opts_cfg.mp3_quality = v.to_i32 }
        opts.on("--opus-profile PROFILE", "Opus encoding profile: music, voice, or lowdelay (default: music)") { |v| opts_cfg.opus_profile = Codec::Opus::Profile.parse(v) }
        opts.on("--bit-depth BITS", "WAV/AIFF bit depth (16, 24, 32)") { |v| opts_cfg.bit_depth = v.to_i32 }
        opts.on("--sample-rate HZ", "Target sample rate") { |v| opts_cfg.sample_rate = v.to_i32; cli_set << :sample_rate }
        opts.on("--channels N", "Target channel count (1 or 2)") { |v| opts_cfg.channels = v.to_i32; cli_set << :channels }
        opts.on("--mono", "Downmix to mono") { opts_cfg.channels = 1; cli_set << :channels }
        opts.on("--auto-mono", "Collapse fake-stereo (dual-mono) inputs to mono") { opts_cfg.auto_mono = true; cli_set << :auto_mono }
        opts.on("--highpass HZ", "Apply 2nd-order Butterworth high-pass filter") { |v| opts_cfg.highpass_hz = v.to_f64; cli_set << :highpass_hz }
        opts.on("--lowpass HZ", "Apply 2nd-order Butterworth low-pass filter") { |v| opts_cfg.lowpass_hz = v.to_f64; cli_set << :lowpass_hz }
        opts.on("--eq FREQ:Q:GAIN_DB", "Apply peaking EQ band (repeatable)") { |v| cli_eq_bands << EQBand.parse(v) }
        opts.on("--compress SPEC", "Apply feed-forward compressor (THRESHOLD_DB:RATIO:ATTACK_MS:RELEASE_MS[:MAKEUP_DB])") { |v| compress_spec = v }
        opts.on("--compress-mode MODE", "Compressor detector mode: rms or peak (default: rms)") { |v| compress_mode = CompressorDetector.parse(v) }
        opts.on("--preset NAME", "Apply mastering DSP preset (#{Presets.builtin_names.join(", ")}, or custom from --config)") { |v| preset_name = v }
        opts.on("--config PATH", "YAML/JSON config defining custom mastering presets") { |v| config_path = v }
        opts.on("--loop-preroll MS", "Wrap N ms of tail audio before sample 0 during stateful EQ/compressor/filters/limiting") { |v| opts_cfg.loop_preroll_ms = v.to_f64; cli_set << :loop_preroll_ms }
        opts.on("--pitch-semitones ST", "Pitch shift in semitones [-48..48]") { |v| opts_cfg.pitch_semitones = v.to_f64; cli_set << :pitch_semitones }
        opts.on("--no-dc-removal", "Disable DC offset removal") { opts_cfg.remove_dc = false }
        opts.on("--fade-in MS", "Raised-cosine fade-in duration in ms") { |v| opts_cfg.fade_in_ms = v.to_f64; cli_set << :fade_in_ms }
        opts.on("--fade-out MS", "Raised-cosine fade-out duration in ms") { |v| opts_cfg.fade_out_ms = v.to_f64; cli_set << :fade_out_ms }
        opts.on("--target-lufs DB", "Normalize loudness in LUFS") { |v| opts_cfg.target_lufs = v.to_f64; cli_set << :target_lufs }
        opts.on("--target-peak DB", "Normalize sample peak in dBFS") { |v| opts_cfg.target_peak_db = v.to_f64; cli_set << :target_peak_db }
        opts.on("--ceiling DB", "Limiter ceiling in dBFS") { |v| opts_cfg.ceiling_db = v.to_f64; cli_set << :ceiling_db }
        opts.on("--no-limiter", "Disable ceiling peak limiter") { opts_cfg.ceiling_db = nil; cli_set << :ceiling_db }
        opts.on("--no-true-peak-limit", "Limit sample peaks only instead of 4x true peaks") { opts_cfg.true_peak_limit = false }
        opts.on("--no-auto-headroom", "Disable automatic lossy (OGG/MP3) post-encode headroom backoff") { opts_cfg.auto_headroom = false }
        opts.on("--dither", "Apply deterministic TPDF dither when encoding 16/24-bit WAV or AIFF") { opts_cfg.dither = true }
        opts.on("--no-preserve-loops", "Do not copy WAV/OGG loop markers to output") { opts_cfg.preserve_loop_markers = false }
        opts.on("--bpm F", "Tag OGG Vorbis with musical tempo in BPM (> 0)") { |v| opts_cfg.bpm = v.to_f64; cli_set << :bpm }
        opts.on("--beat-count N", "Tag OGG Vorbis with explicit beat count (> 0)") { |v| opts_cfg.beat_count = v.to_i32; cli_set << :beat_count }
        opts.on("--bar-beats N", "Tag OGG Vorbis with beats per bar (>= 2)") { |v| opts_cfg.bar_beats = v.to_i32; cli_set << :bar_beats }
        opts.on("--no-verify", "Skip post-encode verification readback") { opts_cfg.verify_encoded = false }
        opts.on("--trim-silence", "Trim leading/trailing silence") { opts_cfg.trim_silence = true; cli_set << :trim_silence }
        opts.on("--trim-threshold DB", "Silence trim threshold in dBFS") { |v| opts_cfg.trim_threshold_db = v.to_f64 }
        opts.on("--trim-pad MS", "Silence trim padding in ms") { |v| opts_cfg.trim_pad_ms = v.to_f64 }
        opts.on("--trim-fade MS", "Silence trim edge fade in ms") { |v| opts_cfg.trim_fade_ms = v.to_f64 }
        opts.on("--start SEC", "Extract starting at SEC seconds before DSP") { |v| opts_cfg.start_sec = v.to_f64 }
        opts.on("--duration SEC", "Extract at most SEC seconds before DSP") { |v| opts_cfg.duration_sec = v.to_f64 }
        opts.on("--end SEC", "Extract ending at SEC seconds before DSP (mutually exclusive with --duration)") { |v| opts_cfg.end_sec = v.to_f64 }
        opts.on("--snap-zero-crossing", "Snap loop boundaries to phase-aligned rising zero-crossings") { opts_cfg.snap_zero_crossing = true }
        opts.on("--snap-window MS", "Zero-crossing snap search window in ms (default: 25)") { |v| opts_cfg.snap_window_ms = v.to_f64 }
        opts.on("--loop-crossfade MS", "Equal-power loop crossfade in ms") { |v| opts_cfg.loop_crossfade_ms = v.to_f64 }
        opts.on("--auto-loop-crossfade MS", "Auto crossfade for looping files in ms") { |v| opts_cfg.auto_loop_crossfade_ms = v.to_f64 }
        opts.on("--loop-glob GLOB", "Glob matching looping audio assets (repeatable, default: *_loop.*)") { |v| loop_globs << v }
        opts.on("--non-loop-glob GLOB", "Glob excluding files from looping (repeatable, overrides loop_globs and markers)") { |v| non_loop_globs << v }
        opts.on("--skip-crossfade-if-looped", "Skip loop crossfade when input carries CHIME_LOOP_COOKED=1 tag") { opts_cfg.skip_crossfade_if_looped = true }
        opts.on("--respect-chime-tags", "Respect CHIME_LOOP_COOKED and CHIME_LIMITED tags to avoid double-crossfading/limiting") { opts_cfg.respect_chime_tags = true }
        opts.on("--no-chime-tags", "Do not embed CHIME_* metadata tags in output") { opts_cfg.write_chime_tags = false }
        opts.on("--input-format FMT", "Raw PCM input format when reading stdin ('-') or headerless file: f32le or s16le") { |v| input_format = Codec::PCM::RawFormat.parse(v) }
        opts.on("--input-rate HZ", "Raw PCM input sample rate in Hz") { |v| input_rate = v.to_i32 }
        opts.on("--input-channels N", "Raw PCM input channel count") { |v| input_channels = v.to_i32 }
        opts.on("--jobs N", "Parallel worker jobs for directory cook (default: #{Parallel.default_jobs})") { |v| jobs = v.to_i32 }
        opts.on("--json", "Emit JSON output") { json_output = true }
        opts.on("-h", "--help", "Show help") { help_requested = true; stdout.puts opts }
        opts.unknown_args { |unknown| inputs.concat(unknown) }
      end
      parser.parse(args)
      return 0 if help_requested
      raise ValidationError.new("chime cook requires exactly one input file, directory, manifest, or '-'") unless inputs.size == 1

      input = inputs[0]
      if out_path.nil? && input != "-" && File.file?(input) && File.extname(input).downcase.in?(".yml", ".yaml")
        report = Manifest.load(input).cook(input, jobs: jobs)
        if json_output
          stdout.puts report.to_pretty_json
        else
          stdout.puts "Cooked #{report.sets_cooked} set(s), #{report.files_cooked} file(s), emitted #{report.randomizers_emitted} randomizer(s)"
        end
        return 0
      end

      dest = out_path
      raise ValidationError.new("chime cook requires -o / --output") unless dest

      custom_presets = (cfg_path = config_path) ? Presets.load_file(cfg_path) : nil
      if pname = preset_name
        p = Presets.resolve(pname, custom: custom_presets)
        opts_cfg.highpass_hz = p.highpass_hz unless cli_set.includes?(:highpass_hz)
        opts_cfg.lowpass_hz = p.lowpass_hz unless cli_set.includes?(:lowpass_hz)
        opts_cfg.eq_bands = p.resolved_eq_bands
        opts_cfg.compressor = p.resolved_compressor
        opts_cfg.loop_preroll_ms = p.loop_preroll_ms unless cli_set.includes?(:loop_preroll_ms)
        opts_cfg.pitch_semitones = p.pitch_semitones unless cli_set.includes?(:pitch_semitones)
        opts_cfg.target_lufs = p.target_lufs unless cli_set.includes?(:target_lufs)
        opts_cfg.target_peak_db = p.target_peak_db unless cli_set.includes?(:target_peak_db)
        opts_cfg.ceiling_db = p.ceiling_db if !p.ceiling_db.nil? && !cli_set.includes?(:ceiling_db)
        opts_cfg.sample_rate = p.sample_rate unless cli_set.includes?(:sample_rate)
        unless cli_set.includes?(:channels)
          if p.mono? == true
            opts_cfg.channels = 1
          elsif !p.channels.nil?
            opts_cfg.channels = p.channels
          end
        end
        unless (am = p.auto_mono?).nil? || cli_set.includes?(:auto_mono)
          opts_cfg.auto_mono = am
        end
        unless (ts = p.trim_silence?).nil? || cli_set.includes?(:trim_silence)
          opts_cfg.trim_silence = ts
        end
        opts_cfg.fade_in_ms = p.fade_in_ms unless cli_set.includes?(:fade_in_ms)
        opts_cfg.fade_out_ms = p.fade_out_ms unless cli_set.includes?(:fade_out_ms)
      end

      opts_cfg.eq_bands = opts_cfg.eq_bands + cli_eq_bands unless cli_eq_bands.empty?
      det_mode = compress_mode
      if spec = compress_spec
        opts_cfg.compressor = CompressorConfig.parse(spec, detector: det_mode || CompressorDetector::RMS)
      elsif cm = det_mode
        if existing_comp = opts_cfg.compressor
          opts_cfg.compressor = existing_comp.with_detector(cm)
        end
      end

      opts_cfg.loop_globs = loop_globs unless loop_globs.empty?
      opts_cfg.non_loop_globs = non_loop_globs unless non_loop_globs.empty?

      if raw_fmt = input_format
        in_sr = input_rate
        in_ch = input_channels
        raise ValidationError.new("--input-format requires --input-rate HZ") unless in_sr
        raise ValidationError.new("--input-format requires --input-channels N") unless in_ch
        raise ValidationError.new("--input-format cannot be used with directory input '#{input}'") if input != "-" && Dir.exists?(input)
        raw_bytes = input == "-" ? stdin.getb_to_end : Chime.read_bytes(input)
        buf = Codec::PCM.decode_raw(raw_bytes, raw_fmt, in_sr, in_ch)
        result = Cooker.cook_buffer_to_file(
          buf,
          dest,
          opts_cfg,
          input_label: input == "-" ? "<stdin>" : input,
          is_loop: Chime.loop_asset?(dest, loop_globs: opts_cfg.loop_globs, base_dir: opts_cfg.base_dir, non_loop_globs: opts_cfg.non_loop_globs)
        )
        print_cook_result(stdout, result, json_output)
      elsif input == "-"
        bytes = stdin.getb_to_end
        src_info = Codec.inspect(bytes, filename: "<stdin>")
        buf = Codec.decode(bytes, format: src_info.format, filename: "<stdin>")
        result = Cooker.cook_buffer_to_file(
          buf,
          dest,
          opts_cfg,
          input_label: "<stdin>",
          src_loop_region: src_info.loop_region,
          src_frames: buf.frames.to_i64,
          is_loop: Chime.loop_asset?(dest, src_info, loop_globs: opts_cfg.loop_globs, base_dir: opts_cfg.base_dir, non_loop_globs: opts_cfg.non_loop_globs),
          src_bpm: src_info.bpm,
          src_beat_count: src_info.beat_count,
          src_bar_beats: src_info.bar_beats,
          src_chime_tags: src_info.chime_tags
        )
        print_cook_result(stdout, result, json_output)
      elsif Dir.exists?(input)
        results = Cooker.cook_directory(input, dest, opts_cfg, jobs: jobs)
        if json_output
          stdout.puts results.to_pretty_json
        else
          results.each do |res|
            stdout.puts "Cooked #{res.input_path} -> #{res.output_path} (#{res.info.sample_rate}Hz #{res.info.channels}ch, #{res.metrics.integrated_lufs.round(2)} LUFS, peak #{res.metrics.peak_dbfs.round(2)} dBFS, tp #{res.metrics.true_peak_dbtp.round(2)} dBTP)"
          end
        end
      else
        result = Cooker.cook_file(input, dest, opts_cfg)
        print_cook_result(stdout, result, json_output)
      end
      0
    end

    private def self.print_cook_result(stdout : IO, result : CookResult, json_output : Bool) : Nil
      if json_output
        stdout.puts result.to_pretty_json
      else
        stdout.puts "Cooked #{result.input_path} -> #{result.output_path} (#{result.info.sample_rate}Hz #{result.info.channels}ch, #{result.metrics.integrated_lufs.round(2)} LUFS, peak #{result.metrics.peak_dbfs.round(2)} dBFS, tp #{result.metrics.true_peak_dbtp.round(2)} dBTP)"
      end
    end

    private struct SliceOutput
      include JSON::Serializable

      getter input_path : String
      getter output_path : String
      getter onset_sec : Float64
      getter peak_sec : Float64
      getter duration_sec : Float64
      getter info : AudioInfo
      getter metrics : SignalMetrics
      getter warnings : Array(String)

      def initialize(
        @input_path : String,
        @output_path : String,
        @onset_sec : Float64,
        @peak_sec : Float64,
        @duration_sec : Float64,
        @info : AudioInfo,
        @metrics : SignalMetrics,
        @warnings : Array(String),
      )
      end
    end

    private def self.handle_slice(args : Array(String), stdout : IO) : Int32
      out_path : String? = nil
      at_sec = 0.0
      window_ms = 0.0
      onset_thresh_db = -30.0
      duration_ms : Float64? = nil
      fade_in_ms = 0.0
      fade_out_ms = 0.0
      pitch_st : Float64? = nil
      explicit_format : Format? = nil
      opts_cfg = CookOptions.new(remove_dc: false, ceiling_db: nil)
      ceiling_set = false
      no_limiter = false
      json_output = false
      help_requested = false
      inputs = [] of String

      parser = OptionParser.new do |opts|
        opts.banner = "Usage: chime slice <input> -o <output> [options]"
        opts.on("-o PATH", "--output PATH", "Output sliced audio file path") { |v| out_path = v }
        opts.on("--at SEC", "Approximate hit timestamp in seconds (default: 0.0)") { |v| at_sec = v.to_f64 }
        opts.on("--window MS", "Search window around --at in ms for local peak & backward onset snap (default: 0)") { |v| window_ms = v.to_f64 }
        opts.on("--onset-threshold DB", "Onset threshold relative to local peak in dB (default: -30)") { |v| onset_thresh_db = v.to_f64 }
        opts.on("--duration MS", "Maximum extracted stem duration in ms") { |v| duration_ms = v.to_f64 }
        opts.on("--fade-in MS", "Raised-cosine fade-in duration in ms (default: 0)") { |v| fade_in_ms = v.to_f64 }
        opts.on("--fade-out MS", "Raised-cosine fade-out duration in ms (default: 0)") { |v| fade_out_ms = v.to_f64 }
        opts.on("--pitch-semitones ST", "Pitch shift in semitones [-48..48]") { |v| pitch_st = v.to_f64 }
        opts.on("--format FMT", "Output format: ogg, wav, aiff, mp3, or opus (default: inferred from -o)") { |v| explicit_format = Format.parse(v) }
        opts.on("--quality Q", "Lossy VBR quality [-0.1..1.0]") { |v| opts_cfg.quality = v.to_f32 }
        opts.on("--bitrate KBPS", "Target CBR bitrate in kbps (8..320 MP3, 6..510 Opus)") { |v| opts_cfg.bitrate = v.to_i32 }
        opts.on("--opus-profile PROFILE", "Opus encoding profile: music, voice, or lowdelay (default: music)") { |v| opts_cfg.opus_profile = Codec::Opus::Profile.parse(v) }
        opts.on("--bit-depth BITS", "WAV/AIFF bit depth (16, 24, 32)") { |v| opts_cfg.bit_depth = v.to_i32 }
        opts.on("--sample-rate HZ", "Target sample rate") { |v| opts_cfg.sample_rate = v.to_i32 }
        opts.on("--channels N", "Target channel count (1 or 2)") { |v| opts_cfg.channels = v.to_i32 }
        opts.on("--mono", "Downmix to mono") { opts_cfg.channels = 1 }
        opts.on("--target-lufs DB", "Normalize loudness in LUFS") { |v| opts_cfg.target_lufs = v.to_f64 }
        opts.on("--target-peak DB", "Normalize sample peak in dBFS") { |v| opts_cfg.target_peak_db = v.to_f64 }
        opts.on("--ceiling DB", "Limiter ceiling in dBFS") { |v| opts_cfg.ceiling_db = v.to_f64; ceiling_set = true }
        opts.on("--no-limiter", "Disable ceiling peak limiter") { no_limiter = true; opts_cfg.ceiling_db = nil }
        opts.on("--dither", "Apply deterministic TPDF dither when encoding 16/24-bit WAV or AIFF") { opts_cfg.dither = true }
        opts.on("--no-verify", "Skip post-encode verification readback") { opts_cfg.verify_encoded = false }
        opts.on("--json", "Emit JSON output") { json_output = true }
        opts.on("-h", "--help", "Show help") { help_requested = true; stdout.puts opts }
        opts.unknown_args { |unknown| inputs.concat(unknown) }
      end
      parser.parse(args)
      return 0 if help_requested
      raise ValidationError.new("chime slice requires exactly one input audio file") unless inputs.size == 1
      dest = out_path
      raise ValidationError.new("chime slice requires -o / --output") unless dest

      opts_cfg.format = explicit_format || Format.from_extension?(dest) || Format::WAV
      if !no_limiter && !ceiling_set && (!opts_cfg.target_lufs.nil? || !opts_cfg.target_peak_db.nil?)
        opts_cfg.ceiling_db = -1.0
      end

      buf = Chime.read(inputs[0])
      slice_res = Transforms::Slicer.extract(
        buf,
        at_sec: at_sec,
        window_ms: window_ms,
        duration_ms: duration_ms,
        onset_threshold_db: onset_thresh_db,
        fade_in_ms: fade_in_ms,
        fade_out_ms: fade_out_ms,
        pitch_semitones: pitch_st
      )
      cook_res = Cooker.cook_buffer_to_file(
        slice_res.buffer,
        dest,
        opts_cfg,
        input_label: inputs[0],
        is_loop: false
      )

      if json_output
        out_obj = SliceOutput.new(
          input_path: cook_res.input_path,
          output_path: cook_res.output_path,
          onset_sec: slice_res.onset_sec.round(6),
          peak_sec: slice_res.peak_sec.round(6),
          duration_sec: cook_res.info.duration_sec.round(6),
          info: cook_res.info,
          metrics: cook_res.metrics,
          warnings: cook_res.warnings
        )
        stdout.puts out_obj.to_pretty_json
      else
        stdout.puts "Sliced #{cook_res.input_path} [onset=#{slice_res.onset_sec.round(4)}s, peak=#{slice_res.peak_sec.round(4)}s] -> #{cook_res.output_path} (#{cook_res.info.sample_rate}Hz #{cook_res.info.channels}ch, #{cook_res.info.duration_sec.round(3)}s, peak #{cook_res.metrics.peak_dbfs.round(2)} dBFS)"
      end
      0
    end

    private struct LoopFindOutput
      include JSON::Serializable

      getter input_path : String
      @[JSON::Field(emit_null: false)]
      getter output_path : String?
      getter candidates : Array(Transforms::LoopFinder::Candidate)

      def initialize(
        @input_path : String,
        @output_path : String?,
        @candidates : Array(Transforms::LoopFinder::Candidate),
      )
      end
    end

    private def self.handle_loop_find(args : Array(String), stdout : IO) : Int32
      opts_cfg = Transforms::LoopFinder::FindOptions.new
      out_path : String? = nil
      explicit_format : Format? = nil
      json_output = false
      help_requested = false
      inputs = [] of String

      parser = OptionParser.new do |opts|
        opts.banner = "Usage: chime loop-find <input> [options]"
        opts.on("--min-duration SEC", "Minimum loop duration in seconds (default: 1.0)") { |v| opts_cfg.min_duration_sec = v.to_f64 }
        opts.on("--max-duration SEC", "Maximum loop duration in seconds (default: 4.0)") { |v| opts_cfg.max_duration_sec = v.to_f64 }
        opts.on("--target-duration SEC", "Preferred loop duration in seconds") { |v| opts_cfg.target_duration_sec = v.to_f64 }
        opts.on("--start SEC", "Search region start time in seconds") { |v| opts_cfg.start_sec = v.to_f64 }
        opts.on("--end SEC", "Search region end time in seconds") { |v| opts_cfg.end_sec = v.to_f64 }
        opts.on("--top N", "Number of ranked candidates to output (default: 5)") { |v| opts_cfg.top = v.to_i32 }
        opts.on("-o PATH", "--output PATH", "Write top-ranked candidate loop segment to PATH") { |v| out_path = v }
        opts.on("--format FMT", "Output format when using -o (default: inferred from -o or wav)") { |v| explicit_format = Format.parse(v) }
        opts.on("--json", "Emit JSON output") { json_output = true }
        opts.on("-h", "--help", "Show help") { help_requested = true; stdout.puts opts }
        opts.unknown_args { |unknown| inputs.concat(unknown) }
      end
      parser.parse(args)
      return 0 if help_requested
      raise ValidationError.new("chime loop-find requires exactly one input audio file") unless inputs.size == 1

      buf = Chime.read(inputs[0])
      candidates = Transforms::LoopFinder.find(buf, opts_cfg)

      if dest = out_path
        raise ValidationError.new("No loop candidates found for '#{inputs[0]}'") if candidates.empty?
        best = candidates[0]
        sliced = Transforms::Trim.slice_frames(buf, best.start_frame, best.end_frame)
        fmt = explicit_format || Format.from_extension?(dest) || Format::WAV
        Chime.write(dest, sliced, format: fmt)
      end

      if json_output
        stdout.puts LoopFindOutput.new(inputs[0], out_path, candidates).to_pretty_json
      else
        stdout.puts "Loop candidates for #{inputs[0]} (#{candidates.size} found):"
        candidates.each_with_index do |cand, idx|
          seam = cand.loop_seam
          stdout.puts "  ##{idx + 1} score=#{cand.score.round(2)}  --start #{cand.start_sec.round(4)} --duration #{cand.duration_sec.round(4)}  [frames #{cand.start_frame}..#{cand.end_frame})  corr=#{cand.correlation.round(3)}  click=#{seam.slope_click_db.round(2)} dBFS  rms_diff=#{seam.rms_mismatch_db.round(2)} dB  stab=#{cand.rms_stability_db.round(2)} dB"
        end
        stdout.puts "Wrote best loop candidate to #{out_path}" if out_path
      end
      0
    end

    private def self.handle_check(args : Array(String), stdout : IO) : Int32
      cfg = Checker::Config.new
      cli_set = Set(Symbol).new
      loop_globs = [] of String
      non_loop_globs = [] of String
      config_path : String? = nil
      json_output = false
      help_requested = false
      paths = [] of String

      parser = OptionParser.new do |opts|
        opts.banner = "Usage: chime check <paths...> [options]"
        opts.on("--config PATH", "Per-glob audio budget config (YAML or JSON)") { |v| config_path = v }
        opts.on("--loop-glob GLOB", "Glob matching looping audio assets (repeatable, default: *_loop.*)") { |v| loop_globs << v; cli_set << :loop_globs }
        opts.on("--non-loop-glob GLOB", "Glob excluding files from looping (repeatable, overrides loop_globs and markers)") { |v| non_loop_globs << v; cli_set << :non_loop_globs }
        opts.on("--max-duration SEC", "Maximum duration in seconds") { |v| cfg.max_duration_sec = v.to_f64; cli_set << :max_duration }
        opts.on("--min-duration SEC", "Minimum duration in seconds") { |v| cfg.min_duration_sec = v.to_f64; cli_set << :min_duration }
        opts.on("--max-file-size BYTES", "Maximum disk size in bytes") { |v| cfg.max_file_size = v.to_i64; cli_set << :max_file_size }
        opts.on("--max-ram BYTES", "Maximum decoded PCM RAM in bytes") { |v| cfg.max_ram_bytes = v.to_i64; cli_set << :max_ram }
        opts.on("--sample-rate HZ", "Required sample rate") { |v| cfg.expected_sample_rate = v.to_i32; cli_set << :sample_rate }
        opts.on("--channels N", "Required channel count") { |v| cfg.expected_channels = v.to_i32; cli_set << :channels }
        opts.on("--mono", "Require mono audio") { cfg.require_mono = true; cli_set << :require_mono }
        opts.on("--max-peak DB", "Maximum sample peak dBFS") { |v| cfg.max_peak_db = v.to_f64; cli_set << :max_peak }
        opts.on("--max-true-peak DB", "Maximum 4x oversampled true peak dBTP") { |v| cfg.max_true_peak_dbtp = v.to_f64; cli_set << :max_true_peak }
        opts.on("--min-lufs DB", "Minimum integrated LUFS") { |v| cfg.min_lufs = v.to_f64; cli_set << :min_lufs }
        opts.on("--max-lufs DB", "Maximum integrated LUFS") { |v| cfg.max_lufs = v.to_f64; cli_set << :max_lufs }
        opts.on("--min-rms DB", "Minimum RMS dBFS") { |v| cfg.min_rms_db = v.to_f64; cli_set << :min_rms }
        opts.on("--max-rms DB", "Maximum RMS dBFS") { |v| cfg.max_rms_db = v.to_f64; cli_set << :max_rms }
        opts.on("--forbid-clipping", "Fail on clipping samples") { cfg.forbid_clipping = true; cli_set << :forbid_clipping }
        opts.on("--max-dc FLOAT", "Maximum absolute DC offset") { |v| cfg.max_dc_offset = v.to_f64; cli_set << :max_dc }
        opts.on("--max-leading-silence MS", "Maximum leading silence in ms") { |v| cfg.max_leading_silence_ms = v.to_f64; cli_set << :max_leading_silence }
        opts.on("--max-trailing-silence MS", "Maximum trailing silence in ms") { |v| cfg.max_trailing_silence_ms = v.to_f64; cli_set << :max_trailing_silence }
        opts.on("--forbid-fake-stereo", "Fail on dual-mono (identical L/R) stereo audio") { cfg.forbid_fake_stereo = true; cli_set << :forbid_fake_stereo }
        opts.on("--min-phase-correlation FLOAT", "Minimum stereo L/R phase correlation [-1..1]") { |v| cfg.min_stereo_correlation = v.to_f64; cli_set << :min_phase_correlation }
        opts.on("--max-loop-seam DB", "--max-loop-seam-db DB", "Maximum loop wrap discontinuity dBFS on looping files") { |v| cfg.max_loop_seam_db = v.to_f64; cli_set << :max_loop_seam }
        opts.on("--max-loop-seam-rms-db DB", "Maximum short-window RMS mismatch in dB across loop boundary") { |v| cfg.max_loop_seam_rms_db = v.to_f64; cli_set << :max_loop_seam_rms }
        opts.on("--max-lra LU", "Maximum EBU R128 loudness range in LU") { |v| cfg.max_lra_lu = v.to_f64; cli_set << :max_lra }
        opts.on("--target NAME", "Target engine (e.g. godot4)") { |v| cfg.target = Target.parse(v); cli_set << :target }
        opts.on("--jobs N", "Parallel worker jobs (default: #{Parallel.default_jobs})") { |v| cfg.jobs = v.to_i32 }
        opts.on("--strict", "Treat warnings as errors") { cfg.strict = true }
        opts.on("--json", "Emit JSON output") { json_output = true }
        opts.on("-h", "--help", "Show help") { help_requested = true; stdout.puts opts }
        opts.unknown_args { |unknown| paths.concat(unknown) }
      end
      parser.parse(args)
      return 0 if help_requested
      raise ValidationError.new("chime check requires at least one path") if paths.empty?
      cfg.loop_globs = loop_globs unless loop_globs.empty?
      cfg.non_loop_globs = non_loop_globs unless non_loop_globs.empty?

      report = if cpath = config_path
                 budget_cfg = Checker::BudgetConfig.load(cpath)
                 Checker.run(paths, budget_cfg, cli_config: cfg, cli_set: cli_set)
               elsif paths.size == 1 && File.file?(paths[0]) && File.extname(paths[0]).downcase.in?(".yml", ".yaml")
                 Manifest.load(paths[0]).check(paths[0], strict: cfg.strict?, jobs: cfg.jobs)
               else
                 Checker.run(paths, cfg)
               end
      if json_output
        stdout.puts report.to_pretty_json
      else
        status = report.passed? ? "PASSED" : "FAILED"
        stdout.puts "Chime check #{status}: #{report.files_checked} file(s), #{report.error_count} error(s), #{report.warning_count} warning(s)"
        report.issues.each do |issue|
          stdout.puts "  [#{issue.severity.label}] #{issue.rule} (#{issue.path}): #{issue.message}"
        end
      end

      report.passed? ? 0 : 2
    end

    private def self.handle_godot_imports(args : Array(String), stdout : IO) : Int32
      opts_cfg = Godot::ImportEnforcer::Options.new
      loop_globs = [] of String
      non_loop_globs = [] of String
      json_output = false
      help_requested = false
      paths = [] of String

      parser = OptionParser.new do |opts|
        opts.banner = "Usage: chime godot-imports <paths...> [--check] [--dry-run] [--create-missing] [--res-root PATH] [--loop-glob GLOB] [--non-loop-glob GLOB] [--wav-compress MODE] [--jobs N] [--json]"
        opts.on("--check", "Verify .import files without modifying; exit 2 on non-compliance") { opts_cfg.check = true }
        opts.on("--dry-run", "Report changes without writing .import files") { opts_cfg.dry_run = true }
        opts.on("--create-missing", "Generate minimal valid Godot 4 .import sidecars for audio files missing one") { opts_cfg.create_missing = true }
        opts.on("--res-root PATH", "Godot project res:// root directory (auto-detected via project.godot when omitted)") { |v| opts_cfg.res_root = v }
        opts.on("--loop-glob GLOB", "Glob matching looping audio assets (repeatable, default: *_loop.*)") { |v| loop_globs << v }
        opts.on("--non-loop-glob GLOB", "Glob excluding files from looping (repeatable, overrides loop_globs and markers)") { |v| non_loop_globs << v }
        opts.on("--wav-compress MODE", "Godot WAV compress/mode for large WAVs (default: 2 = QOA)") { |v| opts_cfg.large_wav_compress_mode = v.to_i32 }
        opts.on("--jobs N", "Parallel worker jobs (default: #{Parallel.default_jobs})") { |v| opts_cfg.jobs = v.to_i32 }
        opts.on("--json", "Emit JSON output") { json_output = true }
        opts.on("-h", "--help", "Show help") { help_requested = true; stdout.puts opts }
        opts.unknown_args { |unknown| paths.concat(unknown) }
      end
      parser.parse(args)
      return 0 if help_requested
      raise ValidationError.new("chime godot-imports requires at least one path") if paths.empty?
      opts_cfg.loop_globs = loop_globs unless loop_globs.empty?
      opts_cfg.non_loop_globs = non_loop_globs unless non_loop_globs.empty?

      report = Godot::ImportEnforcer.run(paths, opts_cfg)
      if json_output
        stdout.puts report.to_pretty_json
      else
        verb = (opts_cfg.check? || opts_cfg.dry_run?) ? "would modify" : "modified"
        create_verb = (opts_cfg.check? || opts_cfg.dry_run?) ? "would create" : "created"
        created_suffix = (opts_cfg.create_missing? || report.created_files > 0) ? ", #{report.created_files} #{create_verb}" : ""
        err_suffix = report.error_files > 0 ? ", #{report.error_files} error(s)" : ""
        stdout.puts "Godot audio imports: #{report.total_files} total, #{report.compliant_files} compliant, #{report.modified_files} #{verb}#{created_suffix}, #{report.missing_asset_files} dangling#{err_suffix}"
        report.created_paths.each { |path| stdout.puts "  + #{path}" }
        report.modified_paths.each { |path| stdout.puts "  ~ #{path}" }
        report.missing_asset_paths.each { |path| stdout.puts "  ! missing backing audio: #{path}" }
        report.error_paths.each { |path| stdout.puts "  ! error inspecting audio: #{path}" }
      end

      report.passed? ? 0 : 2
    end

    private def self.handle_godot_randomizer(args : Array(String), stdout : IO) : Int32
      res_root : String? = nil
      out_dir : String? = nil
      manifest_path : String? = nil
      mode = Godot::RandomizerEmitter::PlaybackMode::RandomNoRepeats
      random_pitch = 1.1
      random_volume_db = 0.0
      min_group = 2
      group_suffix_regex : String? = nil
      output_suffix = ""
      json_output = false
      help_requested = false
      dirs = [] of String

      parser = OptionParser.new do |opts|
        opts.banner = "Usage: chime godot-randomizer <dir_or_manifest> [--res-root <root>] [-o <out_dir>] [options]"
        opts.on("--res-root PATH", "Godot project res:// root directory") { |v| res_root = v }
        opts.on("-o PATH", "--output PATH", "Output directory for .tres resources (default: input dir)") { |v| out_dir = v }
        opts.on("--manifest PATH", "JSON/YAML manifest defining explicit randomizers and/or directory scans") { |v| manifest_path = v }
        opts.on("--group-suffix-regex REGEX", "Regex matching variation suffix on filename stem (e.g. '[_-](\\d+)$')") { |v| group_suffix_regex = v }
        opts.on("--output-suffix SUFFIX", "Suffix appended before .tres (e.g. '_randomizer')") { |v| output_suffix = v }
        opts.on("--mode MODE", "Playback mode: random_no_repeats, random, or sequential") { |v| mode = Godot::RandomizerEmitter::PlaybackMode.parse(v) }
        opts.on("--random-pitch F", "Pitch randomization factor >= 1.0 (default: 1.1)") { |v| random_pitch = v.to_f64 }
        opts.on("--random-volume-db DB", "Random volume offset in dB (default: 0.0)") { |v| random_volume_db = v.to_f64 }
        opts.on("--min-group N", "Minimum variation count per group (default: 2)") { |v| min_group = v.to_i32 }
        opts.on("--json", "Emit JSON output") { json_output = true }
        opts.on("-h", "--help", "Show help") { help_requested = true; stdout.puts opts }
        opts.unknown_args { |unknown| dirs.concat(unknown) }
      end
      parser.parse(args)
      return 0 if help_requested

      mpath = manifest_path
      if mpath.nil? && dirs.size == 1 && File.file?(dirs[0]) && File.extname(dirs[0]).downcase.in?(".yml", ".yaml", ".json")
        mpath = dirs[0]
      end

      if mp = mpath
        report = Godot::RandomizerEmitter.emit_from_manifest(mp, res_root_override: res_root)
        if json_output
          stdout.puts report.to_pretty_json
        else
          stdout.puts "Processed #{report.total} AudioStreamRandomizer resource(s) (#{report.written} written, #{report.unchanged} unchanged):"
          report.paths.each { |path| stdout.puts "  #{path}" }
        end
        return 0
      end

      raise ValidationError.new("chime godot-randomizer requires exactly one audio directory (or --manifest)") unless dirs.size == 1
      root = res_root
      raise ValidationError.new("chime godot-randomizer requires --res-root") unless root

      opts_cfg = Godot::RandomizerEmitter::Options.new(
        playback_mode: mode,
        random_pitch: random_pitch,
        random_volume_offset_db: random_volume_db,
        min_group_size: min_group,
        group_suffix_regex: group_suffix_regex,
        output_suffix: output_suffix
      )
      written = Godot::RandomizerEmitter.emit_for_directory(dirs[0], root, output_dir: out_dir, options: opts_cfg)

      if json_output
        stdout.puts written.to_pretty_json
      else
        stdout.puts "Emitted #{written.size} AudioStreamRandomizer resource(s):"
        written.each { |path| stdout.puts "  #{path}" }
      end
      0
    end

    private def self.handle_godot_interactive(args : Array(String), stdout : IO) : Int32
      res_root : String? = nil
      out_path : String? = nil
      manifest_path : String? = nil
      check_only = false
      strict = false
      loop_globs = [] of String
      non_loop_globs = [] of String
      json_output = false
      help_requested = false
      positionals = [] of String

      parser = OptionParser.new do |opts|
        opts.banner = "Usage: chime godot-interactive <manifest.yml|json> [--res-root <root>] [-o <output.tres>] [--check] [--strict] [--json]"
        opts.on("--res-root PATH", "Godot project res:// root directory") { |v| res_root = v }
        opts.on("-o PATH", "--output PATH", "Output .tres path override for single-stream manifests") { |v| out_path = v }
        opts.on("--manifest PATH", "YAML/JSON manifest defining AudioStreamInteractive clips and transitions") { |v| manifest_path = v }
        opts.on("--check", "Audit manifest stream references and beat/bar BPM metadata without writing") { check_only = true }
        opts.on("--strict", "Treat audit warnings as errors when using --check") { strict = true }
        opts.on("--loop-glob GLOB", "Glob matching looping audio assets for --check (repeatable, default: *_loop.*)") { |v| loop_globs << v }
        opts.on("--non-loop-glob GLOB", "Glob excluding files from looping for --check (repeatable, overrides loop_globs and markers)") { |v| non_loop_globs << v }
        opts.on("--json", "Emit JSON output") { json_output = true }
        opts.on("-h", "--help", "Show help") { help_requested = true; stdout.puts opts }
        opts.unknown_args { |unknown| positionals.concat(unknown) }
      end
      parser.parse(args)
      return 0 if help_requested

      mpath = manifest_path || (positionals.size == 1 ? positionals[0] : nil)
      raise ValidationError.new("chime godot-interactive requires a manifest file path") unless mpath

      if check_only
        issues = Godot::InteractiveEmitter.audit_manifest(
          mpath,
          res_root_override: res_root,
          loop_globs: loop_globs.empty? ? nil : loop_globs,
          non_loop_globs: non_loop_globs.empty? ? nil : non_loop_globs
        )
        err_cnt = issues.count(&.severity.error?)
        warn_cnt = issues.count(&.severity.warning?)
        passed = err_cnt == 0 && (!strict || warn_cnt == 0)
        if json_output
          stdout.puts({
            "passed"        => passed,
            "error_count"   => err_cnt,
            "warning_count" => warn_cnt,
            "issues"        => issues,
          }.to_pretty_json)
        else
          status = passed ? "PASSED" : "FAILED"
          stdout.puts "Interactive audio check #{status}: #{err_cnt} error(s), #{warn_cnt} warning(s)"
          issues.each { |issue| stdout.puts "  [#{issue.severity.label}] #{issue.rule} (#{issue.path}): #{issue.message}" }
        end
        return passed ? 0 : 2
      end

      report = Godot::InteractiveEmitter.emit_from_manifest(mpath, res_root_override: res_root, output_override: out_path)
      if json_output
        stdout.puts report.to_pretty_json
      else
        stdout.puts "Processed #{report.total} AudioStreamInteractive resource(s) (#{report.written} written, #{report.unchanged} unchanged):"
        report.paths.each { |path| stdout.puts "  #{path}" }
      end
      0
    end

    private def self.handle_audit_dups(args : Array(String), stdout : IO) : Int32
      mode = Deduplicator::Mode::Acoustic
      min_bytes = 0_i64
      similarity = 0.985
      jobs = Parallel.default_jobs
      json_output = false
      help_requested = false
      paths = [] of String

      parser = OptionParser.new do |opts|
        opts.banner = "Usage: chime audit-dups <paths...> [--mode acoustic|exact] [--min-bytes N] [--jobs N] [--json]"
        opts.on("--mode MODE", "Deduplication mode: acoustic or exact (default: acoustic)") { |v| mode = Deduplicator::Mode.parse(v) }
        opts.on("--min-bytes N", "Minimum file size in bytes to scan (default: 0)") { |v| min_bytes = v.to_i64 }
        opts.on("--similarity F", "Acoustic similarity threshold [0..1] (default: 0.985)") { |v| similarity = v.to_f64 }
        opts.on("--jobs N", "Parallel worker jobs (default: #{Parallel.default_jobs})") { |v| jobs = v.to_i32 }
        opts.on("--json", "Emit JSON output") { json_output = true }
        opts.on("-h", "--help", "Show help") { help_requested = true; stdout.puts opts }
        opts.unknown_args { |unknown| paths.concat(unknown) }
      end
      parser.parse(args)
      return 0 if help_requested
      raise ValidationError.new("chime audit-dups requires at least one path") if paths.empty?

      report = Deduplicator.run(paths, mode: mode, min_bytes: min_bytes, similarity_threshold: similarity, jobs: jobs)
      if json_output
        stdout.puts report.to_pretty_json
      else
        stdout.puts "Duplicate audio audit (#{report.mode.label}): #{report.total_files} file(s), #{report.duplicate_groups} group(s), #{report.wasted_disk_bytes} B disk wasted, #{report.wasted_ram_bytes} B PCM RAM wasted"
        report.groups.each do |grp|
          stdout.puts "  group (#{grp.occurrences.size} copies, #{grp.wasted_disk_bytes} B disk wasted):"
          grp.occurrences.each do |occ|
            stdout.puts "    - #{occ.path} (#{occ.format.label}, #{occ.file_size} B, sim=#{occ.similarity})"
          end
        end
      end

      report.duplicate_groups == 0 ? 0 : 2
    end
  end
end
