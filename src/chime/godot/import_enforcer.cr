require "json"

module Chime
  module Godot
    # Enforces or checks Godot 4 `*.ogg.import` and `*.wav.import` `[params]` sidecars.
    module ImportEnforcer
      SKIP_DIRS       = Set{".git", ".godot", ".geode-cache", ".cache", "builds", "node_modules", ".shards"}
      IMPORT_SUFFIXES = {".ogg.import", ".oga.import", ".wav.import", ".wave.import", ".mp3.import"}

      struct Options
        property? dry_run : Bool
        property? check : Bool
        property large_wav_ram_threshold : Int64
        property large_wav_compress_mode : Int32
        property small_wav_compress_mode : Int32
        property? enforce_non_loop_off : Bool
        property? disable_godot_dsp : Bool
        property? sync_wav_loop_markers : Bool
        property loop_globs : Array(String)?
        property non_loop_globs : Array(String)?
        property base_dir : String?
        property jobs : Int32

        def initialize(
          @dry_run : Bool = false,
          @check : Bool = false,
          @large_wav_ram_threshold : Int64 = ImportAuditor::LARGE_WAV_RAM_THRESHOLD,
          @large_wav_compress_mode : Int32 = 2,
          @small_wav_compress_mode : Int32 = 0,
          @enforce_non_loop_off : Bool = true,
          @disable_godot_dsp : Bool = true,
          @sync_wav_loop_markers : Bool = true,
          @loop_globs : Array(String)? = nil,
          @non_loop_globs : Array(String)? = nil,
          @base_dir : String? = nil,
          @jobs : Int32 = Parallel.default_jobs,
        )
        end
      end

      struct Report
        include JSON::Serializable

        getter total_files : Int32
        getter modified_files : Int32
        getter compliant_files : Int32
        getter missing_asset_files : Int32
        getter error_files : Int32
        getter modified_paths : Array(String)
        getter missing_asset_paths : Array(String)
        getter error_paths : Array(String)
        getter duration_ms : Float64
        getter? passed : Bool

        def initialize(
          @total_files : Int32,
          @modified_files : Int32,
          @compliant_files : Int32,
          @missing_asset_files : Int32,
          @modified_paths : Array(String),
          @missing_asset_paths : Array(String),
          @duration_ms : Float64,
          @passed : Bool,
          @error_files : Int32 = 0,
          @error_paths : Array(String) = [] of String,
        )
        end
      end

      private record FileOutcome,
        path : String,
        changed : Bool,
        missing_asset : Bool,
        error_message : String? = nil

      def self.run(paths : Array(String), options : Options = Options.new) : Report
        started = Time.instant
        import_files = collect_import_files(paths)
        dry_or_check = options.dry_run? || options.check?

        outcomes = Parallel.map(import_files, jobs: options.jobs) do |imp_path|
          process_import_file(imp_path, options, dry_or_check)
        end

        modified = 0
        compliant = 0
        missing = 0
        errors = 0
        modified_paths = [] of String
        missing_paths = [] of String
        error_paths = [] of String

        outcomes.each do |res|
          if res.error_message
            errors += 1
            error_paths << res.path
          elsif res.missing_asset
            missing += 1
            missing_paths << res.path
          elsif res.changed
            modified += 1
            modified_paths << res.path
          else
            compliant += 1
          end
        end

        modified_paths.sort!
        missing_paths.sort!
        error_paths.sort!
        passed = missing == 0 && errors == 0 && (!options.check? || modified == 0)
        elapsed = (Time.instant - started).total_milliseconds.round(2)

        Report.new(
          total_files: import_files.size,
          modified_files: modified,
          compliant_files: compliant,
          missing_asset_files: missing,
          modified_paths: modified_paths,
          missing_asset_paths: missing_paths,
          duration_ms: elapsed,
          passed: passed,
          error_files: errors,
          error_paths: error_paths
        )
      end

      private def self.process_import_file(
        imp_path : String,
        options : Options,
        dry_or_check : Bool,
      ) : FileOutcome
        asset_path = imp_path.ends_with?(".import") ? imp_path[0...(imp_path.size - ".import".size)] : imp_path
        unless File.file?(asset_path)
          return FileOutcome.new(imp_path, false, true)
        end

        info = Chime.inspect_file(asset_path)
        targets = compute_targets(asset_path, info, options)
        orig = File.read(imp_path)
        updated, changed = update_params_section(orig, targets)

        if changed && !dry_or_check
          Chime.write_atomic_text(imp_path, updated)
        end

        FileOutcome.new(imp_path, changed, false)
      rescue ex : Chime::Error
        FileOutcome.new(imp_path, false, false, error_message: ex.message || "Failed to inspect backing audio")
      end

      private def self.compute_targets(
        audio_path : String,
        info : AudioInfo,
        options : Options,
      ) : Hash(String, String)
        targets = {} of String => String
        is_loop = Chime.loop_asset?(
          audio_path,
          info,
          loop_globs: options.loop_globs,
          base_dir: options.base_dir,
          non_loop_globs: options.non_loop_globs
        )

        case info.format
        in Format::OGG, Format::MP3
          if is_loop
            targets["loop"] = "true"
            if (lr = info.loop_region) && info.sample_rate > 0
              offset_sec = (lr.start_frame.to_f64 / info.sample_rate.to_f64).round(6)
              targets["loop_offset"] = offset_sec.to_s
            end
          elsif options.enforce_non_loop_off?
            targets["loop"] = "false"
          end
        in Format::WAV
          if is_loop
            if (lr = info.loop_region) && options.sync_wav_loop_markers?
              targets["edit/loop_mode"] = "2"
              targets["edit/loop_begin"] = lr.start_frame.to_s
              targets["edit/loop_end"] = lr.end_frame.to_s
            else
              targets["edit/loop_mode"] = "2"
            end
          elsif options.enforce_non_loop_off?
            targets["edit/loop_mode"] = info.loop_region.nil? ? "0" : "1"
          end

          compress_mode = if info.decoded_ram_bytes >= options.large_wav_ram_threshold
                            options.large_wav_compress_mode
                          else
                            options.small_wav_compress_mode
                          end
          targets["compress/mode"] = compress_mode.to_s

          if options.disable_godot_dsp?
            targets["force/8_bit"] = "false"
            targets["force/mono"] = "false"
            targets["force/max_rate"] = "false"
            targets["edit/trim"] = "false"
            targets["edit/normalize"] = "false"
          end
        in Format::FLAC, Format::AIFF, Format::OPUS, Format::QOA
          # Not standard Godot 4 AudioStreamOggVorbis/WAV/MP3 import targets; leave untouched.
        end

        targets
      end

      private def self.update_params_section(content : String, targets : Hash(String, String)) : {String, Bool}
        return {content, false} if targets.empty?

        lines = content.split('\n', remove_empty: false)
        has_trailing_nl = content.ends_with?('\n')
        lines.pop if has_trailing_nl && !lines.empty? && lines.last.empty?

        out_lines = [] of String
        in_params = false
        found_params = false
        seen = Set(String).new
        changed = false

        lines.each do |raw_line|
          stripped = raw_line.strip
          if stripped.starts_with?('[') && stripped.ends_with?(']')
            if in_params
              append_missing_targets(out_lines, targets, seen) do
                changed = true
              end
            end
            sec_name = stripped[1...-1].strip
            in_params = sec_name == "params"
            found_params = true if in_params
            out_lines << raw_line
            next
          end

          if in_params && !stripped.empty? && !stripped.starts_with?('#') && !stripped.starts_with?(';')
            if eq_idx = raw_line.index('=')
              key = raw_line[0...eq_idx].strip
              if desired = targets[key]?
                seen << key
                new_line = "#{key}=#{desired}"
                if raw_line.strip != new_line
                  changed = true
                  out_lines << new_line
                else
                  out_lines << raw_line
                end
                next
              end
            end
          end

          out_lines << raw_line
        end

        if in_params
          append_missing_targets(out_lines, targets, seen) do
            changed = true
          end
        elsif !found_params
          out_lines << "" unless out_lines.empty? || out_lines.last.empty?
          out_lines << "[params]"
          targets.keys.sort!.each do |key|
            out_lines << "#{key}=#{targets[key]}"
            changed = true
          end
        end

        rendered = String.build do |io|
          out_lines.each_with_index do |line, idx|
            io << line
            io << '\n' if idx + 1 < out_lines.size || has_trailing_nl || changed
          end
        end

        {rendered, changed || rendered != content}
      end

      private def self.append_missing_targets(
        out_lines : Array(String),
        targets : Hash(String, String),
        seen : Set(String),
        &on_add : -> Nil
      ) : Nil
        missing_keys = targets.keys.reject { |key| seen.includes?(key) }.sort!
        return if missing_keys.empty?

        insert_at = out_lines.size
        while insert_at > 0 && out_lines[insert_at - 1].strip.empty?
          insert_at -= 1
        end
        trailing_blanks = out_lines[insert_at..]
        out_lines.truncate(0, insert_at)

        missing_keys.each do |key|
          out_lines << "#{key}=#{targets[key]}"
          on_add.call
        end
        out_lines.concat(trailing_blanks)
      end

      private def self.collect_import_files(paths : Array(String)) : Array(String)
        files = [] of String
        paths.each do |path|
          if File.file?(path)
            files << path if import_audio_file?(path)
          elsif Dir.exists?(path)
            walk_imports(path, files)
          else
            raise ValidationError.new("Path does not exist: #{path}")
          end
        end
        files.uniq!.sort!
        files
      end

      private def self.walk_imports(dir : String, out_files : Array(String)) : Nil
        Dir.children(dir).sort!.each do |entry|
          next if entry.starts_with?('.') || SKIP_DIRS.includes?(entry)
          full = File.join(dir, entry)
          next if File.symlink?(full)
          if File.directory?(full)
            walk_imports(full, out_files)
          elsif File.file?(full) && import_audio_file?(full)
            out_files << full
          end
        end
      end

      private def self.import_audio_file?(path : String) : Bool
        lower = path.downcase
        IMPORT_SUFFIXES.any? { |suffix| lower.ends_with?(suffix) }
      end
    end
  end
end
