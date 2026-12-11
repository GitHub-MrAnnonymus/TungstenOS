#!/usr/bin/env python3
"""Renders the default TungstenOS wallpaper: the logo on a topographic pattern.

The pattern is Hero Patterns' "Topography" by Steve Schoger (https://heropatterns.com,
CC BY 4.0; topography.svg here, one 600x600 tile), laid out as the Dux Labs wallpaper
creator (https://wallpaper.duxlabs.dev, MIT) draws it: the tile at twice its size,
repeated from the top-left corner, in the line colour over the background. The credit
ships next to the wallpaper.

On top of it: a soft dark fade, so the contour lines thin out around the logo, and the
full logo from make-logo.py (run that first if the logo changed). Needs rsvg-convert.

One image for every screen shape: it is 16:10, and the shell's "Fill" mode scales it to
the screen's width and trims the top and bottom on wider screens (120 px each at 16:9).
The pattern is the same everywhere and the logo is centred, so nothing is lost.

Writes root_files/usr/share/backgrounds/tungstenos/tungstenos.png (run from anywhere,
then commit the result).
"""
import re
import subprocess
from pathlib import Path

BRANDING = Path(__file__).resolve().parent
ROOT = BRANDING.parent / "root_files"
TILE = BRANDING / "topography.svg"
LOGO = ROOT / "usr/share/pixmaps/tungstenos.svg"
OUTPUT = ROOT / "usr/share/backgrounds/tungstenos/tungstenos.png"

WIDTH, HEIGHT = 3840, 2400  # 16:10
TILE_SCALE = 2              # the 600 px tile repeats every 1200 px
LOGO_SIZE = 520             # the logo's square, in pixels
FADE_RADIUS = 520           # the dark fade around it
BACKGROUND = "#131313"
LINES = "#2d2d2d"


def svg_body(path):
    """An SVG file without its outer <svg> element, and its viewBox."""
    text = path.read_text()
    view_box = re.search(r'viewBox="([^"]+)"', text).group(1)
    body = re.sub(r"^<svg[^>]*>", "", text.strip(), count=1)
    body = re.sub(r"</svg>\s*$", "", body)
    return body, view_box


def wallpaper_svg():
    tile, tile_box = svg_body(TILE)
    tile = tile.replace('fill="#000"', f'fill="{LINES}"')
    tile_size = float(tile_box.split()[2]) * TILE_SCALE
    logo, logo_box = svg_body(LOGO)
    center_x, center_y = WIDTH / 2, HEIGHT / 2
    logo_x, logo_y = center_x - LOGO_SIZE / 2, center_y - LOGO_SIZE / 2
    return f"""<svg xmlns="http://www.w3.org/2000/svg" width="{WIDTH}" height="{HEIGHT}" viewBox="0 0 {WIDTH} {HEIGHT}">
<defs>
  <pattern id="topography" width="{tile_size}" height="{tile_size}" patternUnits="userSpaceOnUse">
    <g transform="scale({TILE_SCALE})">{tile}</g>
  </pattern>
  <radialGradient id="fade" cx="{center_x}" cy="{center_y}" r="{FADE_RADIUS}" gradientUnits="userSpaceOnUse">
    <stop offset="0" stop-color="{BACKGROUND}" stop-opacity="1"/>
    <stop offset="0.55" stop-color="{BACKGROUND}" stop-opacity="0.85"/>
    <stop offset="1" stop-color="{BACKGROUND}" stop-opacity="0"/>
  </radialGradient>
</defs>
<rect width="{WIDTH}" height="{HEIGHT}" fill="{BACKGROUND}"/>
<rect width="{WIDTH}" height="{HEIGHT}" fill="url(#topography)"/>
<rect x="{center_x - FADE_RADIUS}" y="{center_y - FADE_RADIUS}"
      width="{2 * FADE_RADIUS}" height="{2 * FADE_RADIUS}" fill="url(#fade)"/>
<svg x="{logo_x}" y="{logo_y}" width="{LOGO_SIZE}" height="{LOGO_SIZE}" viewBox="{logo_box}">
{logo}
</svg>
</svg>
"""


def main():
    OUTPUT.parent.mkdir(parents=True, exist_ok=True)
    subprocess.run(["rsvg-convert", "-o", str(OUTPUT)], input=wallpaper_svg().encode(),
                   check=True)
    print(f"wrote {OUTPUT}")


if __name__ == "__main__":
    main()
