# Changelog

All notable changes to `chime` are documented in this file.

## [Unreleased]

## [0.11.0] - 2026-12-23

### Added
* **UE5 target support (`Chime::Target::UE5`, `Checker`):** Added `ue5` target parsing and audit warnings for lossy audio sources and non-48 kHz sample rates.

## [0.10.0] - 2026-12-22

### Added
* **Loop/non-loop glob scoping (`CookOptions`, `Checker`, `BudgetConfig`, `Manifest`, `CLI`):** Added `loop_globs`, `non_loop_globs`, and `base_dir` resolution across cooking, checking, and manifest sets, plus an optional `is_loop` override on `Cooker.cook_file` and interactive emitter refinements.

## [0.9.0] - 2026-12-16

### Added
* **Single-pass time-range extraction (`chime cook` & `Transforms::Trim`):** Added `--start SEC`, `--duration SEC`, and `--end SEC` (plus `start_sec`, `duration_sec`, `end_sec` in `chime.yml` manifests) to slice audio before applying the full `chime cook` DSP chain without intermediate files.
* **Loop-seam continuity analysis & checks (`Analyzer`, `Checker`, `chime inspect`, `chime check`):** Added `LoopSeamMetrics` (`amplitude_jump_db`, `slope_click_db` with 3rd-order slope extrapolation, `rms_mismatch_db`, `window_ms`), `--max-loop-seam-rms-db` (`chime.loop_seam_rms`), and the `--max-loop-seam-db` alias.
* **Loop boundary snapping & steady loop finder (`Transforms::LoopFinder`, `chime loop-find`):** Added `--snap-zero-crossing` / `--snap-window MS` to `chime cook` and a `chime loop-find` subcommand to locate steady, phase-aligned, zero-crossing loop windows and optionally export the top candidate.
* **`CHIME_*` metadata tags & double-cook guards:** Embedded `CHIME_LOOP_COOKED`, `CHIME_LIMITED`, and `CHIME_CEILING_DB` tags across WAV (`LIST/INFO/ICMT`), OGG Vorbis, Opus, and AIFF (`ANNO`) containers, with `--skip-crossfade-if-looped`, `--respect-chime-tags`, and `--no-chime-tags` in `chime cook` and `chime.yml`.
* **Godot 4 `.import` sidecar creation (`chime godot-imports --create-missing`):** Added `--create-missing` and `--res-root PATH` (auto-detecting `project.godot`) to generate minimal valid `.ogg.import`, `.wav.import`, and `.mp3.import` sidecars with enforced loop, beat, and compression settings.
* **BPM/beat metadata sync & `AudioStreamInteractive` enhancements:** Added `--bpm`, `--beat-count`, and `--bar-beats` tagging in `Cooker`/`Vorbis`/`ImportAuditor`/`ImportEnforcer`, intro+loop crossfade support in `Transforms::Loop`, and `previous_position` transitions, `ext_resource` deduplication, and `--check` auditing in `Godot::InteractiveEmitter`.

## [0.8.0] - 2026-12-11

### Added
* **Ogg Opus & QOA codecs (`Codec::Opus`, `Codec::QOA`):** Added Opus encoding/decoding/inspection (`libopus`, opt-out via `-Dwithout_opus`) and pure-Crystal QOA decoding/inspection.
* **Godot 4 `AudioStreamInteractive` emitter (`chime godot-interactive`):** Added YAML/JSON clip and transition manifest support for emitting `AudioStreamInteractive` `.tres` resources.

### Changed
* **Crystal `>= 1.22.0`, `Sync` primitives, and `Chime::SIMD`:** Adopted Crystal 1.22+ `Sync::Mutex`, added x86_64/aarch64 SIMD kernels with scalar fallbacks (`Chime::SIMD`), and updated CI dependencies.

## [0.7.0] - 2026-12-11

