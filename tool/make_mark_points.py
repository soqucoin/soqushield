#!/usr/bin/env python3
"""Writes lib/theme/mark_points.dart: the Soqucoin mark as a set of points.

The splash draws the mark the way the site's scene does (soqu-web-next,
site/js/lattice.js, formLogo): points picked from the mark's own pixels on a
256 grid. The site samples at run time; the app ships the sample, so the
splash needs no image decode before its first frame and is the same on every
launch.

    python3 tool/make_mark_points.py path/to/soqucoin-mark.svg

The input is soqucoin-sites/soqu-web/images/soqucoin-mark.svg, pinned by hash:
the Forged Q-Spur mark of 28 November 2026.
The output is reproducible byte for byte (Pillow rasterises; the pick is
seeded). Needs Pillow.
"""

import base64
import hashlib
import math
import random
import re
import sys
from pathlib import Path

from PIL import Image, ImageChops, ImageDraw

SVG_SHA256 = "5c1e12bda10528dc53dc330e2a3887070f82861d83f5e10ea42561a3206987b4"
GRID = 256        # the site's sampling grid
SUPER = 8         # rasterise at GRID * SUPER, then keep cells more than half covered
COUNT = 2000      # points written, in an order where any prefix is evenly spread
MIN_GAP = 2.5     # grid cells between any two points
SEED = 20261013
OUT = Path(__file__).resolve().parent.parent / "lib" / "theme" / "mark_points.dart"


def num_list(text):
    return [float(v) for v in re.findall(r"-?\d*\.?\d+(?:[eE][-+]?\d+)?", text)]


def centreline(d):
    """The path (M, L and semicircular A only) as points with unit tangents."""
    tokens = re.findall(r"[MLA]|-?\d*\.?\d+", d)
    pts, i, x, y = [], 0, 0.0, 0.0
    while i < len(tokens):
        cmd = tokens[i]
        if cmd == "M":
            x, y = float(tokens[i + 1]), float(tokens[i + 2])
            i += 3
        elif cmd == "L":
            nx, ny = float(tokens[i + 1]), float(tokens[i + 2])
            dx, dy = nx - x, ny - y
            n = math.hypot(dx, dy)
            for s in range(0, 65):
                t = s / 64
                pts.append((x + dx * t, y + dy * t, dx / n, dy / n))
            x, y = nx, ny
            i += 3
        elif cmd == "A":
            r, _, _, _, sweep, nx, ny = (float(v) for v in tokens[i + 1:i + 8])
            if abs(math.hypot(nx - x, ny - y) - 2 * r) > 1e-6:
                raise SystemExit("only semicircular arcs are supported")
            cx, cy = (x + nx) / 2, (y + ny) / 2
            a0 = math.atan2(y - cy, x - cx)
            sign = 1 if sweep else -1          # y down: sweep 1 turns clockwise
            for s in range(0, 129):
                a = a0 + sign * math.pi * s / 128
                pts.append((cx + r * math.cos(a), cy + r * math.sin(a),
                            -sign * math.sin(a), sign * math.cos(a)))
            x, y = nx, ny
            i += 8
        else:
            raise SystemExit(f"unsupported path command {cmd!r}")
    return pts


def stroke_outline(line, width):
    """The outline of a butt-capped stroke along a smooth centre line."""
    h = width / 2
    left = [(px - ty * h, py + tx * h) for px, py, tx, ty in line]
    right = [(px + ty * h, py - tx * h) for px, py, tx, ty in line]
    return left + right[::-1]


