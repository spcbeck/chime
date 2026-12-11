# Chime Ecosystem Comparison & Benchmarks

This document compares **`chime` (Crystal)** against the closest audio CLI tools, libraries, and game-audio pipelines in other ecosystems (**C, C++, Python, Rust, Node.js**), followed by reproducible wall-clock and accuracy benchmarks run on an Apple M5 (10 cores).

---

## 1. Cross-Ecosystem Feature Comparison

### Turnkey CLI Tools

| Capability | **`chime`** (Crystal) | **`ffmpeg` / `ffprobe`** (C) | **`sox`** (C) | **`rsgain`** (C++) | **`mediainfo` + `mediaconch`** (C++) | **`ffmpeg-normalize`** (Python) | **`czkawka_cli`** (Rust) | **`AudioHit`** (Rust, wraps SoX) | **`audiosprite`** (Node.js, wraps FFmpeg) | **`Wwise` / `FMOD` CLI** (C++ Middleware) |
| :--- | :--- | :--- | :--- | :--- | :--- | :--- | :--- | :--- | :--- | :--- |
| **Distribution** | Single compiled binary (+ system `libogg`/`vorbis`/`mpg123`/`lame`) | Single binary + shared libs | Single binary + codec libs | Single binary + FFmpeg/TagLib | Native CLI binaries | Python CLI (`pip`/`uv`) wrapping `ffmpeg` | Single Rust binary | Rust binary wrapping `sox` | npm package wrapping `ffmpeg` | Heavyweight proprietary GUI + CLI suite |
| **Formats (Audio)** | Decode: WAV, AIFF, FLAC, OGG, MP3<br>Encode: WAV, AIFF, OGG, MP3, raw PCM stdin | Almost every audio & video format | WAV, AIFF, FLAC, OGG, MP3 (via `libmad`/`lame`) | Scans & tags FLAC, OGG, Opus, MP3, MP4, WAV, AIFF, etc. | Inspects nearly all media containers | Any FFmpeg-supported container/codec | Scans audio/media files | WAV / SoX formats | Outputs WebM, MP3, OGG, AC3, M4A, etc. | Imports WAV; encodes proprietary banks |
| **Deterministic Lossy Output** | Yes (SHA-256 OGG serial, deterministic MP3 Xing/LAME gapless metadata) | Partial (`-bitexact` / explicit flags) | No | N/A (tagger only) | N/A (read-only) | Inherits FFmpeg | N/A (read-only) | No | No | Bank builds deterministic with config |
| **BS.1770-4 LUFS & 4× True Peak** | Built-in (integrated LUFS, LRA, 4× oversampled dBTP, iterative SFX convergence) | `ebur128` + 2-pass `loudnorm` | No native BS.1770-4 LUFS (RMS/peak only) | Yes (`libebur128`, track/album RG2) | No | Yes (2-pass FFmpeg `loudnorm` / RMS / peak) | No | No | No | Yes (middleware loudness metering & norm) |
| **Mastering DSP Chain** | HPF, LPF, multi-band peaking EQ, RMS/peak compressor, presets, pitch shift, fades | Extensive (`aresample`, `highpass`, `equalizer`, `acompressor`, etc.) | Extensive (`highpass`, `rate`, `compand`, `pitch`, `silence`, `norm`) | No (ReplayGain gain metadata only) | No | Pre/post FFmpeg filter strings (`-prf`, `-pof`) | No | Trim silence, fades, pitch transpose, sample chains | Concatenation + silence gaps | Full middleware DSP graph & effects |
| **Onset-Snapped Stem Slicing** | Yes (`chime slice --at ... --window ...`) | Manual `-ss`/`-t` (no onset snap) | Manual `trim` (no onset snap) | No | No | No | No | Fixed-grid / threshold splitting | Sprite cues only | Manual / DAW |
| **Seamless Loop Tooling** | Loop pre-roll (`--loop-preroll`), equal-power loop crossfade, loop seam dB metric, WAV `smpl` / OGG `LOOPSTART`+`LOOPLENGTH` / AIFF `MARK`+`INST` | Manual filtergraph; does not preserve `smpl` / `LOOPSTART` consistently | Manual splice; no `smpl` / `LOOPSTART` preservation | No | Reports basic metadata only | No | No | No | No | Yes (native engine loop regions) |
| **Fake-Stereo Detection & Auto-Mono** | Built-in (`--auto-mono`, `--forbid-fake-stereo`, stereo correlation) | Manual `pan` / `astats` scripting | Manual `remix` / `stats` scripting | Dual-mono RG option (`-d`), no collapse | No | Dual-mono option, no collapse | No | No | No | Platform channel conversion |
| **Post-Encode Verification & Headroom Backoff** | Built-in by default (decodes lossy output, backs off limiter ceiling on overshoot) | Manual second script pass | No | N/A | N/A | Optional `--verify` check (no auto-backoff) | N/A | No | No | Bank profiling only |
| **Declarative Pipeline Manifest** | Yes (`chime.yml` with defaults, per-set DSP, presets, budgets, randomizers) | No (shell scripts) | No (shell scripts) | Preset `.ini` files for RG2 scanning | XML policy files (`mediaconch` validation only) | JSON preset files | No | No | CLI flags -> JSON sprite map | Proprietary XML/JSON project files |
| **CI Audio Budget Linter** | Yes (`chime check`, per-glob YAML budgets, RAM/disk, LUFS, dBTP, silence, seam, clipping) | Manual `ffprobe` + `ebur128` parsing | Manual `sox --stat` scripting | No | Yes (`mediaconch` XML policy checks for archival/broadcast) | No | No | No | No | Middleware profiler / build warnings |
| **Acoustic Deduplication** | Yes (`chime audit-dups --mode exact\|acoustic`, cross-format WAV/OGG/MP3/FLAC/AIFF) | No | No | No | No | No | Yes (`dup` BLAKE3 exact, `music` Chromaprint/tags) | No | No | No |
| **Godot 4 Engine Integration** | Native (`.import` auditor & enforcer, `AudioStreamRandomizer` `.tres` emission) | No | No | No | No | No | No | No | HTML5/Howler JSON sprites | Unreal / Unity / custom integrations (not Godot native) |
| **Native Multi-Core Batching** | Yes (`--jobs N` via `-Dexecution_context` thread pool) | Single-file per process (multi-threaded codecs/filters internally) | Single-file per process | `easy` mode parallelizes per album directory (`-m N`) | Batch CLI args (single-process) | Sequential file loop in Python | Native Rust thread pool (`-T N`) | Parallel/SoX subprocesses | Sequential/batch FFmpeg | Native multi-core bank builds |

