require "json"
require "path"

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

        def initialize(
          @playback_mode : PlaybackMode = PlaybackMode::RandomNoRepeats,
          @random_pitch : Float64 = 1.1,
          @random_volume_offset_db : Float64 = 0.0,
          @streams_weight : Float64 = 1.0,
          @min_group_size : Int32 = 2,
        )
          raise ValidationError.new("min_group_size must be >= 2 (got #{@min_group_size})") if @min_group_size < 2
          raise ValidationError.new("random_pitch must be >= 1.0 (got #{@random_pitch})") if @random_pitch < 1.0
          raise ValidationError.new("streams_weight must be > 0 (got #{@streams_weight})") if @streams_weight <= 0.0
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
      ) : Hash(String, Array(String))
        raise ValidationError.new("min_group_size must be >= 2 (got #{min_group_size})") if min_group_size < 2

        grouped = Hash(String, Array({Int32, String})).new { |hash, key| hash[key] = [] of {Int32, String} }

        audio_paths.each do |path|
          stem = File.basename(path, File.extname(path))
          next if stem.downcase.ends_with?("_loop")
          if match = VARIATION_REGEX.match(stem)
            prefix = match[1]
            index = match[2].to_i32?
            next unless index
            grouped[prefix] << {index, path}
          end
        end

        result = {} of String => Array(String)
        grouped.keys.sort!.each do |prefix|
          items = grouped[prefix]
          next if items.size < min_group_size
          result[prefix] = items.sort_by { |(idx, path)| {idx, path} }.map(&.[1])
        end
        result
      end

      def self.emit(
        stream_paths : Array(String),
        res_root : String,
        options : Options = Options.new,
      ) : String
        raise ValidationError.new("AudioStreamRandomizer requires at least one audio stream") if stream_paths.empty?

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
            io << "stream_" << idx << "/stream = ExtResource(\"" << (idx + 1) << "_stream\")\n"
            io << "stream_" << idx << "/weight = " << options.streams_weight << "\n"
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
      ) : Nil
        content = emit(stream_paths, res_root, options)
        dir = File.dirname(output_path)
        Chime.mkdir_p(dir) unless dir.empty? || dir == "."
        tmp = File.join(dir, ".#{File.basename(output_path)}.#{Process.pid}.#{Fiber.current.object_id}.tmp")
        File.write(tmp, content)
        File.rename(tmp, output_path)
      rescue ex
        File.delete?(tmp) if tmp
        raise ex
      end

      def self.emit_for_directory(
        audio_dir : String,
        res_root : String,
        output_dir : String? = nil,
        options : Options = Options.new,
      ) : Array(String)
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

        written = [] of String
        by_subdir.keys.sort!.each do |rel_dir|
          groups = detect_groups(by_subdir[rel_dir], min_group_size: options.min_group_size)
          target_dir = rel_dir.empty? ? dest_dir : File.join(dest_dir, rel_dir)
          groups.each do |prefix, paths|
            tres_path = File.join(target_dir, "#{prefix}.tres")
            write(tres_path, paths, res_root, options)
            written << tres_path
          end
        end

        written.sort!
        written
      end
    end
  end
end
