require "digest/sha256"
require "json"

module Chime
  # Detects exact PCM and perceptually equivalent duplicate audio files across supported formats.
  module Deduplicator
    BINS = 64

    enum Mode
      ExactPCM
      Acoustic

      def self.parse(str : String) : Mode
        case str.strip.downcase
        when "exact", "exact_pcm", "pcm" then ExactPCM
        when "acoustic", "perceptual"    then Acoustic
        else
          raise ValidationError.new("Unsupported deduplication mode '#{str}' (expected acoustic or exact)")
        end
      end

      def label : String
        case self
        in ExactPCM then "exact"
        in Acoustic then "acoustic"
        end
      end

      def to_json(json : JSON::Builder) : Nil
        json.string(label)
      end

      def self.new(pull : JSON::PullParser) : self
        parse(pull.read_string)
      end
    end

    struct Occurrence
      include JSON::Serializable

      getter path : String
      getter format : Format
      getter file_size : Int64
      getter decoded_ram_bytes : Int64
      getter duration_sec : Float64
      getter similarity : Float64

      def initialize(
        @path : String,
        @format : Format,
        @file_size : Int64,
        @decoded_ram_bytes : Int64,
        @duration_sec : Float64,
        @similarity : Float64 = 1.0,
      )
      end
    end

    struct DupGroup
      include JSON::Serializable

      getter fingerprint : String
      getter wasted_disk_bytes : Int64
      getter wasted_ram_bytes : Int64
      getter occurrences : Array(Occurrence)

      def initialize(
        @fingerprint : String,
        @wasted_disk_bytes : Int64,
        @wasted_ram_bytes : Int64,
        @occurrences : Array(Occurrence),
      )
      end
    end

    struct Report
      include JSON::Serializable

      getter mode : Mode
      getter total_files : Int32
      getter duplicate_groups : Int32
      getter wasted_disk_bytes : Int64
      getter wasted_ram_bytes : Int64
      getter duration_ms : Float64
      getter groups : Array(DupGroup)

      def initialize(
        @mode : Mode,
        @total_files : Int32,
        @duplicate_groups : Int32,
        @wasted_disk_bytes : Int64,
        @wasted_ram_bytes : Int64,
        @duration_ms : Float64,
        @groups : Array(DupGroup),
      )
      end
    end

    struct AcousticSignature
      getter trimmed_duration : Float64
      getter? silent : Bool
      getter rms_bins : Array(Float64)
      getter zcr_bins : Array(Float64)
      getter mean_zcr_hz : Float64
      getter hash : String

      def initialize(
        @trimmed_duration : Float64,
        @silent : Bool,
        @rms_bins : Array(Float64),
        @zcr_bins : Array(Float64),
        @mean_zcr_hz : Float64,
        @hash : String,
      )
      end

      def similarity(other : AcousticSignature) : Float64
        return 1.0 if @silent && other.silent?
        return 0.0 if @silent || other.silent?

        max_dur = Math.max(@trimmed_duration, other.trimmed_duration)
        tol = Math.max(0.05, 0.02 * max_dur)
        return 0.0 if (@trimmed_duration - other.trimmed_duration).abs > tol

        rms_sim = Deduplicator.cosine_similarity(@rms_bins, other.rms_bins)
        zcr_sim = Deduplicator.cosine_similarity(@zcr_bins, other.zcr_bins)
        hi_zcr = Math.max(@mean_zcr_hz, other.mean_zcr_hz)
        lo_zcr = Math.min(@mean_zcr_hz, other.mean_zcr_hz)
        pitch_ratio = (lo_zcr + 20.0) / (hi_zcr + 20.0)

        (0.5 * rms_sim + 0.25 * zcr_sim + 0.25 * pitch_ratio).clamp(0.0, 1.0)
      end
    end

    private record ScannedFile,
      info : AudioInfo,
      pcm_hash : String?,
      signature : AcousticSignature?

    def self.pcm_hash(buffer : AudioBuffer, trim_silence : Bool = false) : String
      buf = if trim_silence
              Transforms::Trim.trim_silence(buffer, threshold_db: -60.0, pad_ms: 0.0, fade_ms: 0.0)
            else
              buffer
            end

      digest = Digest::SHA256.new
      hdr = IO::Memory.new(16)
      hdr.write_bytes(buf.channels, IO::ByteFormat::LittleEndian)
      hdr.write_bytes(buf.sample_rate, IO::ByteFormat::LittleEndian)
      hdr.write_bytes(buf.frames.to_i64, IO::ByteFormat::LittleEndian)
      digest.update(hdr.to_slice)

      chunk = Bytes.new(16_384)
      pos = 0
      buf.samples.each do |smp|
        if pos + 2 > chunk.size
          digest.update(chunk[0, pos])
          pos = 0
        end
        uval = Codec::PCM.quantize_i16(smp).to_u16!
        chunk[pos] = (uval & 0xFF_u16).to_u8
        chunk[pos + 1] = ((uval >> 8) & 0xFF_u16).to_u8
        pos += 2
      end
      digest.update(chunk[0, pos]) if pos > 0
      digest.final.hexstring
    end

    def self.acoustic_signature(buffer : AudioBuffer) : AcousticSignature
      mono = Transforms::Channels.to_mono(buffer)
      trimmed = Transforms::Trim.trim_silence(mono, threshold_db: -50.0, pad_ms: 0.0, fade_ms: 0.0)
      if (trimmed.frames < 2 || trimmed.duration <= 0.0) && buffer.channels > 1 && buffer.samples.any? { |smp| smp.abs > 1e-6_f32 }
        fallback_samples = Slice(Float32).new(buffer.frames) { |frame_idx| buffer.samples[frame_idx * buffer.channels] }
        fallback_mono = AudioBuffer.new(fallback_samples, 1, buffer.sample_rate)
        trimmed = Transforms::Trim.trim_silence(fallback_mono, threshold_db: -50.0, pad_ms: 0.0, fade_ms: 0.0)
      end
      frames = trimmed.frames
      if frames < 2 || trimmed.duration <= 0.0
        zeros = Array(Float64).new(BINS, 0.0)
        return AcousticSignature.new(0.0, true, zeros, zeros, 0.0, "silent")
      end

      samples = trimmed.samples
      peak = 0.0_f32
      samples.each do |smp|
        av = smp.abs
        peak = av if av > peak
      end
      if peak <= 1e-6_f32
        zeros = Array(Float64).new(BINS, 0.0)
        return AcousticSignature.new(0.0, true, zeros, zeros, 0.0, "silent")
      end

      inv_peak = 1.0 / peak.to_f64
      rms_bins = Array(Float64).new(BINS, 0.0)
      zcr_bins = Array(Float64).new(BINS, 0.0)
      total_crossings = 0
      sr_f = Math.max(1.0, trimmed.sample_rate.to_f64)
      # Low-pass ZCR at 4 kHz so lossy high-frequency rolloff (OGG/MP3) does not skew cross-format fingerprints.
      cutoff_hz = Math.min(4000.0, sr_f * 0.45)
      lp_alpha = 1.0 - Math.exp(-Math::TAU * cutoff_hz / sr_f)
      lp_state = samples[0].to_f64 * inv_peak
      prev_lp = lp_state
      weighted_zcr_sum = 0.0
      energy_sum = 0.0

      BINS.times do |bin|
        lo = (bin * frames) // BINS
        hi = Math.min(frames, Math.max(lo + 1, ((bin + 1) * frames) // BINS))
        count = hi - lo
        sum_sq = 0.0
        crossings = 0

        idx = lo
        while idx < hi
          cur = samples[idx].to_f64 * inv_peak
          sum_sq += cur * cur
          lp_state += lp_alpha * (cur - lp_state)
          if idx > lo && ((prev_lp >= 0.0 && lp_state < 0.0) || (prev_lp < 0.0 && lp_state >= 0.0))
            crossings += 1
          end
          prev_lp = lp_state
          idx += 1
        end

        bin_energy = sum_sq / count.to_f64
        bin_zcr = crossings.to_f64 / count.to_f64
        rms_bins[bin] = Math.sqrt(bin_energy)
        zcr_bins[bin] = bin_zcr
        weighted_zcr_sum += (bin_zcr * sr_f) * bin_energy
        energy_sum += bin_energy
        total_crossings += crossings
      end

      normalize_l2!(rms_bins)
      normalize_l2!(zcr_bins)
      mean_zcr_hz = energy_sum > 0.0 ? (weighted_zcr_sum / energy_sum) : (total_crossings.to_f64 / trimmed.duration)

      digest = Digest::SHA256.new
      meta = IO::Memory.new(16)
      meta.write_bytes((trimmed.duration * 100.0).round.to_i64, IO::ByteFormat::LittleEndian)
      meta.write_bytes(mean_zcr_hz.round.to_i64, IO::ByteFormat::LittleEndian)
      digest.update(meta.to_slice)
      rms_bins.each { |val| digest.update("#{(val * 1000.0).round.to_i32}:") }

      AcousticSignature.new(
        trimmed_duration: trimmed.duration,
        silent: false,
        rms_bins: rms_bins,
        zcr_bins: zcr_bins,
        mean_zcr_hz: mean_zcr_hz,
        hash: digest.final.hexstring
      )
    end

    def self.run(
      paths : Array(String),
      mode : Mode = Mode::Acoustic,
      min_bytes : Int64 = 0_i64,
      similarity_threshold : Float64 = 0.985,
      jobs : Int32 = Parallel.default_jobs,
    ) : Report
      started = Time.instant
      all_files = Inspector.collect_files(paths)
      eligible = min_bytes > 0 ? all_files.select { |path| File.size(path) >= min_bytes } : all_files
      decodable = Codec::MP3.decode_supported? ? eligible : eligible.reject { |path| Format.from_extension?(path).try(&.mp3?) }

      candidates = Parallel.map(decodable, jobs: jobs) do |path|
        info, buf = Chime.inspect_and_read(path)
        case mode
        in Mode::ExactPCM
          ScannedFile.new(info, pcm_hash(buf), nil)
        in Mode::Acoustic
          ScannedFile.new(info, nil, acoustic_signature(buf))
        end
      end

      groups = case mode
               in Mode::ExactPCM then group_exact(candidates)
               in Mode::Acoustic then group_acoustic(candidates, similarity_threshold)
               end

      wasted_disk = groups.sum(&.wasted_disk_bytes)
      wasted_ram = groups.sum(&.wasted_ram_bytes)
      elapsed = (Time.instant - started).total_milliseconds.round(2)

      Report.new(
        mode: mode,
        total_files: candidates.size,
        duplicate_groups: groups.size,
        wasted_disk_bytes: wasted_disk,
        wasted_ram_bytes: wasted_ram,
        duration_ms: elapsed,
        groups: groups
      )
    end

    protected def self.cosine_similarity(vec_a : Array(Float64), vec_b : Array(Float64)) : Float64
      dot = 0.0
      norm_a = 0.0
      norm_b = 0.0
      len = Math.min(vec_a.size, vec_b.size)
      i = 0
      while i < len
        va = vec_a[i]
        vb = vec_b[i]
        dot += va * vb
        norm_a += va * va
        norm_b += vb * vb
        i += 1
      end
      return 1.0 if norm_a <= 1e-12 && norm_b <= 1e-12
      return 0.0 if norm_a <= 1e-12 || norm_b <= 1e-12
      denom = Math.sqrt(norm_a * norm_b)
      (dot / denom).clamp(0.0, 1.0)
    end

    private def self.normalize_l2!(vec : Array(Float64)) : Nil
      sum_sq = vec.sum { |val| val * val }
      return if sum_sq <= 1e-12
      inv = 1.0 / Math.sqrt(sum_sq)
      vec.map! { |val| val * inv }
    end

    private def self.group_exact(files : Array(ScannedFile)) : Array(DupGroup)
      buckets = Hash(String, Array(ScannedFile)).new { |hash, key| hash[key] = [] of ScannedFile }
      files.each do |file|
        if hash_val = file.pcm_hash
          buckets[hash_val] << file
        end
      end

      groups = [] of DupGroup
      buckets.each do |hash_val, items|
        next if items.size < 2
        sorted = items.sort_by { |item| item.info.path || "" }
        occs = sorted.map do |item|
          info = item.info
          Occurrence.new(
            path: info.path || "",
            format: info.format,
            file_size: info.file_size,
            decoded_ram_bytes: info.decoded_ram_bytes,
            duration_sec: info.duration_sec,
            similarity: 1.0
          )
        end
        groups << build_group(hash_val, occs)
      end

      groups.sort_by! { |grp| {-grp.wasted_disk_bytes, grp.occurrences.first.path} }
      groups
    end

    private def self.group_acoustic(files : Array(ScannedFile), threshold : Float64) : Array(DupGroup)
      sorted = files.sort_by { |item| item.info.path || "" }
      dur_buckets = Hash(Int64, Array(Int32)).new { |hash, key| hash[key] = [] of Int32 }

      sorted.each_with_index do |item, idx|
        if sig = item.signature
          key = sig.silent? ? -1_i64 : (sig.trimmed_duration * 10.0).round.to_i64
          dur_buckets[key] << idx
        end
      end

      visited = Array(Bool).new(sorted.size, false)
      groups = [] of DupGroup

      sorted.each_with_index do |anchor, idx|
        next if visited[idx]
        sig_a = anchor.signature
        next unless sig_a

        visited[idx] = true
        cluster = [{idx, 1.0}]

        if sig_a.silent?
          (dur_buckets[-1_i64]? || [] of Int32).each do |cand_idx|
            next if visited[cand_idx]
            visited[cand_idx] = true
            cluster << {cand_idx, 1.0}
          end
        else
          base_key = (sig_a.trimmed_duration * 10.0).round.to_i64
          tol = Math.max(0.05, 0.02 * sig_a.trimmed_duration)
          span = (tol * 10.0).ceil.to_i64 + 1_i64
          ((base_key - span)..(base_key + span)).each do |bucket_key|
            next unless bucket = dur_buckets[bucket_key]?
            bucket.each do |cand_idx|
              next if visited[cand_idx]
              sig_b = sorted[cand_idx].signature
              next unless sig_b
              sim = sig_a.similarity(sig_b)
              if sim >= threshold
                visited[cand_idx] = true
                cluster << {cand_idx, sim.round(6)}
              end
            end
          end
        end

        next if cluster.size < 2

        occs = cluster.map do |(c_idx, sim)|
          info = sorted[c_idx].info
          Occurrence.new(
            path: info.path || "",
            format: info.format,
            file_size: info.file_size,
            decoded_ram_bytes: info.decoded_ram_bytes,
            duration_sec: info.duration_sec,
            similarity: sim
          )
        end
        occs.sort_by!(&.path)
        groups << build_group(sig_a.hash, occs)
      end

      groups.sort_by! { |grp| {-grp.wasted_disk_bytes, grp.occurrences.first.path} }
      groups
    end

    private def self.build_group(fingerprint : String, occs : Array(Occurrence)) : DupGroup
      total_disk = occs.sum(&.file_size)
      min_disk = occs.min_of(&.file_size)
      total_ram = occs.sum(&.decoded_ram_bytes)
      min_ram = occs.min_of(&.decoded_ram_bytes)

      DupGroup.new(
        fingerprint: fingerprint,
        wasted_disk_bytes: total_disk - min_disk,
        wasted_ram_bytes: total_ram - min_ram,
        occurrences: occs
      )
    end
  end
end
