# chime

Pure-Crystal WAV, AIFF, FLAC & DSP audio pipeline library and CLI with native `libogg`/`libvorbis` OGG Vorbis support, `libmpg123`/`libmp3lame` MP3 decoding and encoding, ITU-R BS.1770-4 loudness/true-peak/LRA analysis, deterministic OGG & MP3 encoding, acoustic deduplication, `chime.yml` manifests, and **Godot 4** `.import` + `AudioStreamRandomizer` tooling.

## Prerequisites

`chime` links against system `libogg`, `libvorbis`, `libvorbisfile`, `libvorbisenc`, `libmpg123`, and `libmp3lame`:

```sh
# macOS (Homebrew)
brew install libogg libvorbis mpg123 lame

# Debian/Ubuntu
sudo apt-get install libogg-dev libvorbis-dev libmpg123-dev libmp3lame-dev
```

To build without `libmpg123` (keeping pure-Crystal MP3 header inspection and `.mp3.import` auditing while disabling MP3 PCM decoding), pass `-Dwithout_mpg123`.
To build without linking `libmp3lame` (falling back to auto-detected `lame` or `ffmpeg` CLI executables when encoding `.mp3`), pass `-Dwithout_lame`.

## Build & Test

```sh
shards build --release -Dexecution_context
crystal spec
crystal spec -Dexecution_context
```

## CLI Commands

```sh
# Inspect file(s) or directories (WAV, OGG, AIFF, FLAC, MP3) + signal metrics
chime inspect sfx/laser.ogg --metrics --json
chime inspect assets/audio --metrics --jobs 8

# Cook WAV/AIFF/FLAC/MP3 -> high-passed, auto-mono, normalized, loop-crossfaded, deterministic OGG Vorbis
chime cook raw/engine_loop.flac -o cooked/engine_loop.ogg --format ogg --quality 0.6 --sample-rate 44100 --highpass 40 --auto-mono --target-lufs -16 --ceiling -1.0 --trim-silence --loop-crossfade 100

# Radio voice mastering chain with bandpass, peaking EQ, compressor, or declarative preset
chime cook raw/comms.wav -o cooked/comms.ogg --highpass 300 --lowpass 3400 --eq 1800:1.2:3.5 --compress -20:4:5:80:3 --target-lufs -16
chime cook raw/comms.wav -o cooked/comms.ogg --preset radio_clean --target-lufs -16

# Seamless loop mastering with pre-roll wrapping so EQ/compressor/filters/limiter never click at sample 0
chime cook raw/hum_loop.wav -o cooked/hum_loop.ogg --highpass 40 --lowpass 8000 --compress -18:3:10:80:2 --loop-preroll 200 --target-lufs -18

# Pipe raw PCM from an offline synthesizer into chime cook in one pass
synth_tool | chime cook - -o cooked/synth.ogg --input-format f32le --input-rate 48000 --input-channels 2 --target-lufs -16

# Extract dry weapon stems with timestamp-guided backward onset snapping and optional pitch shift
chime slice raw/weapon_take.wav -o stems/shot_01.wav --at 1.45 --window 120 --duration 450 --fade-in 2 --fade-out 15 --pitch-semitones -2

# Cook browser-compatible MP3 (Safari/iOS + Chrome/Firefox) with VBR quality, CBR --bitrate, or --mp3-quality 0..9 (default 3)
chime cook raw/bgm.wav -o cooked/bgm.mp3 --format mp3 --quality 0.7 --target-lufs -16 --ceiling -1.0
chime cook raw/vo.wav -o cooked/vo.mp3 --format mp3 --mono --bitrate 128 --mp3-quality 2 --target-lufs -16 --ceiling -1.0 --trim-silence

# Batch-cook a directory in parallel, or run a standalone chime.yml manifest
chime cook raw/sfx -o cooked/sfx --format ogg --target-lufs -16 --jobs 8
chime cook chime.yml
chime check chime.yml --strict

# Audit audio budgets (CLI flags or per-glob --config), loop conventions, and Godot 4 .import sidecars
chime check assets/audio --sample-rate 44100 --max-peak -0.2 --max-true-peak 0.0 --forbid-clipping --forbid-fake-stereo --max-loop-seam -40 --target godot4 --jobs 8
chime check assets/audio --config budgets.yml --loop-glob "*_loop.*" --loop-glob "ambience/**"

# Enforce or check Godot 4 .ogg.import / .wav.import / .mp3.import sidecar settings (including loop_mode=2/0 on WAV)
chime godot-imports assets/audio --check --loop-glob "*_loop.*"

# Emit Godot 4 AudioStreamRandomizer .tres resources (directory scan with custom regex/suffix or manifest batch mode)
chime godot-randomizer assets/audio/sfx --res-root . --random-pitch 1.1 --group-suffix-regex '[_-](\d+)$' --output-suffix _randomizer
chime godot-randomizer --manifest randomizers.yml --json

# Detect exact PCM or acoustically equivalent duplicates across WAV, AIFF, FLAC, OGG, and MP3
chime audit-dups assets/audio --mode acoustic --jobs 8
```