### Library Stacks (for Custom In-House Pipelines)

When teams do not find a turnkey CLI that fits, they typically build custom scripts out of libraries:
* **Python (`pedalboard` + `pyloudnorm` + `soundfile`):** Great for rapid prototyping, VST3/AU plugin hosting (`pedalboard`), and ML-assisted audio workflows, at the cost of Python runtime distribution and slower cold starts in CI.
* **Rust (`symphonia` + `ebur128` + `hound` + `rayon`):** Closest systems-language building blocks if you want to write a single static binary from scratch; requires writing your own DSP chain, loop marker handling, manifest parser, acoustic dedup, and engine sidecar tooling.

---

## 2. Ecosystem Trade-offs & When to Use What

* **Use `chime`** when you want an all-in-one, fast, deterministic CLI and CI gate tailored to **game audio (especially Godot 4)**: single-pass mastering + iterative LUFS convergence + 4× true-peak limiting + loop preservation + fake-stereo collapse + budget linting + cross-format SFX deduplication + `.import`/`.tres` generation.
* **Use `ffmpeg` / `ffprobe`** when you need **video muxing, exotic codecs** (Opus, AAC, AC-3, Atmos, WebM), or streaming protocols that `chime` intentionally does not touch.
* **Use `sox`** for ad-hoc interactive **sound-design experiments** (reverb, chorus, overdrive, spectrogram plotting, arbitrary effect chaining).
* **Use `rsgain`** for **lossless ReplayGain 2.0 metadata tagging** across personal music collections where modifying PCM/re-encoding is undesirable.
* **Use `mediainfo` + `mediaconch`** for **broadcast or archival preservation QA** (Matroska/FFV1/MXF container conformance).
* **Use `czkawka_cli`** for **whole-disk media cleanup** across images, videos, archives, and full-length music tracks.
* **Use `Wwise` / `FMOD`** when your game needs **runtime interactive music stems, RTPC parameter modulation, occlusion/reverb buses, or live profiling** inside the engine—areas beyond an offline asset-cooking CLI.

