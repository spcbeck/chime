module Chime
  class Error < Exception
  end

  class FormatError < Error
  end

  class ValidationError < Error
  end

  class CodecError < Error
  end
end
