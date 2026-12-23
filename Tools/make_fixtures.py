#!/usr/bin/env python3
"""Generates app icon assets and committed test .ipa fixtures (stdlib only for fixtures)."""
import io
import json
import os
import plistlib
import random
import struct
import zlib
import zipfile

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))


def write_png_rgb(path, width, height, rgb):
    def chunk(tag, data):
        return struct.pack(">I", len(data)) + tag + data + struct.pack(">I", zlib.crc32(tag + data) & 0xFFFFFFFF)

    raw = bytearray()
    row = bytes(rgb) * width
    for _ in range(height):
        raw.append(0)
        raw.extend(row)
    png = (
        b"\x89PNG\r\n\x1a\n"
        + chunk(b"IHDR", struct.pack(">IIBBBBB", width, height, 8, 2, 0, 0, 0))
        + chunk(b"IDAT", zlib.compress(bytes(raw), 6))
        + chunk(b"IEND", b"")
    )
    with open(path, "wb") as f:
        f.write(png)


def make_app_icon():
    from PIL import Image, ImageDraw

    size = 1024
    img = Image.new("RGB", (size, size), (24, 28, 48))
    draw = ImageDraw.Draw(img)
    # Vertical gradient background
    for y in range(size):
        t = y / size
        r = int(38 + 50 * t)
        g = int(52 + 40 * t)
        b = int(130 + 90 * t)
        draw.line([(0, y), (size, y)], fill=(r, g, b))
    # Stacked rounded cards representing icons
    draw.rounded_rectangle((210, 300, 650, 740), radius=120, fill=(255, 255, 255, 40), outline=(255, 255, 255), width=10)
    draw.rounded_rectangle((374, 244, 814, 684), radius=120, fill=(255, 255, 255))
    # Sparkle cutout in center card
    draw.rounded_rectangle((474, 344, 714, 584), radius=48, fill=(58, 92, 220))
    out = os.path.join(ROOT, "IconExtractor", "Assets.xcassets", "AppIcon.appiconset")
    os.makedirs(out, exist_ok=True)
    img.save(os.path.join(out, "AppIcon.png"), "PNG")
    with open(os.path.join(out, "Contents.json"), "w") as f:
        json.dump(
            {
                "images": [
                    {"filename": "AppIcon.png", "idiom": "universal", "platform": "ios", "size": "1024x1024"}
                ],
                "info": {"author": "xcode", "version": 1},
            },
            f,
            indent=2,
        )