---

## 3. Benchmark Environment & Methodology

* **Hardware / OS:** Apple M5 (10 CPU cores, `aarch64-apple-darwin25.6.0`)
* **Tool Versions (from `benchmarks/results.json`):**
  * `chime 0.6.2` (Crystal `1.22.3`, `--release -Dexecution_context`)
  * `ffmpeg` / `ffprobe 9.1`
  * `sox 14.4.2_6`
  * `rsgain 3.8` (`libebur128 1.2.6`, `libav*`, `TagLib 2.3.2`)
  * `mediainfo 26.10` (`MediaInfoLib v26.10`)
  * `czkawka_cli 12.0.2`
  * `ffmpeg-normalize 1.46.2` (Python `3.15.2` via `uv`)
  * `oggenc` (`vorbis-tools 1.4.3`), `lame` (`LAME 64bits 4.0`), `flac 1.5.0`
* **Deterministic Corpora (`40` files per corpus, `157.5 s` total WAV audio):**
  * `corpus_wav/`: 40 synthetic 48 kHz 16-bit WAVs (2.5–5.5 s each, 70% stereo including dual-mono fake stereo, 30% mono, 120 ms leading/trailing near-silence on non-loops, `*_loop.wav` assets).
  * `corpus_mixed/`: 40 files split evenly across WAV, OGG (q=0.6), MP3 (192 kbps), and FLAC.
  * `corpus_dups/`: 40 mixed WAV/OGG/MP3 files containing 28 unique tracks, 6 byte-exact duplicates, and 6 cross-format acoustic duplicates (same synthesized audio encoded across different formats/bitrates).
* **Protocol:** 1 unmeasured warmup pass (warms OS filesystem cache) followed by **3 timed runs** (`Time.instant`). Output directories and `czkawka_cli` caches (`-H`) are cleared before each run. Reported metric is the **median** (`min–max` recorded in `benchmarks/results.json`).
* **Parallelism Fairness:** Tools with native multi-file parallelism (`chime`, `rsgain easy`, `czkawka_cli`) are run natively at `1T` and `10T`. Single-file CLI tools (`ffprobe`, `soxi`, `ffmpeg`, `sox`, `oggenc`, `lame`, `ffmpeg-normalize`) are tested both **1-worker (`1T`)** and **10-worker multi-process fan-out (`10T`)** driven by the Crystal harness.
* **Important Apples-to-Apples Notes:**
  1. **FFmpeg `libvorbis` availability:** Homebrew's `ffmpeg 9.1` bottle omits `libvorbis` (retaining only the experimental native `vorbis` encoder alongside `libmp3lame` and `libopus`). Therefore, `ffmpeg` and `ffmpeg-normalize` are benchmarked against `chime` on **MP3 192 kbps CBR (`libmp3lame`)** in B3b and B4b, while `sox` and `oggenc` (both linking `libvorbis`) are benchmarked against `chime` on **OGG Vorbis q=0.6 (`-q 6`)** in B3a and B4a.
  2. **LAME quality preset:** `chime` defaults to LAME `-q 3` (`--mp3-quality 3`), matching both LAME's and FFmpeg's default quality level, and exposes `--mp3-quality 0..9`. B4b benchmarks both `-q 3` (default) and `-q 2` for `chime` and `lame`.
  3. **Post-encode verification & `SignalMetrics`:** By default, `chime cook` decodes the encoded lossy output to verify peaks and back off headroom if needed; B3b reports both default and `--no-verify --no-auto-headroom`. Even with `--no-verify`, `chime cook` still computes full `SignalMetrics` (`Analyzer.analyze`) on every cooked buffer to populate its JSON `CookResult`.

---

## 4. Benchmark Results (`40` files / `157.5 s` audio)

### B1 — Container Metadata Inspection (`corpus_mixed`: 40 WAV/OGG/FLAC/MP3)

