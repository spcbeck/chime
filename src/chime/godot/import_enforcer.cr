require "json"

module Chime
  module Godot
    # Enforces or checks Godot 4 `*.ogg.import` and `*.wav.import` `[params]` sidecars.
    module ImportEnforcer
      SKIP_DIRS       = Set{".git", ".godot", ".geode-cache", ".cache", "builds", "node_modules", ".shards"}
      IMPORT_SUFFIXES = {".ogg.import", ".oga.import", ".wav.import", ".wave.import", ".mp3.import"}
      AUDIO_SUFFIXES  = {".ogg", ".oga", ".wav", ".wave", ".mp3"}

      struct Options
        property? dry_run : Bool
        property? check : Bool
        property? create_missing : Bool
        property res_root : String?
        property large_wav_ram_threshold : Int64
        property large_wav_compress_mode : Int32
        property small_wav_compress_mode : Int32
        property? enforce_non_loop_off : Bool
        property? disable_godot_dsp : Bool
        property? sync_wav_loop_markers : Bool
        property? sync_beat_metadata : Bool
        property loop_globs : Array(String)?
        property non_loop_globs : Array(String)?
        property base_dir : String?
        property jobs : Int32

        def initialize(
          @dry_run : Bool = false,
          @check : Bool = false,
          @create_missing : Bool = false,
          @res_root : String? = nil,
          @large_wav_ram_threshold : Int64 = ImportAuditor::LARGE_WAV_RAM_THRESHOLD,
          @large_wav_compress_mode : Int32 = 2,
          @small_wav_compress_mode : Int32 = 0,
          @enforce_non_loop_off : Bool = true,
          @disable_godot_dsp : Bool = true,
          @sync_wav_loop_markers : Bool = true,
          @sync_beat_metadata : Bool = true,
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
        getter created_files : Int32
        getter compliant_files : Int32
        getter missing_asset_files : Int32
        getter error_files : Int32
        getter modified_paths : Array(String)
        getter created_paths : Array(String)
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
          @created_files : Int32 = 0,
          @created_paths : Array(String) = [] of String,
        )
        end
      end

      private record FileOutcome,
        path : String,
        changed : Bool,
        missing_asset : Bool,
        created : Bool = false,
        error_message : String? = nil

      def self.run(paths : Array(String), options : Options = Options.new) : Report
        started = Time.instant
        import_files = collect_import_files(paths, include_audio_sidecars: options.create_missing?)
        missing_audio_files = options.create_missing? ? collect_missing_audio_files(paths) : [] of String
        dry_or_check = options.dry_run? || options.check?

        if rr = options.res_root
          unless Dir.exists?(rr)
            raise ValidationError.new("res_root directory does not exist: #{rr}")
          end
        end

        work_items = [] of {String, Bool}
        import_files.each { |imp| work_items << {imp, false} }
        missing_audio_files.each { |audio| work_items << {audio, true} }

        outcomes = Parallel.map(work_items, jobs: options.jobs) do |(item_path, is_create)|
          if is_create
            create_import_file(item_path, options, paths, dry_or_check)
          else
            process_import_file(item_path, options, dry_or_check)
          end
        end

        modified = 0
        created = 0
        compliant = 0
        missing = 0
        errors = 0
        modified_paths = [] of String
        created_paths = [] of String
        missing_paths = [] of String
        error_paths = [] of String

        outcomes.each do |res|
          if res.error_message
            errors += 1
            error_paths << res.path
          elsif res.missing_asset
            missing += 1
            missing_paths << res.path
          elsif res.created
            created += 1
            created_paths << res.path
          elsif res.changed
            modified += 1
            modified_paths << res.path
          else
            compliant += 1
          end
        end

        modified_paths.sort!
        created_paths.sort!
        missing_paths.sort!
        error_paths.sort!
        passed = missing == 0 && errors == 0 && (!options.check? || (modified == 0 && created == 0))
        elapsed = (Time.instant - started).total_milliseconds.round(2)

        Report.new(
          total_files: work_items.size,
          modified_files: modified,
          compliant_files: compliant,
          missing_asset_files: missing,
          modified_paths: modified_paths,
          missing_asset_paths: missing_paths,
          duration_ms: elapsed,
          passed: passed,
          error_files: errors,
          error_paths: error_paths,
          created_files: created,
          created_paths: created_paths
        )
      end

      private def self.create_import_file(
        audio_path : String,
        options : Options,
        input_paths : Array(String),
        dry_or_check : Bool,
      ) : FileOutcome
        imp_path = "#{audio_path}.import"
        info = Chime.inspect_file(audio_path)
        root_dir = resolve_project_root(audio_path, options, input_paths)
        eff_opts = options
        eff_opts.base_dir = root_dir if eff_opts.base_dir.nil?
        targets = compute_targets(audio_path, info, eff_opts)
        source_res_path = compute_source_res_path(audio_path, root_dir)
        content = render_new_import(info.format, source_res_path, targets)

        unless dry_or_check
          Chime.write_atomic_text(imp_path, content)
        end

        FileOutcome.new(imp_path, changed: false, missing_asset: false, created: true)
      rescue ex : Chime::Error
        FileOutcome.new(imp_path || "#{audio_path}.import", changed: false, missing_asset: false, error_message: ex.message || "Failed to inspect backing audio")
      end

      private def self.resolve_project_root(
        audio_path : String,
        options : Options,
        input_paths : Array(String),
      ) : String?
        abs_audio = File.expand_path(audio_path)
        if rr = options.res_root
          abs_rr = File.expand_path(rr)
          rel = Path[abs_audio].relative_to(Path[abs_rr]).to_s.tr("\\", "/")
          if rel == ".." || rel.starts_with?("../") || Path[rel].absolute?
            raise ValidationError.new("Audio file '#{audio_path}' is outside --res-root '#{rr}'")
          end
          return abs_rr
        end

        dir = File.dirname(abs_audio)
        loop do
          return dir if File.file?(File.join(dir, "project.godot"))
          parent = File.dirname(dir)
          break if parent == dir
          dir = parent
        end

        if bd = options.base_dir
          abs_bd = File.expand_path(bd)
          rel = Path[abs_audio].relative_to(Path[abs_bd]).to_s.tr("\\", "/")
          return abs_bd unless rel == ".." || rel.starts_with?("../") || Path[rel].absolute?
        end

        input_paths.each do |candidate|
          next unless Dir.exists?(candidate)
          abs_cand = File.expand_path(candidate)
          rel = Path[abs_audio].relative_to(Path[abs_cand]).to_s.tr("\\", "/")
          return abs_cand unless rel == ".." || rel.starts_with?("../") || Path[rel].absolute?
        end

        nil
      end

      private def self.compute_source_res_path(audio_path : String, root_dir : String?) : String
        abs_audio = File.expand_path(audio_path)
        rel = if rd = root_dir
                Path[abs_audio].relative_to(Path[rd]).to_s.tr("\\", "/")
              else
                File.basename(abs_audio)
              end
        "res://#{rel.lstrip('/')}"
      end

      private def self.render_new_import(
        format : Format,
        source_res_path : String,
        targets : Hash(String, String),
      ) : String
        importer, type_name, defaults, key_order = case format
                                                   in Format::OGG
                                                     {
                                                       "oggvorbisstr",
                                                       "AudioStreamOggVorbis",
                                                       {
                                                         "loop"        => "false",
                                                         "loop_offset" => "0",
                                                         "bpm"         => "0",
                                                         "beat_count"  => "0",
                                                         "bar_beats"   => "4",
                                                       },
                                                       ["loop", "loop_offset", "bpm", "beat_count", "bar_beats"],
                                                     }
                                                   in Format::MP3
                                                     {
                                                       "mp3",
                                                       "AudioStreamMP3",
                                                       {
                                                         "loop"        => "false",
                                                         "loop_offset" => "0",
                                                         "bpm"         => "0",
                                                         "beat_count"  => "0",
                                                         "bar_beats"   => "4",
                                                       },
                                                       ["loop", "loop_offset", "bpm", "beat_count", "bar_beats"],
                                                     }
                                                   in Format::WAV
                                                     {
                                                       "wav",
                                                       "AudioStreamWAV",
                                                       {
                                                         "force/8_bit"       => "false",
                                                         "force/mono"        => "false",
                                                         "force/max_rate"    => "false",
                                                         "force/max_rate_hz" => "44100",
                                                         "edit/trim"         => "false",
                                                         "edit/normalize"    => "false",
                                                         "edit/loop_mode"    => "0",
                                                         "edit/loop_begin"   => "0",
                                                         "edit/loop_end"     => "-1",
                                                         "compress/mode"     => "0",
                                                       },
                                                       [
                                                         "force/8_bit",
                                                         "force/mono",
                                                         "force/max_rate",
                                                         "force/max_rate_hz",
                                                         "edit/trim",
                                                         "edit/normalize",
                                                         "edit/loop_mode",
                                                         "edit/loop_begin",
                                                         "edit/loop_end",
                                                         "compress/mode",
                                                       ],
                                                     }
                                                   in Format::FLAC, Format::AIFF, Format::OPUS, Format::QOA
                                                     raise ValidationError.new("Cannot generate Godot 4 .import sidecar for #{format.label.upcase} asset '#{source_res_path}'")
                                                   end

        merged = defaults.merge(targets)
        String.build do |io|
          io << "[remap]\n\n"
          io << "importer=\"" << importer << "\"\n"
          io << "type=\"" << type_name << "\"\n\n"
          io << "[deps]\n\n"
          io << "source_file=\"" << source_res_path << "\"\n\n"
          io << "[params]\n\n"
          key_order.each do |key|
            if val = merged[key]?
              io << key << '=' << val << '\n'
            end
          end
          extra_keys = merged.keys.reject { |k| key_order.includes?(k) }.sort!
          extra_keys.each do |key|
            io << key << '=' << merged[key] << '\n'
          end
        end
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
              targets["loop_offset"] = format_number(offset_sec)
            end
          elsif options.enforce_non_loop_off?
            targets["loop"] = "false"
          end

          if options.sync_beat_metadata?
            if bpm = info.bpm
              targets["bpm"] = format_number(bpm)
              if bc = info.beat_count
                targets["beat_count"] = bc.to_s
              elsif info.duration_sec > 0.0
                loop_dur = if (lr = info.loop_region) && info.sample_rate > 0
                             lr.length_frames.to_f64 / info.sample_rate.to_f64
                           else
                             info.duration_sec
                           end
                computed_bc = (loop_dur * bpm / 60.0).round.to_i32
                targets["beat_count"] = computed_bc.to_s if computed_bc > 0
              end
            end
            if bb = info.bar_beats
              targets["bar_beats"] = bb.to_s
            end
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

      private def self.format_number(value : Float64) : String
        rounded = value.round
        if (value - rounded).abs < 1e-6
          rounded.to_i64.to_s
        else
          value.round(6).to_s
        end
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

      private def self.collect_import_files(paths : Array(String), include_audio_sidecars : Bool = false) : Array(String)
        files = [] of String
        paths.each do |path|
          if File.file?(path)
            if import_audio_file?(path)
              files << path
            elsif include_audio_sidecars && supported_audio_file?(path)
              sidecar = "#{path}.import"
              files << sidecar if File.file?(sidecar)
            end
          elsif Dir.exists?(path)
            walk_imports(path, files)
          else
            raise ValidationError.new("Path does not exist: #{path}")
          end
        end
        files.uniq!.sort!
        files
      end

      private def self.collect_missing_audio_files(paths : Array(String)) : Array(String)
        files = [] of String
        paths.each do |path|
          if File.file?(path)
            if supported_audio_file?(path) && !File.file?("#{path}.import")
              files << path
            end
          elsif Dir.exists?(path)
            walk_missing_audio(path, files)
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

      private def self.walk_missing_audio(dir : String, out_files : Array(String)) : Nil
        Dir.children(dir).sort!.each do |entry|
          next if entry.starts_with?('.') || SKIP_DIRS.includes?(entry)
          full = File.join(dir, entry)
          next if File.symlink?(full)
          if File.directory?(full)
            walk_missing_audio(full, out_files)
          elsif File.file?(full) && supported_audio_file?(full) && !File.file?("#{full}.import")
            out_files << full
          end
        end
      end

      private def self.import_audio_file?(path : String) : Bool
        lower = path.downcase
        IMPORT_SUFFIXES.any? { |suffix| lower.ends_with?(suffix) }
      end

      private def self.supported_audio_file?(path : String) : Bool
        AUDIO_SUFFIXES.includes?(File.extname(path).downcase)
      end
    end
  end
end
