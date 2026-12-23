#!/bin/bash
set -euo pipefail
OUT="${1:-$PWD/probe-out}"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
mkdir -p "$OUT" "$WORK/Assets.xcassets"

python3 - "$WORK/Assets.xcassets" <<'PY'
import json, os, struct, sys, zlib

root = sys.argv[1]

def write_png(path, size, rgb, tag):
    def chunk(t, d):
        return struct.pack(">I", len(d)) + t + d + struct.pack(">I", zlib.crc32(t + d) & 0xFFFFFFFF)
    raw = bytearray()
    for y in range(size):
        raw.append(0)
        # Distinct pattern per icon so each is recognizably different
        row = bytearray()
        for x in range(size):
            mod = ((x // max(1, size // 16)) + (y // max(1, size // 16))) % 3
            f = 1.0 if mod != tag else 0.55
            row.extend(min(255, int(c * f)) for c in rgb)
        raw.extend(row)
    with open(path, "wb") as f:
        f.write(b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", size, size, 8, 2, 0, 0, 0))
                + chunk(b"IDAT", zlib.compress(bytes(raw), 6)) + chunk(b"IEND", b""))

def make_set(name, slots, rgb, tag):
    d = os.path.join(root, name)
    os.makedirs(d, exist_ok=True)
    images = []
    for idiom, pt, scale, px in slots:
        fn = f"{name}_{idiom}_{pt}_{scale}.png"
        write_png(os.path.join(d, fn), px, rgb, tag)
        images.append({"idiom": idiom, "size": pt, "scale": scale, "filename": fn})
    with open(os.path.join(d, "Contents.json"), "w") as f:
        json.dump({"images": images, "info": {"author": "xcode", "version": 1}}, f)

appicon_slots = [
    ("iphone", "20x20", "2x", 40), ("iphone", "20x20", "3x", 60),
    ("iphone", "29x29", "2x", 58), ("iphone", "29x29", "3x", 87),
    ("iphone", "40x40", "2x", 80), ("iphone", "40x40", "3x", 120),
    ("iphone", "60x60", "2x", 120), ("iphone", "60x60", "3x", 180),
    ("ipad", "20x20", "1x", 20), ("ipad", "20x20", "2x", 40),
    ("ipad", "29x29", "1x", 29), ("ipad", "29x29", "2x", 58),
    ("ipad", "40x40", "1x", 40), ("ipad", "40x40", "2x", 80),
    ("ipad", "76x76", "1x", 76), ("ipad", "76x76", "2x", 152),
    ("ipad", "83.5x83.5", "2x", 167), ("ios-marketing", "1024x1024", "1x", 1024),
]
make_set("AppIcon.appiconset", appicon_slots, (60, 130, 230), 1)
make_set("AltBlue.appiconset", appicon_slots, (200, 50, 60), 2)

# Decoy square non-icon imageset
os.makedirs(os.path.join(root, "SquareBanner.imageset"), exist_ok=True)
write_png(os.path.join(root, "SquareBanner.imageset", "square_banner.png"), 1024, (10, 200, 80), 3)
with open(os.path.join(root, "SquareBanner.imageset", "Contents.json"), "w") as f:
    json.dump({"images": [{"idiom": "universal", "scale": "1x", "filename": "square_banner.png"}], "info": {"author": "xcode", "version": 1}}, f)

with open(os.path.join(root, "Contents.json"), "w") as f:
    json.dump({"info": {"author": "xcode", "version": 1}}, f)
PY

mkdir -p "$WORK/compiled"
xcrun actool \
    --compile "$WORK/compiled" \
    --platform iphoneos \
    --minimum-deployment-target 16.0 \
    --app-icon AppIcon \
    --output-partial-info-plist "$WORK/partial.plist" \
    "$WORK/Assets.xcassets"

cp "$WORK/compiled/Assets.car" "$OUT/Assets.car"
cp "$WORK/partial.plist" "$OUT/partial.plist"
xcrun assetutil -I "$OUT/Assets.car" > "$OUT/assetutil.json" 2>/dev/null || xcrun assetutil --info "$OUT/Assets.car" > "$OUT/assetutil.json"
(cd "$OUT" && tar -czf "$PWD/car-probe.tar.gz" Assets.car partial.plist assetutil.json) || true
ls -la "$OUT"