| Tool & Mode | Parallelism | Threads | Median (ms) | Range (ms) | Throughput | Realtime | vs `chime` (10T) |
| :--- | :--- | ---: | ---: | :---: | ---: | ---: | ---: |
| **`chime inspect --json`** | native | **10** | **15.3** | 14.6–15.3 | **2,622.9 files/s** | **10,327.7×** | **1.0×** |
| **`chime inspect --json`** | native | **1** | **16.6** | 15.8–18.6 | 2,410.3 files/s | 9,490.7× | 1.09× slower |
| `soxi` | harness-fanout | 10 | 47.4 | 46.3–47.7 | 843.2 files/s | 3,319.9× | 3.1× slower |
| `mediainfo --Output=JSON` (batch) | single-process | 1 | 219.4 | 190.3–230.6 | 182.3 files/s | 718.0× | 14.4× slower |
| `soxi` | single-process | 1 | 271.4 | 248.8–359.4 | 147.4 files/s | 580.4× | 17.8× slower |
| `ffprobe json` | harness-fanout | 10 | 283.6 | 282.9–569.0 | 141.1 files/s | 555.4× | 18.6× slower |
| `ffprobe json` | single-process | 1 | 2,341.6 | 2,320.2–2,345.4 | 17.1 files/s | 67.3× | 153.5× slower |

*Takeaway:* `chime inspect` parses WAV, AIFF, FLAC, MP3, and OGG headers in a single native process without spawning per-file subprocesses, completing 40 mixed files in **15.3 ms** (**18.6× faster** than 10-worker `ffprobe` and **14.4× faster** than batch `mediainfo`).

---

### B2 — BS.1770-4 LUFS + True-Peak Analysis (`corpus_wav`: 40 WAVs)

| Tool & Mode | Parallelism | Threads | Median (ms) | Range (ms) | Throughput | Realtime | vs `chime` (10T) |
| :--- | :--- | ---: | ---: | :---: | ---: | ---: | ---: |
| **`chime inspect --metrics --json`** | native | **10** | **67.7** | 67.6–75.2 | **591.0 files/s** | **2,326.9×** | **1.0×** |
| **`chime inspect --metrics --json`** | native | **1** | **266.8** | 251.5–273.7 | 149.9 files/s | 590.4× | 3.9× slower |
| `ffmpeg ebur128=peak=true` | harness-fanout | 10 | 991.4 | 600.5–1,745.8 | 40.3 files/s | 158.9× | 14.6× slower |
| `rsgain easy -m 10` (scan-only preset) | native | 10 | 1,159.4 | 1,158.3–1,235.8 | 34.5 files/s | 135.9× | 17.1× slower |
| `rsgain custom -s s -t` (scan-only) | single-process | 1 | 1,175.8 | 1,123.2–1,608.2 | 34.0 files/s | 133.9× | 17.4× slower |
| `rsgain easy -m 1` (scan-only preset) | native | 1 | 2,744.9 | 2,644.2–3,120.8 | 14.6 files/s | 57.4× | 40.6× slower |
| `ffmpeg ebur128=peak=true` | single-process | 1 | 4,610.9 | 2,743.9–5,200.3 | 8.7 files/s | 34.2× | 68.1× slower |

*Takeaway:* `chime` scans all 40 WAVs in **67.7 ms** (2,327× realtime) while simultaneously computing integrated LUFS, LRA, 4× oversampled true peak, sample peak, RMS, DC offset, clipping count, leading/trailing silence, stereo correlation, and loop seam dB. Notice `rsgain easy` only parallelizes across *directories* (albums), so on a single directory `rsgain easy -m 10` matches single-process `rsgain custom` (~1.16 s).

---

### B3a — Batch DSP + Peak Normalization → OGG Vorbis q=0.6 (`40 WAV → 44.1 kHz OGG`)

Pipeline: 40 Hz high-pass → 44.1 kHz resample → silence trim (-60 dBFS) → -1.0 dBFS peak norm → OGG q=0.6 (`-C 6`).

| Tool & Mode | Parallelism | Threads | Median (ms) | Range (ms) | Throughput | Realtime | vs `chime` |
| :--- | :--- | ---: | ---: | :---: | ---: | ---: | ---: |
| **`chime cook`** (`--no-verify --no-auto-headroom`) | native | **10** | **384.2** | 361.0–391.5 | **104.1 files/s** | **410.0×** | **1.0×** |
| `sox` (`highpass 40 rate 44100 silence ... norm -1`) | harness-fanout | 10 | 445.2 | 435.6–447.3 | 89.9 files/s | 353.8× | 1.16× slower |
| **`chime cook`** (`--no-verify --no-auto-headroom`) | native | **1** | **1,148.0** | 1,115.9–1,174.1 | 34.8 files/s | 137.2× | **1.0× (1T)** |
| `sox` (`highpass 40 rate 44100 silence ... norm -1`) | single-process | 1 | 3,839.7 | 3,631.2–3,957.3 | 10.4 files/s | 41.0× | 3.34× slower (1T) |

