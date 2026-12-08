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

      def self.audit(audio_path : String, info : AudioInfo) : Array(Checker::Issue)
        issues = [] of Checker::Issue
        import_path = "#{audio_path}.import"
        return issues unless File.file?(import_path)

        parsed = parse(File.read(import_path))
        stem = File.basename(audio_path, File.extname(audio_path)).downcase
        is_loop = stem.ends_with?("_loop")
        ext = File.extname(audio_path).downcase

        case ext
        when ".ogg", ".oga"
          if is_loop && parsed.param("loop") == "false"
            issues << Checker::Issue.new(
              path: import_path,
              rule: "godot4.loop_disabled",
              severity: "warning",
              message: "Looping audio '*_loop' has loop=false in .import"
            )
          end
        when ".wav", ".wave"
          if is_loop && parsed.param("edit/loop_mode") == "0"
            issues << Checker::Issue.new(
              path: import_path,
              rule: "godot4.loop_disabled",
              severity: "warning",
              message: "Looping WAV '*_loop' has edit/loop_mode=0 in .import"
            )
          end

          if info.decoded_ram_bytes >= LARGE_WAV_RAM_THRESHOLD && parsed.param("compress/mode") == "0"
            issues << Checker::Issue.new(
              path: import_path,
              rule: "godot4.uncompressed_large_wav",
              severity: "warning",
              message: "Large WAV (#{info.decoded_ram_bytes} bytes PCM) uses compress/mode=0 (uncompressed)"
            )
          end

          if parsed.param("force/8_bit") == "true"
            issues << Checker::Issue.new(
              path: import_path,
              rule: "godot4.wav_force_8bit",
              severity: "warning",
              message: "WAV has force/8_bit=true enabled in .import"
            )
          end
        end

        issues
      end
    end
  end
end
