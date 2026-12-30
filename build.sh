#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")" && pwd)"
APP_NAME="FullView Cam"
BUNDLE_DIR="$ROOT_DIR/${APP_NAME}.app"
CONTENTS_DIR="$BUNDLE_DIR/Contents"
MACOS_DIR="$CONTENTS_DIR/MacOS"
RESOURCES_DIR="$CONTENTS_DIR/Resources"
BUILD_TMP="$ROOT_DIR/.build_tmp"

MODULE_CACHE="$ROOT_DIR/.build_cache/module-cache"
rm -rf "$BUNDLE_DIR" "$BUILD_TMP"
mkdir -p "$MACOS_DIR" "$RESOURCES_DIR" "$MODULE_CACHE"

echo "1/4 Generating app icon..."
swift -module-cache-path "$MODULE_CACHE" "$ROOT_DIR/make_icon.swift" "$RESOURCES_DIR/AppIcon.icns"

echo "2/4 Compiling Swift sources..."
swiftc \
    -O \
    -module-cache-path "$MODULE_CACHE" \
    -target arm64-apple-macosx14.0 \
    -swift-version 5 \
    -framework AppKit \
    -framework SwiftUI \
    -framework AVFoundation \
    -framework CoreMedia \
    -framework CoreVideo \
    -framework CoreImage \
    -framework Vision \
    -framework UniformTypeIdentifiers \
    "$ROOT_DIR/Sources/Models.swift" \
    "$ROOT_DIR/Sources/SensorMapStitcher.swift" \
    "$ROOT_DIR/Sources/CameraManager.swift" \
    "$ROOT_DIR/Sources/CameraPreviewView.swift" \
    "$ROOT_DIR/Sources/SensorMapView.swift" \
    "$ROOT_DIR/Sources/ContentView.swift" \
    "$ROOT_DIR/Sources/FullViewCamApp.swift" \
    -o "$MACOS_DIR/FullViewCam"

echo "3/4 Packaging bundle metadata..."
cp "$ROOT_DIR/Resources/Info.plist" "$CONTENTS_DIR/Info.plist"

echo "4/4 Ad-hoc signing with camera entitlement..."
codesign --force --deep --sign - --entitlements "$ROOT_DIR/Resources/entitlements.plist" "$BUNDLE_DIR"

rm -rf "$BUILD_TMP"
echo "Done: $BUNDLE_DIR"
