#!/usr/bin/env python3
"""Hottest functions and stacks from a bluesample run (tools/bluerun/bluesample.c).

  tools/bluesample-report.py SAMPLES.txt [--dsc DIR] [--top 25] [--thread NAME]

Names come from the run's own Y lines (each library's exported symbols, read on the
phone) and from the iOS 16.7 shared cache's local symbols (DIR/dyld_shared_cache_arm64
.symbols; default ~/ios-cupid/research/dsc). The cache must be the phone's: the run's
U line carries its UUID, checked against DIR's.

Prints, for the samples taken while a thread was running: the functions most often at
the top of the stack (self) and anywhere in it (inclusive), per thread and in all; and
for the main thread, how often it was running or waiting and where it waited.
"""
import argparse
import bisect
import collections
import os
import re
import struct
import uuid

ap = argparse.ArgumentParser()
ap.add_argument('samples')
ap.add_argument('--dsc', default=os.path.expanduser('~/ios-cupid/research/dsc'))
ap.add_argument('--top', type=int, default=25)
ap.add_argument('--thread', help='only threads whose name contains this')
a = ap.parse_args()

BASE = 0x180000000
slide = cache_lo = cache_hi = 0
run_uuid = '?'
images = []          # (load address, path) outside the cache
tnames = {}
stacks = []          # (tid, running, [addresses])
exported = {}        # address -> (symbol address, name, image)
for line in open(a.samples, errors='replace'):
    p = line.split()
    if not p:
        continue
    if p[0] == 'U' and len(p) >= 5:
        run_uuid, slide, cache_lo = p[1], int(p[2], 16), int(p[3], 16)
        cache_hi = cache_lo + int(p[4], 16)
    elif p[0] == 'I' and len(p) >= 3:
        images.append((int(p[1], 16), ' '.join(p[2:])))
    elif p[0] == 'T' and len(p) >= 3:
        tnames[p[1]] = ' '.join(p[2:])
    elif p[0] == 'S' and len(p) >= 6:
        addrs = [int(x, 16) for x in p[4:]]
        stacks.append((p[2], p[3] == 'R', addrs[:1] + [x for x in addrs[1:] if x]))
    elif p[0] == 'Y' and len(p) >= 5 and p[1] != 'bluesample:':
        exported[int(p[1], 16)] = (int(p[2], 16), p[3], p[-1])
images.sort()
ibases = [b for b, _ in images]

# ---- the cache's local symbols ------------------------------------------------------------
sympath = os.path.join(a.dsc, 'dyld_shared_cache_arm64.symbols')
mainpath = os.path.join(a.dsc, 'dyld_shared_cache_arm64')
local = None
if os.path.exists(sympath) and os.path.exists(mainpath):
    with open(mainpath, 'rb') as f:
        dsc_uuid = str(uuid.UUID(bytes=f.read(0x68)[0x58:0x68])).upper()
    if dsc_uuid != run_uuid:
        print(f'WARNING: the phone\'s cache is {run_uuid}, {mainpath} is {dsc_uuid}: local names will be wrong')
    else:
        sf = open(sympath, 'rb')
        hdr = sf.read(0x58)
        lso = struct.unpack_from('<Q', hdr, 0x48)[0]
        sf.seek(lso)
        nlo, nlc, sto, sts, eno, enc = struct.unpack('<6I', sf.read(24))
        sf.seek(lso + eno)
        ents = sorted(struct.iter_unpack('<QII', sf.read(enc * 16)))
        local = (sf, lso, nlo, sto, ents, [e[0] for e in ents], {})
else:
    print(f'(no {sympath}: exported names only)')


def local_sym(unslid):
    sf, lso, nlo, sto, ents, offs, cache = local
    i = bisect.bisect_right(offs, unslid - BASE) - 1
    if i < 0:
        return None
    if i not in cache:
        off, start, count = ents[i]
        sf.seek(lso + nlo + start * 16)
        syms = []
        for strx, typ, sect, desc, val in struct.iter_unpack('<IBBHQ', sf.read(count * 16)):
            if not (typ & 0xe0) and (typ & 0x0e) == 0x0e:
                syms.append((val, strx))
        syms.sort()
        cache[i] = ([v for v, _ in syms], [s for _, s in syms])
    vals, strs = cache[i]
    j = bisect.bisect_right(vals, unslid) - 1
    if j < 0:
        return None
    sf.seek(lso + sto + strs[j])
    name = sf.read(512).split(b'\0', 1)[0].decode(errors='replace')
    return vals[j], name


names = {}


def name(addr, is_pc):
    """function name for a code address (a return address is looked up one byte back)"""
    key = (addr, is_pc)
    if key in names:
        return names[key]
    look = addr if is_pc else addr - 1
    if cache_lo <= look < cache_hi:
        best = None
        e = exported.get(addr)
        img = '?'
        if e:
            img = e[2].rsplit('/', 1)[-1]
            if e[1] not in ('?', '<redacted>'):
                best = (e[0] - slide, e[1])
        if local:
            ls = local_sym(look - slide)
            if ls and (not best or ls[0] > best[0]):
                best = ls
        n = f'{best[1]} ({img})' if best else f'{img}+{look - slide:#x}'
    else:
        i = bisect.bisect_right(ibases, look) - 1
        n = f'{images[i][1].rsplit("/", 1)[-1]}+{look - images[i][0]:#x}' if i >= 0 else f'{look:#x}'
    names[key] = n
    return n


def show(title, counter, total):
    print(f'\n{title}')
    for fn, c in counter.most_common(a.top):
        print(f'  {100 * c / max(total, 1):5.1f}%  {c:6}  {fn}')


sel = [s for s in stacks if not a.thread or a.thread in tnames.get(s[0], '')]
print(f'{len(stacks)} stacks from {len(tnames)} threads; cache {run_uuid} slide {slide:#x}')
per = collections.Counter(t for t, r, _ in sel if r)
print('\nrunning samples per thread:')
for t, c in per.most_common(12):
    print(f'  {c:6}  {tnames.get(t, t)}')

running = [s for s in sel if s[1]]
self_c, incl_c = collections.Counter(), collections.Counter()
for t, r, addrs in running:
    fns = [name(addrs[0], True)] + [name(x, False) for x in addrs[1:]]
    self_c[fns[0]] += 1
    for f in set(fns):
        incl_c[f] += 1
show('on CPU, top of the stack (self):', self_c, len(running))
show('on CPU, anywhere in the stack (inclusive):', incl_c, len(running))

main = stacks[0][0] if stacks else None
if main and (not a.thread or a.thread in tnames.get(main, '')):
    ms = [s for s in stacks if s[0] == main]
    run = sum(r for _, r, _ in ms)
    print(f'\nmain thread ({tnames.get(main, main)}): {len(ms)} samples, running {run}, waiting {len(ms) - run}')
    wait = collections.Counter()
    for t, r, addrs in ms:
        if not r:
            fns = [name(addrs[0], True)] + [name(x, False) for x in addrs[1:6]]
            wait[' < '.join(fns[:4])] += 1
    show('main thread waiting, top 4 frames:', wait, len(ms) - run)
    mincl = collections.Counter()
    for t, r, addrs in ms:
        if r:
            for f in set([name(addrs[0], True)] + [name(x, False) for x in addrs[1:]]):
                mincl[f] += 1
    show('main thread running, inclusive:', mincl, run)