## MP3 Encoder Delay & Padding

Encoded MP3 outputs include LAME Xing/Info gapless encoder-delay and encoder-padding metadata so `Chime::Inspector`, `Chime::Checker`, and `libmpg123` preserve exact frame counts, durations, and leading/trailing silence measurements (no false failures when `trim_silence` + `trim_pad_ms` are paired with `max_leading_silence_ms` / `max_trailing_silence_ms`). For third-party MP3 files lacking LAME/Lavc gapless tags, `Chime::Checker` automatically accounts for standard 1-frame MPEG padding when evaluating silence budgets.

## Manifest (`chime.yml`)

Manifest fields support `mp3_quality` (`0..9`, default `3`), and numeric float fields accept both integer and decimal YAML scalars (e.g. `target_lufs: -16` or `-16.0`, `auto_loop_crossfade_ms: 80`).

```yaml
version: 1
target: godot4
res_root: ./game
defaults:
  format: ogg
  quality: 0.6
  sample_rate: 44100
  target_lufs: -16.0
  ceiling_db: -1.0
  budgets:
    forbid_clipping: true
sets:
  - name: footsteps
    source: raw/sfx/footsteps
    output: game/assets/audio/footsteps
    auto_mono: true
    emit_randomizer: true
    budgets:
      require_mono: true
      max_leading_silence_ms: 15
```

## Benchmarks & Ecosystem Comparison

Measured on an Apple M5 (10 cores, macOS) across 40 deterministic files (`157.5 s` audio, median of 3 timed runs):

| Workload | `chime` (10T) | Closest CLI Competitors | Result |
| :--- | ---: | :--- | :--- |
| **Container Metadata (B1)** | **15.3 ms** | `soxi` (10T): 47.4 ms · `mediainfo` (1T batch): 219.4 ms · `ffprobe` (10T): 283.6 ms | **14.4×** faster than `mediainfo`, **18.6×** faster than `ffprobe` |
| **BS.1770-4 LUFS + 4× True Peak (B2)** | **67.7 ms** | `ffmpeg ebur128` (10T): 991.4 ms · `rsgain easy -m 10`: 1,159.4 ms | **14.6×** faster than `ffmpeg`, **17.1×** faster than `rsgain` |
| **Full `-16 LUFS` Mastering → MP3 192k (B3b)** | **433.5 ms** (`--no-verify`)<br>**567.8 ms** (default + verify) | `ffmpeg` 2-pass `loudnorm` (10T): 1,964.3 ms · `ffmpeg-normalize` (10T / 1T): 4,713.7 / 13,733.5 ms | **3.5×–4.5×** faster than `ffmpeg`, **24×–32×** faster than `ffmpeg-normalize`; **0.18 LU** (OGG) / **0.36 LU** (MP3) max error vs **1.51 LU** for FFmpeg `loudnorm` |
| **Raw WAV → MP3 192k (B4b)** | **302.1 ms** (`-q 3`) | `lame -b 192` (10T): 325.0 ms · `ffmpeg` (10T): 667.9 ms | Faster than `lame` CLI and **2.2×** faster than `ffmpeg` |
| **Acoustic Deduplication (B5)** | **52.4 ms** | `czkawka_cli music -s CONTENT`: 196.6 ms | **3.75×** faster with **12/12** recall (vs **4/12**) on short SFX |

See [`benchmarks/README.md`](benchmarks/README.md) for the full 12-dimension cross-ecosystem feature matrix (`ffmpeg`, `sox`, `rsgain`, `mediainfo`/`mediaconch`, `ffmpeg-normalize`, `czkawka_cli`, `AudioHit`, `audiosprite`, `Wwise`/`FMOD`, and Python/Rust library stacks), complete B1–B6 tables, and reproduction instructions.