---

### B3b — Full LUFS Mastering Chain (`40 WAV → 44.1 kHz, HPF 40 Hz, -16 LUFS, -1 dBTP`)

#### Throughput

| Tool & Output | Parallelism | Threads | Median (ms) | Range (ms) | Throughput | Realtime |
| :--- | :--- | ---: | ---: | :---: | ---: | ---: |
| **`chime cook → OGG q=0.6`** (`--no-verify --no-auto-headroom`) | native | **10** | **418.2** | 373.8–471.1 | **95.6 files/s** | **376.6×** |
| **`chime cook → MP3 192k`** (`--no-verify --no-auto-headroom`) | native | **10** | **433.5** | 414.9–575.1 | **92.3 files/s** | **363.3×** |
| **`chime cook → MP3 192k`** (default: 4×TP + verify + auto-headroom) | native | **10** | **567.8** | 491.2–817.4 | **70.4 files/s** | **277.4×** |
| **`chime cook → OGG q=0.6`** (default: 4×TP + verify + auto-headroom) | native | **10** | **673.8** | 519.4–854.9 | **59.4 files/s** | **233.8×** |
| **`chime cook → OGG q=0.6`** (`--no-verify --no-auto-headroom`) | native | 1 | 1,506.3 | 1,467.8–1,668.3 | 26.6 files/s | 104.6× |
| **`chime cook → MP3 192k`** (`--no-verify --no-auto-headroom`) | native | 1 | 1,787.0 | 1,768.3–2,299.3 | 22.4 files/s | 88.1× |
| **`chime cook → MP3 192k`** (default) | native | 1 | 1,875.2 | 1,809.8–2,225.0 | 21.3 files/s | 84.0× |
| `ffmpeg → MP3 192k` (2-pass `loudnorm`, `linear=true`) | harness-fanout | 10 | 1,964.3 | 1,944.5–2,085.1 | 20.4 files/s | 80.2× |
| **`chime cook → OGG q=0.6`** (default) | native | 1 | 2,006.0 | 1,823.8–2,184.5 | 19.9 files/s | 78.5× |
| `ffmpeg-normalize → MP3 192k` (harness-parallel) | harness-fanout | 10 | 4,713.7 | 4,632.2–7,573.5 | 8.5 files/s | 33.4× |
| `ffmpeg → MP3 192k` (2-pass `loudnorm`) | single-process | 1 | 10,089.5 | 9,157.6–10,246.3 | 4.0 files/s | 15.6× |
| `ffmpeg-normalize → MP3 192k` (native batch CLI) | single-process | 1 | 13,733.5 | 11,817.9–15,869.1 | 2.9 files/s | 11.5× |

*Note:* On identical MP3 192 kbps output (`--no-verify`), `chime` (10T: **433.5 ms**) is **4.5× faster** than 10-worker 2-pass `ffmpeg` (**1,964.3 ms**) and **10.9× faster** than 10-worker `ffmpeg-normalize` (**4,713.7 ms**) — and **31.7× faster** than `ffmpeg-normalize`'s native sequential CLI (**13,733.5 ms**). Even with full post-encode verification + auto-headroom enabled (**567.8 ms**), `chime` is **3.5× faster** than 10-worker `ffmpeg` and **24.2× faster** than `ffmpeg-normalize`.

#### B3b Loudness & True-Peak Accuracy (Target: `-16.0 LUFS`, Ceiling: `-1.0 dBTP`)

| Tool & Output | Files | Mean LUFS | Range (LUFS) | Max \|Error\| (LU) | Max True Peak (dBTP) | Clipping Files |
| :--- | ---: | ---: | :---: | ---: | ---: | ---: |
| **`chime OGG` (default)** | 40 | **-15.96** | -16.07 .. -15.82 | **0.18** | -1.60 | 0 |
| **`chime MP3` (default)** | 40 | **-16.27** | -16.36 .. -16.26 | **0.36** | -1.81 | 0 |
| **`chime MP3` (`--no-verify --no-auto-headroom`)** | 40 | **-16.27** | -16.36 .. -16.26 | **0.36** | -1.81 | 0 |
| `ffmpeg MP3` (2-pass `loudnorm`) | 40 | -15.58 | -16.31 .. -14.49 | 1.51 | -1.34 | 0 |
| `ffmpeg-normalize MP3` | 40 | -15.57 | -16.31 .. -14.49 | 1.51 | -1.23 | 0 |

