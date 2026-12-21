#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

MACOS_ARCH="${MACOS_ARCH:-all}"
VERSION="${VERSION:-0.1.0-nano.1}"
BASE_VERSION="${VERSION%%-*}"
SCRATCH_DIR="${SCRATCH_DIR:-$ROOT_DIR/.build}"
DIST_DIR="$ROOT_DIR/dist"
APP_NAME="OpenUU Nano"

export CLANG_MODULE_CACHE_PATH="${CLANG_MODULE_CACHE_PATH:-/tmp/openuu-nano-clang-cache}"

if [ "$MACOS_ARCH" = "all" ]; then
  ARCH_LIST=(arm64 x86_64)
else
  ARCH_LIST=("$MACOS_ARCH")
fi

BUILD_FLAGS=(
  -Xswiftc -Osize
  -Xswiftc -whole-module-optimization
  -Xswiftc -enforce-exclusivity=unchecked
  -Xswiftc -Xfrontend -Xswiftc -disable-reflection-metadata
  -Xcc -Oz
  -Xcc -flto=thin
  -Xcc -ffunction-sections
  -Xcc -fdata-sections
  -Xcc -fno-unwind-tables
  -Xcc -fno-asynchronous-unwind-tables
  -Xlinker -dead_strip
  -Xlinker -dead_strip_dylibs
)

SWIFT_HELP="$(swiftc -frontend -help-hidden 2>/dev/null || true)"
for flag in \
  -disable-reflection-names \
  -disable-generic-metadata-prespecialization \
  -mergeable-traps; do
  if grep -Eq -- "(^|[[:space:]])${flag}([[:space:]]|$)" <<< "$SWIFT_HELP"; then
    BUILD_FLAGS+=(-Xswiftc -Xfrontend -Xswiftc "$flag")
  fi
done

echo "==> [1/4] Rasterizing Resources/logo.svg into ultra-compact indexed AppIcon.icns (~10 KB)..."
mkdir -p "$DIST_DIR"
ICON_TMP="$(mktemp -d)"
trap 'rm -rf "$ICON_TMP"' EXIT
ICON_ICNS="$ICON_TMP/AppIcon.icns"

python3 - "$ROOT_DIR/Resources/logo.svg" "$ICON_ICNS" "$ICON_TMP" << 'EOF'
import struct, subprocess, sys, zlib

svg_path, icns_out, tmp_dir = sys.argv[1], sys.argv[2], sys.argv[3]

swift_render = f'''
import AppKit
let svg = NSImage(contentsOf: URL(fileURLWithPath: "{svg_path}"))!
for px in [32, 256] {{
    let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px,
        bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
        colorSpaceName: .deviceRGB, bytesPerRow: px * 4, bitsPerPixel: 32
    )!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let s = CGFloat(px)
    svg.draw(in: NSRect(x: 0, y: 0, width: s, height: s))
    NSGraphicsContext.restoreGraphicsState()
    let raw = Data(bytes: rep.bitmapData!, count: px * px * 4)
    try! raw.write(to: URL(fileURLWithPath: "{tmp_dir}/raw_\\(px).rgba"))
}}
'''
subprocess.run(["swift", "-"], input=swift_render.encode(), check=True)

def png_chunk(tag: bytes, data: bytes) -> bytes:
    return struct.pack(">I", len(data)) + tag + data + struct.pack(">I", zlib.crc32(tag + data) & 0xFFFFFFFF)