### Added
* **Configurable LAME MP3 algorithm quality (`--mp3-quality 0..9`):** Added `mp3_quality` (`0..9`) across `Codec::MP3.encode`, `Codec.encode`, `Chime.encode`, `Chime.write`, `CookOptions`, `chime cook --mp3-quality`, and `chime.yml` manifests.
* **Cross-ecosystem feature comparison & benchmark suite (`benchmarks/`):** Added `benchmarks/run.cr` and `benchmarks/README.md` comparing `chime` against `ffmpeg`/`ffprobe`, `sox`, `rsgain`, `mediainfo`, `ffmpeg-normalize`, `czkawka_cli`, `oggenc`, and `lame` across metadata inspection, BS.1770-4 loudness analysis, batch DSP/LUFS mastering, pure codec throughput, acoustic deduplication, and end-to-end Godot 4 pipelines.

### Changed
* **Default LAME MP3 quality (`-q 3`):** Changed `Codec::MP3::DEFAULT_LAME_QUALITY` from `2` to `3` (matching LAME and FFmpeg defaults) for ~2–4× faster MP3 encoding while keeping `--mp3-quality 2` available when maximum psychoacoustic search is desired.
* **Cross-format acoustic deduplication (`Chime::Deduplicator.acoustic_signature`):** Filtered zero-crossing analysis with a 4 kHz 1-pole low-pass filter and weighted `mean_zcr_hz` by per-bin RMS energy so lossy high-frequency rolloff and quiet tails do not skew WAV↔OGG/MP3 similarity.

### Fixed
* **Parallel MP3 decoding thread-safety (`Chime::Codec::MP3`):** Guarded `mpg123_init`/`mpg123_new` and `mpg123_close`/`mpg123_delete` with `@@mpg123_mutex` while keeping stream decoding parallel, eliminating intermittent `SIGBUS` (`signal 10`) crashes under `-Dexecution_context`.
* **Manifest float parsing (`Chime::Manifest`):** Applied `YamlFloatConverter` to all `Float64?` fields in `CookFields` and `BudgetFields` so integer YAML scalars (such as `target_lufs: -16` or `auto_loop_crossfade_ms: 80`) parse cleanly.

## [0.6.2] - 2026-12-10

### Fixed
* **Linux `-Dwithout_lame` MP3 encoding (`Chime::Codec::MP3.encode_with_cli`):** Encoded the intermediate WAV as 24-bit PCM (`format_tag = 1`) instead of 32-bit IEEE float (`format_tag = 3`) so `lame` builds without `libsndfile` (such as Ubuntu/Debian `lame`) read samples accurately.

## [0.6.1] - 2026-12-10

### Fixed
* **Ameba compliance (`spec/mp3_encode_spec.cr`):** Renamed `sr` block parameter to `sample_rate` to satisfy `Naming/BlockParameterName` in CI.

## [0.6.0] - 2026-12-10

### Added
* **Explicit non-loop glob override (`Chime.should_loop?`):** Added optional `non_loop_globs` parameter to override default loop heuristics cleanly per glob pattern.

### Fixed
* **Analyzer & Godot import enforcement (`Chime::Analyzer`, `Chime::Godot::ImportAuditor`, `Chime::Godot::ImportEnforcer`):** Hardened loop seam / audio signal analysis edge cases and Godot `.import` enforcement and regression checks.

## [0.5.1] - 2026-12-09

### Fixed
* **Parallel pool & output safety (`Chime::Parallel` / `Chime::Cooker`):** Replaced the sequential `@@active_pool` fallback with mutex-guarded `@@pool` reuse for `-Dexecution_context`, resolved `--preset` options before cooking to file in `cook_buffer_to_file`, and rejected colliding destination paths before parallel cooking.
* **Deduplicator edge cases (`Chime::Deduplicator`):** Returned `0.0` when only one acoustic vector has zero norm and handled anti-phase stereo cancellation (`L = -R`) cleanly in `acoustic_signature`.

## [0.5.0] - 2026-12-09

