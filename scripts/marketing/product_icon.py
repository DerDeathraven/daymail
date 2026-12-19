#!/usr/bin/env python3
"""Render the Daymail marketing icon with librsvg, Pillow and macOS iconutil."""

import io
from pathlib import Path
import subprocess
import tempfile
import xml.etree.ElementTree as ET

from PIL import Image, ImageFilter


BRAND = Path(__file__).resolve().parents[2] / "docs/marketing/product-page/brand"
SVG = "http://www.w3.org/2000/svg"
ET.register_namespace("", SVG)

# The flat mark is the geometry master. Its daylight and paper folds also appear
# on the app tile with the light falling from the upper left.
PAINT = """
<defs>
  <linearGradient id="tile" x2="0.84" y2="1" gradientUnits="objectBoundingBox">
    <stop stop-color="#364C45"/><stop offset="0.42" stop-color="#202F2C"/>
    <stop offset="1" stop-color="#14191C"/>
  </linearGradient>
  <linearGradient id="edge" x2="0.45" y2="1">
    <stop stop-color="#738E80"/><stop offset=".42" stop-color="#354943"/><stop offset="1" stop-color="#1D2827"/>
  </linearGradient>
  <linearGradient id="sunlight" x2=".6" y2="1">
    <stop stop-color="#FFFDEE"/><stop offset="1" stop-color="#EFE7CB"/>
  </linearGradient>
  <linearGradient id="wings" x2="1" y2=".83">
    <stop stop-color="#78D7A7"/><stop offset=".54" stop-color="#4DBB90"/><stop offset="1" stop-color="#269873"/>
  </linearGradient>
  <linearGradient id="pocket" x2=".84" y2="1">
    <stop stop-color="#78DEAD"/><stop offset="1" stop-color="#4DBD90"/>
  </linearGradient>
  <linearGradient id="paper" x2=".35" y2="1">
    <stop stop-color="#ADF2D2"/><stop offset=".58" stop-color="#88E3B8"/><stop offset="1" stop-color="#65D8A5"/>
  </linearGradient>
</defs>
"""

TILE = """
<rect x="101" y="98" width="822" height="822" rx="182"
      fill="url(#tile)" stroke="url(#edge)" stroke-width="3"/>
"""


def render_svg(fragment, size):
    svg = f'<svg xmlns="{SVG}" viewBox="0 0 1024 1024">{PAINT}{fragment}</svg>'
    data = subprocess.check_output(["rsvg-convert", "--width", str(size), "--height", str(size)], input=svg.encode())
    return Image.open(io.BytesIO(data)).convert("RGBA")


def shadow(layer, radius, dy, opacity):
    """Keep shadows off the transparent corners and independent of SVG filter support."""
    alpha = layer.getchannel("A")
    mask = Image.new("L", layer.size)
    mask.paste(alpha, (0, dy))
    mask = mask.filter(ImageFilter.GaussianBlur(radius)).point(lambda a: round(a * opacity))
    shaded = Image.new("RGBA", layer.size, "#08130F")
    shaded.putalpha(mask)
    return shaded


def paint_mark():
    mark = ET.parse(BRAND / "daymail-mark.svg")
    fills = {"sun": "url(#sunlight)", "envelope": "url(#wings)",
             "bottom-fold": "url(#pocket)", "flap": "url(#paper)"}
    parts = []
    for path in mark.getroot().findall(f"{{{SVG}}}path"):
        identity = path.attrib["id"]
        if identity in fills:
            path.set("fill", fills[identity])
        if identity == "sun":
            path.set("stroke", "#334D40")
            path.set("stroke-width", "1.25")
        if identity == "rays":
            path.set("stroke", "#C7E4CE")
        parts.append(ET.tostring(path, encoding="unicode"))
    # Highlight just the upper edge of the flap, ending inside its rounded corners.
    parts.append('<path d="M19 41.5h122" fill="none" stroke="#E3F8E7" '
                 'stroke-linecap="round" stroke-width="0.7" opacity=".8"/>')
    return '<g transform="translate(144 247) scale(4.6)">' + "".join(parts) + "</g>"


def app_artwork():
    # Render at twice the delivery scale to preserve smooth low-contrast curves.
    tile = render_svg(TILE, 2048)
    mark = render_svg(paint_mark(), 2048)
    artwork = shadow(tile, 17, 15, 0.26)
    artwork.alpha_composite(tile)
    artwork.alpha_composite(shadow(mark, 19, 19, 0.38))
    artwork.alpha_composite(mark)
    return artwork


def main():
    source = app_artwork()
    def resized(size):
        return source.resize((size, size), Image.Resampling.LANCZOS)

    resized(1024).save(BRAND / "daymail-icon-1024.png", optimize=True)
    resized(256).save(BRAND / "daymail-icon-256.webp", lossless=True, method=6)
    with tempfile.TemporaryDirectory() as work:
        iconset = Path(work) / "Daymail.iconset"
        iconset.mkdir()
        for points in (16, 32, 128, 256, 512):
            for ratio, suffix in ((1, ""), (2, "@2x")):
                resized(points * ratio).save(iconset / f"icon_{points}x{points}{suffix}.png")
        subprocess.run(["iconutil", "-c", "icns", str(iconset), "-o", str(BRAND / "Daymail.icns")], check=True)


if __name__ == "__main__":
    main()
