#!/bin/bash
# Builds a universal SnapText.app into dist/ and publishes it as a GitHub release.
# The release build is signed ad hoc, so it carries no personal certificate.
set -euo pipefail

VERSION="${1:?usage: ./release.sh <version>   e.g. ./release.sh 1.0.0}"
APP_NAME="SnapText"
SRC_DIR="$(cd "$(dirname "$0")" && pwd)"
DIST="$SRC_DIR/dist"
APP_DIR="$DIST/$APP_NAME.app"
CONTENTS="$APP_DIR/Contents"

rm -rf "$DIST"
mkdir -p "$CONTENTS/MacOS" "$CONTENTS/Resources"

for ARCH in arm64 x86_64; do
    echo "→ Compiling $APP_NAME for $ARCH-apple-macos13.0"
    swiftc -O \
        -target "${ARCH}-apple-macos13.0" \
        -parse-as-library \
        -o "$DIST/$APP_NAME-$ARCH" \
        "$SRC_DIR/App.swift"
done
lipo -create -output "$CONTENTS/MacOS/$APP_NAME" "$DIST/$APP_NAME-arm64" "$DIST/$APP_NAME-x86_64"
rm "$DIST/$APP_NAME-arm64" "$DIST/$APP_NAME-x86_64"

cp "$SRC_DIR/Info.plist" "$CONTENTS/Info.plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $VERSION" "$CONTENTS/Info.plist"

echo "→ Ad-hoc codesigning"
codesign --force --deep --sign - "$APP_DIR"

ditto -c -k --keepParent "$APP_DIR" "$DIST/$APP_NAME.zip"
echo "✓ Built $DIST/$APP_NAME.zip"

gh release create "v$VERSION" "$DIST/$APP_NAME.zip" --title "$APP_NAME $VERSION" --generate-notes
