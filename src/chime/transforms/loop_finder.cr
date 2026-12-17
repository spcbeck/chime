require "json"

module Chime
  module Transforms
    # Finds steady harmonic loop windows and snaps loop boundaries to phase-aligned rising zero-crossings.
    module LoopFinder
      struct Candidate
        include JSON::Serializable

        getter start_frame : Int32
        getter end_frame : Int32
        getter start_sec : Float64
        getter end_sec : Float64
        getter duration_sec : Float64
        getter score : Float64
        getter correlation : Float64
        getter rms_stability_db : Float64
        getter pitch_stability : Float64
        getter loop_seam : LoopSeamMetrics

        def initialize(
          @start_frame : Int32,
          @end_frame : Int32,
          @start_sec : Float64,
          @end_sec : Float64,
          @duration_sec : Float64,
          @score : Float64,
          @correlation : Float64,
          @rms_stability_db : Float64,
          @pitch_stability : Float64,
          @loop_seam : LoopSeamMetrics,
        )
        end
      end

      struct FindOptions
        property min_duration_sec : Float64
        property max_duration_sec : Float64
        property target_duration_sec : Float64?
        property start_sec : Float64?
        property end_sec : Float64?
        property top : Int32

        def initialize(
          @min_duration_sec : Float64 = 1.0,
          @max_duration_sec : Float64 = 4.0,
          @target_duration_sec : Float64? = nil,
          @start_sec : Float64? = nil,
          @end_sec : Float64? = nil,
          @top : Int32 = 5,
        )
        end
      end

      private record CoarseWindow,
        start_hop : Int32,
        end_hop : Int32,
        cost : Float64,
        rms_std_db : Float64,
        zcr_cv : Float64

      def self.snap_boundaries(
        buffer : AudioBuffer,
        start_frame : Int32,
        end_frame : Int32,
        search_ms : Float64 = 25.0,
      ) : {Int32, Int32}
        unless search_ms.finite? && search_ms >= 0.0
          raise ValidationError.new("snap_window_ms must be >= 0 (got #{search_ms})")
        end
        frames = buffer.frames
        if start_frame < 0 || end_frame > frames || end_frame <= start_frame
          raise ValidationError.new("Invalid frame range [#{start_frame}, #{end_frame}) for buffer with #{frames} frames")
        end

        span = end_frame - start_frame
        return {start_frame, end_frame} if search_ms == 0.0 || span < 8

        sr = buffer.sample_rate.to_f64
        search_f = Math.min(((search_ms / 1000.0) * sr).round.to_i32, span // 4)
        return {start_frame, end_frame} if search_f < 1

        mono = build_dc_centered_mono(buffer, start_frame, end_frame)

        start_max = Math.min(end_frame - 4, start_frame + search_f)
        start_cands = collect_rising_crossings(mono, start_frame, start_max, start_frame, max_count: 16, base_offset: start_frame)
        start_cands << start_frame if start_cands.empty?

        end_min = Math.max(start_frame + 4, end_frame - search_f)
        end_cands = collect_rising_crossings(mono, end_min, end_frame, end_frame, max_count: 32, base_offset: start_frame)
        end_cands << end_frame if end_cands.empty?

        min_span = Math.max(8, span // 2)
        cmp_w = Math.min(Math.max(16, (0.01 * sr).round.to_i32), span // 8)

        best_s = start_frame
        best_e = end_frame
        best_score = -Float64::INFINITY

        start_cands.each do |start_f|
          end_cands.each do |end_f|
            next if end_f - start_f < min_span
            corr = boundary_correlation(buffer, start_f, end_f, cmp_w)
            seam = Analyzer.analyze_loop_seam(buffer, LoopRegion.new(start_f.to_i64, end_f.to_i64))
            dur_preservation = -((span - (end_f - start_f)).abs.to_f64 / span.to_f64) * 2.0
            pair_score = corr * 40.0 -
                         seam.slope_click_db.clamp(-120.0, 0.0) * 0.4 -
                         seam.amplitude_jump_db.clamp(-120.0, 0.0) * 0.25 -
                         seam.rms_mismatch_db * 1.5 +
                         dur_preservation
            if pair_score > best_score
              best_score = pair_score
              best_s = start_f
              best_e = end_f
            end
          end
        end

        {best_s, best_e}
      end

      def self.snap_buffer(buffer : AudioBuffer, search_ms : Float64 = 25.0) : AudioBuffer
        s, e = snap_boundaries(buffer, 0, buffer.frames, search_ms: search_ms)
        Trim.slice_frames(buffer, s, e)
      end

      def self.find(buffer : AudioBuffer, options : FindOptions = FindOptions.new) : Array(Candidate)
        validate_find_options!(options)
        frames = buffer.frames
        raise ValidationError.new("Cannot search for loop candidates in empty audio") if frames < 8

        sr = buffer.sample_rate.to_f64
        reg_start, reg_end = resolve_search_region(buffer, options)
        reg_frames = reg_end - reg_start
        reg_dur = reg_frames.to_f64 / sr

        if reg_dur < options.min_duration_sec
          raise ValidationError.new(
            "Search region duration #{reg_dur.round(3)}s is shorter than min_duration #{options.min_duration_sec}s"
          )
        end

        min_frames = Math.max(8, (options.min_duration_sec * sr).round.to_i32)
        max_frames = Math.min(reg_frames, (options.max_duration_sec * sr).round.to_i32)
        max_frames = Math.max(min_frames, max_frames)

        mono = build_dc_centered_mono(buffer, reg_start, reg_end)
        hop_frames = Math.max(1, (0.02 * sr).round.to_i32)
        num_hops = Math.max(1, reg_frames // hop_frames)

        hop_rms_db, hop_zcr, active_flags = compute_hop_features(mono, hop_frames, num_hops, sr)
        coarse_windows = select_coarse_windows(
          hop_rms_db,
          hop_zcr,
          active_flags,
          hop_frames,
          sr,
          min_frames,
          max_frames,
          options.target_duration_sec
        )

        # Fallback if region is shorter than one coarse hop grid or yielded nothing.
        if coarse_windows.empty?
          mid_dur = options.target_duration_sec || Math.min(reg_dur, 0.5 * (options.min_duration_sec + options.max_duration_sec))
          def_frames = Math.min(max_frames, Math.max(min_frames, (mid_dur * sr).round.to_i32))
          cs = reg_start + (reg_frames - def_frames) // 2
          ce = cs + def_frames
          cand = evaluate_candidate(buffer, cs, ce, 0.0, 0.0, options.target_duration_sec)
          return [cand]
        end

        candidates = [] of Candidate
        start_search_f = Math.max(1, (0.025 * sr).round.to_i32)
        cmp_w = Math.max(16, (0.02 * sr).round.to_i32)

        coarse_windows.each do |win|
          cs = reg_start + win.start_hop * hop_frames
          ce = Math.min(reg_end, reg_start + win.end_hop * hop_frames)
          win_len = ce - cs
          next if win_len < min_frames

          s_lo = Math.max(reg_start, cs - start_search_f)
          s_hi = Math.min(reg_end - min_frames, cs + start_search_f)
          next if s_hi < s_lo

          s_cands = collect_rising_crossings(mono, s_lo, s_hi, cs, max_count: 8, base_offset: reg_start)
          s_cands << cs if s_cands.empty?

          end_search_f = Math.min((0.10 * sr).round.to_i32, Math.max(start_search_f, (win_len * 0.15).round.to_i32))

          best_local : Candidate? = nil
          s_cands.each do |start_f|
            e_min = Math.max(start_f + min_frames, ce - end_search_f)
            e_max = Math.min(Math.min(reg_end, start_f + max_frames), ce + end_search_f)
            next if e_max < e_min

            e_cands = collect_rising_crossings(mono, e_min, e_max, ce, max_count: 48, base_offset: reg_start)
            e_cands << e_max.clamp(start_f + min_frames, Math.min(reg_end, start_f + max_frames)) if e_cands.empty?

            e_cands.each do |end_f|
              next if end_f - start_f < min_frames || end_f - start_f > max_frames
              cand = evaluate_candidate(buffer, start_f, end_f, win.rms_std_db, win.zcr_cv, options.target_duration_sec, cmp_w: cmp_w)
              if cur_best = best_local
                best_local = cand if cand.score > cur_best.score
              else
                best_local = cand
              end
            end
          end

          candidates << best_local if best_local
        end

        candidates.sort! { |a, b| b.score <=> a.score }
        deduped = [] of Candidate
        candidates.each do |cand|
          duplicate = deduped.any? do |kept|
            (kept.start_sec - cand.start_sec).abs < 0.1 && (kept.end_sec - cand.end_sec).abs < 0.1
          end
          next if duplicate
          deduped << cand
          break if deduped.size >= options.top
        end

        deduped
      end

      private def self.validate_find_options!(options : FindOptions) : Nil
        unless options.min_duration_sec.finite? && options.min_duration_sec > 0.0
          raise ValidationError.new("min_duration_sec must be > 0 (got #{options.min_duration_sec})")
        end
        unless options.max_duration_sec.finite? && options.max_duration_sec >= options.min_duration_sec
          raise ValidationError.new("max_duration_sec (#{options.max_duration_sec}) must be >= min_duration_sec (#{options.min_duration_sec})")
        end
        if t = options.target_duration_sec
          raise ValidationError.new("target_duration_sec must be > 0 (got #{t})") unless t.finite? && t > 0.0
        end
        raise ValidationError.new("top must be >= 1 (got #{options.top})") if options.top < 1
      end

      private def self.resolve_search_region(buffer : AudioBuffer, options : FindOptions) : {Int32, Int32}
        if options.start_sec.nil? && options.end_sec.nil?
          return {0, buffer.frames}
        end
        Trim.resolve_range_frames(buffer, start_sec: options.start_sec, end_sec: options.end_sec)
      end

      private def self.build_dc_centered_mono(buffer : AudioBuffer, start_f : Int32, end_f : Int32) : Array(Float64)
        len = end_f - start_f
        channels = buffer.channels
        samples = buffer.samples
        mono = Array(Float64).new(len, 0.0)
        return mono if len <= 0

        sum = 0.0
        i = 0
        while i < len
          base = (start_f + i) * channels
          acc = 0.0
          ch = 0
          while ch < channels
            acc += samples[base + ch].to_f64
            ch += 1
          end
          v = acc / channels.to_f64
          mono[i] = v
          sum += v
          i += 1
        end

        mean = sum / len.to_f64
        if mean.abs > 1e-9
          i = 0
          while i < len
            mono[i] -= mean
            i += 1
          end
        end
        mono
      end

      private def self.collect_rising_crossings(
        mono : Array(Float64),
        from_frame : Int32,
        to_frame : Int32,
        anchor_frame : Int32,
        max_count : Int32,
        base_offset : Int32,
      ) : Array(Int32)
        lo = Math.max(base_offset + 1, from_frame)
        hi = Math.min(base_offset + mono.size - 1, to_frame)
        return [] of Int32 if hi < lo

        crossings = [] of Int32
        f = lo
        while f <= hi
          idx = f - base_offset
          if mono[idx - 1] <= 0.0 && mono[idx] > 0.0
            crossings << f
          end
          f += 1
        end

        if crossings.empty?
          # Fallback: pick frames with smallest magnitude and positive slope.
          near = [] of {Int32, Float64}
          f = lo
          while f <= hi
            idx = f - base_offset
            if mono[idx] >= mono[idx - 1]
              near << {f, mono[idx].abs}
            end
            f += 1
          end
          near.sort! { |a, b| a[1] <=> b[1] }
          limit = Math.min(max_count, near.size)
          return near[0, limit].map(&.[0])
        end

        if crossings.size > max_count
          crossings.sort! { |a, b| (a - anchor_frame).abs <=> (b - anchor_frame).abs }
          crossings = crossings[0, max_count]
        end
        crossings
      end

      private def self.compute_hop_features(
        mono : Array(Float64),
        hop_frames : Int32,
        num_hops : Int32,
        sr : Float64,
      ) : {Array(Float64), Array(Float64), Array(Int32)}
        rms_db = Array(Float64).new(num_hops, Analyzer::FLOOR_DB)
        zcr = Array(Float64).new(num_hops, 0.0)
        hop_dur = hop_frames.to_f64 / sr
        max_rms = Analyzer::FLOOR_DB

        h = 0
        while h < num_hops
          start_i = h * hop_frames
          end_i = Math.min(mono.size, start_i + hop_frames)
          count = end_i - start_i
          if count > 0
            sq = 0.0
            zc = 0
            prev = mono[start_i]
            i = start_i
            while i < end_i
              v = mono[i]
              sq += v * v
              zc += 1 if i > start_i && ((prev <= 0.0 && v > 0.0) || (prev >= 0.0 && v < 0.0))
              prev = v
              i += 1
            end
            db = Analyzer.linear_to_db(Math.sqrt(sq / count.to_f64))
            rms_db[h] = db
            max_rms = db if db > max_rms
            zcr[h] = hop_dur > 0.0 ? (zc.to_f64 / hop_dur) : 0.0
          end
          h += 1
        end

        active_floor = max_rms - 24.0
        active = Array(Int32).new(num_hops) { |idx| rms_db[idx] >= active_floor ? 1 : 0 }
        {rms_db, zcr, active}
      end

      private def self.select_coarse_windows(
        rms_db : Array(Float64),
        zcr : Array(Float64),
        active : Array(Int32),
        hop_frames : Int32,
        sr : Float64,
        min_frames : Int32,
        max_frames : Int32,
        target_dur_sec : Float64?,
      ) : Array(CoarseWindow)
        n = rms_db.size
        min_hops = Math.max(2, (min_frames.to_f64 / hop_frames.to_f64).ceil.to_i32)
        max_hops = Math.min(n, Math.max(min_hops, (max_frames.to_f64 / hop_frames.to_f64).floor.to_i32))
        return [] of CoarseWindow if n < min_hops

        pref_r = Array(Float64).new(n + 1, 0.0)
        pref_r2 = Array(Float64).new(n + 1, 0.0)
        pref_z = Array(Float64).new(n + 1, 0.0)
        pref_z2 = Array(Float64).new(n + 1, 0.0)
        pref_act = Array(Int32).new(n + 1, 0)

        n.times do |i|
          r = rms_db[i]
          z = zcr[i]
          pref_r[i + 1] = pref_r[i] + r
          pref_r2[i + 1] = pref_r2[i] + r * r
          pref_z[i + 1] = pref_z[i] + z
          pref_z2[i + 1] = pref_z2[i] + z * z
          pref_act[i + 1] = pref_act[i] + active[i]
        end

        step_hops = Math.max(1, (n // 80))
        dur_steps = Math.max(1, (max_hops - min_hops) // 10)
        hop_sec = hop_frames.to_f64 / sr

        all_windows = [] of CoarseWindow
        active_windows = [] of CoarseWindow

        len_h = min_hops
        while len_h <= max_hops
          dur_pen = if td = target_dur_sec
                      ((len_h.to_f64 * hop_sec) - td).abs * 1.5
                    else
                      0.0
                    end
          len_f = len_h.to_f64
          s_h = 0
          while s_h + len_h <= n
            e_h = s_h + len_h
            mean_r = (pref_r[e_h] - pref_r[s_h]) / len_f
            var_r = Math.max(0.0, (pref_r2[e_h] - pref_r2[s_h]) / len_f - mean_r * mean_r)
            rms_std = Math.sqrt(var_r)

            mean_z = (pref_z[e_h] - pref_z[s_h]) / len_f
            var_z = Math.max(0.0, (pref_z2[e_h] - pref_z2[s_h]) / len_f - mean_z * mean_z)
            zcr_cv = mean_z > 1e-6 ? Math.sqrt(var_z) / mean_z : 0.0

            edge_diff = (rms_db[s_h] - rms_db[e_h - 1]).abs
            cost = rms_std * 3.0 + zcr_cv * 15.0 + edge_diff * 2.0 + dur_pen

            win_cand = CoarseWindow.new(s_h, e_h, cost, rms_std, zcr_cv)
            all_windows << win_cand
            act_ratio = (pref_act[e_h] - pref_act[s_h]).to_f64 / len_f
            active_windows << win_cand if act_ratio >= 0.8
            s_h += step_hops
          end

          break if len_h == max_hops
          len_h = Math.min(max_hops, len_h + dur_steps)
        end

        pool = active_windows.empty? ? all_windows : active_windows
        pool.sort! { |a, b| a.cost <=> b.cost }

        sep_hops = Math.max(2, min_hops // 4)
        selected = [] of CoarseWindow
        pool.each do |win|
          near = selected.any? do |kept|
            (kept.start_hop - win.start_hop).abs < sep_hops && (kept.end_hop - win.end_hop).abs < sep_hops
          end
          next if near
          selected << win
          break if selected.size >= 24
        end
        selected
      end

      private def self.boundary_correlation(buffer : AudioBuffer, s : Int32, e : Int32, cmp_w : Int32) : Float64
        w = Math.min(cmp_w, (e - s) // 2)
        return 0.0 if w < 4

        corrs = [] of Float64
        if s >= w
          corrs << segment_correlation(buffer, s - w, e - w, w)
        end
        if e + w <= buffer.frames
          corrs << segment_correlation(buffer, s, e, w)
        end
        if corrs.empty?
          # Wrap-interior fallback comparing head[s, s+w) vs tail[e-w, e) is shifted by w;
          # use direct half-window comparison around s and e only if both sides exist.
          0.0
        else
          corrs.sum / corrs.size.to_f64
        end
      end

      private def self.segment_correlation(buffer : AudioBuffer, a_start : Int32, b_start : Int32, len : Int32) : Float64
        channels = buffer.channels
        samples = buffer.samples
        sum_ab = 0.0
        sum_a2 = 0.0
        sum_b2 = 0.0

        i = 0
        while i < len
          a_base = (a_start + i) * channels
          b_base = (b_start + i) * channels
          ch = 0
          while ch < channels
            a = samples[a_base + ch].to_f64
            b = samples[b_base + ch].to_f64
            sum_ab += a * b
            sum_a2 += a * a
            sum_b2 += b * b
            ch += 1
          end
          i += 1
        end

        denom = Math.sqrt(sum_a2 * sum_b2)
        return 1.0 if denom <= 1e-12 && sum_a2 <= 1e-12 && sum_b2 <= 1e-12
        return 0.0 if denom <= 1e-12
        (sum_ab / denom).clamp(-1.0, 1.0)
      end

      private def self.evaluate_candidate(
        buffer : AudioBuffer,
        s : Int32,
        e : Int32,
        rms_std_db : Float64,
        zcr_cv : Float64,
        target_dur_sec : Float64?,
        cmp_w : Int32 = 882,
      ) : Candidate
        sr = buffer.sample_rate.to_f64
        corr = boundary_correlation(buffer, s, e, cmp_w)
        seam = Analyzer.analyze_loop_seam(buffer, LoopRegion.new(s.to_i64, e.to_i64))
        dur_sec = (e - s).to_f64 / sr

        corr_pts = Math.max(0.0, corr) * 45.0
        click_pts = ((-10.0 - seam.slope_click_db.clamp(-80.0, -10.0)) / 70.0) * 25.0
        rms_pts = ((6.0 - seam.rms_mismatch_db.clamp(0.0, 6.0)) / 6.0) * 15.0
        stab_pen = (rms_std_db * 2.5 + zcr_cv * 12.0).clamp(0.0, 15.0)
        stab_pts = 15.0 - stab_pen
        dur_pen = if td = target_dur_sec
                    ((dur_sec - td).abs / Math.max(0.1, td) * 10.0).clamp(0.0, 10.0)
                  else
                    0.0
                  end

        score = (corr_pts + click_pts + rms_pts + stab_pts - dur_pen).clamp(0.0, 100.0).round(2)

        Candidate.new(
          start_frame: s,
          end_frame: e,
          start_sec: (s.to_f64 / sr).round(6),
          end_sec: (e.to_f64 / sr).round(6),
          duration_sec: dur_sec.round(6),
          score: score,
          correlation: corr.round(4),
          rms_stability_db: rms_std_db.round(3),
          pitch_stability: zcr_cv.round(4),
          loop_seam: seam
        )
      end
    end
  end
end