*Takeaway:* Because FFmpeg's `loudnorm` filter relies on 3-second sliding loudness windows and switches modes on short transient SFX (2.5–5.5 s), it drifted by up to **1.51 LU** from `-16.0 LUFS`. `chime`'s iterative LUFS convergence stayed within **0.18 LU** (OGG) and **0.36 LU** (MP3).

---

### B4 — Pure Codec Throughput (`40 WAVs`, minimal DSP)

#### B4a — WAV → OGG Vorbis q=0.6 / q=6 (`libvorbis`)

| Tool & Mode | Parallelism | Threads | Median (ms) | Range (ms) | Throughput | Realtime |
| :--- | :--- | ---: | ---: | :---: | ---: | ---: |
| `sox -C 6` | harness-fanout | 10 | **750.0** | 701.4–754.8 | 53.3 files/s | 210.0× |
| **`chime cook` (raw OGG q=0.6)** | native | 10 | **905.9** | 814.4–1,519.2 | 44.2 files/s | 173.9× |
| `oggenc -Q -q 6` | harness-fanout | 10 | 1,856.6 | 1,567.6–3,208.5 | 21.5 files/s | 84.8× |
| **`chime cook` (raw OGG q=0.6)** | native | 1 | **2,760.7** | 2,303.7–3,091.4 | 14.5 files/s | 57.1× |
| `sox -C 6` | single-process | 1 | 3,017.3 | 2,881.6–3,077.4 | 13.3 files/s | 52.2× |
| `oggenc -Q -q 6` | single-process | 1 | 4,108.6 | 3,524.7–5,567.2 | 9.7 files/s | 38.3× |

#### B4b — WAV → MP3 192 kbps CBR (`libmp3lame`)

| Tool & Mode | Parallelism | Threads | Median (ms) | Range (ms) | Throughput | Realtime |
| :--- | :--- | ---: | ---: | :---: | ---: | ---: |
| **`chime cook` (raw MP3 192k, default `-q 3`)** | native | **10** | **302.1** | 301.2–304.9 | **132.4 files/s** | **521.4×** |
| `lame --silent -b 192` (default `-q 3`) | harness-fanout | 10 | 325.0 | 316.2–483.0 | 123.1 files/s | 484.6× |
| **`chime cook` (raw MP3 192k, `--mp3-quality 2`)** | native | 10 | 628.8 | 594.5–841.4 | 63.6 files/s | 250.5× |
| `lame --silent -q 2 -b 192` | harness-fanout | 10 | 643.9 | 620.6–648.0 | 62.1 files/s | 244.6× |
| `ffmpeg -c:a libmp3lame -b:a 192k` | harness-fanout | 10 | 667.9 | 619.9–723.4 | 59.9 files/s | 235.8× |
| `lame --silent -b 192` (default `-q 3`) | single-process | 1 | **1,277.3** | 1,166.5–1,302.0 | 31.3 files/s | 123.3× |
| **`chime cook` (raw MP3 192k, default `-q 3`)** | native | 1 | 1,464.4 | 1,401.8–1,506.4 | 27.3 files/s | 107.6× |
| `lame --silent -q 2 -b 192` | single-process | 1 | 2,163.0 | 2,160.3–2,444.1 | 18.5 files/s | 72.8× |
| **`chime cook` (raw MP3 192k, `--mp3-quality 2`)** | native | 1 | 2,702.9 | 2,551.4–2,871.1 | 14.8 files/s | 58.3× |
| `ffmpeg -c:a libmp3lame -b:a 192k` | single-process | 1 | 3,119.3 | 2,995.9–3,172.2 | 12.8 files/s | 50.5× |

*Takeaway:* With `-q 3` as the default (matching LAME and FFmpeg), `chime` (10T: **302.1 ms**, **521.4× RT**) beats both 10-worker `lame` (**325.0 ms**) and 10-worker `ffmpeg` (**667.9 ms**, **2.2× faster**), even while still computing full `SignalMetrics` (`Analyzer.analyze`). Passing `--mp3-quality 2` trades ~2× CPU time for LAME's slower `-q 2` psychoacoustic search (**628.8 ms** vs `lame -q 2` **643.9 ms**).

