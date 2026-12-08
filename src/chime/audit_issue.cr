require "json"

module Chime
  # Diagnostic severity for audio budget and engine import audits.
  enum Severity
    Warning
    Error

    def self.parse(str : String) : Severity
      case str.strip.downcase
      when "warning" then Warning
      when "error"   then Error
      else
        raise ValidationError.new("Unsupported severity '#{str}' (expected warning or error)")
      end
    end

    def label : String
      case self
      in Warning then "warning"
      in Error   then "error"
      end
    end

    def to_json(json : JSON::Builder) : Nil
      json.string(label)
    end

    def self.new(pull : JSON::PullParser) : self
      parse(pull.read_string)
    end
  end

  # A single validation or hygiene diagnostic emitted by `Checker` or `Godot::ImportAuditor`.
  struct AuditIssue
    include JSON::Serializable

    getter path : String
    getter rule : String
    getter severity : Severity
    getter message : String

    def initialize(@path : String, @rule : String, @severity : Severity, @message : String)
    end
  end
end
