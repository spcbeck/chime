require "json"
require "option_parser"
require "../chime"

module Chime
  module CLI
    def self.run(args : Array(String), stdout : IO = STDOUT, stderr : IO = STDERR) : Int32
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
      when "inspect" then handle_inspect(rest, stdout)
      when "cook"    then handle_cook(rest, stdout)
      when "check"   then handle_check(rest, stdout)
      else
        stderr.puts "Unknown command '#{cmd}'. Run 'chime --help' for usage."
        1
      end
    rescue ex : Chime::Error | OptionParser::Exception
      stderr.puts "Error: #{ex.message}"
      1
    end

    private def self.print_help(io : IO) : Nil
      io.puts <<-HELP
        chime #{Chime::VERSION} — audio pipeline & Godot 4 validator

        Commands:
          inspect   Inspect container metadata and optional PCM signal metrics
          cook      Process and encode WAV/OGG audio with DSP normalization and loop crossfade
          check     Validate audio budgets and Godot 4 .import sidecars
        HELP
    end

    private def self.handle_inspect(args : Array(String), stdout : IO) : Int32
      with_metrics = false
      json_output = false
      help_requested = false
      paths = [] of String

      parser = OptionParser.new do |opts|
        opts.banner = "Usage: chime inspect <file...> [--metrics] [--json]"
        opts.on("--metrics", "Decode PCM and compute peak, RMS, LUFS, DC, and silence") { with_metrics = true }
        opts.on("--json", "Emit JSON output") { json_output = true }
        opts.on("-h", "--help", "Show help") { help_requested = true; stdout.puts opts }
        opts.unknown_args { |unknown| paths.concat(unknown) }
      end
      parser.parse(args)
      return 0 if help_requested
      raise ValidationError.new("chime inspect requires at least one file path") if paths.empty?

      reports = paths.map do |path|
        with_metrics ? Chime.analyze_file(path) : InspectReport.new(info: Chime.inspect_file(path))
      end

      if json_output
        stdout.puts(reports.size == 1 ? reports[0].to_pretty_json : reports.to_pretty_json)
      else
        reports.each do |rep|
          info = rep.info
          stdout.puts "#{info.path || "<buffer>"}: #{info.format.upcase} #{info.sample_rate}Hz #{info.channels}ch #{info.duration_sec.round(3)}s (#{info.file_size} B disk, #{info.decoded_ram_bytes} B PCM)"
          if m = rep.metrics
            stdout.puts "  peak=#{m.peak_dbfs.round(2)} dBFS  rms=#{m.rms_dbfs.round(2)} dBFS  lufs=#{m.integrated_lufs.round(2)}  dc=#{m.dc_offset.round(4)}  clips=#{m.clipping_samples}"
          end
        end
      end
      0
    end

    private def self.handle_cook(args : Array(String), stdout : IO) : Int32
      out_path : String? = nil
      opts_cfg = CookOptions.new
      json_output = false
      help_requested = false
      inputs = [] of String

      parser = OptionParser.new do |opts|
        opts.banner = "Usage: chime cook <input> -o <output> [options]"
        opts.on("-o PATH", "--output PATH", "Output file path") { |v| out_path = v }
        opts.on("--format FMT", "Output format: ogg or wav") { |v| opts_cfg.format = Format.parse(v) }
        opts.on("--quality Q", "Vorbis quality [-0.1..1.0]") { |v| opts_cfg.quality = v.to_f32 }
        opts.on("--bit-depth BITS", "WAV bit depth (16, 24, 32)") { |v| opts_cfg.bit_depth = v.to_i32 }
        opts.on("--sample-rate HZ", "Target sample rate") { |v| opts_cfg.sample_rate = v.to_i32 }
        opts.on("--channels N", "Target channel count (1 or 2)") { |v| opts_cfg.channels = v.to_i32 }
        opts.on("--mono", "Downmix to mono") { opts_cfg.channels = 1 }
        opts.on("--target-lufs DB", "Normalize loudness in LUFS") { |v| opts_cfg.target_lufs = v.to_f64 }
        opts.on("--target-peak DB", "Normalize sample peak in dBFS") { |v| opts_cfg.target_peak_db = v.to_f64 }
        opts.on("--ceiling DB", "Limiter ceiling in dBFS") { |v| opts_cfg.ceiling_db = v.to_f64 }
        opts.on("--trim-silence", "Trim leading/trailing silence") { opts_cfg.trim_silence = true }
        opts.on("--loop-crossfade MS", "Equal-power loop crossfade in ms") { |v| opts_cfg.loop_crossfade_ms = v.to_f64 }
        opts.on("--json", "Emit JSON output") { json_output = true }
        opts.on("-h", "--help", "Show help") { help_requested = true; stdout.puts opts }
        opts.unknown_args { |unknown| inputs.concat(unknown) }
      end
      parser.parse(args)
      return 0 if help_requested
      raise ValidationError.new("chime cook requires exactly one input file") unless inputs.size == 1
      dest = out_path
      raise ValidationError.new("chime cook requires -o / --output") unless dest

      result = Cooker.cook_file(inputs[0], dest, opts_cfg)
      if json_output
        stdout.puts result.to_pretty_json
      else
        stdout.puts "Cooked #{result.input_path} -> #{result.output_path} (#{result.info.sample_rate}Hz #{result.info.channels}ch, #{result.metrics.integrated_lufs.round(2)} LUFS, peak #{result.metrics.peak_dbfs.round(2)} dBFS)"
      end
      0
    end

    private def self.handle_check(args : Array(String), stdout : IO) : Int32
      cfg = Checker::Config.new
      json_output = false
      help_requested = false
      paths = [] of String

      parser = OptionParser.new do |opts|
        opts.banner = "Usage: chime check <paths...> [options]"
        opts.on("--max-duration SEC", "Maximum duration in seconds") { |v| cfg.max_duration_sec = v.to_f64 }
        opts.on("--min-duration SEC", "Minimum duration in seconds") { |v| cfg.min_duration_sec = v.to_f64 }
        opts.on("--max-file-size BYTES", "Maximum disk size in bytes") { |v| cfg.max_file_size = v.to_i64 }
        opts.on("--max-ram BYTES", "Maximum decoded PCM RAM in bytes") { |v| cfg.max_ram_bytes = v.to_i64 }
        opts.on("--sample-rate HZ", "Required sample rate") { |v| cfg.expected_sample_rate = v.to_i32 }
        opts.on("--channels N", "Required channel count") { |v| cfg.expected_channels = v.to_i32 }
        opts.on("--mono", "Require mono audio") { cfg.require_mono = true }
        opts.on("--max-peak DB", "Maximum peak dBFS") { |v| cfg.max_peak_db = v.to_f64 }
        opts.on("--min-lufs DB", "Minimum integrated LUFS") { |v| cfg.min_lufs = v.to_f64 }
        opts.on("--max-lufs DB", "Maximum integrated LUFS") { |v| cfg.max_lufs = v.to_f64 }
        opts.on("--forbid-clipping", "Fail on clipping samples") { cfg.forbid_clipping = true }
        opts.on("--target NAME", "Target engine (e.g. godot4)") { |v| cfg.target = v }
        opts.on("--strict", "Treat warnings as errors") { cfg.strict = true }
        opts.on("--json", "Emit JSON output") { json_output = true }
        opts.on("-h", "--help", "Show help") { help_requested = true; stdout.puts opts }
        opts.unknown_args { |unknown| paths.concat(unknown) }
      end
      parser.parse(args)
      return 0 if help_requested
      raise ValidationError.new("chime check requires at least one path") if paths.empty?

      report = Checker.run(paths, cfg)
      if json_output
        stdout.puts report.to_pretty_json
      else
        status = report.passed? ? "PASSED" : "FAILED"
        stdout.puts "Chime check #{status}: #{report.files_checked} file(s), #{report.error_count} error(s), #{report.warning_count} warning(s)"
        report.issues.each do |issue|
          stdout.puts "  [#{issue.severity}] #{issue.rule} (#{issue.path}): #{issue.message}"
        end
      end

      report.passed? ? 0 : 2
    end
  end
end
