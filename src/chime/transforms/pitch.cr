module Chime
  module Transforms
    # Resampling-based pitch shift in semitones preserving output sample rate.
    module Pitch
      def self.shift(buffer : AudioBuffer, semitones : Float64) : AudioBuffer
        unless semitones.finite? && semitones >= -48.0 && semitones <= 48.0
          raise ValidationError.new("pitch_semitones must be in [-48.0, 48.0] (got #{semitones})")
        end
        return buffer.clone if semitones.abs < 1e-9 || buffer.frames == 0

        pitch_factor = 2.0 ** (semitones / 12.0)
        Resample.resample_by_ratio(buffer, 1.0 / pitch_factor, buffer.sample_rate)
      end
    end
  end
end
