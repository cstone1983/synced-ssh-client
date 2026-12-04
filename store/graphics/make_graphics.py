"""Draws every SSH Sync icon and the Play feature graphic.

Run from the repository root:  python3 store/graphics/make_graphics.py
Needs Pillow. It rewrites:
  app/android/app/src/main/res/mipmap-*/ic_launcher*.png   (legacy + adaptive layers)
  app/android/app/src/main/res/mipmap-anydpi-v26/ic_launcher.xml
  app/android/app/src/main/res/drawable/ic_launcher_background.xml
  app/windows/runner/resources/app_icon.ico
  store/graphics/icon-512.png, feature-graphic-1024x500.png
and flattens store/graphics/screenshots/*.png to 24-bit (Play rejects alpha).
The screenshots themselves come from app/test/store_screenshots_test.dart:
  cd app && SCREENSHOTS=../store/graphics/screenshots flutter test test/store_screenshots_test.dart
  cd .. && python3 store/graphics/make_graphics.py

The design: a terminal prompt '>_' (green) inside two sync arrows (blue) on
the app's dark ground. Colours match the app theme (app/lib/theme.dart).
"""
import math, os, sys
from PIL import Image, ImageDraw, ImageFont

GROUND_TOP = (0x1A, 0x21, 0x2B)
GROUND_BOT = (0x0E, 0x11, 0x16)
ACCENT = (0x3D, 0xDC, 0x97)
INFO = (0x5A, 0xB0, 0xFF)
S = 4096  # work size

def _arc_with_head(d, cx, cy, r, w, a0, a1, color):
    # thick arc from a0 to a1 degrees (clockwise in PIL coords), arrowhead at a1
    bbox = [cx - r, cy - r, cx + r, cy + r]
    d.arc(bbox, a0, a1, fill=color, width=w)
    # round cap at start
    sx, sy = cx + r * math.cos(math.radians(a0)), cy + r * math.sin(math.radians(a0))
    d.ellipse([sx - w / 2, sy - w / 2, sx + w / 2, sy + w / 2], fill=color)
    # arrowhead: triangle tangent to circle at a1
    t = math.radians(a1)
    ex, ey = cx + r * math.cos(t), cy + r * math.sin(t)
    tx, ty = -math.sin(t), math.cos(t)          # tangent (direction of travel)
    nx, ny = math.cos(t), math.sin(t)           # outward normal
    L, H = w * 1.55, w * 1.35
    tip = (ex + tx * L, ey + ty * L)
    b1 = (ex + nx * H, ey + ny * H)
    b2 = (ex - nx * H, ey - ny * H)
    d.polygon([tip, b1, b2], fill=color)

def foreground(scale=1.0):
    """Layer at S x S; content fits in the central `scale` fraction."""
    img = Image.new("RGBA", (S, S), (0, 0, 0, 0))
    d = ImageDraw.Draw(img)
    c = S / 2
    u = S * scale / 1000.0   # 1000-unit design box
    # sync arcs
    r, w = 395 * u, 62 * u
    _arc_with_head(d, c, c, r, int(w), 200, 330, INFO)
    _arc_with_head(d, c, c, r, int(w), 20, 150, INFO)
    # prompt chevron '>'
    cw = 92 * u
    p1 = (c - 205 * u, c - 165 * u)
    p2 = (c - 25 * u, c + 0 * u)
    p3 = (c - 205 * u, c + 165 * u)
    d.line([p1, p2, p3], fill=ACCENT, width=int(cw), joint="curve")
    for p in (p1, p3):
        d.ellipse([p[0] - cw / 2, p[1] - cw / 2, p[0] + cw / 2, p[1] + cw / 2], fill=ACCENT)
    # underscore '_'
    y = c + 150 * u
    x0, x1 = c + 40 * u, c + 230 * u
    d.rounded_rectangle([x0, y - cw / 2, x1, y + cw / 2], radius=cw / 2, fill=ACCENT)
    return img

def ground():
    img = Image.new("RGBA", (S, S))
    d = ImageDraw.Draw(img)
    for yy in range(S):
        f = yy / (S - 1)
        col = tuple(int(GROUND_TOP[i] * (1 - f) + GROUND_BOT[i] * f) for i in range(3))
        d.line([(0, yy), (S, yy)], fill=col + (255,))
    return img

def full(scale=0.80):
    g = ground()
    g.alpha_composite(foreground(scale))
    return g

def save(img, size, path):
    os.makedirs(os.path.dirname(path) or ".", exist_ok=True)
    img.resize((size, size), Image.LANCZOS).save(path, optimize=True)


def rounded(img, radius_frac):
    """Clips a square image to a rounded square (legacy and Windows icons)."""
    mask = Image.new("L", img.size, 0)
    r = int(img.size[0] * radius_frac)
    ImageDraw.Draw(mask).rounded_rectangle([0, 0, img.size[0] - 1, img.size[1] - 1], radius=r, fill=255)
    out = Image.new("RGBA", img.size, (0, 0, 0, 0))
    out.paste(img, (0, 0), mask)
    return out


