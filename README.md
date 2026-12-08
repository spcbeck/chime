# chime

Pure-Crystal WAV & DSP audio pipeline library and CLI with native `libogg`/`libvorbis` OGG Vorbis support and **Godot 4** `.import` auditing.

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
```

## CLI Commands

```sh
# Inspect metadata + signal metrics (peak, RMS, BS.1770 LUFS, DC, silence)
chime inspect sfx/laser.ogg --metrics --json

# Cook WAV -> normalized, trimmed, loop-crossfaded OGG Vorbis
chime cook raw/engine_loop.wav -o cooked/engine_loop.ogg --format ogg --quality 0.6 --sample-rate 44100 --target-lufs -16 --ceiling -1.0 --trim-silence --loop-crossfade 100

# Audit audio budgets & Godot 4 .ogg.import / .wav.import sidecars
chime check assets/audio --sample-rate 44100 --max-peak -0.2 --forbid-clipping --target godot4
```
