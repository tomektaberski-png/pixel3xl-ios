#!/usr/bin/env python3
"""Draw BlueInstaller's icon as PNG with only the standard library: icon.py OUT.png SIZE.
A blue gradient with a white downward arrow onto a tray. iOS rounds the corners."""
import struct
import sys
import zlib


def pixel(x, y):
    """RGB at (x, y) in a 0..1 square."""
    top, bottom = (40, 140, 255), (10, 70, 200)
    bg = tuple(int(top[i] + (bottom[i] - top[i]) * y) for i in range(3))
    white = (255, 255, 255)
    if abs(x - 0.5) < 0.06 and 0.18 < y < 0.58:                 # shaft
        return white
    if 0.42 < y < 0.66 and abs(x - 0.5) < (0.66 - y) * 1.15:    # head
        return white
    if 0.72 < y < 0.79 and 0.22 < x < 0.78:                     # tray bottom
        return white
    if 0.60 < y < 0.79 and (0.22 < x < 0.29 or 0.71 < x < 0.78):  # tray sides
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
