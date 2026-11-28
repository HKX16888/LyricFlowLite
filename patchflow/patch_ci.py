# -*- coding: utf-8 -*-
"""
LyricFlow 1.4.1 补丁 v10 —— CI 版（无第三方依赖，只用标准库）

输入（同目录）：
    LyricFlow.dylib.orig   原始 1.4.1 fat dylib（arm64 + arm64e），干净未改动
    base.deb               原始 1.4.1 安装包
输出：
    LyricFlow_1.4.1_no_card_v10.deb

改动 5 条指令 x 2 个架构 = 50 字节：
  1. buildPlayerCard 里 [self addSubview:playerCard]        -> nop
  2. sweepNativeMediaInView:csView:depth:                   -> return 0
  3. scheduleDeferredTrackClear                             -> return 0
  4. applyCombinedAlphaToOverlay: fmul d0,d8,d0             -> fmov d0,d8
  5. applyCombinedAlphaToOverlay: cset w2,gt                -> mov w2,#1

明确不动（死机教训）：
  notifAvoidanceAlpha / suppressMediaDescendantsInView:depth: /
  suppressPlatterChainFromView: / suppressMediaViewAndEnclosingPlatter: /
  sweepMainPageReoStack:
"""
import io
import os
import struct
import tarfile
import time

HERE = os.path.dirname(os.path.abspath(__file__))

NOP        = '1f2003d5'                   # nop
RET0       = '00008052' + 'c0035fd6'      # mov w0,#0 ; ret
FMOV_D0_D8 = '0041601e'                   # fmov d0, d8
MOV_W2_1   = '22008052'                   # mov w2, #1

# (VA, 原始4字节, 新代码)
PATCHES = {
    'arm64': (16384, [
        (0x2c320, 'd0750094', NOP),
        (0x3ca6c, 'eb2bb86d', RET0),
        (0xceb0,  'ffc301d1', RET0),
        (0x3dd64, '0009601e', FMOV_D0_D8),
        (0x3dda8, 'e2d79f1a', MOV_W2_1),
    ]),
    'arm64e': (573440, [
        (0x2a408, '8e7d0094', NOP),
        (0x3b470, '7f2303d5', RET0),
        (0x9dfc,  '7f2303d5', RET0),
        (0x3c7a4, '0009601e', FMOV_D0_D8),
        (0x3c7e8, 'e2d79f1a', MOV_W2_1),
    ]),
}

# 必须保持原样的关键位置
GUARD = {
    'arm64': (16384, [0x40dd0, 0x3a95c, 0x3add4, 0x3ba1c, 0x3c338]),
    'arm64e': (573440, [0x3f9ac, 0x39318, 0x3979c, 0x3a3f8, 0x3ad34]),
}

orig = open(os.path.join(HERE, 'LyricFlow.dylib.orig'), 'rb').read()
assert struct.unpack('>I', orig[:4])[0] == 0xcafebabe, 'not a fat binary'
out = bytearray(orig)

