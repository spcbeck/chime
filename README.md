# chime

Pure-Crystal WAV, AIFF, FLAC & DSP audio pipeline library and CLI with native `libogg`/`libvorbis` OGG Vorbis support, `libmpg123` MP3 decoding/transcoding, ITU-R BS.1770-4 loudness/true-peak/LRA analysis, deterministic OGG encoding, acoustic deduplication, `chime.yml` manifests, and **Godot 4** `.import` + `AudioStreamRandomizer` tooling.

## Prerequisites

`chime` links against system `libogg`, `libvorbis`, `libvorbisfile`, `libvorbisenc`, and `libmpg123`:

```sh
# macOS (Homebrew)
brew install libogg libvorbis mpg123

# Debian/Ubuntu
sudo apt-get install libogg-dev libvorbis-dev libmpg123-dev
```

To build without `libmpg123` (keeping pure-Crystal MP3 header inspection and `.mp3.import` auditing while disabling MP3 PCM decoding), pass `-Dwithout_mpg123`.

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

# Batch-cook a directory in parallel, or run a standalone chime.yml manifest
chime cook raw/sfx -o cooked/sfx --format ogg --target-lufs -16 --jobs 8
chime cook chime.yml
chime check chime.yml --strict

# Audit audio budgets, silence, fake-stereo, phase correlation, loop seams, LRA & Godot 4 .import sidecars
chime check assets/audio --sample-rate 44100 --max-peak -0.2 --max-true-peak 0.0 --forbid-clipping --forbid-fake-stereo --max-loop-seam -40 --target godot4 --jobs 8

# Enforce or check Godot 4 .ogg.import / .wav.import / .mp3.import sidecar settings
chime godot-imports assets/audio --check

# Emit Godot 4 AudioStreamRandomizer .tres resources for variation sets (footstep_01, footstep_02, ...)
chime godot-randomizer assets/audio/sfx --res-root . --random-pitch 1.1

# Detect exact PCM or acoustically equivalent duplicates across WAV, AIFF, FLAC, and OGG
chime audit-dups assets/audio --mode acoustic --jobs 8
```

## Manifest (`chime.yml`)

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
