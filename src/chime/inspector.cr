module Chime
  # Discovers and inspects audio files across files and directories.
  module Inspector
    def self.collect_files(paths : Array(String), recursive : Bool = true) : Array(String)
      files = [] of String
      paths.each do |path|
        if File.file?(path)
          files << path
        elsif File.directory?(path)
          walk_audio(path, recursive, files)
        else
          raise ValidationError.new("Path does not exist: #{path}")
        end
      end
      files.uniq!.sort!
      files
    end

    def self.inspect_paths(
      paths : Array(String),
      with_metrics : Bool = false,
      silence_threshold_db : Float64 = -60.0,
      jobs : Int32 = Parallel.default_jobs,
    ) : Array(InspectReport)
      files = collect_files(paths)
      Parallel.map(files, jobs: jobs) do |path|
        if with_metrics
          Chime.analyze_file(path, silence_threshold_db: silence_threshold_db)
        else
          InspectReport.new(info: Chime.inspect_file(path))
        end
      end
    end

    private def self.walk_audio(dir : String, recursive : Bool, out_files : Array(String)) : Nil
      Dir.children(dir).sort!.each do |entry|
        next if entry.starts_with?('.')
        full = File.join(dir, entry)
        next if File.symlink?(full)
        if File.directory?(full)
          walk_audio(full, true, out_files) if recursive
        elsif File.file?(full) && Format.from_extension?(full)
          out_files << full
        end
      end
    end
  end
end
