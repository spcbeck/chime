require "json"

module Chime
  # Supported engine/pipeline targets.
  enum Target
    Godot4
    UE5

    def self.parse(str : String) : Target
      case str.strip.downcase
      when "godot4" then Godot4
      when "ue5"    then UE5
      else
        raise ValidationError.new("Unsupported target '#{str}' (expected godot4 or ue5)")
      end
    end

    def label : String
      case self
      in Godot4 then "godot4"
      in UE5    then "ue5"
      end
    end

    def to_json(json : JSON::Builder) : Nil
      json.string(label)
    end

    def self.new(pull : JSON::PullParser) : self
      parse(pull.read_string)
    end
  end
end
