#!/usr/bin/env python3
"""Draws Lumen's 1024x1024 app icon with the standard library only (no Pillow)."""
import struct, sys, zlib

S = 1024
A, B, DARK = (250, 92, 74), (140, 92, 250), (18, 14, 30)
cx = cy = 512
R = 300
# play triangle
T = [(440, 360), (440, 664), (700, 512)]

def inside_tri(x, y):
    (x1, y1), (x2, y2), (x3, y3) = T
    d1 = (x - x2) * (y1 - y2) - (x1 - x2) * (y - y2)
    d2 = (x - x3) * (y2 - y3) - (x2 - x3) * (y - y3)
    d3 = (x - x1) * (y3 - y1) - (x3 - x1) * (y - y1)
    neg = d1 < 0 or d2 < 0 or d3 < 0
    pos = d1 > 0 or d2 > 0 or d3 > 0
    return not (neg and pos)

rows = bytearray()
for y in range(S):
    rows.append(0)
    for x in range(S):
        t = (x + y) / (2 * S)
        px = tuple(int(A[i] * (1 - t) + B[i] * t) for i in range(3))
        if (x - cx) ** 2 + (y - cy) ** 2 <= R * R:
            px = (255, 255, 255) if inside_tri(x, y) else DARK
        rows.extend(px)

def chunk(tag, data):
    c = struct.pack(">I", len(data)) + tag + data
    return c + struct.pack(">I", zlib.crc32(tag + data) & 0xFFFFFFFF)

png = b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", S, S, 8, 2, 0, 0, 0)) \
    + chunk(b"IDAT", zlib.compress(bytes(rows), 9)) + chunk(b"IEND", b"")
open(sys.argv[1], "wb").write(png)
print("icon written", len(png), "bytes")
