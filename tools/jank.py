#!/usr/bin/env python3
"""Animation smoothness from eagl's timeline ("BLUEEAGL: tl: g N began US ...", or Metal mode's "tl: m").

  tools/jank.py RUN.txt ...

The idle home screen draws a frame every 100 ms; gaps of 95 ms or more are idle, not
animation. Of the animation gaps: smooth <= 20 ms (one 60 Hz frame with slack), janky
20-95 ms. "lost" is the time over 16.7 ms summed over the janky gaps: the stutter.
"""
import re
import sys

print(f"{'run':28} {'anim':>5} {'smooth':>7} {'janky':>6} {'jank%':>6} {'lost ms':>8} {'worst':>6}")
for path in sys.argv[1:]:
    t = []
    for line in open(path, errors='replace'):
        m = re.search(r'BLUEEAGL: tl: g \d+ began (\d+)', line)
        if m:
            t.append(int(m.group(1)))
        elif 'BLUEEAGL: tl: m ' in line:   # Metal mode: "tl: m FIRST began:us ..." (blueeagl.c)
            t += [int(x.split(':')[0]) for x in line.split('tl: m ', 1)[1].split()[1:]
                  if ':' in x and x.split(':')[0].isdigit()]   # a log line run into it leaves other words
    g = [(y - x) / 1000 for x, y in zip(t, t[1:])]
    anim = [x for x in g if 0 < x < 95]
    jank = [x for x in anim if x > 20]
    name = '/'.join(path.split('/')[-2:])
    print(f"{name:28} {len(anim):5} {len(anim) - len(jank):7} {len(jank):6} "
          f"{100 * len(jank) / max(len(anim), 1):5.1f}% {sum(x - 16.7 for x in jank):8.0f} {max(anim, default=0):6.1f}")
