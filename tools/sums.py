#!/usr/bin/env python3
"""What eagl spent adding up pictures' memory (the "tl: h" lines of touch_lat=1).

  tools/sums.py RUN.txt ...

Per run: frames with looks, bytes and milliseconds added up (all, and in the worst
frame), and the changes found: by the sum alone (no seed moved) of wrapped pictures
and of the others, against changes the seed told of.
"""
import re
import sys

re_h = re.compile(r'tl: h (\d+) looks (\d+) bytes (\d+) us (\d+) changed wrapped (\d+) other (\d+) seed (\d+)')
for path in sys.argv[1:]:
    rows = [tuple(map(int, m.groups())) for m in map(re_h.search, open(path, errors='replace')) if m]
    if not rows:
        print(f'{path}: no "tl: h" lines')
        continue
    looks = sum(r[1] for r in rows)
    mb = sum(r[2] for r in rows) / 1e6
    ms = sum(r[3] for r in rows) / 1e3
    worst = max(rows, key=lambda r: r[3])
    print(f'{path}: {len(rows)} frames, {looks} looks, {mb:.0f} MB in {ms:.0f} ms '
          f'({mb / max(ms, 1e-3):.2f} GB/s); worst frame {worst[0]}: {worst[3] / 1e3:.1f} ms, {worst[2] / 1e6:.1f} MB; '
          f'changes by sum: wrapped {sum(r[4] for r in rows)}, other {sum(r[5] for r in rows)}; '
          f'by seed {sum(r[6] for r in rows)}')
