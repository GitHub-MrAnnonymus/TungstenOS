#!/usr/bin/env python3
"""Generates the TungstenOS logo files from one geometry.

The mark: an isometric body-centred cubic cell (tungsten's crystal lattice). Four of its
real edges trace a W - down the left edge, up to the near corner, down, up the right
edge - whose middle peak lands on the body-centred atom. The W is drawn as a glowing
filament, the rest of the cell as a metal frame.

Writes into root_files/ (run from anywhere, then commit the results):
  usr/share/pixmaps/tungstenos.svg            full mark (coiled filament, atoms, glow)
  usr/share/pixmaps/tungstenos-small.svg      small sizes (straight filament, no blur)
  usr/share/icons/hicolor/scalable/apps/tungstenos.svg
  usr/share/plymouth/themes/tungsten/{frame,cold,hot,glow}.svg   boot splash layers
  usr/share/plymouth/themes/tungsten/warn-*.svg   boot warning screens (filament states,
                                              headlines, key caps, countdown bar)
  usr/share/tungsten/fastfetch-logo.txt       Braille version for fastfetch
"""
import math
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent / "root_files"
R = 100.0
S = math.sqrt(3) / 2
P = {"T": (0, -R), "UR": (S * R, -R / 2), "LR": (S * R, R / 2), "B": (0, R),
     "LL": (-S * R, R / 2), "UL": (-S * R, -R / 2), "C": (0, 0)}
W = [P[k] for k in ("UL", "LL", "C", "LR", "UR")]
FRAME = [("UL", "T"), ("T", "UR"), ("LL", "B"), ("B", "LR"), ("C", "T")]
CORNERS = ("T", "UR", "LR", "B", "LL", "UL")

METAL, METAL_DARK, GLOW, HOT, EMBER = "#8f96a3", "#2b2f36", "#ffb46b", "#fff3df", "#5a1f0a"


def f(n):
    return f"{n:.2f}"


def line(points):
    return "".join(("L" if i else "M") + f(x) + " " + f(y) for i, (x, y) in enumerate(points))


def coil_points(p1, p2, t0=0.0, t1=1.0, amp=5.5, waves=9, steps=140):
    """One edge of the coiled filament, from t0 to t1 along it."""
    (x1, y1), (x2, y2) = p1, p2
    dx, dy = x2 - x1, y2 - y1
    length = math.hypot(dx, dy)
    nx, ny = -dy / length, dx / length
    out = []
    for j in range(round(steps * t0), round(steps * t1) + 1):
        t = j / steps
        env = min(1, t * 6, (1 - t) * 6)
        o = math.sin(t * waves * 2 * math.pi) * amp * env
        out.append((x1 + dx * t + nx * o, y1 + dy * t + ny * o))
    return out


def coil(points, amp=5.5, waves=9, steps=140):
    """The W as a coiled filament: a sine offset across each edge, flat at the corners."""
    out = []
    for p1, p2 in zip(points, points[1:]):
        out += coil_points(p1, p2, amp=amp, waves=waves, steps=steps)
    return line(out)


def svg(body, pad=22):
    v = R + pad
    return (f'<svg xmlns="http://www.w3.org/2000/svg" viewBox="{f(-v)} {f(-v)} {f(2 * v)} {f(2 * v)}" '
            f'width="512" height="512">\n<defs><filter id="blur" x="-50%" y="-50%" width="200%" height="200%">'
            f'<feGaussianBlur stdDeviation="9"/></filter></defs>\n{body}</svg>\n')


def frame_paths(color, width, opacity=1.0):
    return "".join(f'<path d="{line([P[a], P[b]])}" stroke="{color}" stroke-width="{width}" '
                   f'stroke-linecap="round" fill="none" opacity="{opacity}"/>\n' for a, b in FRAME)


def atoms(color, r=5.5):
    return "".join(f'<circle cx="{f(P[k][0])}" cy="{f(P[k][1])}" r="{r}" fill="{color}"/>\n' for k in CORNERS)


def glow_path(color, width, opacity):
    return (f'<path d="{line(W)}" stroke="{color}" stroke-width="{width}" stroke-linejoin="round" '
            f'stroke-linecap="round" fill="none" opacity="{opacity}" filter="url(#blur)"/>\n')


def filament(d, color, width):
    return (f'<path d="{d}" stroke="{color}" stroke-width="{width}" stroke-linejoin="round" '
            f'stroke-linecap="round" fill="none"/>\n')


def centre(color, halo=True):
    s = f'<circle cx="0" cy="0" r="22" fill="{GLOW}" opacity=".35" filter="url(#blur)"/>\n' if halo else ""
    return s + f'<circle cx="0" cy="0" r="9" fill="{color}"/>\n'


