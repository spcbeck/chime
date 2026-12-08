# chime

Pure-Crystal WAV & DSP audio pipeline library and CLI with native `libogg`/`libvorbis` OGG Vorbis support, ITU-R BS.1770-4 loudness/true-peak/LRA analysis, deterministic OGG encoding, acoustic deduplication, and **Godot 4** `.import` + `AudioStreamRandomizer` tooling.

## Prerequisites

`chime` links against system `libogg`, `libvorbis`, `libvorbisfile`, and `libvorbisenc`:

```sh
# macOS (Homebrew)
brew install libogg libvorbis

# Debian/Ubuntu
sudo apt-get install libogg-dev libvorbis-dev
```

## Build & Test

```sh
shards build --release -Dexecution_context
crystal spec
crystal spec -Dexecution_context
```

## CLI Commands

```sh
# Inspect file(s) or directories + signal metrics (peak, true peak dBTP, RMS, LUFS, LRA, DC, silence)
chime inspect sfx/laser.ogg --metrics --json
chime inspect assets/audio --metrics --jobs 8

# Cook WAV -> high-passed, auto-mono, normalized, loop-crossfaded, deterministic OGG Vorbis
chime cook raw/engine_loop.wav -o cooked/engine_loop.ogg --format ogg --quality 0.6 --sample-rate 44100 --highpass 40 --auto-mono --target-lufs -16 --ceiling -1.0 --trim-silence --loop-crossfade 100

# Batch-cook a directory in parallel (or encode dithered 16-bit WAV without limiter)
chime cook raw/sfx -o cooked/sfx --format ogg --target-lufs -16 --jobs 8
chime cook raw/ambience.wav -o cooked/ambience.wav --format wav --dither --no-limiter

# Audit audio budgets, silence, fake-stereo, phase correlation, loop seams, LRA & Godot 4 .import sidecars
chime check assets/audio --sample-rate 44100 --max-peak -0.2 --max-true-peak 0.0 --forbid-clipping --forbid-fake-stereo --max-loop-seam -40 --target godot4 --jobs 8

# Enforce or check Godot 4 .ogg.import / .wav.import sidecar settings (syncing WAV smpl/OGG loop tags)
chime godot-imports assets/audio --check

# Emit Godot 4 AudioStreamRandomizer .tres resources for variation sets (footstep_01, footstep_02, ...)
chime godot-randomizer assets/audio/sfx --res-root . --random-pitch 1.1

# Detect exact PCM or acoustically equivalent duplicates across WAV and OGG
chime audit-dups assets/audio --mode acoustic --jobs 8
```
