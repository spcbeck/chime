require "json"
require "path"
require "yaml"
require "./randomizer_emitter"

module Chime
  module Godot
    # Emits Godot 4 `AudioStreamInteractive` `.tres` resource files from YAML/JSON clip and transition manifests.
    module InteractiveEmitter
      enum AutoAdvance : Int32
        Disabled     = 0
        Enabled      = 1
        ReturnToHold = 2

        def self.parse(str : String) : AutoAdvance
          case str.strip.downcase
          when "disabled", "none", "0"         then Disabled
          when "enabled", "auto", "1"          then Enabled
          when "return_to_hold", "return", "2" then ReturnToHold
          else
            raise ValidationError.new("Unsupported auto_advance '#{str}' (expected disabled, enabled, or return_to_hold)")
          end
        end
      end

      enum FromTime : Int32
        Immediate = 0
        NextBeat  = 1
        NextBar   = 2
        End       = 3

        def self.parse(str : String) : FromTime
          case str.strip.downcase
          when "immediate", "0" then Immediate
          when "next_beat", "1" then NextBeat
          when "next_bar", "2"  then NextBar
          when "end", "3"       then End
          else
            raise ValidationError.new("Unsupported from_time '#{str}' (expected immediate, next_beat, next_bar, or end)")
          end
        end
      end

      enum ToTime : Int32
        SamePosition = 0
        Start        = 1

        def self.parse(str : String) : ToTime
          case str.strip.downcase
          when "same_position", "same", "0" then SamePosition
          when "start", "beginning", "1"    then Start
          else
            raise ValidationError.new("Unsupported to_time '#{str}' (expected same_position or start)")
          end
        end
      end

      enum FadeMode : Int32
        Disabled  = 0
        FadeIn    = 1
        FadeOut   = 2
        Cross     = 3
        Automatic = 4

        def self.parse(str : String) : FadeMode
          case str.strip.downcase
          when "disabled", "none", "0" then Disabled
          when "fade_in", "1"          then FadeIn
          when "fade_out", "2"         then FadeOut
          when "cross", "crossfade", "3"
            Cross
          when "automatic", "auto", "4" then Automatic
          else
            raise ValidationError.new("Unsupported fade_mode '#{str}' (expected disabled, fade_in, fade_out, cross, or automatic)")
          end
        end
      end

      class ClipEntry
        include YAML::Serializable

        getter name : String
        getter stream : String
        getter auto_advance : String?
        getter next_clip : YAML::Any?

        def initialize
          @name = ""
          @stream = ""
        end
      end

      class TransitionEntry
        include YAML::Serializable

        getter from : YAML::Any
        getter to : YAML::Any
        getter from_time : String?
        getter to_time : String?
        getter fade_mode : String?
        @[YAML::Field(converter: Chime::YamlFloatConverter)]
        getter fade_beats : Float64?
        getter filler_clip : YAML::Any?
        getter? hold_previous : Bool?

        def initialize
          @from = YAML::Any.new(-1_i64)
          @to = YAML::Any.new(-1_i64)
        end
      end

      class StreamSpec
        include YAML::Serializable

        getter output : String?
        getter initial_clip : YAML::Any?
        getter clips : Array(ClipEntry)
        getter transitions : Array(TransitionEntry)?

        def initialize
          @clips = [] of ClipEntry
        end
      end

      class InteractiveManifest
        include YAML::Serializable

        getter res_root : String?
        getter output : String?
        getter initial_clip : YAML::Any?
        getter clips : Array(ClipEntry)?
        getter transitions : Array(TransitionEntry)?
        getter streams : Array(StreamSpec)?

        def initialize
        end
      end

      def self.emit(
        spec : StreamSpec,
        res_root : String,
        base_dir : String,
      ) : String
        raise ValidationError.new("AudioStreamInteractive requires at least one clip") if spec.clips.empty?

        name_to_idx = {} of String => Int32
        res_paths = [] of String

        spec.clips.each_with_index do |clip, idx|
          cname = clip.name.strip
          raise ValidationError.new("Clip #{idx} is missing non-empty name") if cname.empty?
          raise ValidationError.new("Duplicate interactive clip name '#{cname}'") if name_to_idx.has_key?(cname)
          name_to_idx[cname] = idx
          res_paths << resolve_stream_res_path(clip.stream, res_root, base_dir)
        end

        initial_idx = if ic = spec.initial_clip
                        resolve_clip_ref(ic, name_to_idx, spec.clips.size, allow_any: false, field: "initial_clip")
                      else
                        0
                      end

        load_steps = res_paths.size + 1

        String.build do |io|
          io << "[gd_resource type=\"AudioStreamInteractive\" load_steps=" << load_steps << " format=3]\n\n"
          res_paths.each_with_index do |rpath, idx|
            io << "[ext_resource type=\"AudioStream\" path=\"" << rpath << "\" id=\"" << (idx + 1) << "_clip\"]\n"
          end
          io << "\n[resource]\n"
          io << "clip_count = " << spec.clips.size << "\n"
          io << "initial_clip = " << initial_idx << "\n"

          spec.clips.each_with_index do |clip, idx|
            auto_adv = (raw_aa = clip.auto_advance) ? AutoAdvance.parse(raw_aa) : AutoAdvance::Disabled
            io << "clip_" << idx << "/name = &\"" << escape_godot_string(clip.name.strip) << "\"\n"
            io << "clip_" << idx << "/stream = ExtResource(\"" << (idx + 1) << "_clip\")\n"
            io << "clip_" << idx << "/auto_advance = " << auto_adv.value << "\n"
            if nc = clip.next_clip
              nc_idx = resolve_clip_ref(nc, name_to_idx, spec.clips.size, allow_any: false, field: "clip_#{idx}.next_clip")
              io << "clip_" << idx << "/next_clip = " << nc_idx << "\n"
            end
          end

          transitions = spec.transitions || [] of TransitionEntry
          unless transitions.empty?
            io << "_transitions = {\n"
            transitions.each_with_index do |trans, t_idx|
              from_idx = resolve_clip_ref(trans.from, name_to_idx, spec.clips.size, allow_any: true, field: "transitions[#{t_idx}].from")
              to_idx = resolve_clip_ref(trans.to, name_to_idx, spec.clips.size, allow_any: true, field: "transitions[#{t_idx}].to")
              from_time = (raw_ft = trans.from_time) ? FromTime.parse(raw_ft) : FromTime::Immediate
              to_time = (raw_tt = trans.to_time) ? ToTime.parse(raw_tt) : ToTime::Start
              fade_mode = (raw_fm = trans.fade_mode) ? FadeMode.parse(raw_fm) : FadeMode::Automatic
              fade_beats = trans.fade_beats || 1.0
              if fade_beats < 0.0 || !fade_beats.finite?
                raise ValidationError.new("transitions[#{t_idx}].fade_beats must be >= 0 (got #{fade_beats})")
              end

              io << "Vector2i(" << from_idx << ", " << to_idx << "): {\n"
              io << "\"fade_beats\": " << fade_beats << ",\n"
              io << "\"fade_mode\": " << fade_mode.value << ",\n"
              if fc = trans.filler_clip
                fc_idx = resolve_clip_ref(fc, name_to_idx, spec.clips.size, allow_any: false, field: "transitions[#{t_idx}].filler_clip")
                io << "\"filler_clip\": " << fc_idx << ",\n"
              end
              io << "\"from_time\": " << from_time.value << ",\n"
              if trans.hold_previous? == true
                io << "\"hold_previous\": true,\n"
              end
              io << "\"to_time\": " << to_time.value
              if !trans.filler_clip.nil?
                io << ",\n\"use_filler_clip\": true"
              end
              io << "\n}"
              io << "," if t_idx < transitions.size - 1
              io << "\n"
            end
            io << "}\n"
          end
        end
      end

      def self.write_if_changed(
        output_path : String,
        spec : StreamSpec,
        res_root : String,
        base_dir : String,
      ) : Bool
        content = emit(spec, res_root, base_dir)
        if File.file?(output_path) && File.read(output_path) == content
          return false
        end
        Chime.write_atomic_text(output_path, content)
        true
      end

      def self.load_manifest(manifest_path : String) : InteractiveManifest
        raise FormatError.new("Interactive manifest not found: #{manifest_path}") unless File.file?(manifest_path)
        begin
          InteractiveManifest.from_yaml(File.read(manifest_path))
        rescue ex : YAML::ParseException
          raise ValidationError.new("Failed to parse AudioStreamInteractive manifest '#{manifest_path}': #{ex.message}")
        end
      end

      def self.emit_from_manifest(
        manifest_path : String,
        res_root_override : String? = nil,
        output_override : String? = nil,
      ) : RandomizerEmitter::BatchReport
        manifest = load_manifest(manifest_path)
        manifest_dir = File.dirname(File.expand_path(manifest_path))
        root_raw = res_root_override || manifest.res_root
        raise ValidationError.new("AudioStreamInteractive manifest requires res_root or --res-root") unless root_raw
        root = Path[root_raw].absolute? ? root_raw : File.expand_path(root_raw, manifest_dir)

        entries = resolve_manifest_entries(manifest, manifest_path, manifest_dir, output_override)
        written = 0
        unchanged = 0
        paths = [] of String

        entries.each do |out_path, spec|
          if write_if_changed(out_path, spec, root, manifest_dir)
            written += 1
          else
            unchanged += 1
          end
          paths << File.expand_path(out_path)
        end

        RandomizerEmitter::BatchReport.new(total: entries.size, written: written, unchanged: unchanged, paths: paths)
      end

      def self.resolve_referenced_streams(manifest_path : String, res_root : String) : Array(String)
        manifest = load_manifest(manifest_path)
        manifest_dir = File.dirname(File.expand_path(manifest_path))
        specs = manifest.streams || begin
          if clips = manifest.clips
            [single_spec_from_manifest(manifest, clips)]
          else
            [] of StreamSpec
          end
        end

        paths = [] of String
        specs.each do |spec|
          spec.clips.each do |clip|
            raw = clip.stream.strip
            next if raw.empty?
            resolved = if raw.starts_with?("res://")
                         File.expand_path(raw["res://".size..], res_root)
                       else
                         File.expand_path(raw, manifest_dir)
                       end
            paths << resolved
          end
        end
        paths.uniq!
        paths
      end

      def self.inspect_manifest(manifest_path : String) : {Int32, Int32}
        manifest = load_manifest(manifest_path)
        if specs = manifest.streams
          clips = specs.sum(&.clips.size)
          transitions = specs.sum { |entry| entry.transitions.try(&.size) || 0 }
          return {clips, transitions}
        end
        clips_count = manifest.clips.try(&.size) || 0
        transitions_count = manifest.transitions.try(&.size) || 0
        {clips_count, transitions_count}
      end

      private def self.resolve_manifest_entries(
        manifest : InteractiveManifest,
        manifest_path : String,
        manifest_dir : String,
        output_override : String?,
      ) : Array({String, StreamSpec})
        if batch = manifest.streams
          raise ValidationError.new("Interactive manifest 'streams' list is empty") if batch.empty?
          if output_override && batch.size > 1
            raise ValidationError.new("--output cannot override multiple entries in 'streams' manifest")
          end
          return batch.map do |spec|
            out_raw = output_override || spec.output
            raise ValidationError.new("Each stream entry in interactive manifest requires 'output'") unless out_raw
            out_path = File.expand_path(out_raw, manifest_dir)
            {out_path, spec}
          end
        end

        clips = manifest.clips || raise ValidationError.new("Interactive manifest requires 'clips' or 'streams'")
        spec = single_spec_from_manifest(manifest, clips)
        out_raw = output_override || spec.output || File.join(manifest_dir, "#{File.basename(manifest_path, File.extname(manifest_path))}.tres")
        out_path = File.expand_path(out_raw, manifest_dir)
        [{out_path, spec}]
      end

      private def self.single_spec_from_manifest(manifest : InteractiveManifest, clips : Array(ClipEntry)) : StreamSpec
        StreamSpec.from_yaml({
          "output"       => manifest.output,
          "initial_clip" => manifest.initial_clip,
          "clips"        => clips,
          "transitions"  => manifest.transitions,
        }.to_yaml)
      end

      private def self.resolve_stream_res_path(raw_stream : String, res_root : String, base_dir : String) : String
        trimmed = raw_stream.strip
        raise ValidationError.new("Interactive clip stream path cannot be empty") if trimmed.empty?
        if trimmed.starts_with?("res://")
          return trimmed
        end
        abs_stream = File.expand_path(trimmed, base_dir)
        RandomizerEmitter.res_path(abs_stream, res_root)
      end

      private def self.resolve_clip_ref(
        raw_ref : YAML::Any,
        name_to_idx : Hash(String, Int32),
        clip_count : Int32,
        allow_any : Bool,
        field : String,
      ) : Int32
        case val = raw_ref.raw
        when Int64
          idx = val.to_i32
          if allow_any && idx == -1
            return -1
          end
          if idx < 0 || idx >= clip_count
            raise ValidationError.new("#{field}: clip index #{idx} out of bounds (0..#{clip_count - 1})")
          end
          idx
        when String
          key = val.strip
          if allow_any && key.downcase.in?("any", "*", "-1")
            return -1
          end
          if idx = name_to_idx[key]?
            return idx
          end
          if parsed = key.to_i32?
            return -1 if allow_any && parsed == -1
            if parsed >= 0 && parsed < clip_count
              return parsed
            end
          end
          raise ValidationError.new("#{field}: unknown clip reference '#{val}'")
        else
          raise ValidationError.new("#{field}: expected clip name string or integer index")
        end
      end

      private def self.escape_godot_string(str : String) : String
        str.gsub("\\", "\\\\").gsub("\"", "\\\"")
      end
    end
  end
end