### Added
* **MP3 encoding (`Codec::MP3` / `--bitrate`):** Added MP3 encoding via `libmp3lame` (optional opt-out via `-Dwithout_mp3lame`), configurable `--bitrate`, MP3 encoder-delay padding awareness in `Checker`, and `spec/mp3_encode_spec.cr`.
* **Mastering DSP presets & transforms:** Added `Presets` (`radio_clean`, `radio_gritty`, `sfx_punch`, custom YAML presets), `Transforms::Filter.lowpass` & `peaking_eq` (`--lowpass`, `--eq`), `Transforms::Compressor` (`--compress`, `--compress-mode rms|peak`), `Transforms::Pitch` (`--pitch`), `Transforms::Slice`, and `Transforms::Loop.with_preroll` (`--loop-preroll-ms`).
* **Glob-based budgets & Godot 4 randomizer upgrades:** Added `BudgetConfig` glob-rule resolution, `loop_globs` support across `Checker` and `Godot::ImportEnforcer`, and `group_suffix_regex` / explicit weights in `Godot::RandomizerEmitter`.

## [0.4.0] - 2026-12-09

### Added
* **4× oversampled true-peak limiting & iterative LUFS convergence:** `Transforms::Normalize.limit` now limits against 4× oversampled true peaks by default (`true_peak: true`), `Transforms::Normalize.normalize_lufs` iterates up to `max_iterations = 4` to converge transient SFX to `target_lufs` within `tolerance_lu = 0.25`, and `Cooker.cook_file` applies automatic post-encode OGG headroom backoff (`true_peak_limit`, `auto_headroom`, `--no-true-peak-limit`, `--no-auto-headroom`).

### Changed
* **Default MP3 decoding:** Link `libmpg123` by default for out-of-the-box MP3 PCM decoding and transcoding (replacing `-Dwith_mpg123` opt-in with `-Dwithout_mpg123` opt-out).

### Fixed
* Added shared `Codec::PCM` helpers (`src/chime/codec/pcm.cr`), deterministic 24-bit dithered WAV/AIFF round-trips, and WAV/AIFF overflowing sample-count `FormatError` rejection.
* Fixed 64-bit unaligned reads and multi-byte unary runs in `Codec::FLAC::BitReader` and preserved embedded WAV `smpl` loop markers in `Chime.analyze_file`.
* Added LUT-accelerated `Transforms::Resample`, corrupt-audio handling in `Godot::ImportEnforcer`, and validation for negative durations and non-positive `highpass_hz` in `Manifest.load`.

## [0.3.1] - 2026-12-08

### Fixed
* `Codec::FLAC`: Added 64-bit bit-reader support and fixed 33-bit `read_bits_i64` sign extension on 32-bit joint-stereo side channels.
* `Codec::MP3`, `Checker`, and `Deduplicator`: Exposed `MP3.decode_supported?`, reported structured `chime.mp3_decode_unavailable` warnings instead of crashing without `-Dwith_mpg123`, and skipped undecodable MP3 files in deduplication.
* `Manifest#check`: Honored per-set `budgets.strict` overrides cleanly via `all_passed`.
* `Analyzer` and `Godot::RandomizerEmitter`: Added `LoopRegion` support to `compute_loop_seam_db` / `Analyzer.analyze`, separated variation groups by subdirectory, filtered non-audio extensions, and made `.tres` writes atomic.

## [0.3.0] - 2026-12-08

### Added
* Pure-Crystal `AIFF` / `AIFC` inspector, decoder (`NONE`, `sowt`, `fl32`/`FL32`), encoder (16/24/32-bit PCM), and `MARK`/`INST` loop markers.
* Pure-Crystal RFC 9639 `FLAC` inspector and full frame decoder (constant, verbatim, fixed, and LPC subframes; independent, left-side, right-side, and mid-side channels; `VORBIS_COMMENT` `LOOPSTART`/`LOOPLENGTH` parsing) with zero external C libraries.
* Pure-Crystal `MP3` frame/Xing/VBRI header inspector, optional `-Dwith_mpg123` (`libmpg123`) PCM decoder, and Godot 4 `.mp3.import` support in `ImportAuditor` and `ImportEnforcer`.
* Standalone `chime.yml` manifest support (`Chime::Manifest`, `chime cook chime.yml`, `chime check chime.yml`) with shared defaults, per-set budgets, and `emit_randomizer`.

