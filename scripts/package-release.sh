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

for y in range(S):
    for x in range(S):
        dx = max(0, 6 - x, x - (S - 7))
        dy = max(0, 6 - y, y - (S - 7))
        if dx * dx + dy * dy <= 36:
            is_edge = (dx * dx + dy * dy >= 26) or x in (0, S - 1) or y in (0, S - 1)
            grid[y][x] = border if is_edge else bg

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

install -m 0755 "$BIN_DIR/PixelPerchApp" "$APP_DIR/Contents/MacOS/PixelPerchApp"
install -m 0755 "$BIN_DIR/perch" "$APP_DIR/Contents/MacOS/perch"
install -m 0755 "$BIN_DIR/perch-discover" "$APP_DIR/Contents/MacOS/perch-discover"
generate_app_icon "$APP_DIR/Contents/Resources/PixelPerch.icns" || true

cat > "$APP_DIR/Contents/Info.plist" <<PLIST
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