def write(rel, text):
    p = ROOT / rel
    p.parent.mkdir(parents=True, exist_ok=True)
    p.write_text(text)
    print("wrote", p.relative_to(ROOT.parent))


full = svg(frame_paths(METAL, 2.2, 0.9) + glow_path(GLOW, 30, 0.35)
           + filament(coil(W), GLOW, 3.7) + atoms(METAL) + centre(HOT))
small = svg(frame_paths(METAL, 6) + filament(line(W), GLOW, 13)
            + atoms(METAL, 8) + centre(HOT, halo=False), pad=14)
write("usr/share/pixmaps/tungstenos.svg", full)
write("usr/share/icons/hicolor/scalable/apps/tungstenos.svg", full)
write("usr/share/pixmaps/tungstenos-small.svg", small)

# Plymouth: layers stacked by the script; the hot filament and glow fade in with progress.
T = "usr/share/plymouth/themes/tungsten/"
write(T + "frame.svg", svg(frame_paths(METAL_DARK, 2.2) + atoms(METAL_DARK)))
write(T + "cold.svg", svg(filament(coil(W), EMBER, 3.7) + centre(EMBER, halo=False)))
write(T + "hot.svg", svg(filament(coil(W), GLOW, 3.7) + centre(HOT, halo=False)))
write(T + "glow.svg", svg(glow_path(GLOW, 30, 0.55)
                          + '<circle cx="0" cy="0" r="22" fill="#ffb46b" opacity=".5" filter="url(#blur)"/>\n'))


# One dot of the passphrase/PIN prompt (fonts in the initramfs lack ●): a round point with
# a soft glow, rendered at its displayed size (24 px), as Plymouth scales coarsely.
write(T + "bullet.svg",
      '<svg xmlns="http://www.w3.org/2000/svg" viewBox="-12 -12 24 24" width="24" height="24">\n'
      '<defs><filter id="b" x="-50%" y="-50%" width="200%" height="200%"><feGaussianBlur stdDeviation="2.2"/></filter>\n'
      f'<radialGradient id="g"><stop offset="0" stop-color="{HOT}"/><stop offset="1" stop-color="{GLOW}"/></radialGradient></defs>\n'
      f'<circle r="6.5" fill="{GLOW}" opacity=".35" filter="url(#b)"/>\n<circle r="3.6" fill="url(#g)"/>\n</svg>\n')


# The wordmark at the bottom of the boot splash. Text in Manrope, rendered to PNG at build
# time (rsvg-convert, with the font installed), so Plymouth needs no fonts for it.
write(T + "wordmark.svg",
      '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 1000 140" width="1000" height="140">\n'
      # Semibold with Manrope's own spacing: at boot sizes a lighter weight with extra
      # tracking falls apart into single letters. A lighter grey than the frame metal,
      # so the thin strokes keep their contrast on black.
      '<text x="500" y="100" text-anchor="middle" font-family="Manrope, sans-serif" font-weight="600" '
      'font-size="84" letter-spacing="1">'
      '<tspan fill="#a3a9b4">Tungsten</tspan>'
      f'<tspan fill="{GLOW}">OS</tspan></text>\n</svg>\n')



# Boot warning screens (/usr/lib/tungsten/boot-warning): the cell with the filament in the
# state's colour, drawn over frame.png, as a straight W (the splash keeps its coil): calmer
# than the heated filament, and the same on every screen. Glowing red: /usr was damaged and
# the previous version started, or this version is below the rollback floor. Burnt out
# (dark, broken, no glow): damaged with nothing to fall back to. Amber: Secure Boot is off,
# or rollback protection is not set up. Headlines and key caps are fixed text in Manrope
# SemiBold, rendered to PNG at build time like the wordmark (Plymouth draws text in one
# weight only).
RED, BURNT = "#ff6b61", "#a8342c"
AMBER = "#ffc53d"
for name, color in (("red", RED), ("amber", AMBER)):
    write(T + f"warn-{name}.svg", svg(glow_path(color, 22, 0.55) + filament(line(W), color, 4.2)))


def along(p1, p2, t):
    return (p1[0] + (p2[0] - p1[0]) * t, p1[1] + (p2[1] - p1[1]) * t)


# Broken where the inner strokes meet the centre: the left one stops short, with a piece
# hanging down from where it broke; the right one is gone for its first third.
edges = list(zip(W, W[1:]))
break_at = along(*edges[1], 0.70)
hang = (break_at[0] + 9.0, break_at[1] + 6.5)
pieces = [[edges[0][0], edges[0][1]], [edges[1][0], along(*edges[1], 0.58)], [break_at, hang],
          [along(*edges[2], 0.32), edges[2][1]], [edges[3][0], edges[3][1]]]
