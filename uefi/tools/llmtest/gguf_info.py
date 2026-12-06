#!/usr/bin/env python3
"""Print a GGUF file's metadata (arrays shortened) and tensor list.
Reads only the header, so it works on a partly downloaded file.
usage: gguf_info.py FILE [--tensors]"""
import struct, sys
from collections import Counter

TYPES = {0: 'F32', 1: 'F16', 2: 'Q4_0', 3: 'Q4_1', 6: 'Q5_0', 7: 'Q5_1', 8: 'Q8_0',
         9: 'Q8_1', 10: 'Q2_K', 11: 'Q3_K', 12: 'Q4_K', 13: 'Q5_K', 14: 'Q6_K',
         15: 'Q8_K', 30: 'BF16'}
f = open(sys.argv[1], 'rb')
def rd(fmt):
    return struct.unpack('<' + fmt, f.read(struct.calcsize('<' + fmt)))[0]
def rstr():
    return f.read(rd('Q')).decode('utf-8', 'replace')
SC = {0: 'B', 1: 'b', 2: 'H', 3: 'h', 4: 'I', 5: 'i', 6: 'f', 7: '?', 10: 'Q', 11: 'q', 12: 'd'}
def rval(t):
    if t == 8:
        return rstr()
    if t == 9:
        et, n = rd('I'), rd('Q')
        items = [rval(et) for _ in range(n)]
        return items
    return rd(SC[t])
assert f.read(4) == b'GGUF'
ver, nt, nkv = rd('I'), rd('Q'), rd('Q')
print(f'GGUF v{ver}, {nt} tensors, {nkv} keys')
for _ in range(nkv):
    k = rstr(); t = rd('I'); v = rval(t)
    if isinstance(v, list):
        s = f'[{len(v)} items] ' + repr(v[:5])[:100]
    elif isinstance(v, str) and len(v) > 100:
        s = repr(v[:100]) + '...'
    else:
        s = repr(v)
    print(f'  {k} = {s}')
cnt = Counter(); size = Counter()
rows = []
for _ in range(nt):
    name = rstr(); nd = rd('I'); dims = [rd('Q') for _ in range(nd)]
    t = rd('I'); off = rd('Q')
    tn = TYPES.get(t, str(t)); cnt[tn] += 1
    rows.append((name, dims, tn, off))
print('tensor types:', dict(cnt))
kinds = Counter((r[0].split('.', 2)[-1] if r[0].startswith('blk.') else r[0], r[2]) for r in rows)
for (k, t), n in sorted(kinds.items()):
    print(f'  {k:28s} {t:5s} x{n}')
if '--tensors' in sys.argv:
    for r in rows:
        print(r)
