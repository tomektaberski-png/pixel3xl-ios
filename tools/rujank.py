#!/usr/bin/env python3
"""Jank from blueeagl's "ru:" lines (/var/mobile/blueeagl.ru): every render_update Core Animation made,
GL and Metal mode alike (one per frame shown). Animation = calls closer than 60 ms; a gap over 25 ms in
one is a missed vsync. Prints: file, calls in animations, gaps over 25 ms, %, ms lost past 16.7 ms each."""
import sys
for f in sys.argv[1:]:
    t = []
    for l in open(f, errors='replace'):
        if 'BLUEEAGL: ru:' in l:
            for x in l.split('ru:', 1)[1].split():
                p = x.split(':')
                if len(p) == 4 and p[0].isdigit():
                    t.append(int(p[0]))
    t.sort()
    n = slow = 0; lost = 0.0
    for a, b in zip(t, t[1:]):
        g = (b - a) / 1000
        if g >= 60:
            continue
        n += 1
        if g > 25:
            slow += 1; lost += g - 16.7
    print('%-28s %5d %5d %5.1f%% %6d' % (f.split('work/')[-1], n, slow, 100 * slow / max(n, 1), lost))
