require "json"
require "path"
require "yaml"

module Chime
  module Godot
    # Emits Godot 4 `AudioStreamRandomizer` `.tres` resource files for variation sets.
    module RandomizerEmitter
      VARIATION_REGEX = /\A(.+?)[_-](?:var|v)?(\d+)\z/i

      enum PlaybackMode : Int32
        RandomNoRepeats = 0
        Random          = 1
        Sequential      = 2

        def self.parse(str : String) : PlaybackMode
          case str.strip.downcase
          when "random_no_repeats", "random-no-repeats", "0" then RandomNoRepeats
          when "random", "1"                                 then Random
          when "sequential", "seq", "2"                      then Sequential
          else
            raise ValidationError.new("Unsupported playback_mode '#{str}' (expected random_no_repeats, random, or sequential)")
          end
        end

        def label : String
          case self
          in RandomNoRepeats then "random_no_repeats"
          in Random          then "random"
          in Sequential      then "sequential"
          end
        end

        def to_json(json : JSON::Builder) : Nil
          json.string(label)
        end

        def self.new(pull : JSON::PullParser) : self
          parse(pull.read_string)
        end
      end

      struct Options
        property playback_mode : PlaybackMode
        property random_pitch : Float64
        property random_volume_offset_db : Float64
        property streams_weight : Float64
        property min_group_size : Int32
        property group_suffix_regex : String?
        property output_suffix : String

        def initialize(
          @playback_mode : PlaybackMode = PlaybackMode::RandomNoRepeats,
          @random_pitch : Float64 = 1.1,
          @random_volume_offset_db : Float64 = 0.0,
          @streams_weight : Float64 = 1.0,
          @min_group_size : Int32 = 2,
          @group_suffix_regex : String? = nil,
          @output_suffix : String = "",
        )
          raise ValidationError.new("min_group_size must be >= 2 (got #{@min_group_size})") if @min_group_size < 2
          raise ValidationError.new("random_pitch must be >= 1.0 (got #{@random_pitch})") if @random_pitch < 1.0
          raise ValidationError.new("streams_weight must be > 0 (got #{@streams_weight})") if @streams_weight <= 0.0
          if rx = @group_suffix_regex
            begin
              Regex.new(rx)
            rescue ex : ArgumentError
              raise ValidationError.new("Invalid group_suffix_regex '#{rx}': #{ex.message}")
            end
          end
        end
      end

      struct BatchReport
        include JSON::Serializable

        getter total : Int32
        getter written : Int32
        getter unchanged : Int32
        getter paths : Array(String)

        def initialize(@total : Int32, @written : Int32, @unchanged : Int32, @paths : Array(String))
        end
      end

      class ManifestDefaults
        include YAML::Serializable

        getter playback_mode : String?
        @[YAML::Field(converter: Chime::YamlFloatConverter)]
        getter random_pitch : Float64?
        @[YAML::Field(converter: Chime::YamlFloatConverter)]
        getter random_volume_offset_db : Float64?
        @[YAML::Field(converter: Chime::YamlFloatConverter)]
        getter streams_weight : Float64?
        getter min_group_size : Int32?
        getter group_suffix_regex : String?
        getter output_suffix : String?

        def initialize
        end
      end

      class ExplicitEntry
        include YAML::Serializable

        getter output : String
        getter streams : Array(String)?
        getter glob : String?
        getter weights : Array(Float64)?
        getter playback_mode : String?
        @[YAML::Field(converter: Chime::YamlFloatConverter)]
        getter random_pitch : Float64?
        @[YAML::Field(converter: Chime::YamlFloatConverter)]
        getter random_volume_offset_db : Float64?
        @[YAML::Field(converter: Chime::YamlFloatConverter)]
        getter streams_weight : Float64?

        def initialize
          @output = ""
        end
      end

      class ScanEntry
        include YAML::Serializable

        getter dir : String
        getter output_dir : String?
        getter group_suffix_regex : String?
        getter output_suffix : String?
        getter min_group_size : Int32?
        getter playback_mode : String?
        @[YAML::Field(converter: Chime::YamlFloatConverter)]
        getter random_pitch : Float64?
        @[YAML::Field(converter: Chime::YamlFloatConverter)]
        getter random_volume_offset_db : Float64?
        @[YAML::Field(converter: Chime::YamlFloatConverter)]
        getter streams_weight : Float64?

        def initialize
          @dir = ""
        end
      end

      class RandomizerManifest
        include YAML::Serializable

        getter res_root : String?
        getter defaults : ManifestDefaults?
        getter randomizers : Array(ExplicitEntry)?
        getter scans : Array(ScanEntry)?

        def initialize
        end
      end

      def self.res_path(file_path : String, res_root : String) : String
        root_abs = Path.new(File.expand_path(res_root)).normalize
        file_abs = Path.new(File.expand_path(file_path)).normalize
        rel = file_abs.relative_to(root_abs).to_s.tr("\\", "/")

        if rel == "." || rel == ".." || rel.starts_with?("../")
          raise ValidationError.new("Audio path '#{file_path}' is outside Godot res_root '#{res_root}'")
        end

        "res://#{rel}"
      end

      def self.detect_groups(
        audio_paths : Array(String),
        min_group_size : Int32 = 2,
        group_suffix_regex : String? = nil,
      ) : Hash(String, Array(String))
        raise ValidationError.new("min_group_size must be >= 2 (got #{min_group_size})") if min_group_size < 2

        custom_rx = if rx_str = group_suffix_regex
                      begin
                        Regex.new(rx_str)
                      rescue ex : ArgumentError
                        raise ValidationError.new("Invalid group_suffix_regex '#{rx_str}': #{ex.message}")
                      end
                    end

        grouped = Hash(String, Array({String, String})).new { |hash, key| hash[key] = [] of {String, String} }

        audio_paths.each do |path|
          stem = File.basename(path, File.extname(path))
          next if stem.downcase.ends_with?("_loop")

          if rx = custom_rx
            if match = rx.match(stem)
              prefix, token = if match.begin(0) == 0 && match.end(0) == stem.size && match.size > 1
                                {match[1], match[2]? || stem}
                              else
                                {stem[0...match.begin(0)], match[1]? || match[0]}
                              end
              next if prefix.empty?
              grouped[prefix] << {token, path}
            end
          elsif match = VARIATION_REGEX.match(stem)
            prefix = match[1]
            token = match[2]
            next unless token.to_i32?
            grouped[prefix] << {token, path}
          end
        end

        result = {} of String => Array(String)
        grouped.keys.sort!.each do |prefix|
          items = grouped[prefix]
          next if items.size < min_group_size
          all_numeric = items.all? { |(tok, _)| !tok.to_i32?.nil? }
          sorted = if all_numeric
                     items.sort_by { |(tok, path)| {tok.to_i32, path} }
                   else
                     items.sort_by { |(tok, path)| {tok, path} }
                   end
          result[prefix] = sorted.map(&.[1])
        end
        result
      end

      def self.emit(
        stream_paths : Array(String),
        res_root : String,
        options : Options = Options.new,
        weights : Array(Float64)? = nil,
      ) : String
        raise ValidationError.new("AudioStreamRandomizer requires at least one audio stream") if stream_paths.empty?
        if w = weights
          if w.size != stream_paths.size
            raise ValidationError.new("weights count (#{w.size}) must match streams count (#{stream_paths.size})")
          end
          w.each do |val|
            raise ValidationError.new("stream weight must be > 0 (got #{val})") if val <= 0.0
          end
        end

        res_paths = stream_paths.map { |path| res_path(path, res_root) }
        load_steps = res_paths.size + 1

        String.build do |io|
          io << "[gd_resource type=\"AudioStreamRandomizer\" load_steps=" << load_steps << " format=3]\n\n"
          res_paths.each_with_index do |rpath, idx|
            io << "[ext_resource type=\"AudioStream\" path=\"" << rpath << "\" id=\"" << (idx + 1) << "_stream\"]\n"
          end
          io << "\n[resource]\n"
          io << "streams_count = " << res_paths.size << "\n"
          res_paths.each_with_index do |_rpath, idx|
            w_val = weights ? weights[idx] : options.streams_weight
            io << "stream_" << idx << "/stream = ExtResource(\"" << (idx + 1) << "_stream\")\n"
            io << "stream_" << idx << "/weight = " << w_val << "\n"
          end
          io << "playback_mode = " << options.playback_mode.value << "\n"
          io << "random_pitch = " << options.random_pitch << "\n"
          io << "random_volume_offset_db = " << options.random_volume_offset_db << "\n"
        end
      end

      GODOT_AUDIO_EXTS = Set{".ogg", ".oga", ".wav", ".wave", ".mp3"}

      def self.write(
        output_path : String,
        stream_paths : Array(String),
        res_root : String,
        options : Options = Options.new,
        weights : Array(Float64)? = nil,
      ) : Nil
        write_if_changed(output_path, stream_paths, res_root, options, weights: weights)
      end

      def self.write_if_changed(
        output_path : String,
        stream_paths : Array(String),
        res_root : String,
        options : Options = Options.new,
        weights : Array(Float64)? = nil,
      ) : Bool
        content = emit(stream_paths, res_root, options, weights: weights)
        if File.file?(output_path) && File.read(output_path) == content
          return false
        end
        Chime.write_atomic_text(output_path, content)
        true
      end

      def self.emit_for_directory(
        audio_dir : String,
        res_root : String,
        output_dir : String? = nil,
        options : Options = Options.new,
      ) : Array(String)
        written, _unchanged, all_paths = emit_for_directory_with_stats(audio_dir, res_root, output_dir: output_dir, options: options)
        _ = written
        all_paths
      end

      def self.emit_for_directory_with_stats(
        audio_dir : String,
        res_root : String,
        output_dir : String? = nil,
        options : Options = Options.new,
      ) : {Int32, Int32, Array(String)}
        unless Dir.exists?(audio_dir)
          raise ValidationError.new("Audio directory does not exist: #{audio_dir}")
        end

        audio_root = File.expand_path(audio_dir)
        dest_dir = output_dir || audio_dir
        files = Inspector.collect_files([audio_dir]).select do |path|
          GODOT_AUDIO_EXTS.includes?(File.extname(path).downcase)
        end

        by_subdir = Hash(String, Array(String)).new { |hash, key| hash[key] = [] of String }
        files.each do |file_path|
          rel = Path[File.expand_path(file_path)].relative_to(Path[audio_root]).to_s.tr("\\", "/")
          rel_dir = File.dirname(rel)
          by_subdir[rel_dir == "." ? "" : rel_dir] << file_path
        end

        paths = [] of String
        written_count = 0
        unchanged_count = 0

        by_subdir.keys.sort!.each do |rel_dir|
          groups = detect_groups(
            by_subdir[rel_dir],
            min_group_size: options.min_group_size,
            group_suffix_regex: options.group_suffix_regex
          )
          target_dir = rel_dir.empty? ? dest_dir : File.join(dest_dir, rel_dir)
          groups.each do |prefix, stream_list|
            tres_path = File.join(target_dir, "#{prefix}#{options.output_suffix}.tres")
            if write_if_changed(tres_path, stream_list, res_root, options)
              written_count += 1
            else
              unchanged_count += 1
            end
            paths << tres_path
          end
        end

        paths.sort!
        {written_count, unchanged_count, paths}
      end

      def self.emit_from_manifest(
        manifest_path : String,
        res_root_override : String? = nil,
      ) : BatchReport
        raise Error.new("Randomizer manifest '#{manifest_path}' not found") unless File.file?(manifest_path)
        raw = File.read(manifest_path)
        manifest = begin
          RandomizerManifest.from_yaml(raw)
        rescue ex : YAML::ParseException
          raise ValidationError.new("Invalid randomizer manifest '#{manifest_path}': #{ex.message}")
        end

        base_dir = File.dirname(File.expand_path(manifest_path))
        eff_res_root = if ov = res_root_override
                         File.expand_path(ov)
                       elsif rr = manifest.res_root
                         File.expand_path(rr, base_dir)
                       else
                         raise ValidationError.new("Randomizer manifest '#{manifest_path}' must specify res_root (or pass --res-root)")
                       end

        defs = manifest.defaults
        all_paths = [] of String
        written_count = 0
        unchanged_count = 0

        if entries = manifest.randomizers
          entries.each_with_index do |entry, idx|
            raise ValidationError.new("randomizers[#{idx}].output must not be empty") if entry.output.strip.empty?
            out_tres = File.expand_path(entry.output, base_dir)
            stream_paths = resolve_explicit_streams(entry, idx, base_dir)
            opts = build_manifest_options(
              defs,
              mode_str: entry.playback_mode,
              pitch: entry.random_pitch,
              vol: entry.random_volume_offset_db,
              weight: entry.streams_weight
            )
            if write_if_changed(out_tres, stream_paths, eff_res_root, opts, weights: entry.weights)
              written_count += 1
            else
              unchanged_count += 1
            end
            all_paths << out_tres
          end
        end

        if scans = manifest.scans
          scans.each_with_index do |scan, idx|
            raise ValidationError.new("scans[#{idx}].dir must not be empty") if scan.dir.strip.empty?
            scan_dir = File.expand_path(scan.dir, base_dir)
            out_dir = (sod = scan.output_dir) ? File.expand_path(sod, base_dir) : nil
            opts = build_manifest_options(
              defs,
              mode_str: scan.playback_mode,
              pitch: scan.random_pitch,
              vol: scan.random_volume_offset_db,
              weight: scan.streams_weight,
              min_group: scan.min_group_size,
              rx: scan.group_suffix_regex,
              suffix: scan.output_suffix
            )
            w, u, ps = emit_for_directory_with_stats(scan_dir, eff_res_root, output_dir: out_dir, options: opts)
            written_count += w
            unchanged_count += u
            all_paths.concat(ps)
          end
        end

        all_paths.sort!
        BatchReport.new(
          total: all_paths.size,
          written: written_count,
          unchanged: unchanged_count,
          paths: all_paths
        )
      end

      private def self.resolve_explicit_streams(entry : ExplicitEntry, idx : Int32, base_dir : String) : Array(String)
        if explicit = entry.streams
          raise ValidationError.new("randomizers[#{idx}].streams must not be empty") if explicit.empty?
          return explicit.map { |path| File.expand_path(path, base_dir) }
        end

        if pat = entry.glob
          full_pat = Path[pat].absolute? ? pat : File.join(base_dir, pat)
          matched = Dir.glob(full_pat.tr("\\", "/")).select do |path|
            File.file?(path) && GODOT_AUDIO_EXTS.includes?(File.extname(path).downcase)
          end.sort!
          if matched.empty?
            raise ValidationError.new("randomizers[#{idx}].glob '#{pat}' matched no audio files")
          end
          return matched
        end

        raise ValidationError.new("randomizers[#{idx}] must define either 'streams' or 'glob'")
      end

      private def self.build_manifest_options(
        defs : ManifestDefaults?,
        mode_str : String? = nil,
        pitch : Float64? = nil,
        vol : Float64? = nil,
        weight : Float64? = nil,
        min_group : Int32? = nil,
        rx : String? = nil,
        suffix : String? = nil,
      ) : Options
        m_str = mode_str || defs.try(&.playback_mode)
        mode = m_str ? PlaybackMode.parse(m_str) : PlaybackMode::RandomNoRepeats
        Options.new(
          playback_mode: mode,
          random_pitch: pitch || defs.try(&.random_pitch) || 1.1,
          random_volume_offset_db: vol || defs.try(&.random_volume_offset_db) || 0.0,
          streams_weight: weight || defs.try(&.streams_weight) || 1.0,
          min_group_size: min_group || defs.try(&.min_group_size) || 2,
          group_suffix_regex: rx || defs.try(&.group_suffix_regex),
          output_suffix: suffix || defs.try(&.output_suffix) || ""
        )
      end
    end
  end
end
