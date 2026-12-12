#!/usr/bin/env bash
set -euo pipefail

# Packages a self-contained macOS PixelPerch.app bundle (with embedded `perch` and `perch-discover`
# helpers), a drag-to-Applications .dmg disk image, a .zip archive, and SHA-256 checksums.
#
# Usage:
#   ./scripts/package-release.sh [version] [output-dir]
# Example:
#   ./scripts/package-release.sh 0.2.0 dist

VERSION="${1:-0.2.0}"
OUT_DIR="${2:-dist}"

if [ "$(uname -s)" != "Darwin" ]; then
  echo "package-release.sh must run on macOS 14+." >&2
  exit 1
fi

ARCH="$(uname -m)"
REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$REPO_ROOT"

echo "Building Pixel Perch v${VERSION} (${ARCH}) for release..."
swift build -c release --product perch
swift build -c release --product perch-discover
swift build -c release --product PixelPerchApp
BIN_DIR="$(swift build -c release --show-bin-path)"

STAGE_DIR="$(mktemp -d)"
trap 'rm -rf "$STAGE_DIR"' EXIT

APP_DIR="$STAGE_DIR/PixelPerch.app"
mkdir -p "$APP_DIR/Contents/MacOS" "$APP_DIR/Contents/Resources" "$OUT_DIR"

install -m 0755 "$BIN_DIR/PixelPerchApp" "$APP_DIR/Contents/MacOS/PixelPerchApp"
install -m 0755 "$BIN_DIR/perch" "$APP_DIR/Contents/MacOS/perch"
install -m 0755 "$BIN_DIR/perch-discover" "$APP_DIR/Contents/MacOS/perch-discover"

cat > "$APP_DIR/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleDevelopmentRegion</key>
  <string>en</string>
  <key>CFBundleExecutable</key>
  <string>PixelPerchApp</string>
  <key>CFBundleIdentifier</key>
  <string>dev.pixelperch.app</string>
  <key>CFBundleInfoDictionaryVersion</key>
  <string>6.0</string>
  <key>CFBundleName</key>
  <string>Pixel Perch</string>
  <key>CFBundlePackageType</key>
  <string>APPL</string>
  <key>CFBundleShortVersionString</key>
  <string>${VERSION}</string>
  <key>CFBundleVersion</key>
  <string>${VERSION}</string>
  <key>LSMinimumSystemVersion</key>
  <string>14.0</string>
  <key>LSUIElement</key>
  <true/>
</dict>
</plist>
PLIST

SIGN_IDENTITY="${MACOS_SIGN_IDENTITY:--}"
if command -v codesign >/dev/null 2>&1; then
  echo "Signing PixelPerch.app (identity: ${SIGN_IDENTITY})..."
  codesign --force --deep --options runtime --sign "$SIGN_IDENTITY" "$APP_DIR" 2>/dev/null \
    || codesign --force --deep --sign - "$APP_DIR"
fi

ZIP_NAME="PixelPerch-${VERSION}-macos-${ARCH}.zip"
DMG_NAME="PixelPerch-${VERSION}-macos-${ARCH}.dmg"
OUT_ABS="$(cd "$OUT_DIR" && pwd)"

echo "Creating ${ZIP_NAME}..."
ditto -c -k --sequesterRsrc --keepParent "$APP_DIR" "$OUT_ABS/$ZIP_NAME"

echo "Creating ${DMG_NAME}..."
DMG_STAGE="$STAGE_DIR/dmg-root"
mkdir -p "$DMG_STAGE"
cp -R "$APP_DIR" "$DMG_STAGE/"
ln -s /Applications "$DMG_STAGE/Applications"
hdiutil create -volname "Pixel Perch ${VERSION}" \
  -srcfolder "$DMG_STAGE" \
  -ov -format UDZO \
  "$OUT_ABS/$DMG_NAME" >/dev/null

echo "Generating SHA-256 checksums..."
(
  cd "$OUT_ABS"
  shasum -a 256 "$ZIP_NAME" "$DMG_NAME" > "PixelPerch-${VERSION}-macos-${ARCH}.sha256"
)

echo "Release artifacts ready in ${OUT_ABS}:"
ls -lh "$OUT_ABS"
