#!/bin/bash
# Downloads the latest SnapText release, puts it in /Applications and opens it.
# Another folder: SNAPTEXT_DEST=~/Applications ./install.sh
set -euo pipefail

DEST="${SNAPTEXT_DEST:-/Applications}"
URL="https://github.com/christi10/SnapText/releases/latest/download/SnapText.zip"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

echo "→ Downloading SnapText"
curl -fsSL "$URL" -o "$TMP/SnapText.zip"
ditto -x -k "$TMP/SnapText.zip" "$TMP"

pkill -x SnapText 2>/dev/null || true
mkdir -p "$DEST"
rm -rf "$DEST/SnapText.app"
mv "$TMP/SnapText.app" "$DEST/"

open "$DEST/SnapText.app"
echo "✓ Installed $DEST/SnapText.app"
echo "  Press ⌘⇧2 and allow Screen Recording when macOS asks, then accept Quit & Reopen."
