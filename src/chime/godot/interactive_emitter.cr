require "json"
require "path"
require "yaml"
require "./import_auditor"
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
        SamePosition     = 0
        Start            = 1
        PreviousPosition = 2

        def self.parse(str : String) : ToTime
          case str.strip.downcase
          when "same_position", "same", "0"                 then SamePosition
          when "start", "beginning", "1"                    then Start
          when "previous_position", "previous", "prev", "2" then PreviousPosition
          else
            raise ValidationError.new("Unsupported to_time '#{str}' (expected same_position, start, or previous_position)")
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
        @[YAML::Field(converter: Chime::YamlFloatConverter)]
        getter bpm : Float64?
        getter beat_count : Int32?
        getter bar_beats : Int32?
        getter? loop : Bool?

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
        @[YAML::Field(converter: Chime::YamlFloatConverter)]
        getter bpm : Float64?
        getter bar_beats : Int32?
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
        @[YAML::Field(converter: Chime::YamlFloatConverter)]
        getter bpm : Float64?
        getter bar_beats : Int32?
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
        validate_musical_fields(spec.bpm, nil, spec.bar_beats, "interactive stream")

        name_to_idx = {} of String => Int32
        unique_res_paths = [] of String
        rpath_to_id = {} of String => String
        clip_res_ids = [] of String

        spec.clips.each_with_index do |clip, idx|
          cname = clip.name.strip
          raise ValidationError.new("Clip #{idx} is missing non-empty name") if cname.empty?
          raise ValidationError.new("Duplicate interactive clip name '#{cname}'") if name_to_idx.has_key?(cname)
          validate_musical_fields(clip.bpm, clip.beat_count, clip.bar_beats, "clip '#{cname}'")
          name_to_idx[cname] = idx

          rpath = resolve_stream_res_path(clip.stream, res_root, base_dir)
          res_id = rpath_to_id[rpath]?
          unless res_id
            res_id = "#{unique_res_paths.size + 1}_clip"
            rpath_to_id[rpath] = res_id
            unique_res_paths << rpath
          end
          clip_res_ids << res_id
        end

        initial_idx = if ic = spec.initial_clip
                        resolve_clip_ref(ic, name_to_idx, spec.clips.size, allow_any: false, field: "initial_clip")
                      else
                        0
                      end

        load_steps = unique_res_paths.size + 1

        String.build do |io|
          io << "[gd_resource type=\"AudioStreamInteractive\" load_steps=" << load_steps << " format=3]\n\n"
          unique_res_paths.each_with_index do |rpath, idx|
            io << "[ext_resource type=\"AudioStream\" path=\"" << rpath << "\" id=\"" << (idx + 1) << "_clip\"]\n"
          end
          io << "\n[resource]\n"
          io << "clip_count = " << spec.clips.size << "\n"
          io << "initial_clip = " << initial_idx << "\n"

          spec.clips.each_with_index do |clip, idx|
            cname = clip.name.strip
            auto_adv = (raw_aa = clip.auto_advance) ? AutoAdvance.parse(raw_aa) : AutoAdvance::Disabled
            if auto_adv.enabled? && clip.next_clip.nil?
              raise ValidationError.new("Clip '#{cname}' uses auto_advance=enabled and requires 'next_clip'")
            end
            io << "clip_" << idx << "/name = &\"" << escape_godot_string(cname) << "\"\n"
            io << "clip_" << idx << "/stream = ExtResource(\"" << clip_res_ids[idx] << "\")\n"
            io << "clip_" << idx << "/auto_advance = " << auto_adv.value << "\n"
            if nc = clip.next_clip
              nc_idx = resolve_clip_ref(nc, name_to_idx, spec.clips.size, allow_any: false, field: "clip_#{idx}.next_clip")
              io << "clip_" << idx << "/next_clip = " << nc_idx << "\n"
            end
          end

          transitions = spec.transitions || [] of TransitionEntry
          unless transitions.empty?
            seen_pairs = Set({Int32, Int32}).new
            io << "_transitions = {\n"
            transitions.each_with_index do |trans, t_idx|
              from_idx = resolve_clip_ref(trans.from, name_to_idx, spec.clips.size, allow_any: true, field: "transitions[#{t_idx}].from")
              to_idx = resolve_clip_ref(trans.to, name_to_idx, spec.clips.size, allow_any: true, field: "transitions[#{t_idx}].to")
              unless seen_pairs.add?({from_idx, to_idx})
                raise ValidationError.new("Duplicate transition for pair (#{from_idx}, #{to_idx})")
              end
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
        root = resolve_manifest_res_root(manifest, manifest_dir, res_root_override)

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

      private record ClipDiskMeta,
        name : String,
        disk_path : String,
        exists : Bool,
        is_tres : Bool,
        has_import : Bool,
        import_bpm : Float64?,
        import_beat_count : Int32?,
        import_bar_beats : Int32?,
        import_loop : Bool?,
        audio_bpm : Float64?,
        audio_bar_beats : Int32?,
        audio_loop : Bool

      def self.audit_manifest(
        manifest_path : String,
        res_root_override : String? = nil,
        loop_globs : Array(String)? = nil,
        non_loop_globs : Array(String)? = nil,
      ) : Array(AuditIssue)
        manifest = load_manifest(manifest_path)
        manifest_dir = File.dirname(File.expand_path(manifest_path))
        root = resolve_manifest_res_root(manifest, manifest_dir, res_root_override)

        entries = resolve_manifest_entries(manifest, manifest_path, manifest_dir, nil)
        issues = [] of AuditIssue
        entries.each do |_out_path, spec|
          audit_stream_spec(spec, root, manifest_dir, issues, loop_globs: loop_globs, non_loop_globs: non_loop_globs)
        end
        issues
      end

      private def self.audit_stream_spec(
        spec : StreamSpec,
        res_root : String,
        base_dir : String,
        issues : Array(AuditIssue),
        loop_globs : Array(String)? = nil,
        non_loop_globs : Array(String)? = nil,
      ) : Nil
        return if spec.clips.empty?

        name_to_idx = {} of String => Int32
        metas = [] of ClipDiskMeta

        spec.clips.each_with_index do |clip, idx|
          cname = clip.name.strip
          name_to_idx[cname] = idx
          disk_path = resolve_stream_disk_path(clip.stream, res_root, base_dir)
          exists = File.file?(disk_path)
          is_tres = File.extname(disk_path).downcase == ".tres"

          unless exists
            issues << AuditIssue.new(
              path: disk_path,
              rule: "chime.interactive.missing_stream",
              severity: Severity::Error,
              message: "Interactive clip '#{cname}' references missing stream '#{clip.stream}'"
            )
            metas << ClipDiskMeta.new(cname, disk_path, false, is_tres, false, nil, nil, nil, nil, nil, nil, false)
            next
          end

          imp_path = "#{disk_path}.import"
          has_import = File.file?(imp_path)
          imp_bpm : Float64? = nil
          imp_bc : Int32? = nil
          imp_bb : Int32? = nil
          imp_loop : Bool? = nil
          if has_import
            parsed = ImportAuditor.parse(File.read(imp_path))
            imp_bpm = parsed.param("bpm").try(&.to_f64?)
            imp_bc = parsed.param("beat_count").try(&.to_i32?)
            imp_bb = parsed.param("bar_beats").try(&.to_i32?)
            if lp = parsed.param("loop")
              imp_loop = (lp == "true")
            elsif lm = parsed.param("edit/loop_mode")
              imp_loop = lm.in?("1", "2", "3", "4")
            end
          end

          audio_bpm : Float64? = nil
          audio_bb : Int32? = nil
          audio_loop = false
          unless is_tres
            info = Chime.inspect_file(disk_path)
            audio_bpm = info.bpm
            audio_bb = info.bar_beats
            audio_loop = Chime.loop_asset?(
              disk_path,
              info,
              loop_globs: loop_globs,
              base_dir: res_root,
              non_loop_globs: non_loop_globs
            )
          end

          meta = ClipDiskMeta.new(cname, disk_path, true, is_tres, has_import, imp_bpm, imp_bc, imp_bb, imp_loop, audio_bpm, audio_bb, audio_loop)
          metas << meta

          eff_loop = imp_loop.nil? ? audio_loop : imp_loop
          auto_adv = (raw_aa = clip.auto_advance) ? AutoAdvance.parse(raw_aa) : AutoAdvance::Disabled
          if (auto_adv.enabled? || auto_adv.return_to_hold?) && eff_loop
            issues << AuditIssue.new(
              path: disk_path,
              rule: "chime.interactive.auto_advance_on_loop",
              severity: Severity::Warning,
              message: "Clip '#{cname}' enables auto_advance=#{raw_aa} on a looping stream (Godot may never advance past loop)"
            )
          end

          expected_bpm = clip.bpm || spec.bpm
          if exp_b = expected_bpm
            actual_b = has_import ? (imp_bpm || 0.0) : (audio_bpm || 0.0)
            if !is_tres && (actual_b <= 0.0 || (actual_b - exp_b).abs > 0.05)
              target_file = has_import ? imp_path : disk_path
              issues << AuditIssue.new(
                path: target_file,
                rule: "chime.interactive.import_bpm_mismatch",
                severity: Severity::Error,
                message: "Clip '#{cname}' expects bpm=#{exp_b}, but '#{target_file}' has bpm=#{actual_b}"
              )
            end
          elsif has_import && (ab = audio_bpm) && (imp_bpm.nil? || imp_bpm <= 0.0)
            issues << AuditIssue.new(
              path: imp_path,
              rule: "chime.interactive.import_bpm_unset",
              severity: Severity::Warning,
              message: "Clip '#{cname}' OGG carries BPM=#{ab}, but '#{imp_path}' has bpm=#{imp_bpm || "unset"} (run chime godot-imports)"
            )
          end

          expected_bb = clip.bar_beats || spec.bar_beats
          if (exp_bb = expected_bb) && has_import && !is_tres
            actual_bb = imp_bb || 4
            if actual_bb != exp_bb
              issues << AuditIssue.new(
                path: imp_path,
                rule: "chime.interactive.import_bar_beats_mismatch",
                severity: Severity::Warning,
                message: "Clip '#{cname}' expects bar_beats=#{exp_bb}, but '#{imp_path}' has bar_beats=#{imp_bb || "unset"}"
              )
            end
          end

          if !(exp_loop = clip.loop?).nil? && has_import && !is_tres
            if imp_loop != exp_loop
              issues << AuditIssue.new(
                path: imp_path,
                rule: "chime.interactive.import_loop_mismatch",
                severity: Severity::Warning,
                message: "Clip '#{cname}' expects loop=#{exp_loop}, but '#{imp_path}' has loop=#{imp_loop}"
              )
            end
          end
        end

        transitions = spec.transitions || [] of TransitionEntry
        return if transitions.empty?

        explicit_pairs = Set({Int32, Int32}).new
        filler_indices = Set(Int32).new
        referenced_non_filler = Set(Int32).new
        initial_idx = (ic = spec.initial_clip) ? resolve_clip_ref(ic, name_to_idx, spec.clips.size, allow_any: false, field: "initial_clip") : 0
        referenced_non_filler << initial_idx

        parsed_transitions = transitions.map_with_index do |trans, t_idx|
          f_idx = resolve_clip_ref(trans.from, name_to_idx, spec.clips.size, allow_any: true, field: "transitions[#{t_idx}].from")
          t_i = resolve_clip_ref(trans.to, name_to_idx, spec.clips.size, allow_any: true, field: "transitions[#{t_idx}].to")
          ft = (raw_ft = trans.from_time) ? FromTime.parse(raw_ft) : FromTime::Immediate
          fm = (raw_fm = trans.fade_mode) ? FadeMode.parse(raw_fm) : FadeMode::Automatic
          fb = trans.fade_beats || 1.0
          explicit_pairs << {f_idx, t_i} if f_idx >= 0 && t_i >= 0
          referenced_non_filler << f_idx if f_idx >= 0
          referenced_non_filler << t_i if t_i >= 0
          if fc = trans.filler_clip
            filler_indices << resolve_clip_ref(fc, name_to_idx, spec.clips.size, allow_any: false, field: "transitions[#{t_idx}].filler_clip")
          end
          {f_idx, t_i, ft, fm, fb}
        end

        filler_only = filler_indices.reject { |idx| referenced_non_filler.includes?(idx) }.to_set
        reported_missing_bpm = Set(Int32).new

        parsed_transitions.each do |(f_idx, t_i, ft, fm, fb)|
          uses_beat = ft.next_beat? || ft.next_bar? || (fb > 0.0 && !fm.disabled?)
          next unless uses_beat

          src_indices = if f_idx >= 0
                          [f_idx]
                        else
                          (0...metas.size).reject do |c_idx|
                            filler_only.includes?(c_idx) || (t_i >= 0 && explicit_pairs.includes?({c_idx, t_i}))
                          end
                        end

          src_indices.each do |c_idx|
            meta = metas[c_idx]
            next if !meta.exists || meta.is_tres
            eff_bpm = meta.has_import ? (meta.import_bpm || 0.0) : (meta.audio_bpm || 0.0)
            if eff_bpm <= 0.0 && reported_missing_bpm.add?(c_idx)
              target_file = meta.has_import ? "#{meta.disk_path}.import" : meta.disk_path
              issues << AuditIssue.new(
                path: target_file,
                rule: "chime.interactive.missing_bpm",
                severity: Severity::Error,
                message: "Clip '#{meta.name}' participates in beat/bar-synced transition (#{ft.to_s.downcase}, fade_beats=#{fb}) but '#{target_file}' has bpm=0"
              )
            end
            if ft.next_bar?
              eff_bb = meta.import_bar_beats || meta.audio_bar_beats || 4
              if eff_bb < 2
                issues << AuditIssue.new(
                  path: meta.has_import ? "#{meta.disk_path}.import" : meta.disk_path,
                  rule: "chime.interactive.invalid_bar_beats",
                  severity: Severity::Error,
                  message: "Clip '#{meta.name}' uses from_time=next_bar with invalid bar_beats=#{eff_bb}"
                )
              end
            end
          end
        end
      end

      private def self.validate_musical_fields(bpm : Float64?, beat_count : Int32?, bar_beats : Int32?, context : String) : Nil
        if b = bpm
          raise ValidationError.new("#{context}: bpm must be > 0 (got #{b})") unless b.finite? && b > 0.0
        end
        if bc = beat_count
          raise ValidationError.new("#{context}: beat_count must be > 0 (got #{bc})") unless bc > 0
        end
        if bb = bar_beats
          raise ValidationError.new("#{context}: bar_beats must be >= 2 (got #{bb})") unless bb >= 2
        end
      end

      private def self.resolve_stream_disk_path(raw_stream : String, res_root : String, base_dir : String) : String
        trimmed = raw_stream.strip
        if trimmed.starts_with?("res://")
          File.expand_path(trimmed["res://".size..], res_root)
        else
          File.expand_path(trimmed, base_dir)
        end
      end

      private def self.resolve_manifest_res_root(
        manifest : InteractiveManifest,
        manifest_dir : String,
        res_root_override : String?,
      ) : String
        if ov = res_root_override
          File.expand_path(ov)
        elsif rr = manifest.res_root
          File.expand_path(rr, manifest_dir)
        else
          raise ValidationError.new("AudioStreamInteractive manifest requires res_root or --res-root")
        end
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
          "bpm"          => manifest.bpm,
          "bar_beats"    => manifest.bar_beats,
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