def make_fixtures():
    from PIL import Image, ImageDraw

    fixtures_dir = os.path.join(ROOT, "IconExtractorTests", "Fixtures")
    os.makedirs(fixtures_dir, exist_ok=True)
    ipa_path = os.path.join(fixtures_dir, "BasicIcons.ipa")
    if os.path.exists(ipa_path):
        os.remove(ipa_path)

    def png_bytes(w, h, color, label):
        img = Image.new("RGB", (w, h), color)
        d = ImageDraw.Draw(img)
        d.rectangle((w * 0.12, h * 0.12, w * 0.88, h * 0.88), outline=(255, 255, 255), width=max(2, w // 40))
        d.text((w * 0.3, h * 0.42), label, fill=(255, 255, 255))
        buf = io.BytesIO()
        img.save(buf, "PNG")
        return buf.getvalue()

    def jpeg_bytes(w, h, color):
        img = Image.new("RGB", (w, h), color)
        buf = io.BytesIO()
        img.save(buf, "JPEG", quality=95)
        return buf.getvalue()

    info = {
        "CFBundleDisplayName": "Demo App",
        "CFBundleIdentifier": "com.example.demo",
        "CFBundleIconName": "AppIcon",
        "CFBundleIcons": {
            "CFBundlePrimaryIcon": {
                "CFBundleIconName": "AppIcon",
                "CFBundleIconFiles": ["AppIcon60x60"],
            },
            "CFBundleAlternateIcons": {
                "BlueAlt": {"CFBundleIconFiles": ["BlueAlt"]},
                "GreenAlt": {"CFBundleIconName": "GreenAltAsset", "CFBundleIconFiles": ["GreenAlt"]},
            },
        },
    }
    binary_plist = plistlib.dumps(info, fmt=plistlib.FMT_BINARY)

    red3 = png_bytes(180, 180, (210, 30, 40), "R180")
    red2 = png_bytes(120, 120, (210, 30, 40), "R120")
    blue3 = png_bytes(180, 180, (30, 90, 220), "B180")
    blue2 = png_bytes(120, 120, (30, 90, 220), "B120")
    green1024 = png_bytes(1024, 1024, (30, 170, 70), "G1024")
    purple58 = png_bytes(58, 58, (140, 50, 190), "S")
    artwork1024 = png_bytes(1024, 1024, (230, 150, 20), "ART")
    artwork512_jpg = jpeg_bytes(512, 512, (230, 80, 20))
    decoy_icon_settings = png_bytes(64, 64, (90, 90, 90), "gear")
    decoy_banner = png_bytes(600, 200, (90, 90, 90), "banner")

    rng = random.Random(42)
    big_bin = bytes(rng.getrandbits(8) for _ in range(1024 * 1024))

    with zipfile.ZipFile(ipa_path, "w", allowZip64=True) as zf:
        # Binary plist deflated
        zf.writestr("Payload/Demo.app/Info.plist", binary_plist, compress_type=zipfile.ZIP_DEFLATED)
        # Mix of stored and deflated
        zf.writestr("Payload/Demo.app/AppIcon60x60@3x.png", red3, compress_type=zipfile.ZIP_DEFLATED)
        # Forced ZIP64 local header entry
        zi = zipfile.ZipInfo("Payload/Demo.app/AppIcon60x60@2x.png")
        with zf.open(zi, mode="w", force_zip64=True) as f:
            f.write(red2)
        # Duplicate content under another icon filename -> must be deduped
        zf.writestr("Payload/Demo.app/AppIcon@2x.png", red2, compress_type=zipfile.ZIP_STORED)
        zf.writestr("Payload/Demo.app/BlueAlt@3x.png", blue3, compress_type=zipfile.ZIP_DEFLATED)
        zf.writestr("Payload/Demo.app/BlueAlt.png", blue2, compress_type=zipfile.ZIP_DEFLATED)
        zf.writestr("Payload/Demo.app/GreenAlt.png", green1024, compress_type=zipfile.ZIP_DEFLATED)
        zf.writestr("Payload/Demo.app/Icon-Small.png", purple58, compress_type=zipfile.ZIP_DEFLATED)
        # Decoys that must be ignored
        zf.writestr("Payload/Demo.app/icon_settings.png", decoy_icon_settings, compress_type=zipfile.ZIP_DEFLATED)
        zf.writestr("Payload/Demo.app/Banner.png", decoy_banner, compress_type=zipfile.ZIP_DEFLATED)
        zf.writestr("Payload/Demo.app/bigfile.bin", big_bin, compress_type=zipfile.ZIP_DEFLATED)
        zf.writestr("Payload/Demo.app/SubFolder/AppIconSub.png", red3, compress_type=zipfile.ZIP_DEFLATED)
        # Root artwork (no extension) and @2x JPEG
        zf.writestr("iTunesArtwork", artwork1024, compress_type=zipfile.ZIP_STORED)
        zf.writestr("iTunesArtwork@2x", artwork512_jpg, compress_type=zipfile.ZIP_DEFLATED)
        # dSYM-like decoy outside Payload
        zf.writestr("SwiftSupport/libswiftCore.dylib", b"\x00" * 128, compress_type=zipfile.ZIP_STORED)

    print("Wrote", ipa_path)


if __name__ == "__main__":
    make_app_icon()
    make_fixtures()
