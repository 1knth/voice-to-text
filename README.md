# Whisper

Local macOS menu-bar dictation app written in Swift, with zero Swift package dependencies. Hold a global shortcut to speak, see live captions or a minimal waveform HUD, and deliver the transcript directly into the focused app.

- **Local engines:** warm in-process `libparakeet` (Metal GPU, live streaming words, 5-minute idle unload), optional Cohere Transcribe 2 Nano, or `whisper-cli` fallback
- **Switchable HUD:** **Liquid Pill** (monochrome waveform) or **Whisper Bar** (adaptive light/dark bar with live words)
- **Flexible delivery:** type directly via keystrokes (default), paste via clipboard, or copy only
- **Hash-pinned artifacts:** verifies executable, model, and GGML backend SHA-256 checksums before loading

## Requirements

- macOS 13 or later (Apple Silicon recommended for Metal)
- Xcode Command Line Tools (`swift`, `xcrun`) and CMake (or Homebrew `whisper-cpp`)
- Separately downloaded engine binaries and model weights (not bundled in this repo)

## Quick Start

```sh
# Run core tests
swift test --scratch-path .build

# Build Whisper.app (uses artifacts/ApprovedInference.local.json when present)
bash scripts/build-app.sh
open dist/Whisper.app
```

## Local Engine & Models

Built against upstream [whisper.cpp](https://github.com/ggml-org/whisper.cpp) (1.9+), which provides both Parakeet and Whisper binaries/libraries.

| Engine | Recommended model | Notes |
| --- | --- | --- |
| **Parakeet TDT 0.6B v3** *(recommended)* | `ggml-parakeet-tdt-0.6b-v3-q8_0.bin` or `q4_k` from [ggml-org/parakeet-GGUF](https://huggingface.co/ggml-org/parakeet-GGUF) | Loads `libparakeet` in-process on Metal, streams live words in Whisper Bar, auto-detects 25 languages, unloads after 5 min idle |
| **Cohere Transcribe 2 Nano** *(optional)* | `cohere-transcribe-2.0-nano-Q8_0.gguf` from [handy-computer](https://huggingface.co/handy-computer/cohere-transcribe-2.0-nano-gguf) | Loads `libtranscribe` in-process on Metal, removes filler words, streams live words in Whisper Bar; English-only |
| **Whisper (`whisper-cli`)** | `ggml-tiny.en.bin` (or any GGML Whisper model) | Runs as a subprocess per recording; English-only (`-l en`) |

Build from source (or install `whisper-cpp` via Homebrew):

```sh
git clone https://github.com/ggml-org/whisper.cpp.git
cd whisper.cpp
sh ./models/download-ggml-model.sh tiny.en
cmake -B build
cmake --build build -j --config Release
```

## Local Approval Manifest

The checked-in [Resources/ApprovedInference.json](Resources/ApprovedInference.json) is an unapproved template. To enable local inference:

1. Review your engine binary, model file, linked dylibs (`otool -L`), and GGML backend `.so` files.
2. Compute their SHA-256 digests (`shasum -a 256 /abs/path/to/file`).
3. Save an approved schema-1 manifest to `artifacts/ApprovedInference.local.json` (gitignored), setting:
   - `approvedForLocalTesting: true`
   - `cliPath` and `modelPath` (absolute paths)
   - `artifacts` (every reviewed executable, model, dylib, and backend `.so` with its SHA-256)
   - `aliases` (symlink `path` → `resolvesTo`) and `backendSearchDirectories`
4. Rebuild with `bash scripts/build-app.sh` (or pass `WHISPER_INFERENCE_MANIFEST=/path/to/manifest.json`).

### Adding Cohere Transcribe 2 Nano

1. Download the model and the `macos-arm64-metal` archive from the [transcribe.cpp 0.6.0 release](https://github.com/handy-computer/transcribe.cpp/releases/tag/v0.6.0). Keep its five dylibs in one folder.
2. Write a second approved manifest, `artifacts/ApprovedCohere.local.json`, with `libtranscribe.dylib` as `cliPath`, the GGUF as `modelPath`, and all six files in `artifacts`.
3. Rebuild (or pass `WHISPER_COHERE_MANIFEST=/path/to/manifest.json`), then choose **Settings → Advanced → Engine → Cohere Nano**.

The first load after each build can take around 20 seconds while macOS compiles the engine's Metal shaders.

On launch, Whisper syncs its executable and model paths to the bundled manifest and verifies every hash before loading `libparakeet` or `libtranscribe`, or spawning a CLI process. While the app stays open, a file is hashed again only if it changed on disk. Hash-pinning catches unexpected file changes; it is not a sandbox or security audit.

## Usage & Permissions

Grant **Microphone** and **Accessibility** access in System Settings → Privacy & Security.

- **Dictate:** hold `Option+D` (configurable in Settings) to record; release to finish. Press `Esc` while holding to cancel.
- **HUD theme:** switch between **Liquid Pill** and **Whisper Bar** from the menu bar **HUD Theme** submenu or **Settings → General → Appearance**.
- **Delivery mode** (**Settings → General → Delivery**):
  - **Type directly** *(default)* — sends Unicode keystrokes to the focused app without touching the clipboard (falls back to copy during Secure Keyboard Entry).
  - **Paste via clipboard** — copies the transcript and sends `Cmd+V` (optional plain-text clipboard restore).
  - **Copy to clipboard** — copies only; never presses Enter in any mode.

## Privacy & Status

- Temporary audio and transcript files live in private per-user temp job directories (`0600`) and are removed after each job (not secure erasure; crashes can leave files until next startup cleanup).
- Early personal prototype tested on macOS arm64 (Apple M2). Live microphone capture, focus handling, and automatic delivery have not been broadly tested across other Macs or macOS versions — test before relying on automatic delivery in sensitive destinations.