def rasterise(svg):
    """The mark's coverage on the grid, drawn from the SVG's own figures.

    soqucoin-mark.svg (the Forged Q-Spur) is one ink: a ring and the Q's spur,
    with a wide S cut out of them, and a narrower S drawn in the cut, clipped
    to the ring's outer edge. Everything sits in one group transform.
    """
    vb = num_list(re.search(r'viewBox="([^"]+)"', svg).group(1))
    mask_el = re.search(r"<mask .*?</mask>", svg).group(0)
    ring = re.search(r'<circle cx="([^"]+)" cy="([^"]+)" r="([^"]+)"[^>]*stroke-width="([^"]+)"', mask_el)
    rcx, rcy, rr, rw = (float(v) for v in ring.groups())
    spur = num_list(re.search(r'<polygon points="([^"]+)"', mask_el).group(1))
    spur = list(zip(spur[0::2], spur[1::2]))
    d = re.search(r'<path d="([^"]+)"', mask_el).group(1)
    cut_w = float(re.search(r'<path [^>]*stroke-width="([^"]+)"', mask_el).group(1))
    rot, ox, oy = num_list(re.search(r'rotate\(([^)]+)\)', mask_el).group(1))
    clip = re.search(r'<clipPath .*?<circle cx="([^"]+)" cy="([^"]+)" r="([^"]+)"', svg)
    ccx, ccy, cr = (float(v) for v in clip.groups())
    body = svg[svg.index("</defs>"):]
    s_w = float(re.search(r'<g clip-path=[^>]*><path [^>]*stroke-width="([^"]+)"', body).group(1))
    gt = re.search(r'translate\(([^)]+)\) scale\(([^)]+)\) translate\(([^)]+)\)', body)
    (t1x, t1y), (k,), (t2x, t2y) = (num_list(g) for g in gt.groups())

    size = GRID * SUPER
    px = size / max(vb[2], vb[3])                     # xMidYMid meet
    a = math.radians(rot)

    def to_grid(x, y, rotate=False):
        if rotate:
            x, y = x - ox, y - oy
            x, y = ox + x * math.cos(a) - y * math.sin(a), oy + x * math.sin(a) + y * math.cos(a)
        x, y = t1x + k * (x + t2x), t1y + k * (y + t2y)
        return ((x - vb[0]) * px, (y - vb[1]) * px)

    def disc(cx, cy, r):
        layer = Image.new("1", (size, size), 0)
        (x, y), rr_ = to_grid(cx, cy), r * k * px
        ImageDraw.Draw(layer).ellipse((x - rr_, y - rr_, x + rr_, y + rr_), fill=1)
        return layer

    def poly(points, rotate=False):
        layer = Image.new("1", (size, size), 0)
        ImageDraw.Draw(layer).polygon([to_grid(x, y, rotate) for x, y in points], fill=1)
        return layer

    line = centreline(d)
    q = ImageChops.logical_xor(disc(rcx, rcy, rr + rw / 2), disc(rcx, rcy, rr - rw / 2))
    q = ImageChops.logical_or(q, poly(spur))
    cut = poly(stroke_outline(line, cut_w), rotate=True)
    q = ImageChops.logical_and(q, ImageChops.invert(cut.convert("L")).convert("1"))
    s = ImageChops.logical_and(poly(stroke_outline(line, s_w), rotate=True), disc(ccx, ccy, cr))
    mask = ImageChops.logical_or(q, s)
    small = mask.convert("L").resize((GRID, GRID), Image.BOX)
    return [(x, y) for y in range(GRID) for x in range(GRID) if small.getpixel((x, y)) > 127]


def pick(cells):
    """COUNT cells, no two closer than MIN_GAP, so the mark reads evenly at a low count."""
    rng = random.Random(SEED)
    rng.shuffle(cells)
    taken, bins, gap2 = [], {}, MIN_GAP * MIN_GAP
    for x, y in cells:
        bx, by = x // 3, y // 3
        if any((x - px) ** 2 + (y - py) ** 2 < gap2
               for ax in (bx - 1, bx, bx + 1) for ay in (by - 1, by, by + 1)
               for px, py in bins.get((ax, ay), ())):
            continue
        bins.setdefault((bx, by), []).append((x, y))
        taken.append((x, y))
        if len(taken) == COUNT:
            return taken
    raise SystemExit(f"only {len(taken)} points fit at MIN_GAP {MIN_GAP}")


def main():
    if len(sys.argv) != 2:
        raise SystemExit(__doc__)
    raw = Path(sys.argv[1]).read_bytes()
    if hashlib.sha256(raw).hexdigest() != SVG_SHA256:
        raise SystemExit("the mark's hash does not match SVG_SHA256")
    points = pick(rasterise(raw.decode("utf-8")))
    data = base64.b64encode(bytes(v for p in points for v in p)).decode("ascii")
    lines = "\n".join(f"    '{data[i:i + 72]}'" for i in range(0, len(data), 72))
    OUT.write_text(f"""// GENERATED by tool/make_mark_points.py. Do not edit by hand.
//
// The Soqucoin mark as {COUNT} points on a {GRID} grid, picked from the mark's own
// pixels (soqucoin-mark.svg, SHA-256
// {SVG_SHA256}).
// Any prefix of the list is spread evenly over the mark.
//
// Copyright 2026 Soqucoin Labs Inc.

import 'dart:convert';
import 'dart:typed_data';

/// The side of the grid the points sit on.
const int kMarkGrid = {GRID};

/// x, y pairs, one byte each, y down.
final Uint8List kMarkPoints = base64Decode(_data);

const String _data =
{lines};
""")
    print(f"{OUT}: {len(points)} points")


if __name__ == "__main__":
    main()
