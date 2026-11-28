#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")" && pwd)"
BUILD_DIR="$ROOT_DIR/build"
APP_BUNDLE="$BUILD_DIR/CanvasDriver.app"
MODCACHE="/tmp/canvasdriver-swift-modcache"

STAGE_APP="/tmp/canvasdriver-stage/CanvasDriver.app"

rm -rf "$STAGE_APP"
mkdir -p "$BUILD_DIR" "$MODCACHE" "$STAGE_APP/Contents/MacOS" "$STAGE_APP/Contents/Resources"

CORE_SOURCES=(
  "$ROOT_DIR/Sources/DisplayMapper.swift"
  "$ROOT_DIR/Sources/HIDParsers.swift"
  "$ROOT_DIR/Sources/PenEngine.swift"
  "$ROOT_DIR/Sources/TouchEngine.swift"
  "$ROOT_DIR/Sources/HIDController.swift"
  "$ROOT_DIR/Sources/Preferences.swift"
  "$ROOT_DIR/Sources/CalibrationWindow.swift"
)

echo "==> Compiling CanvasDriver..."
swiftc \
  -O \
  -module-cache-path "$MODCACHE" \
  -framework AppKit \
  -framework CoreGraphics \
  -framework ApplicationServices \
  -framework IOKit \
  "${CORE_SOURCES[@]}" \
  "$ROOT_DIR/Sources/App.swift" \
  -o "$STAGE_APP/Contents/MacOS/CanvasDriver"

COPYFILE_DISABLE=1 cp -X "$ROOT_DIR/Resources/Info.plist" "$STAGE_APP/Contents/Info.plist"
xattr -cr "$STAGE_APP" 2>/dev/null || true

echo "==> Ad-hoc code signing CanvasDriver.app..."
codesign --force --deep --sign - --identifier com.canvasdriver.dellcanvas "$STAGE_APP"
codesign --verify --deep --strict "$STAGE_APP"

rm -rf "$APP_BUNDLE"
COPYFILE_DISABLE=1 ditto --norsrc --noextattr "$STAGE_APP" "$APP_BUNDLE"

echo "==> Built: $APP_BUNDLE"

if [[ "${1:-}" == "--test" || "${1:-}" == "test" ]]; then
  echo "==> Compiling and running unit tests..."
  TEST_BIN="/tmp/canvasdriver-stage/CanvasDriverTests"
  swiftc \
    -module-cache-path "$MODCACHE" \
    -framework AppKit \
    -framework CoreGraphics \
    -framework ApplicationServices \
    -framework IOKit \
    "${CORE_SOURCES[@]}" \
    "$ROOT_DIR/Tests/DriverTests.swift" \
    -o "$TEST_BIN"
  "$TEST_BIN"
fi
