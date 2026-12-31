#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
# Apple tooling only. This package has no third-party dependencies or build plugins.
export CLANG_MODULE_CACHE_PATH="$PWD/.build/clang-module-cache"
export SWIFTPM_MODULECACHE_OVERRIDE="$PWD/.build/swift-module-cache"
swift build --scratch-path .build -c release
BIN_DIR="$(swift build --scratch-path .build -c release --show-bin-path)"
APP="$PWD/dist/Whisper.app"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN_DIR/Whisper" "$APP/Contents/MacOS/Whisper"
cp Resources/Info.plist "$APP/Contents/Info.plist"
# Keep this machine's reviewed configuration outside tracked source files.
INFERENCE_MANIFEST="${WHISPER_INFERENCE_MANIFEST:-$PWD/artifacts/ApprovedInference.local.json}"
if [[ ! -f "$INFERENCE_MANIFEST" ]]; then
    INFERENCE_MANIFEST="$PWD/Resources/ApprovedInference.json"
fi
cp "$INFERENCE_MANIFEST" "$APP/Contents/Resources/ApprovedInference.json"
COHERE_MANIFEST="${WHISPER_COHERE_MANIFEST:-$PWD/artifacts/ApprovedCohere.local.json}"
rm -f "$APP/Contents/Resources/ApprovedCohere.json"
if [[ -f "$COHERE_MANIFEST" ]]; then
    cp "$COHERE_MANIFEST" "$APP/Contents/Resources/ApprovedCohere.json"
fi
/usr/bin/xcrun swiftc scripts/generate-icon.swift -o .build/generate-icon
.build/generate-icon "$PWD/.build/Whisper.iconset"
/usr/bin/iconutil -c icns .build/Whisper.iconset -o "$APP/Contents/Resources/Whisper.icns"
/usr/bin/plutil -lint "$APP/Contents/Info.plist"
SIGNING_IDENTITY="-"
if [[ "$(security find-identity -p codesigning)" == *'"Whisper Local Signing"'* ]]; then
    SIGNING_IDENTITY="Whisper Local Signing"
fi
/usr/bin/codesign --force --sign "$SIGNING_IDENTITY" "$APP"
/usr/bin/codesign --verify --strict "$APP"
printf '\nBuilt %s (signed with: %s)\n' "$APP" "$SIGNING_IDENTITY"
printf 'Not notarized. Existing inference artifacts are hash-pinned for approved local testing.\n'
