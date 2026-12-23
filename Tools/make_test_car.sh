#!/bin/bash
# Builds a real compiled Assets.car (via actool) inside a minimal IPA fixture
# containing ONLY Assets.car + Info.plist (no loose PNGs, no iTunesArtwork).
set -euo pipefail

OUT_DIR="${1:-build/test-fixtures}"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

mkdir -p "$OUT_DIR"
ABS_OUT="$(cd "$OUT_DIR" && pwd)"

python3 - "$WORK" <<'PY'
import json
import os
import plistlib
import struct
import sys
import zlib

work = sys.argv[1]
xcassets = os.path.join(work, "Assets.xcassets")
appiconset = os.path.join(xcassets, "AppIcon.appiconset")
os.makedirs(appiconset, exist_ok=True)


def write_png(path, size, rgb):
    def chunk(tag, data):
        return struct.pack(">I", len(data)) + tag + data + struct.pack(">I", zlib.crc32(tag + data) & 0xFFFFFFFF)
    # Simple diagonal pattern so renditions have non-trivial distinct pixels
    raw = bytearray()
    for y in range(size):
        raw.append(0)
        for x in range(size):
            factor = 0.75 + 0.25 * ((x + y) % max(1, size // 8)) / max(1, size // 8)
            raw.extend(int(c * factor) for c in rgb)
    with open(path, "wb") as f:
        f.write(
            b"\x89PNG\r\n\x1a\n"
            + chunk(b"IHDR", struct.pack(">IIBBBBB", size, size, 8, 2, 0, 0, 0))
            + chunk(b"IDAT", zlib.compress(bytes(raw), 6))
            + chunk(b"IEND", b"")
        )


slots = [
    ("iphone", "20x20", "2x", 40),
    ("iphone", "20x20", "3x", 60),
    ("iphone", "29x29", "2x", 58),
    ("iphone", "29x29", "3x", 87),
    ("iphone", "40x40", "2x", 80),
    ("iphone", "40x40", "3x", 120),
    ("iphone", "60x60", "2x", 120),
    ("iphone", "60x60", "3x", 180),
    ("ipad", "20x20", "1x", 20),
    ("ipad", "20x20", "2x", 40),
    ("ipad", "29x29", "1x", 29),
    ("ipad", "29x29", "2x", 58),
    ("ipad", "40x40", "1x", 40),
    ("ipad", "40x40", "2x", 80),
    ("ipad", "76x76", "1x", 76),
    ("ipad", "76x76", "2x", 152),
    ("ipad", "83.5x83.5", "2x", 167),
    ("ios-marketing", "1024x1024", "1x", 1024),
]

images = []
seen = {}
for idiom, pt_size, scale, px in slots:
    key = (idiom, pt_size, scale)
    filename = f"icon_{idiom}_{pt_size}_{scale}.png"
    write_png(os.path.join(appiconset, filename), px, (64, 130, 220))
    images.append({"idiom": idiom, "size": pt_size, "scale": scale, "filename": filename})

with open(os.path.join(appiconset, "Contents.json"), "w") as f:
    json.dump({"images": images, "info": {"author": "xcode", "version": 1}}, f, indent=2)

# Decoy square non-icon image: solid magenta 1024x1024 imageset
banner_dir = os.path.join(xcassets, "SquareBanner.imageset")
os.makedirs(banner_dir, exist_ok=True)
write_png(os.path.join(banner_dir, "square_banner.png"), 1024, (255, 0, 255))
with open(os.path.join(banner_dir, "Contents.json"), "w") as f:
    json.dump({"images": [{"idiom": "universal", "scale": "1x", "filename": "square_banner.png"}], "info": {"author": "xcode", "version": 1}}, f, indent=2)

with open(os.path.join(xcassets, "Contents.json"), "w") as f:
    json.dump({"info": {"author": "xcode", "version": 1}}, f, indent=2)
PY

mkdir -p "$WORK/compiled"
if ! xcrun actool \
    --compile "$WORK/compiled" \
    --platform iphonesimulator \
    --minimum-deployment-target 16.0 \
    --app-icon AppIcon \
    --output-partial-info-plist "$WORK/partial.plist" \
    "$WORK/Assets.xcassets"; then
    xcrun actool \
        --compile "$WORK/compiled" \
        --platform iphonesimulator \
        --minimum-deployment-target 16.0 \
        --app-icon AppIcon \
        --output-partial-info-plist "$WORK/partial.plist" \
        "$WORK/Assets.xcassets"
fi

test -f "$WORK/compiled/Assets.car"

mkdir -p "$WORK/stage/Payload/CarFixture.app"
cp "$WORK/compiled/Assets.car" "$WORK/stage/Payload/CarFixture.app/Assets.car"

python3 - "$WORK/partial.plist" "$WORK/stage/Payload/CarFixture.app/Info.plist" <<'PY'
import plistlib
import sys

partial = plistlib.load(open(sys.argv[1], "rb"))
info = {
    "CFBundleDisplayName": "CarFixture",
    "CFBundleExecutable": "CarFixture",
    "CFBundleIdentifier": "com.example.carfixture",
    "CFBundleName": "CarFixture",
    "CFBundlePackageType": "APPL",
    "CFBundleShortVersionString": "1.0",
    "CFBundleVersion": "1",
}
info.update(partial)
# Ensure CFBundleIconName is present alongside actool's partial icon keys.
info.setdefault("CFBundleIconName", "AppIcon")
with open(sys.argv[2], "wb") as f:
    plistlib.dump(info, f, fmt=plistlib.FMT_BINARY)
print("Fixture Info.plist icons:", info.get("CFBundleIcons"), info.get("CFBundleIconFiles"))
PY

rm -f "$ABS_OUT/CarFixture.ipa"
(cd "$WORK/stage" && /usr/bin/zip -qry "$ABS_OUT/CarFixture.ipa" Payload)
ls -lh "$ABS_OUT/CarFixture.ipa" "$WORK/stage/Payload/CarFixture.app/Assets.car"
