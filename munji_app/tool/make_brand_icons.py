"""Makes the app icon sources and the status-bar icon from the Munji logo.

Run from munji_app/:

    python tool/make_brand_icons.py [preview_dir]

Reads assets/brand/logo-mark.png (the heart from the official brand
guideline, page 3, unedited) and writes:

  assets/brand/icon_foreground.png  1024x1024, transparent, heart 60% tall
                                    (inside the adaptive icon's safe zone)
  assets/brand/icon_full.png        1024x1024, opaque on #FFFFFF, heart 64%
                                    or, as here, the logo's own 626 px (61%)
                                    when 64% would enlarge it
  android/app/src/main/res/drawable-*/ic_stat_munji.png
                                    the heart's shape in white, for the
                                    monitoring notification (24 to 96 px,
                                    shape inside 22 of 24 dp)

The logo is only scaled down, never up, and its colour is never changed:
the guideline allows no other colour (but black) for the logo. The
status-bar icon is a white silhouette because Android draws every app's
small notification icon as a one-colour shape in a colour of its own.

Then flutter_launcher_icons makes the launcher icons from the two 1024
sources (pubspec.yaml). With preview_dir, it also writes previews there
(white on dark grey at 24 and 48 px, and a small icon_full) to look at.

Needs Python 3 and Pillow.
"""

import sys
from collections import Counter
from pathlib import Path

from PIL import Image

ROOT = Path(__file__).resolve().parent.parent
LOGO = ROOT / "assets/brand/logo-mark.png"
BRAND = ROOT / "assets/brand"
RES = ROOT / "android/app/src/main/res"

LOGO_SIZE = (674, 674)
HEART_SIZE = (495, 626)
BRAND_BLUE = (0x00, 0x53, 0x7A)

SOURCE = 1024
FOREGROUND_HEIGHT = 0.60
FULL_HEIGHT = 0.64

# drawable density -> pixels of a 24 dp icon
STATUS_SIZES = {"mdpi": 24, "hdpi": 36, "xhdpi": 48, "xxhdpi": 72, "xxxhdpi": 96}
STATUS_SHAPE = 22 / 24


def fail(message):
    print("STOP: " + message)
    sys.exit(1)


def most_common_opaque(image):
    """The most common colour of the fully opaque pixels that are not white."""
    pixels = [p[:3] for p in image.convert("RGBA").getdata()
              if p[3] == 255 and p[:3] != (255, 255, 255)]
    return Counter(pixels).most_common(1)[0][0], len(pixels)


def check_logo():
    if not LOGO.exists():
        fail(f"{LOGO.relative_to(ROOT)} is missing")
    logo = Image.open(LOGO).convert("RGBA")
    if logo.size != LOGO_SIZE:
        fail(f"logo is {logo.size}, expected {LOGO_SIZE}")
    box = logo.getchannel("A").getbbox()
    size = (box[2] - box[0], box[3] - box[1])
    if size != HEART_SIZE:
        fail(f"heart is {size}, expected {HEART_SIZE}")
    colour, _ = most_common_opaque(logo)
    if colour != BRAND_BLUE:
        fail(f"logo colour is #{bytes(colour).hex()}, expected #00537a")
    print(f"logo: {logo.size}, heart {size} at {box}, colour #{bytes(colour).hex()}")
    return logo.crop(box)


def scaled(heart, height):
    """The heart at [height] px tall, same proportions. Down only."""
    if height > heart.height:
        fail(f"{height} px would enlarge the {heart.height} px logo")
    width = round(heart.width * height / heart.height)
    # Pillow scales RGBA with premultiplied alpha, so the edges do not
    # darken or pick up the colour of the transparent pixels.
    return heart.resize((width, height), Image.LANCZOS)


def centred(canvas, image):
    x = (canvas.width - image.width) // 2
    y = (canvas.height - image.height) // 2
    canvas.alpha_composite(image, (x, y))
    return canvas


def make_sources(heart):
    foreground = centred(
        Image.new("RGBA", (SOURCE, SOURCE), (0, 0, 0, 0)),
        scaled(heart, round(SOURCE * FOREGROUND_HEIGHT)))
    foreground.save(BRAND / "icon_foreground.png")

    # 64% of 1024 is 655 px, more than the logo's 626: that would enlarge
    # it. So the heart stays at its own 626 px (61%), pixel for pixel.
    full_height = min(round(SOURCE * FULL_HEIGHT), heart.height)
    if full_height < round(SOURCE * FULL_HEIGHT):
        print(f"icon_full.png: 64% would be {round(SOURCE * FULL_HEIGHT)} px, "
              f"more than the logo's {heart.height}; the heart stays "
              f"{full_height} px ({full_height / SOURCE:.1%})")
    full = centred(
        Image.new("RGBA", (SOURCE, SOURCE), (255, 255, 255, 255)),
        heart if full_height == heart.height else scaled(heart, full_height)
    ).convert("RGB")
    full.save(BRAND / "icon_full.png")

    for name, image in (("icon_foreground", foreground), ("icon_full", full)):
        colour, count = most_common_opaque(image)
        print(f"{name}.png: {image.size} {image.mode}, "
              f"most common opaque colour #{bytes(colour).hex()} ({count} px)")
        if image.size != (SOURCE, SOURCE) or colour != BRAND_BLUE:
            fail(f"{name}.png is not as expected")
    return full


def make_status_icons(heart):
    alpha = heart.getchannel("A")
    icons = {}
    for density, px in STATUS_SIZES.items():
        height = round(px * STATUS_SHAPE)
        width = round(heart.width * height / heart.height)
        shape = alpha.resize((width, height), Image.LANCZOS)
        icon = Image.new("RGBA", (px, px), (255, 255, 255, 0))
        mask = Image.new("L", (px, px), 0)
        mask.paste(shape, ((px - width) // 2, (px - height) // 2))
        icon.putalpha(mask)
        folder = RES / f"drawable-{density}"
        folder.mkdir(exist_ok=True)
        icon.save(folder / "ic_stat_munji.png")
        pixels = list(icon.getdata())
        white = all(p[:3] == (255, 255, 255) for p in pixels)
        shown = sum(1 for p in pixels if p[3] > 0)
        print(f"drawable-{density}/ic_stat_munji.png: {px}x{px}, "
              f"shape {width}x{height}, {shown} px not transparent, "
              f"every pixel white or transparent: {white}")
        if not white:
            fail("ic_stat_munji has a pixel that is not white")
        icons[px] = icon
    return icons


def write_previews(folder, icons, full):
    folder.mkdir(parents=True, exist_ok=True)
    for px in (24, 48):
        pad = px // 2
        board = Image.new("RGBA", (px + 2 * pad, px + 2 * pad), (0x30, 0x30, 0x30, 255))
        board.alpha_composite(icons[px], (pad, pad))
        board.convert("RGB").save(folder / f"preview_ic_stat_munji_{px}.png")
        # the same, 8x (nearest) so the pixels can be seen
        board.resize((board.width * 8, board.height * 8), Image.NEAREST) \
            .convert("RGB").save(folder / f"preview_ic_stat_munji_{px}_x8.png")
    full.resize((192, 192), Image.LANCZOS).save(folder / "preview_icon_full_192.png")
    print(f"previews in {folder}")


def main():
    heart = check_logo()
    full = make_sources(heart)
    icons = make_status_icons(heart)
    if len(sys.argv) > 1:
        write_previews(Path(sys.argv[1]), icons, full)


if __name__ == "__main__":
    main()
