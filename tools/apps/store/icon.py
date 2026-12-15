#!/usr/bin/env python3
"""Draw BlueStore's icon as PNG with only the standard library: icon.py OUT.png SIZE.
An indigo-to-blue diagonal gradient with a white shopping bag (body, handle, a blue star on it).
iOS rounds the corners."""
import math
import struct
import sys
import zlib


def pixel(x, y):
    """RGB at (x, y) in a 0..1 square."""
    t = (x + y) / 2
    top, bottom = (99, 72, 235), (24, 150, 255)
    bg = tuple(int(top[i] + (bottom[i] - top[i]) * t) for i in range(3))
    white = (255, 255, 255)
    # bag body: a trapezoid, slightly wider at the bottom
    if 0.36 < y < 0.80:
        half = 0.24 + (y - 0.36) * 0.08
        if abs(x - 0.5) < half:
            # a four-point star in the middle, in the background colour
            dx, dy = abs(x - 0.5), abs(y - 0.585)
            if dx ** 0.5 + dy ** 0.5 < 0.32:
                return bg
            return white
    # handle: an arc above the body
    r = math.hypot(x - 0.5, (y - 0.38) * 1.1)
    if y < 0.38 and 0.105 < r < 0.155:
        return white
    return bg


def main():
    out, n = sys.argv[1], int(sys.argv[2])
    rows = bytearray()
    for j in range(n):
        rows.append(0)
        for i in range(n):
            rows.extend(pixel((i + 0.5) / n, (j + 0.5) / n))

    def chunk(kind, data):
        c = kind + data
        return struct.pack('>I', len(data)) + c + struct.pack('>I', zlib.crc32(c) & 0xffffffff)

    png = (b'\x89PNG\r\n\x1a\n' + chunk(b'IHDR', struct.pack('>IIBBBBB', n, n, 8, 2, 0, 0, 0)) +
           chunk(b'IDAT', zlib.compress(bytes(rows), 9)) + chunk(b'IEND', b''))
    with open(out, 'wb') as f:
        f.write(png)


main()
