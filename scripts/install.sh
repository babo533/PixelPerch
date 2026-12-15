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

generate_app_icon() {
  local out_icns="$1"
  command -v python3 >/dev/null 2>&1 || return 0
  python3 - "$out_icns" <<'PY'
import struct, sys, zlib

out_path = sys.argv[1]
S = 32
grid = [[(0, 0, 0, 0) for _ in range(S)] for _ in range(S)]

def hex_rgba(h, a=255):
    return ((h >> 16) & 0xFF, (h >> 8) & 0xFF, h & 0xFF, a)

bg = hex_rgba(0x1E1B2E)
border = hex_rgba(0x3D3759)
grass_top = hex_rgba(0x78CE63)
grass_mid = hex_rgba(0x4E9B52)
dirt = hex_rgba(0x8E5D3B)

# Rounded squircle icon badge (radius 6 on 32x32)
for y in range(S):
    for x in range(S):
        dx = max(0, 6 - x, x - (S - 7))
        dy = max(0, 6 - y, y - (S - 7))
        if dx * dx + dy * dy <= 36:
            is_edge = (dx * dx + dy * dy >= 26) or x in (0, S - 1) or y in (0, S - 1)
            grid[y][x] = border if is_edge else bg

# Mini grassy island perch at bottom of icon
for x in range(4, S - 4):
    grid[26][x] = grass_top
    grid[27][x] = grass_mid
for x in range(6, S - 6):
    grid[28][x] = dirt
for x in range(8, S - 8):
    grid[29][x] = dirt

ink = hex_rgba(0x30283F)
cream = hex_rgba(0xFFF6DC)
pink = hex_rgba(0xFF9890)
fur = {
    "k": ink, "w": cream, "p": pink,
    "a": hex_rgba(0xFD8B44), "b": hex_rgba(0xC85237),
    "h": hex_rgba(0xFFC268), "s": hex_rgba(0xE4C8AE),
}
laptop = {
    "k": ink, "w": cream, "p": pink,
    "l": hex_rgba(0xD5DFEF), "m": hex_rgba(0x939FC3), "d": hex_rgba(0x64668C),
}

def stamp(ox, oy, rows, pal):
    for j, row in enumerate(rows):
        for i, ch in enumerate(row):
            if ch in pal:
                px, py = ox + i, oy + j
                if 0 <= px < S and 0 <= py < S:
                    grid[py][px] = pal[ch]

# Authentic Pip fox + laptop sprite (offset slightly up onto the grassy perch)
stamp(1, 11, [
    "..kkk", "..kwwkk", ".kwwwwwk", ".kwwswwk", "kwwsssaak",
    "kwaasaaak", "khaaaaabk", "khaaaaabkk", ".kaaaaabbk",
    ".kbaaaabbbkk", "..kkbaaaabbkk", "....kkbbbbbbk", "......kkkkkkk"
], fur)
stamp(7, 2, [
    ".kkk............kkk.", ".khakk........kkahk.", ".khpakkkkkkkkkkapak.",
    ".khppaahhhhhhaappak.", ".khpbaaaaaaaaaabpak.", ".kaaaaaaaaaaaaaaaak.",
    "khaaaaaaaaaaaaaaaaak", "khaaabaaaaaaaaabaaak", "kaaaakkaaaaaaaakkaak",
    "kwaaakkawwwwaaakkawk", "kwwppwwwkkkkwwwppwwk", ".kwwwwwwwkkwwwwwwwk.",
    "..kkwwwwwwwwwwwwkk..", "....kksssssssskk....", "....kbaawwwwaabk....",
    "...khaawwwwwwaabk...", "...kaawwwwwwwwaak...", "...kbbaawwwwaabbk...",
    "....kkbbbbbbbbkk....", "......kkkkkkkk......"
], fur)
stamp(11, 18, [
    "..kkkkkkkkkkkkkkk", "..kllllllllllllmk", "..klmmmmmmmmmmmdk",
    "..klmmmmwwmmmmmdk", "..klmmmwwwwmmmmdk", "..klmmmmwwmmmmmdk",
    "..kmmmmmmmmmmmmdk", "kkkddddddddddddkkk", "kllllllllllllllllk"
], laptop)

def png_chunk(tag, data):
    return struct.pack(">I", len(data)) + tag + data + struct.pack(">I", zlib.crc32(tag + data) & 0xFFFFFFFF)

def render_png(size):
    scale = size // S
    raw = bytearray()
    for y in range(S):
        row_bytes = bytearray()
        for x in range(S):
            r, g, b, a = grid[y][x]
            row_bytes.extend(bytes((r, g, b, a)) * scale)
        for _ in range(scale):
            raw.append(0)
            raw.extend(row_bytes)
    ihdr = struct.pack(">IIBBBBB", size, size, 8, 6, 0, 0, 0)
    return b"\x89PNG\r\n\x1a\n" + png_chunk(b"IHDR", ihdr) + png_chunk(b"IDAT", zlib.compress(bytes(raw), 9)) + png_chunk(b"IEND", b"")

entries = bytearray()
for ostype, dim in ((b"ic07", 128), (b"ic08", 256), (b"ic09", 512)):
    png = render_png(dim)
    entries.extend(ostype)
    entries.extend(struct.pack(">I", 8 + len(png)))
    entries.extend(png)

with open(out_path, "wb") as f:
    f.write(b"icns")
    f.write(struct.pack(">I", 8 + len(entries)))
    f.write(entries)
PY
}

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
  generate_app_icon "$APP_DIR/Contents/Resources/PixelPerch.icns" || true
  cat > "$APP_DIR/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleDevelopmentRegion</key>
  <string>en</string>
  <key>CFBundleExecutable</key>
  <string>PixelPerchApp</string>
  <key>CFBundleIconFile</key>
  <string>PixelPerch</string>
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

case ":$PATH:" in
  *":$PREFIX:"*) ;;
  *)
    echo ""
    echo "Note: $PREFIX is not currently in your PATH."
    echo "Run this in your terminal (and add it to ~/.zshrc):"
    echo "  export PATH=\"$PREFIX:\$PATH\""
    ;;
esac

echo ""
echo "Next steps:"
if [ "$BUILD_APP" -eq 1 ]; then
  echo "  open ~/Applications/PixelPerch.app"
fi
echo "  perch demo"
echo "  perch doctor"
echo "  perch connect"