---

### B5 — Duplicate & Acoustic Similarity Detection (`corpus_dups`: 40 mixed files, 12 seeded pairs)

`corpus_dups` contains **6 byte-exact duplicate pairs** and **6 cross-format acoustic duplicate pairs** (WAV/OGG/MP3 re-encodes).

| Tool & Mode | Parallelism | Threads | Median (ms) | Range (ms) | Recall (Groups Found) |
| :--- | :--- | ---: | ---: | :---: | :--- |
| **`chime audit-dups --mode exact`** | native | **10** | **40.5** | 39.5–43.9 | **6 / 6** exact pairs (decoded PCM SHA-256) |
| **`chime audit-dups --mode acoustic`** | native | **10** | **52.4** | 52.0–63.1 | **12 / 12** pairs (`6/6` exact + `6/6` cross-format, 0 false positives) |
| `czkawka_cli dup` (BLAKE3, cache off) | native | 10 | 155.0 | 154.2–156.1 | **6 / 6** exact pairs (file-hash only) |
| `czkawka_cli dup` (BLAKE3, cache off) | native | 1 | 158.4 | 151.5–159.5 | **6 / 6** exact pairs (file-hash only) |
| **`chime audit-dups --mode acoustic`** | native | 1 | 178.0 | 163.4–179.7 | **12 / 12** pairs (`6/6` exact + `6/6` cross-format) |
| **`chime audit-dups --mode exact`** | native | 1 | 190.6 | 177.2–190.7 | **6 / 6** exact pairs |
| `czkawka_cli music -s CONTENT -l 1.5` | native | 10 | 196.6 | 181.1–204.0 | **4 / 12** pairs (`2/6` exact + `2/6` cross-format) |
| `czkawka_cli music -s CONTENT -l 1.5` | native | 1 | 320.2 | 320.0–377.2 | **4 / 12** pairs (`2/6` exact + `2/6` cross-format) |

*Takeaway:* `chime audit-dups --mode exact` (**40.5 ms** at 10T) is **3.8× faster** than `czkawka_cli dup` (**155.0 ms**) while hashing decoded PCM rather than container bytes. For cross-format acoustic matching on short 2.5–5.5 s game SFX, `chime audit-dups --mode acoustic` (**52.4 ms**) is **3.75× faster** than `czkawka_cli music -s CONTENT` (**196.6 ms**) and achieves **12 / 12** recall (vs **4 / 12**) with zero false positives.

---

### B6 — End-to-End Game-Audio Pipeline (`chime.yml` + Godot 4 Strict Audit, 40 WAVs)

No single competitor tool covers this combined workflow natively:

| Step | Threads | Median (ms) | Range (ms) | Throughput | Realtime | What It Performs |
| :--- | ---: | ---: | :---: | ---: | ---: | :--- |
| **`chime cook chime.yml`** | **10** | **1,384.3** | 944.5–3,692.1 | 28.9 files/s | 113.8× | YAML manifest, HPF, 44.1 kHz resample, auto-mono, silence trim, loop crossfade, -16 LUFS, 4× true-peak limit, post-encode verify + auto-headroom, OGG encode, `AudioStreamRandomizer` `.tres` emission |
| **`chime check chime.yml --strict`** | **10** | **1,292.9** | 884.6–1,486.2 | 30.9 files/s | 121.8× | Full signal decode & metrics (LUFS, 4× dBTP, clipping, fake stereo) + manifest budget assertions + Godot 4 `.ogg.import` sidecar verification |

---

## 5. Reproducing the Benchmarks

```sh
# 1. Build chime and the benchmark harness in release mode with multi-threading
shards build --release -Dexecution_context
crystal build --release -Dexecution_context benchmarks/run.cr -o bin/chime-bench

# 2. (Optional) Install competitor tools on macOS to include all comparison rows
brew install ffmpeg sox rsgain media-info czkawka vorbis-tools lame flac
uv tool install ffmpeg-normalize

# 3. Run the full suite (40 files/corpus, 1 warmup + 3 timed runs)
./bin/chime-bench --count 40 --runs 3 --json benchmarks/results.json

# Run a quick subset or smaller corpus:
./bin/chime-bench --count 16 --runs 1 --only B1,B2,B5
```
