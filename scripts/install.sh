#!/usr/bin/env bash
set -euo pipefail

# Pixel Perch installer & macOS .app bundle builder.
# Usage:
#   ./scripts/install.sh              # Build & install `perch` and `perch-discover` into ~/.local/bin
#   ./scripts/install.sh --app        # Also build ~/Applications/PixelPerch.app (macOS 14+)
#   ./scripts/install.sh --uninstall  # Disconnect Pixel Perch hooks and remove installed binaries

PREFIX="${PREFIX:-$HOME/.local/bin}"
BUILD_APP=0
UNINSTALL=0

for arg in "$@"; do
  case "$arg" in
    --app) BUILD_APP=1 ;;
    --uninstall) UNINSTALL=1 ;;
    -h|--help)
      sed -n '3,8p' "$0"
      exit 0
      ;;
    *)
      echo "Unknown option: $arg" >&2
      exit 2
      ;;
  esac
done

if [ "$UNINSTALL" -eq 1 ]; then
  if [ -x "$PREFIX/perch" ]; then
    "$PREFIX/perch" disconnect || true
  fi
  rm -f "$PREFIX/perch" "$PREFIX/perch-discover"
  rm -rf "$HOME/Applications/PixelPerch.app"
  echo "Uninstalled Pixel Perch from $PREFIX."
  exit 0
fi

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$REPO_ROOT"

echo "Building Pixel Perch (release)..."
swift build -c release --product perch
swift build -c release --product perch-discover
BIN_DIR="$(swift build -c release --show-bin-path)"

mkdir -p "$PREFIX"
install -m 0755 "$BIN_DIR/perch" "$PREFIX/perch"
install -m 0755 "$BIN_DIR/perch-discover" "$PREFIX/perch-discover"

echo "Installed:"
echo "  $PREFIX/perch"
echo "  $PREFIX/perch-discover"

if [ "$BUILD_APP" -eq 1 ]; then
  if [ "$(uname -s)" != "Darwin" ]; then
    echo "--app is only supported on macOS 14+." >&2
    exit 1
  fi
  echo "Building PixelPerch.app (macOS menu bar app)..."
  swift build -c release --product PixelPerchApp
  APP_DIR="$HOME/Applications/PixelPerch.app"
  mkdir -p "$APP_DIR/Contents/MacOS" "$APP_DIR/Contents/Resources"
  install -m 0755 "$BIN_DIR/PixelPerchApp" "$APP_DIR/Contents/MacOS/PixelPerchApp"
  install -m 0755 "$BIN_DIR/perch" "$APP_DIR/Contents/MacOS/perch"
  install -m 0755 "$BIN_DIR/perch-discover" "$APP_DIR/Contents/MacOS/perch-discover"
  cat > "$APP_DIR/Contents/Info.plist" <<'PLIST'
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
  <string>0.2.0</string>
  <key>CFBundleVersion</key>
  <string>1</string>
  <key>LSMinimumSystemVersion</key>
  <string>14.0</string>
  <key>LSUIElement</key>
  <true/>
</dict>
</plist>
PLIST
  if command -v codesign >/dev/null 2>&1; then
    codesign --force --sign - "$APP_DIR" >/dev/null 2>&1 || true
  fi
  echo "Installed macOS app bundle: $APP_DIR"
fi

echo ""
echo "Next steps:"
echo "  perch demo     # Offline preview with zero side effects"
echo "  perch doctor   # Inspect detected agents and privacy settings"
echo "  perch connect  # Safely install user-scope hooks"