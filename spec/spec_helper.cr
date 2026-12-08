require "file_utils"
require "json"
require "random/secure"
require "spec"
require "../src/chime"
require "../src/chime/cli"

def with_temp_dir(& : String ->) : Nil
  dir = File.join(Dir.tempdir, "chime_spec_#{Random::Secure.hex(6)}")
  FileUtils.mkdir_p(dir)
  begin
    yield dir
  ensure
    FileUtils.rm_rf(dir)
  end
end
