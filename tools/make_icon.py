#!/usr/bin/env python3
"""Draws the Onyx TV 1024x1024 app icon with the standard library only (no Pillow):
gold tile, dark octagon, gold play triangle (same as the Android Onyx icon)."""
import math, struct, sys, zlib

S = 1024
GOLD, GOLD2, DARK = (230, 168, 23), (246, 195, 67), (14, 14, 18)
cx = cy = 512
R = 360  # octagon circumradius
OCT = [(cx + R * math.cos(math.radians(22.5 + 45 * k)), cy + R * math.sin(math.radians(22.5 + 45 * k))) for k in range(8)]
T = [(448, 372), (448, 652), (690, 512)]

def inside_poly(x, y, pts):
    n = len(pts); sign = 0
    for i in range(n):
        (x1, y1), (x2, y2) = pts[i], pts[(i + 1) % n]
        c = (x2 - x1) * (y - y1) - (y2 - y1) * (x - x1)
        if c != 0:
            s = 1 if c > 0 else -1
            if sign == 0: sign = s
            elif s != sign: return False
    return True

rows = bytearray()
for y in range(S):
    rows.append(0)
    for x in range(S):
        t = y / S
        px = tuple(int(GOLD2[i] * (1 - t) + GOLD[i] * t) for i in range(3))
        if inside_poly(x, y, OCT):
            px = GOLD if inside_poly(x, y, T) else DARK
        rows.extend(px)

def chunk(tag, data):
    c = struct.pack(">I", len(data)) + tag + data
    return c + struct.pack(">I", zlib.crc32(tag + data) & 0xFFFFFFFF)

png = b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", S, S, 8, 2, 0, 0, 0)) \
    + chunk(b"IDAT", zlib.compress(bytes(rows), 9)) + chunk(b"IEND", b"")
open(sys.argv[1], "wb").write(png)
print("icon written", len(png), "bytes")