write(T + "warn-burnt.svg", svg("".join(filament(line(p), BURNT, 4.2) for p in pieces)))
# The dot between details and between choices on the bottom line.
write(T + "warn-dot.svg",
      '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 16 16" width="16" height="16">'
      '<circle cx="8" cy="8" r="7" fill="#6b717c"/></svg>\n')

def text_svg(text, color, size=84, weight=600):
    return ('<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 1800 140" width="1800" height="140">\n'
            f'<text x="900" y="100" text-anchor="middle" font-family="Manrope, sans-serif" '
            f'font-weight="{weight}" font-size="{size}">{text}</text>\n</svg>\n').replace(
                "<text ", f'<text fill="{color}" ')

write(T + "warn-title-damaged.svg", text_svg("System files were damaged", RED))
write(T + "warn-title-broken.svg", text_svg("System files are damaged", RED))
write(T + "warn-title-secureboot.svg", text_svg("Secure Boot is off", AMBER))
# Rollback protection (/usr/lib/tungsten/rollback): red, this version is below the floor;
# amber, the TPM has no floor yet.
write(T + "warn-title-rollback.svg", text_svg("This version may not start", RED))
write(T + "warn-title-rollback-setup.svg", text_svg("Rollback protection is off", AMBER))
# Outlined key caps; enter-default is filled: the choice taken by default when a screen
# offers two.
for name, key, fill, stroke, ink in (("enter", "Enter", "none", "#6b717c", "#eef0f3"),
                                     ("space", "Space", "none", "#6b717c", "#eef0f3"),
                                     ("enter-default", "Enter", "#eef0f3", "#eef0f3", "#0d0f12")):
    write(T + f"warn-key-{name}.svg",
          '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 120 48" width="120" height="48">\n'
          f'<rect x="1.5" y="1.5" width="117" height="45" rx="9" fill="{fill}" stroke="{stroke}" stroke-width="2.5"/>\n'
          '<text x="60" y="32" text-anchor="middle" font-family="Manrope, sans-serif" font-weight="600" '
          f'font-size="22" fill="{ink}">{key}</text>\n</svg>\n')
# Countdown bar: solid pixels, scaled by the script.
for name, color in (("track", "#1d2026"), ("fill", AMBER)):
    write(T + f"warn-bar-{name}.svg",
          f'<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 4 4" width="4" height="4">'
          f'<rect width="4" height="4" fill="{color}"/></svg>\n')


# fastfetch: Braille (2x4 dots per character), $1 frame grey, $2 filament orange.
def braille():
    cols, rows = 30, 15
    wdots, hdots = cols * 2, rows * 4
    scale = (hdots / 2 - 2) / R
    cx, cy = wdots / 2, hdots / 2
    grid = [[0] * wdots for _ in range(hdots)]
    kind = [[0] * wdots for _ in range(hdots)]

    def plot(x, y, k):
        xi, yi = int(round(cx + x * scale)), int(round(cy + y * scale))
        if 0 <= xi < wdots and 0 <= yi < hdots:
            grid[yi][xi] = 1
            kind[yi][xi] = max(kind[yi][xi], k)

    def seg(a, b, k, thick=0):
        n = 200
        for i in range(n + 1):
            t = i / n
            x, y = a[0] + (b[0] - a[0]) * t, a[1] + (b[1] - a[1]) * t
            for ox in range(-thick, thick + 1):
                plot(x + ox / scale, y, k)

    for a, b in FRAME:
        seg(P[a], P[b], 1)
    for a, b in zip(W, W[1:]):
        seg(a, b, 2, thick=1)
    bits = [(0, 0, 0x01), (0, 1, 0x02), (0, 2, 0x04), (1, 0, 0x08), (1, 1, 0x10), (1, 2, 0x20), (0, 3, 0x40), (1, 3, 0x80)]
    out = []
    for r in range(rows):
        s, cur = "", None
        for c in range(cols):
            code, k = 0, 0
            for dx, dy, bit in bits:
                y, x = r * 4 + dy, c * 2 + dx
                if grid[y][x]:
                    code |= bit
                    k = max(k, kind[y][x])
            want = "$2" if k == 2 else "$1"
            if code and want != cur:
                s += want
                cur = want
            s += chr(0x2800 + code) if code else " "
        out.append(s.rstrip())
    return "\n".join(out) + "\n"


write("usr/share/tungsten/fastfetch-logo.txt", braille())