def white(img):
    """Same shapes in white, for Android 13 themed (monochrome) icons."""
    a = img.getchannel("A")
    out = Image.new("RGBA", img.size, (255, 255, 255, 0))
    out.putalpha(a)
    return out


RES = "app/android/app/src/main/res"
DENSITIES = {"mdpi": 1, "hdpi": 1.5, "xhdpi": 2, "xxhdpi": 3, "xxxhdpi": 4}

# Adaptive icon layers are 108dp; launchers mask them to a shape and only the
# central 66dp circle is sure to show. The art reaches 0.48 of its box from
# the centre, so 0.58 keeps it inside that circle with a little air.
ADAPTIVE_SCALE = 0.58


def android():
    fg = foreground(ADAPTIVE_SCALE)
    mono = white(fg)
    legacy = rounded(full(0.80), 0.18)
    for name, f in DENSITIES.items():
        d = f"{RES}/mipmap-{name}"
        save(legacy, int(48 * f), f"{d}/ic_launcher.png")
        save(fg, int(108 * f), f"{d}/ic_launcher_foreground.png")
        save(mono, int(108 * f), f"{d}/ic_launcher_monochrome.png")
    os.makedirs(f"{RES}/mipmap-anydpi-v26", exist_ok=True)
    with open(f"{RES}/mipmap-anydpi-v26/ic_launcher.xml", "w") as fh:
        fh.write("""<?xml version="1.0" encoding="utf-8"?>
<!-- Generated by store/graphics/make_graphics.py -->
<adaptive-icon xmlns:android="http://schemas.android.com/apk/res/android">
    <background android:drawable="@drawable/ic_launcher_background" />
    <foreground android:drawable="@mipmap/ic_launcher_foreground" />
    <monochrome android:drawable="@mipmap/ic_launcher_monochrome" />
</adaptive-icon>
""")
    hexc = lambda c: "#FF%02X%02X%02X" % c
    with open(f"{RES}/drawable/ic_launcher_background.xml", "w") as fh:
        fh.write(f"""<?xml version="1.0" encoding="utf-8"?>
<!-- Generated by store/graphics/make_graphics.py -->
<shape xmlns:android="http://schemas.android.com/apk/res/android" android:shape="rectangle">
    <gradient android:angle="270" android:startColor="{hexc(GROUND_TOP)}" android:endColor="{hexc(GROUND_BOT)}" />
</shape>
""")


def windows():
    img = rounded(full(0.80), 0.18).resize((256, 256), Image.LANCZOS)
    img.save("app/windows/runner/resources/app_icon.ico",
             sizes=[(16, 16), (24, 24), (32, 32), (48, 48), (64, 64), (128, 128), (256, 256)])


def _font(path, size, variation=None):
    f = ImageFont.truetype(path, size)
    if variation:
        try:
            f.set_variation_by_name(variation)
        except Exception:
            pass
    return f


def feature_graphic(path):
    W, H = 1024, 500
    bg = ground().resize((W, H), Image.LANCZOS)
    d = ImageDraw.Draw(bg)
    # icon on the left, without its own ground so it sits on the banner
    ic = foreground(0.92).resize((300, 300), Image.LANCZOS)
    bg.alpha_composite(ic, (70, (H - 300) // 2))
    inter = "app/assets/fonts/Inter.ttf"
    mono = "app/assets/fonts/JetBrainsMono-Regular.ttf"
    title = _font(inter, 92, b"Bold")
    tag = _font(inter, 34, b"Medium")
    code = _font(mono, 26)
    x = 420
    d.text((x, 118), "SSH Sync", font=title, fill=(0xEE, 0xF2, 0xF6))
    d.text((x, 236), "Private SSH client with", font=tag, fill=(0xB8, 0xC2, 0xCE))
    d.text((x, 280), "end-to-end encrypted sync", font=tag, fill=(0xB8, 0xC2, 0xCE))
    d.text((x, 350), "$ ssh you@home-server", font=code, fill=ACCENT)
    bg.convert("RGB").save(path, optimize=True)


def flatten_screenshots(folder="store/graphics/screenshots"):
    if not os.path.isdir(folder):
        return
    for name in sorted(os.listdir(folder)):
        if name.endswith(".png"):
            path = os.path.join(folder, name)
            img = Image.open(path)
            if img.mode != "RGB":
                img.convert("RGB").save(path, optimize=True)


if __name__ == "__main__":
    here = os.path.dirname(os.path.abspath(__file__))
    os.chdir(os.path.join(here, "..", ".."))
    android()
    windows()
    save(full(0.80), 512, "store/graphics/icon-512.png")
    feature_graphic("store/graphics/feature-graphic-1024x500.png")
    flatten_screenshots()
    print("done")
