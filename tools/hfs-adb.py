#!/usr/bin/env python3
"""Read files from the iOS root (HFS+/HFSX on userdata) with the phone in recovery, over adb.

  tools/hfs-adb.py ls PATH            list a directory
  tools/hfs-adb.py get PATH LOCAL     copy a file off the phone
  tools/hfs-adb.py stat PATH          size, extents, dates

Reads only the blocks it needs (volume header, catalog B-tree nodes, the file's
extents) with dd through `adb exec-out`; nothing is written. Read-only HFS+:
no extents-overflow files (a fragmented big file is refused), no decmpfs.
"""
import struct
import subprocess
import sys
import datetime

PART = '/dev/block/by-name/userdata'
_cache = {}


def rd(off, n):
    """n bytes at byte offset off of the partition (4 KiB-aligned reads, cached)."""
    out = b''
    blk0, blk1 = off // 4096, (off + n + 4095) // 4096
    missing = [b for b in range(blk0, blk1) if b not in _cache]
    i = 0
    while i < len(missing):
        j = i
        while j + 1 < len(missing) and missing[j + 1] == missing[j] + 1 and j - i < 2047:
            j += 1
        s, cnt = missing[i], j - i + 1
        data = subprocess.run(['adb', 'exec-out', 'dd if=%s bs=4096 skip=%d count=%d 2>/dev/null' % (PART, s, cnt)],
                              capture_output=True, check=True).stdout
        if len(data) != cnt * 4096:
            sys.exit('short read at block %d (%d of %d bytes): is the phone in recovery?' % (s, len(data), cnt * 4096))
        for k in range(cnt):
            _cache[s + k] = data[k * 4096:(k + 1) * 4096]
        i = j + 1
    for b in range(blk0, blk1):
        out += _cache[b]
    return out[off - blk0 * 4096:off - blk0 * 4096 + n]


class Vol:
    def __init__(self):
        h = rd(1024, 512)
        sig = h[:2]
        if sig not in (b'H+', b'HX'):
            sys.exit('no HFS+ volume header (signature %r)' % sig)
        self.hfsx = sig == b'HX'
        self.bs = struct.unpack('>I', h[40:44])[0]
        cat = h[272:352]  # catalogFile fork
        self.cat_size = struct.unpack('>Q', cat[0:8])[0]
        self.cat_ext = self.extents(cat[16:80])
        node0 = self.cat_read(0, 512)
        # header record at offset 14 of node 0
        hr = node0[14:14 + 106]
        self.root = struct.unpack('>I', hr[2:6])[0]
        self.node_size = struct.unpack('>H', hr[18:20])[0]
        self.cmp_type = hr[37]
        self.binary = self.hfsx and self.cmp_type == 0xBC

    @staticmethod
    def extents(raw):
        ext = []
        for i in range(8):
            start, cnt = struct.unpack('>II', raw[i * 8:i * 8 + 8])
            if cnt:
                ext.append((start, cnt))
        return ext

    def fork_read(self, ext, off, n):
        out = b''
        pos = 0
        for start, cnt in ext:
            length = cnt * self.bs
            if off < pos + length and n > 0:
                o = off - pos
                take = min(n, length - o)
                out += rd(start * self.bs + o, take)
                off += take
                n -= take
            pos += length
        if n > 0:
            raise ValueError('read past the extents in the volume header (extents overflow not supported)')
        return out

    def cat_read(self, off, n):
        return self.fork_read(self.cat_ext, off, n)

    def node(self, i):
        raw = self.cat_read(i * self.node_size, self.node_size)
        kind = struct.unpack('>b', raw[8:9])[0]
        nrec = struct.unpack('>H', raw[10:12])[0]
        offs = [struct.unpack('>H', raw[self.node_size - 2 * (k + 1):self.node_size - 2 * k])[0] for k in range(nrec + 1)]
        recs = [raw[offs[k]:offs[k + 1]] for k in range(nrec)]
        flink = struct.unpack('>I', raw[0:4])[0]
        return kind, recs, flink

    def keyof(self, name):
        u = name.encode('utf-16-be')
        units = [struct.unpack('>H', u[i:i + 2])[0] for i in range(0, len(u), 2)]
        if not self.binary:
            units = [c + 32 if 65 <= c <= 90 else c for c in units]  # ASCII case folding (approximate)
        return units

    def cmp(self, pid, units, rec):
        klen = struct.unpack('>H', rec[0:2])[0]
        rpid = struct.unpack('>I', rec[2:6])[0]
        nlen = struct.unpack('>H', rec[6:8])[0]
        r = [struct.unpack('>H', rec[8 + 2 * i:10 + 2 * i])[0] for i in range(nlen)]
        if not self.binary:
            r = [c + 32 if 65 <= c <= 90 else c for c in r]
        a, b = (pid, units), (rpid, r)
        return (a > b) - (a < b), klen

    def lookup(self, pid, name):
        """catalog record (bytes after the key) for (parent id, name)"""
        units = self.keyof(name)
        n = self.root
        while True:
            kind, recs, _ = self.node(n)
            if kind == 0:  # index
                child = None
                for rec in recs:
                    c, klen = self.cmp(pid, units, rec)
                    if c >= 0:
                        child = struct.unpack('>I', rec[2 + klen:6 + klen])[0]
                    else:
                        break
                if child is None:
                    return None
                n = child
            elif kind == -1:  # leaf
                for rec in recs:
                    c, klen = self.cmp(pid, units, rec)
                    if c == 0:
                        return rec[2 + klen:]
                return None
            else:
                sys.exit('unexpected node kind %d' % kind)

    def children(self, pid):
        """all (name, record) with this parent id: find the thread, then walk leaves"""
        units = []
        n = self.root
        while True:
            kind, recs, _ = self.node(n)
            if kind == 0:
                child = struct.unpack('>I', recs[0][2 + struct.unpack('>H', recs[0][0:2])[0]:][:4])[0]
                for rec in recs:
                    c, klen = self.cmp(pid, units, rec)
                    if c >= 0:
                        child = struct.unpack('>I', rec[2 + klen:6 + klen])[0]
                    else:
                        break
                n = child
            else:
                break
        out = []
        while n:
            kind, recs, flink = self.node(n)
            for rec in recs:
                klen = struct.unpack('>H', rec[0:2])[0]
                rpid = struct.unpack('>I', rec[2:6])[0]
                if rpid > pid:
                    return out
                if rpid == pid:
                    nlen = struct.unpack('>H', rec[6:8])[0]
                    name = rec[8:8 + 2 * nlen].decode('utf-16-be')
                    body = rec[2 + klen:]
                    if struct.unpack('>h', body[0:2])[0] in (1, 2):
                        out.append((name, body))
            n = flink
        return out

    def resolve(self, path):
        pid, rec = 2, None   # 2 = root folder
        for comp in [c for c in path.split('/') if c]:
            rec = self.lookup(pid, comp)
            if rec is None:
                sys.exit('%s: not found (at %s)' % (path, comp))
            t = struct.unpack('>h', rec[0:2])[0]
            if t == 1:
                pid = struct.unpack('>I', rec[8:12])[0]
            elif t == 2:
                pid = None
            else:
                sys.exit('%s: unexpected record type %d' % (path, t))
        return pid, rec


