# Whisper

A small, early macOS menu-bar dictation app written in Swift. It captures speech through a configurable keyboard shortcut, transcribes it locally with `parakeet-cli` / `libparakeet` or `whisper-cli`, and types directly into the focused app (or pastes/copies). It is a personal prototype, not a finished or broadly tested app.

## Run it locally

### Requirements

- A Mac running macOS 13 or later, with Xcode Command Line Tools (including Swift and `xcrun`) and CMake. The Whisper engine and model are separate downloads; this repository does not include them, and inference runs locally without downloading anything.

There are no Swift package dependencies. Build the app with:

```sh
bash scripts/build-app.sh
open dist/Whisper.app
```

To run the core tests:

```sh
swift test --scratch-path .build
```

### Get a local engine and model

I use the upstream [whisper.cpp](https://github.com/ggml-org/whisper.cpp) project (1.9+), which builds both `parakeet-cli` / `libparakeet` and `whisper-cli`.

- **Parakeet TDT 0.6B v3 (recommended on Apple Silicon):** install `whisper.cpp` (via Homebrew or its CMake build) and download a GGML weight file such as `ggml-parakeet-tdt-0.6b-v3-q8_0.bin` (or `q4_k`) from [ggml-org/parakeet-GGUF](https://huggingface.co/ggml-org/parakeet-GGUF). When `libparakeet` and the `ggml` Metal libraries are pinned in the manifest, the app loads the model in-process on Metal, streams live partial words in **Whisper Bar** while you hold the shortcut, and unloads GPU memory after 5 minutes idle.
- **Whisper (`whisper-cli`):** still supported as a subprocess engine with GGML Whisper models (such as `tiny.en`).

On macOS, install Apple's Command Line Tools and CMake first (for example, install CMake from its official distribution or a package manager you trust), then build upstream from source (or install `whisper-cpp` via Homebrew):

```sh
git clone https://github.com/ggml-org/whisper.cpp.git
cd whisper.cpp
sh ./models/download-ggml-model.sh tiny.en
cmake -B build
cmake --build build -j --config Release
```

Keep the engine libraries and model files in place while using the app, or update the manifest paths if you move them. See upstream's [build and model instructions](https://github.com/ggml-org/whisper.cpp#quick-start) for current details. Review the upstream source, build configuration, downloaded model provenance, and anything your package manager installs before building or running it; these commands fetch and build third-party code and model data. I have not independently tested this setup on other Macs.

### Configure local inference

The checked-in `Resources/ApprovedInference.json` is an unapproved template, not a working machine configuration. Before dictation can run, review the inference executable, model, and every native library/backend they use. Fill in the template's schema-1 fields with `approvedForLocalTesting: true`, the absolute `cliPath` and `modelPath`, and an `artifacts` entry for each reviewed executable/model/library containing its absolute `path` and SHA-256 `sha256`. Include dependency `aliases` (each link's `path` and resolved target in `resolvesTo`) and `backendSearchDirectories` where needed. For example, `shasum -a 256 /absolute/path/to/file` prints a file's hash; it does not establish that the file is safe. Inspect the built executable's linked libraries and backend files, and pin all required files before approving. Save the reviewed configuration as `artifacts/ApprovedInference.local.json` (ignored by Git). The build prefers this local file over the unapproved template, so rebuilds retain the machine configuration. You can also set `WHISPER_INFERENCE_MANIFEST` to an explicit manifest path. Rebuild so the manifest is copied into the bundle:

```sh
bash scripts/build-app.sh
```

On launch, the app syncs its configured executable and model paths to the bundled approved manifest and verifies the manifest and hashes before loading `libparakeet` or spawning a CLI process; a missing approval, changed file, or unapproved backend blocks execution. Do not approve files you have not reviewed, and do not copy another machine's paths or approval blindly. This hash-pinning is not a sandbox or a complete security audit.

Grant Microphone permission to record and Accessibility permission for the global shortcut and paste behavior. Hold your configured shortcut (Option–D by default) to dictate; release it to finish recording. Only the selected shortcut is captured. You can switch the recording indicator between **Liquid Pill** (monochrome harmonic waveform) and **Whisper Bar** (adaptive frosted bar with live streaming words on warm Parakeet) from the menu bar **HUD Theme** submenu or **Settings → General → Appearance**. Every shortcut follows the **After transcription** setting: type directly (the default), paste via clipboard, or copy to clipboard. Type directly sends the transcript as keystrokes to whichever app is focused when transcription finishes and never touches the clipboard; when secure input is active (password fields, Secure Keyboard Entry) it copies to the clipboard instead. Paste via clipboard places the transcript on the clipboard and sends Cmd+V. Existing saved delivery preferences are preserved. The app does not press Enter.

Temporary audio and transcript files are stored in private per-user temporary job folders and removed after processing when possible. A crash can leave temporary files until a later cleanup; deletion is not secure erasure. The app is not self-contained: it relies on the separately configured inference files.

## What I've tested

I've only used this on my own Mac. On this machine, I verified the arm64 build with Swift 6.1.2 on macOS 15.7.7, and the core tests have passed. I have not tested it on another Mac, on Intel, or across other macOS versions. Passing core tests and building the app do not establish that live microphone capture, permissions, focus handling, the visual interface, or automatic paste work reliably for other people; those need interactive testing.

## Project status

This is an early prototype. Do not use automatic delivery in sensitive destinations without testing it yourself. See the source and tests for implementation details.
