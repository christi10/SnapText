#!/bin/bash
set -euo pipefail

APP_NAME="SnapText"
SRC_DIR="$(cd "$(dirname "$0")" && pwd)"
APP_DIR="$SRC_DIR/$APP_NAME.app"
CONTENTS="$APP_DIR/Contents"
MACOS="$CONTENTS/MacOS"
RES="$CONTENTS/Resources"

ARCH="$(uname -m)"

rm -rf "$APP_DIR"
mkdir -p "$MACOS" "$RES"

echo "→ Compiling $APP_NAME for $ARCH-apple-macos13.0"
swiftc -O \
    -target "${ARCH}-apple-macos13.0" \
    -parse-as-library \
    -o "$MACOS/$APP_NAME" \
    "$SRC_DIR/App.swift"

cp "$SRC_DIR/Info.plist" "$CONTENTS/Info.plist"
chmod +x "$MACOS/$APP_NAME"

# A real identity keeps the Screen Recording / Accessibility grants across rebuilds; ad-hoc loses them every time.
IDENTITY="$(security find-identity -v -p codesigning | awk '/Apple Development/ {print $2; exit}')"
echo "→ Codesigning (${IDENTITY:-ad-hoc})"
codesign --force --deep --sign "${IDENTITY:--}" "$APP_DIR" >/dev/null 2>&1 || codesign --force --deep --sign - "$APP_DIR" >/dev/null 2>&1 || true

echo "✓ Built $APP_DIR"
