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
          audit_stream_import(import_path, parsed, "\"oggvorbisstr\"", "OGG", is_loop, issues)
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
          audit_stream_import(import_path, parsed, "\"mp3\"", "MP3", is_loop, issues)
        end

        issues
      end

      private def self.audit_stream_import(
        import_path : String,
        parsed : ParsedImport,
        expected_importer : String,
        label : String,
        is_loop : Bool,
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
      end
    end
  end
end