## [0.2.0] - 2026-12-08

### Added
* WAV `smpl` chunk and OGG Vorbis `LOOPSTART` / `LOOPLENGTH` loop marker parsing, writing, and preservation across `Cooker.cook_file` (`LoopRegion`, `AudioInfo#loop_region`).
* Game-audio DSP transforms: 2nd-order Butterworth high-pass filter (`Transforms::Filter.highpass`, `--highpass`), raised-cosine fade-in/out (`Transforms::Fade.apply`, `--fade-in`/`--fade-out`), fake-stereo detection and collapse (`Transforms::Channels.fake_stereo?`/`auto_mono`, `--auto-mono`), deterministic TPDF 16-bit WAV dithering (`--dither`), and lookahead envelope limiting in `Transforms::Normalize.limit`.
* Extended signal metrics (`SignalMetrics#loop_seam_db`, `stereo_correlation`, `fake_stereo?`, `loudness_range_lu`) and `Checker` rules (`--max-leading-silence`, `--max-trailing-silence`, `--forbid-fake-stereo`, `--min-phase-correlation`, `--max-loop-seam`, `--max-lra`).
* Expanded `Godot::ImportAuditor` checks (`godot4.audio_importer_mismatch`, `godot4.non_loop_enabled`, `godot4.wav_double_processing`), new `Godot::ImportEnforcer` (`chime godot-imports`), and `Godot::RandomizerEmitter` (`chime godot-randomizer`) for `AudioStreamRandomizer` `.tres` generation.
* Content-based audio deduplicator (`Chime::Deduplicator`, `chime audit-dups`) supporting both exact PCM SHA-256 and cross-format acoustic fingerprint matching.
* Deterministic OGG Vorbis stream serial derivation via SHA-256 of audio payload and encoding settings (with optional explicit `serial` override).
* ITU-R BS.1770-4 4× oversampled polyphase FIR true peak measurement (`SignalMetrics#true_peak_linear`, `SignalMetrics#true_peak_dbtp`) and `Checker::Config#max_true_peak_dbtp` / `--max-true-peak`.
* Post-encode verification readback in `Cooker.cook_file` (`CookOptions#verify_encoded?`, `--no-verify`) with ceiling/clipping warnings when lossy encoding introduces overshoot.
* Multi-core `Chime::Parallel.map` (`-Dexecution_context`), `Chime::Inspector.collect_files` / `inspect_paths`, `Cooker.cook_directory`, and `--jobs` support across `inspect`, `cook`, and `check`.
* Typed `Chime::Target` (`Godot4`), `Chime::Severity` (`Warning`, `Error`), and top-level `Chime::AuditIssue` matching `luster` v0.4 conventions.
* 64-bit IEEE float WAV decoding, RIFF `fact` chunk emission for 32-bit float WAVs, 4 GiB RIFF payload guard, and chained OGG bitstream format mismatch detection.
* GitHub Actions CI workflow (`.github/workflows/ci.yml`).

### Changed
* **Breaking:** `AudioInfo#format` is now typed as `Chime::Format` (serialized as `"wav"`/`"ogg"` in JSON).
* **Breaking:** `Checker::Config#target` is now `Chime::Target?` and `Checker::Issue` is aliased to `Chime::AuditIssue` with typed `Chime::Severity` (`"warning"`/`"error"` in JSON).
* `WAV.inspect` now computes `decoded_ram_bytes` using the actual WAV bit depth instead of hardcoding 16-bit.
* `CookOptions#ceiling_db = nil` (`--no-limiter`) now disables limiting even when `target_lufs` is specified.

## [0.1.0] - 2026-12-07

### Added
* Initial `chime` WAV/OGG Vorbis codec, BS.1770-4 LUFS analyzer, DSP transforms, `Cooker`, `Checker`, Godot 4 `.import` auditor, and CLI (`inspect`, `cook`, `check`).
