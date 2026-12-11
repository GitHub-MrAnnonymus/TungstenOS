#!/usr/bin/env python3
"""Renders the default TungstenOS wallpaper: the logo on a topographic pattern.

The pattern (wallpaper-topography.png, 3840x2160) was made with the Dux Labs wallpaper
creator (https://wallpaper.duxlabs.dev, MIT) from Hero Patterns' "Topography" by Steve
Schoger (https://heropatterns.com, CC BY 4.0). The credit ships next to the wallpaper.

On top of it: a soft dark fade, so the contour lines thin out around the logo, and the
full logo from make-logo.py (run that first if the logo changed). Needs rsvg-convert.

Writes root_files/usr/share/backgrounds/tungstenos/tungstenos.png (run from anywhere,
then commit the result).
"""
import re
import subprocess
import tempfile
from pathlib import Path

BRANDING = Path(__file__).resolve().parent
ROOT = BRANDING.parent / "root_files"
PATTERN = BRANDING / "wallpaper-topography.png"
LOGO = ROOT / "usr/share/pixmaps/tungstenos.svg"
OUTPUT = ROOT / "usr/share/backgrounds/tungstenos/tungstenos.png"

WIDTH, HEIGHT = 3840, 2160
LOGO_SIZE = 520           # the logo's square, in pixels
FADE_RADIUS = 520         # the dark fade around it
BACKGROUND = "#121212"    # the pattern's background colour


def logo_body():
    """The logo SVG without its outer <svg> element, and its viewBox."""
    text = LOGO.read_text()
    view_box = re.search(r'viewBox="([^"]+)"', text).group(1)
    body = re.sub(r"^<svg[^>]*>", "", text.strip(), count=1)
    body = re.sub(r"</svg>\s*$", "", body)
    return body, view_box


def wallpaper_svg():
    body, view_box = logo_body()
    center_x, center_y = WIDTH / 2, HEIGHT / 2
    logo_x, logo_y = center_x - LOGO_SIZE / 2, center_y - LOGO_SIZE / 2
    return f"""<svg xmlns="http://www.w3.org/2000/svg" xmlns:xlink="http://www.w3.org/1999/xlink"
     width="{WIDTH}" height="{HEIGHT}" viewBox="0 0 {WIDTH} {HEIGHT}">
<image href="{PATTERN.name}" xlink:href="{PATTERN.name}" x="0" y="0" width="{WIDTH}" height="{HEIGHT}"/>
<defs>
  <radialGradient id="fade" cx="{center_x}" cy="{center_y}" r="{FADE_RADIUS}" gradientUnits="userSpaceOnUse">
    <stop offset="0" stop-color="{BACKGROUND}" stop-opacity="1"/>
    <stop offset="0.55" stop-color="{BACKGROUND}" stop-opacity="0.85"/>
    <stop offset="1" stop-color="{BACKGROUND}" stop-opacity="0"/>
  </radialGradient>
</defs>
<rect x="{center_x - FADE_RADIUS}" y="{center_y - FADE_RADIUS}"
      width="{2 * FADE_RADIUS}" height="{2 * FADE_RADIUS}" fill="url(#fade)"/>
<svg x="{logo_x}" y="{logo_y}" width="{LOGO_SIZE}" height="{LOGO_SIZE}" viewBox="{view_box}">
{body}
</svg>
</svg>
"""


def main():
    OUTPUT.parent.mkdir(parents=True, exist_ok=True)
    # librsvg loads images only from the SVG's own folder, so the SVG goes next to the pattern.
    with tempfile.NamedTemporaryFile("w", suffix=".svg", dir=BRANDING) as svg:
        svg.write(wallpaper_svg())
        svg.flush()
        subprocess.run(["rsvg-convert", svg.name, "-o", str(OUTPUT)], check=True)
    print(f"wrote {OUTPUT}")


if __name__ == "__main__":
    main()
