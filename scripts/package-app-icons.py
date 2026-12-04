#!/usr/bin/env python3
"""Package the 512px PNG staging images produced by macos/scripts/app-icons.swift.

Requires Pillow and macOS iconutil. The 24 source PNGs remain outside the repository.
"""
import pathlib
import subprocess
import sys
import tempfile

from PIL import Image


def save_windows_icon(image, path):
    # The HEIC artwork includes Dock padding. Let the opaque tile fill the Windows icon at taskbar sizes.
    content = image.getchannel("A").point(lambda alpha: 255 if alpha > 90 else 0).getbbox()
    if content:
        left, top, right, bottom = content
        edge = round(max(right - left, bottom - top) / 0.94)
        x = (left + right - edge) // 2
        y = (top + bottom - edge) // 2
        image = image.crop((x, y, x + edge, y + edge)).resize((256, 256), Image.Resampling.LANCZOS)
    sizes = [16, 20, 24, 32, 40, 48, 64, 128, 256]
    image.save(path, format="ICO", sizes=[(size, size) for size in sizes])


root = pathlib.Path(__file__).resolve().parent.parent
staging = pathlib.Path(sys.argv[1])
windows = root / "shared/icons/app"
images = sorted(staging.glob("*.png"))
if len(images) != 24 or not (staging / "base-original.png").is_file():
    raise SystemExit("Expected all 24 staged PNG icons")

for path in images:
    image = Image.open(path).convert("RGBA")
    if image.size != (512, 512):
        raise SystemExit(f"Unexpected size: {path}")
    preview = image.resize((256, 256), Image.Resampling.LANCZOS)
    preview.save(windows / path.name, optimize=True)
    save_windows_icon(preview, windows / (path.stem + ".ico"))

original = Image.open(staging / "base-original.png").convert("RGBA")
original.save(root / "shared/icons/mica-512.png", optimize=True)
save_windows_icon(original, root / "shared/icons/mica.ico")
with tempfile.TemporaryDirectory() as tmp:
    iconset = pathlib.Path(tmp) / "mica.iconset"
    iconset.mkdir()
    for logical in (16, 32, 128, 256, 512):
        for scale in (1, 2):
            pixels = logical * scale
            target = iconset / f"icon_{logical}x{logical}{'@2x' if scale == 2 else ''}.png"
            original.resize((pixels, pixels), Image.Resampling.LANCZOS).save(target, optimize=True)
    subprocess.run(["iconutil", "-c", "icns", str(iconset), "-o", str(root / "macos/Resources/App/mica.icns")], check=True)
