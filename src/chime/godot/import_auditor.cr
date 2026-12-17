module Chime
  module Godot
    # Audits existing Godot 4 `*.ogg.import` and `*.wav.import` sidecars for common issues.
    module ImportAuditor
      LARGE_WAV_RAM_THRESHOLD = 1_048_576_i64 # 1 MiB

      struct ParsedImport
        getter sections : Hash(String, Hash(String, String))

        def initialize(@sections : Hash(String, Hash(String, String)))
        end

        def param(key : String) : String?
          @sections["params"]?.try(&.[key]?)
        end

        def remap(key : String) : String?
          @sections["remap"]?.try(&.[key]?)
        end
      end

      def self.parse(content : String) : ParsedImport
        sections = Hash(String, Hash(String, String)).new { |hash, key| hash[key] = {} of String => String }
        current = ""

        content.each_line do |raw_line|
          line = raw_line.strip
          next if line.empty? || line.starts_with?(';') || line.starts_with?('#')

          if line.starts_with?('[') && line.ends_with?(']')
            current = line[1...-1].strip
            next
          end

          if eq_idx = line.index('=')
            key = line[0...eq_idx].strip
            val = line[(eq_idx + 1)..].strip
            sections[current][key] = val
          end
        end

        ParsedImport.new(sections)
      end

      def self.audit(
        audio_path : String,
        info : AudioInfo,
        loop_globs : Array(String)? = nil,
        base_dir : String? = nil,
        non_loop_globs : Array(String)? = nil,
        large_wav_ram_threshold : Int64 = LARGE_WAV_RAM_THRESHOLD,
      ) : Array(AuditIssue)
        issues = [] of AuditIssue
        import_path = "#{audio_path}.import"
        return issues unless File.file?(import_path)

        parsed = parse(File.read(import_path))
        is_loop = Chime.loop_asset?(
          audio_path,
          info,
          loop_globs: loop_globs,
          base_dir: base_dir,
          non_loop_globs: non_loop_globs
        )
        ext = File.extname(audio_path).downcase

        case ext
        when ".ogg", ".oga"
          audit_stream_import(import_path, parsed, "\"oggvorbisstr\"", "OGG", is_loop, info, issues)
        when ".wav", ".wave"
          if importer = parsed.remap("importer")
            if importer != "\"wav\""
              issues << AuditIssue.new(
                path: import_path,
                rule: "godot4.audio_importer_mismatch",
                severity: Severity::Error,
                message: "WAV audio uses importer=#{importer} instead of \"wav\""
              )
            end
          end

          loop_mode = parsed.param("edit/loop_mode")
          if is_loop && (loop_mode.nil? || loop_mode == "0" || loop_mode == "1")
            issues << AuditIssue.new(
              path: import_path,
              rule: "godot4.loop_disabled",
              severity: Severity::Warning,
              message: "Looping WAV has edit/loop_mode=#{loop_mode || "unset"} in .import (expected 2)"
            )
          elsif !is_loop && ((loop_mode && loop_mode.in?("2", "3", "4")) || (!info.loop_region.nil? && (loop_mode.nil? || loop_mode == "0")))
            issues << AuditIssue.new(
              path: import_path,
              rule: "godot4.non_loop_enabled",
              severity: Severity::Warning,
              message: "Non-looping WAV has edit/loop_mode=#{loop_mode || "unset"} in .import (expected #{info.loop_region.nil? ? "0" : "1"})"
            )
          end

          if info.decoded_ram_bytes >= large_wav_ram_threshold && parsed.param("compress/mode") == "0"
            issues << AuditIssue.new(
              path: import_path,
              rule: "godot4.uncompressed_large_wav",
              severity: Severity::Warning,
              message: "Large WAV (#{info.decoded_ram_bytes} bytes PCM) uses compress/mode=0 (uncompressed)"
            )
          end

          if parsed.param("force/8_bit") == "true"
            issues << AuditIssue.new(
              path: import_path,
              rule: "godot4.wav_force_8bit",
              severity: Severity::Warning,
              message: "WAV has force/8_bit=true enabled in .import"
            )
          end

          {"edit/trim", "edit/normalize", "force/max_rate", "force/mono"}.each do |flag_key|
            if parsed.param(flag_key) == "true"
              issues << AuditIssue.new(
                path: import_path,
                rule: "godot4.wav_double_processing",
                severity: Severity::Warning,
                message: "WAV has #{flag_key}=true enabled in .import (risks altering chime-cooked audio)"
              )
            end
          end
        when ".mp3"
          audit_stream_import(import_path, parsed, "\"mp3\"", "MP3", is_loop, info, issues)
        end

        issues
      end

      private def self.audit_stream_import(
        import_path : String,
        parsed : ParsedImport,
        expected_importer : String,
        label : String,
        is_loop : Bool,
        info : AudioInfo,
        issues : Array(AuditIssue),
      ) : Nil
        if importer = parsed.remap("importer")
          if importer != expected_importer
            issues << AuditIssue.new(
              path: import_path,
              rule: "godot4.audio_importer_mismatch",
              severity: Severity::Error,
              message: "#{label} audio uses importer=#{importer} instead of #{expected_importer}"
            )
          end
        end

        loop_param = parsed.param("loop")
        if is_loop && loop_param != "true"
          issues << AuditIssue.new(
            path: import_path,
            rule: "godot4.loop_disabled",
            severity: Severity::Warning,
            message: "Looping #{label} has loop=#{loop_param || "unset"} in .import (expected true)"
          )
        elsif !is_loop && loop_param == "true"
          issues << AuditIssue.new(
            path: import_path,
            rule: "godot4.non_loop_enabled",
            severity: Severity::Warning,
            message: "Non-looping #{label} has loop=true in .import (expected false)"
          )
        end

        if info.format.ogg? && (lr = info.loop_region) && info.frames > 1 && lr.end_frame < info.frames - 1
          issues << AuditIssue.new(
            path: import_path,
            rule: "godot4.ogg_partial_loop_end",
            severity: Severity::Warning,
            message: "OGG loop_region ends at frame #{lr.end_frame} before EOF (#{info.frames}); Godot AudioStreamOggVorbis always loops at EOF"
          )
        end

        if is_loop && (lr = info.loop_region) && info.sample_rate > 0
          expected_offset = lr.start_frame.to_f64 / info.sample_rate.to_f64
          raw_offset = parsed.param("loop_offset")
          actual_offset = raw_offset.try(&.to_f64?) || 0.0
          if (expected_offset > 0.005 || !raw_offset.nil?) && (actual_offset - expected_offset).abs > 0.005
            issues << AuditIssue.new(
              path: import_path,
              rule: "godot4.loop_offset_mismatch",
              severity: Severity::Warning,
              message: "#{label} loop_offset=#{raw_offset || "unset"}s in .import disagrees with marker (#{expected_offset.round(4)}s)"
            )
          end
        end

        if bpm = info.bpm
          imp_bpm = parsed.param("bpm").try(&.to_f64?)
          if imp_bpm.nil? || imp_bpm <= 0.0 || (imp_bpm - bpm).abs > 0.05
            issues << AuditIssue.new(
              path: import_path,
              rule: "godot4.beat_metadata_mismatch",
              severity: Severity::Warning,
              message: "#{label} audio carries BPM=#{bpm.round(3)} metadata, but .import has bpm=#{parsed.param("bpm") || "unset"}"
            )
          end
        end
        if bc = info.beat_count
          imp_bc = parsed.param("beat_count").try(&.to_i32?)
          if imp_bc.nil? || imp_bc != bc
            issues << AuditIssue.new(
              path: import_path,
              rule: "godot4.beat_metadata_mismatch",
              severity: Severity::Warning,
              message: "#{label} audio carries BEAT_COUNT=#{bc} metadata, but .import has beat_count=#{parsed.param("beat_count") || "unset"}"
            )
          end
        end
        if bb = info.bar_beats
          imp_bb = parsed.param("bar_beats").try(&.to_i32?)
          if imp_bb.nil? || imp_bb != bb
            issues << AuditIssue.new(
              path: import_path,
              rule: "godot4.beat_metadata_mismatch",
              severity: Severity::Warning,
              message: "#{label} audio carries BAR_BEATS=#{bb} metadata, but .import has bar_beats=#{parsed.param("bar_beats") || "unset"}"
            )
          end
        end
      end
    end
  end
end