def hfsdate(v):
    return (datetime.datetime(1904, 1, 1) + datetime.timedelta(seconds=v)).isoformat() if v else '-'


def file_info(rec):
    cnid = struct.unpack('>I', rec[8:12])[0]
    mdate = struct.unpack('>I', rec[16:20])[0]
    mode = struct.unpack('>H', rec[42:44])[0]
    data = rec[88:88 + 80]
    size = struct.unpack('>Q', data[0:8])[0]
    return cnid, mdate, mode, size, Vol.extents(data[16:80])


def main(a):
    if len(a) < 2:
        sys.exit(__doc__)
    v = Vol()
    if a[0] == 'ls':
        pid, rec = v.resolve(a[1])
        if pid is None:
            sys.exit('%s: not a directory' % a[1])
        for name, body in sorted(v.children(pid)):
            if struct.unpack('>h', body[0:2])[0] == 1:
                print('d %10s %s %s/' % ('-', hfsdate(struct.unpack('>I', body[16:20])[0]), name))
            else:
                cnid, mdate, mode, size, ext = file_info(body)
                print('- %10d %s %s' % (size, hfsdate(mdate), name))
    elif a[0] in ('get', 'stat'):
        pid, rec = v.resolve(a[1])
        if pid is not None:
            sys.exit('%s: is a directory' % a[1])
        cnid, mdate, mode, size, ext = file_info(rec)
        if a[0] == 'stat':
            print('cnid %d size %d mtime %s extents %s' % (cnid, size, hfsdate(mdate), ext))
            return
        need = (size + v.bs - 1) // v.bs
        if sum(c for _, c in ext) < need:
            sys.exit('%s: fragmented beyond 8 extents, not supported' % a[1])
        data = v.fork_read(ext, 0, size)
        open(a[2], 'wb').write(data)
        print('%s: %d bytes -> %s' % (a[1], size, a[2]))
    else:
        sys.exit(__doc__)


if __name__ == '__main__':
    main(sys.argv[1:])
