# Draws the Convertor app icon in the style of René's Vector and Inspector icons: the same
# mountain and campfire artwork, a film strip ending in a gold play button instead of
# Inspector's PCB tracks, and the letters CO in the Space Age font in the center.
# Usage: python3 Icon/make-icon.py <output folder> [font .ttf] [text]  (default: the bundled Space Age, "CO")
#   writes foreground.png (for Icon/AppIcon.icon), full.png (square artwork) and
#   AppIcon.png (legacy macOS tile, for Support/AppIcon.png).
import sys, os
from PIL import Image, ImageDraw, ImageFont, ImageFilter

HERE = os.path.dirname(os.path.abspath(__file__))
ARTWORK = os.path.join(HERE, "..", "Sources", "VideoApp", "Resources", "About", "AboutArtwork.jpg")
S = 4            # supersampling
N = 1024
out = sys.argv[1]
font_path = sys.argv[2] if len(sys.argv) > 2 else os.path.join(HERE, "..", "Sources", "VideoApp", "Resources", "Fonts", "SpaceAge.ttf")
TEXT = sys.argv[3] if len(sys.argv) > 3 else "CO"

TRACK = (255, 255, 255, 215)
GOLD = (226, 184, 96, 255)
HOLE = (24, 30, 42, 255)
LETTER = (255, 255, 255, 255)


def s(v):
    return int(round(v * S))


def artwork():
    # The same framing as Vector's icon: a 522 px square of the 640×800 artwork, from the
    # mountain down to the campfire.
    art = Image.open(ARTWORK).convert("RGB")
    return art.crop((63, 172, 585, 694)).resize((N, N), Image.LANCZOS).convert("RGBA")


def foreground():
    W = N * S
    im = Image.new("RGBA", (W, W), (0, 0, 0, 0))
    d = ImageDraw.Draw(im)

    # A strip of film coming in from the bottom-left edge, left of the campfire, ending in a
    # gold play button: video in, HEVC out.
    top, bottom = 740, 870
    d.rounded_rectangle([s(-40), s(top), s(400), s(bottom)], radius=s(14), fill=TRACK)
    for x in range(-10, 380, 56):
        d.rounded_rectangle([s(x), s(top + 12), s(x + 30), s(top + 32)], radius=s(5), fill=HOLE)
        d.rounded_rectangle([s(x), s(bottom - 32), s(x + 30), s(bottom - 12)], radius=s(5), fill=HOLE)
    for x in (10, 140, 270):
        d.rounded_rectangle([s(x), s(top + 44), s(x + 110), s(bottom - 44)], radius=s(6), fill=HOLE)
    cx, cy, r = 460, (top + bottom) / 2, 52
    d.ellipse([s(cx - r), s(cy - r), s(cx + r), s(cy + r)], fill=GOLD)
    d.polygon([(s(cx - 16), s(cy - 26)), (s(cx - 16), s(cy + 26)), (s(cx + 28), s(cy))], fill=HOLE)

    # A soft shadow under the tracks and the letter, so they stand out from the artwork.
    letter = Image.new("RGBA", (W, W), (0, 0, 0, 0))
    ld = ImageDraw.Draw(letter)
    # Use exactly the font size of Inspector's icon: its rule (at most 460 px tall and 600 px
    # wide) applied to Inspector's letters "In". CO is wider, so it runs to the icon's edges.
    probe = ImageFont.truetype(font_path, 1000)
    pb = ld.textbbox((0, 0), "In", font=probe)
    k = min(s(460) / (pb[3] - pb[1]), s(600) / (pb[2] - pb[0]))
    font = ImageFont.truetype(font_path, int(1000 * k))
    box = ld.textbbox((0, 0), TEXT, font=font)
    x = (W - (box[2] - box[0])) / 2 - box[0]
    y = (W - (box[3] - box[1])) / 2 - box[1]
    ld.text((x, y), TEXT, font=font, fill=LETTER)
    im.alpha_composite(letter)

    shadow = Image.new("RGBA", (W, W), (0, 0, 0, 0))
    shadow.putalpha(im.getchannel("A").point(lambda a: int(a * 0.55)))
    small = shadow.resize((N // 2, N // 2), Image.LANCZOS).filter(ImageFilter.GaussianBlur(6))
    result = Image.new("RGBA", (W, W), (0, 0, 0, 0))
    result.alpha_composite(small.resize((W, W)), (0, s(6)))
    result.alpha_composite(im)
    return result.resize((N, N), Image.LANCZOS)


def squircle_mask(size, n=4.2):
    W = size * S
    m = Image.new("L", (W, W), 0)
    d = ImageDraw.Draw(m)
    h = W / 2
    for y in range(W):
        v = abs((y + 0.5 - h) / h) ** n
        if v >= 1:
            continue
        xr = (1 - v) ** (1 / n) * h
        d.line([(int(h - xr), y), (int(h + xr), y)], fill=255)
    return m.resize((size, size), Image.LANCZOS)


bg = artwork()
fg = foreground()
os.makedirs(out, exist_ok=True)
# The .icon gets the artwork and the drawing as one layer (the system adds its own shape and light).
full = bg.copy(); full.alpha_composite(fg)
full.save(os.path.join(out, "foreground.png"))
full.save(os.path.join(out, "full.png"))
# Legacy .icns artwork: the macOS squircle on Apple's grid (824 pt in 1024), no frame, no border.
tile = full.resize((824, 824), Image.LANCZOS)
tile.putalpha(squircle_mask(824))
canvas = Image.new("RGBA", (N, N), (0, 0, 0, 0))
canvas.alpha_composite(tile, (100, 100))
canvas.save(os.path.join(out, "AppIcon.png"))