print('=== patching ===')
for tag, (off, items) in PATCHES.items():
    print('--- %s ---' % tag)
    for va, expect, code in items:
        fo = off + va
        actual = out[fo:fo + 4].hex()
        assert actual == expect, '%s 0x%x 原始字节不符: %s != %s' % (tag, va, actual, expect)
        out[fo:fo + len(code) // 2] = bytes.fromhex(code)
        print('  0x%-6x %s -> %s' % (va, expect, code))

print('\n=== guard (must be untouched) ===')
for tag, (off, vas) in GUARD.items():
    for va in vas:
        fo = off + va
        assert orig[fo:fo + 8] == out[fo:fo + 8], 'FATAL: touched %s 0x%x' % (tag, va)
        print('  %-7s 0x%-6x UNTOUCHED' % (tag, va))

changed = sum(1 for i in range(len(orig)) if orig[i] != out[i])
print('\nchanged bytes: %d' % changed)

# ---------------- 重新打包 ----------------
deb = open(os.path.join(HERE, 'base.deb'), 'rb').read()
members, order = {}, []
i = 8
while i < len(deb):
    if deb[i:i + 1] == b'\n':
        i += 1
        continue
    hdr = deb[i:i + 60]
    name = hdr[0:16].decode().strip().rstrip('/')
    sz = int(hdr[48:58].decode().strip())
    i += 60
    members[name] = deb[i:i + sz]
    i += sz
    order.append(name)
    if sz % 2 == 1:
        i += 1
print('ar members:', order)


def rebuild_tar(raw, repl=None, control_patch=False):
    tf = tarfile.open(fileobj=io.BytesIO(raw), mode='r:gz')
    buf = io.BytesIO()
    to = tarfile.open(fileobj=buf, mode='w:gz')
    for m in tf.getmembers():
        data = tf.extractfile(m).read() if m.isfile() else None
        if repl and m.name in repl:
            data = repl[m.name]
        elif control_patch and m.isfile() and m.name.endswith('control'):
            data = data.replace(b'Version: 1.4.1\n', b'Version: 1.4.1-10\n')
        if m.isfile():
            ti = tarfile.TarInfo(name=m.name)
            ti.size = len(data)
            ti.mode = m.mode
            ti.uid = m.uid
            ti.gid = m.gid
            ti.mtime = m.mtime
            ti.type = tarfile.REGTYPE
            to.addfile(ti, io.BytesIO(data))
        else:
            to.addfile(m)
    to.close()
    tf.close()
    return buf.getvalue()


DYLIB = './var/jb/Library/MobileSubstrate/DynamicLibraries/LyricFlow.dylib'
data_tar = rebuild_tar(members['data.tar.gz'], repl={DYLIB: bytes(out)})
ctrl_tar = rebuild_tar(members['control.tar.gz'], control_patch=True)


def ar_member(name, content):
    hdr = (name + ' ' * 16)[:16]
    hdr += (str(int(time.time())) + ' ' * 12)[:12]
    hdr += ('0' + ' ' * 6)[:6] + ('0' + ' ' * 6)[:6]
    hdr += ('100644' + ' ' * 8)[:8]
    hdr += (str(len(content)) + ' ' * 10)[:10]
    hdr += '`\n'
    d = hdr.encode() + content
    if len(content) % 2 == 1:
        d += b'\n'
    return d


new_deb = io.BytesIO()
new_deb.write(b'!<arch>\n')
new_deb.write(ar_member('debian-binary', members['debian-binary']))
new_deb.write(ar_member('control.tar.gz', ctrl_tar))
new_deb.write(ar_member('data.tar.gz', data_tar))

OUT = os.path.join(HERE, 'LyricFlow_1.4.1_no_card_v10.deb')
open(OUT, 'wb').write(new_deb.getvalue())
print('\nwritten %s  %d bytes' % (OUT, len(new_deb.getvalue())))

# ---------------- 自检 ----------------
chk = open(OUT, 'rb').read()
i, mem = 8, {}
while i < len(chk):
    if chk[i:i + 1] == b'\n':
        i += 1
        continue
    hdr = chk[i:i + 60]
    nm = hdr[0:16].decode().strip().rstrip('/')
    sz = int(hdr[48:58].decode().strip())
    i += 60
    mem[nm] = chk[i:i + sz]
    i += sz
    if sz % 2:
        i += 1
tf = tarfile.open(fileobj=io.BytesIO(mem['data.tar.gz']), mode='r:gz')
print('self-check:', tf.extractfile(DYLIB).read() == bytes(out))
tf2 = tarfile.open(fileobj=io.BytesIO(mem['control.tar.gz']), mode='r:gz')
for m in tf2.getmembers():
    if m.name.endswith('control'):
        for line in tf2.extractfile(m).read().decode().splitlines():
            if line.startswith(('Package', 'Version')):
                print(line)