def qchan(v: int, levels: int, dither: int) -> int:
    if v >= 253:
        return 255
    if v <= 2:
        return 0
    vd = min(255, max(0, v + dither))
    idx = (vd * levels + 127) // 255
    return (idx * 255 + (levels // 2)) // levels

BAYER2 = ((-2, 2), (3, -1))

def encode_indexed_png(w: int, h: int, rgba: bytes) -> bytes:
    freq = {}
    pixels = [None] * (w * h)
    for y in range(h):
        b_row = BAYER2[y & 1]
        for x in range(w):
            d = b_row[x & 1]
            i = (y * w + x) * 4
            a = rgba[i + 3]
            if a < 6:
                c = (0, 0, 0, 0)
            elif a > 250:
                c = (qchan(rgba[i], 28, d), qchan(rgba[i + 1], 28, d), qchan(rgba[i + 2], 28, d), 255)
            else:
                c = (qchan(rgba[i], 8, 0), qchan(rgba[i + 1], 8, 0), qchan(rgba[i + 2], 8, 0), qchan(a, 7, 0))
            pixels[y * w + x] = c
            freq[c] = freq.get(c, 0) + 1

    palette = sorted(freq.keys(), key=lambda c: (0 if c[3] == 0 else (1 if c[3] < 255 else 2), -freq[c]))[:256]
    pal_map = {c: idx for idx, c in enumerate(palette)}

    def nearest(c):
        res = pal_map.get(c)
        if res is not None:
            return res
        r, g, b, a = c
        best_i, best_d = 0, 1 << 30
        for idx, (pr, pg, pb, pa) in enumerate(palette):
            dist = (r - pr) ** 2 + (g - pg) ** 2 + (b - pb) ** 2 + ((a - pa) * 2) ** 2
            if dist < best_d:
                best_d, best_i = dist, idx
        pal_map[c] = best_i
        return best_i

    plte = bytearray()
    trns = bytearray()
    last_alpha = -1
    for idx, (r, g, b, a) in enumerate(palette):
        plte.extend((r, g, b))
        trns.append(a)
        if a < 255:
            last_alpha = idx

    raw = bytearray()
    for y in range(h):
        raw.append(0)
        off = y * w
        for x in range(w):
            raw.append(nearest(pixels[off + x]))

    ihdr = struct.pack(">IIBBBBB", w, h, 8, 3, 0, 0, 0)
    out = b"\x89PNG\r\n\x1a\n" + png_chunk(b"IHDR", ihdr) + png_chunk(b"PLTE", bytes(plte))
    if last_alpha >= 0:
        out += png_chunk(b"tRNS", bytes(trns[:last_alpha + 1]))
    out += png_chunk(b"IDAT", zlib.compress(bytes(raw), 9)) + png_chunk(b"IEND", b"")
    return out

p32 = encode_indexed_png(32, 32, open(f"{tmp_dir}/raw_32.rgba", "rb").read())
p256 = encode_indexed_png(256, 256, open(f"{tmp_dir}/raw_256.rgba", "rb").read())
chunks = (b"icp5" + struct.pack(">I", 8 + len(p32)) + p32 +
          b"ic08" + struct.pack(">I", 8 + len(p256)) + p256)
icns = b"icns" + struct.pack(">I", 8 + len(chunks)) + chunks
open(icns_out, "wb").write(icns)
EOF

if [ -n "${SIGN_IDENTITY:-}" ]; then
  CODESIGN_ID="$SIGN_IDENTITY"
else
  IDENTITIES="$(security find-identity -v -p codesigning 2>/dev/null || true)"
  CODESIGN_ID="$(awk -F'"' '/"Developer ID Application:/ {print $2; exit}' <<< "$IDENTITIES")"
  if [ -z "$CODESIGN_ID" ]; then
    CODESIGN_ID="$(awk -F'"' '/"Apple Development:/ {print $2; exit}' <<< "$IDENTITIES")"
  fi
fi

rm -f "$DIST_DIR"/OpenUU-Nano-v*-macOS-*.dmg "$DIST_DIR/SHA256SUMS.txt"

for ARCH in "${ARCH_LIST[@]}"; do
  echo "==> [2/4] Compiling OpenUU Nano (${ARCH}, Release -Osize)..."
  swift build \
    --disable-sandbox \
    --scratch-path "$SCRATCH_DIR" \
    -c release \
    --arch "$ARCH" \
    --product OpenUUNano \
    "${BUILD_FLAGS[@]}"

  BIN_DIR="$(swift build --disable-sandbox --scratch-path "$SCRATCH_DIR" -c release --arch "$ARCH" --show-bin-path)"
  BIN_SRC="$BIN_DIR/OpenUUNano"

  if [ "$ARCH" = "arm64" ]; then
    APP_BUNDLE="$DIST_DIR/$APP_NAME.app"
  else
    APP_BUNDLE="$DIST_DIR/${APP_NAME}-${ARCH}.app"
  fi
  DMG_PATH="$DIST_DIR/OpenUU-Nano-v${VERSION}-macOS-${ARCH}.dmg"

  echo "==> [3/4] Assembling & stripping $APP_BUNDLE..."
  rm -rf "$APP_BUNDLE"
  mkdir -p "$APP_BUNDLE/Contents/MacOS" "$APP_BUNDLE/Contents/Resources"

  cp "$BIN_SRC" "$APP_BUNDLE/Contents/MacOS/OpenUUNano"
  strip -x "$APP_BUNDLE/Contents/MacOS/OpenUUNano"
  cp "$ICON_ICNS" "$APP_BUNDLE/Contents/Resources/AppIcon.icns"

  cat > "$APP_BUNDLE/Contents/Info.plist" << EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>en</string>
    <key>CFBundleDisplayName</key>
    <string>OpenUU Nano</string>
    <key>CFBundleExecutable</key>
    <string>OpenUUNano</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>CFBundleIdentifier</key>
    <string>ren.1kb.openuu.nano</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>OpenUU Nano</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>${BASE_VERSION}</string>
    <key>CFBundleVersion</key>
    <string>1</string>
    <key>LSMinimumSystemVersion</key>
    <string>14.0</string>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSLocalNetworkUsageDescription</key>
    <string>OpenUU Nano connects directly to your other Mac over Tailscale or LAN.</string>
    <key>NSScreenCaptureUsageDescription</key>
    <string>OpenUU Nano streams individual application windows you select.</string>
</dict>
</plist>
EOF

  if [ -n "$CODESIGN_ID" ]; then
    echo "    Signing (${ARCH}) with certificate: $CODESIGN_ID"
    codesign --force --sign "$CODESIGN_ID" --timestamp=none "$APP_BUNDLE"
  else
    echo "    Signing (${ARCH}) ad-hoc (ren.1kb.openuu.nano)"
    codesign --force --sign - --identifier "ren.1kb.openuu.nano" --timestamp=none "$APP_BUNDLE"
  fi
  codesign --verify --deep --strict "$APP_BUNDLE"

  echo "==> [4/4] Packaging compressed DMG ($DMG_PATH)..."
  STAGE_DMG="$(mktemp -d)"
  cp -R "$APP_BUNDLE" "$STAGE_DMG/$APP_NAME.app"
  ln -s /Applications "$STAGE_DMG/Applications"
  hdiutil create -volname "OpenUU Nano" -srcfolder "$STAGE_DMG" -fs HFS+ -ov -format ULFO "$DMG_PATH" >/dev/null
  rm -rf "$STAGE_DMG"

  BIN_BYTES=$(stat -f%z "$APP_BUNDLE/Contents/MacOS/OpenUUNano")
  ICON_BYTES=$(stat -f%z "$APP_BUNDLE/Contents/Resources/AppIcon.icns")
  DMG_BYTES=$(stat -f%z "$DMG_PATH")

  echo ""
  echo "=========================================================="
  echo "  OpenUU Nano Build Summary (${ARCH})"
  echo "----------------------------------------------------------"
  awk -v b="$BIN_BYTES" -v ic="$ICON_BYTES" -v d="$DMG_BYTES" 'BEGIN {
    printf "  Mach-O Binary : %7d bytes  (%.1f KB / %.3f MB)\n", b, b/1024, b/1048576;
    printf "  AppIcon.icns  : %7d bytes  (%.1f KB)\n", ic, ic/1024;
    printf "  Signed .dmg   : %7d bytes  (%.1f KB / %.3f MB)\n", d, d/1024, d/1048576;
  }'
  echo "----------------------------------------------------------"
  echo "  App Bundle : $APP_BUNDLE"
  echo "  DMG Image  : $DMG_PATH"
  echo "=========================================================="
done

(
  cd "$DIST_DIR"
  shasum -a 256 OpenUU-Nano-v"${VERSION}"-macOS-*.dmg > SHA256SUMS.txt
)
echo "==> Generated $DIST_DIR/SHA256SUMS.txt:"
cat "$DIST_DIR/SHA256SUMS.txt"
