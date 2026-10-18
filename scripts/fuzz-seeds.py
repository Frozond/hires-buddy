#!/usr/bin/env python3
"""Writes the fuzz seed corpora in Tests/Fixtures/fuzz/<target>/ from known-good bytes (BTStream test vectors,
session scripts of the XM4 captures, aptX blocks). Usage: python3 -I scripts/fuzz-seeds.py [repo root]"""
import os, re, struct, glob, hashlib, sys
root = sys.argv[1] if len(sys.argv) > 1 else os.path.join(os.path.dirname(os.path.abspath(__file__)), "..")
fx = os.path.join(root, "Tests/Fixtures/fuzz")
def put(target, name, b):
    d = os.path.join(fx, target); os.makedirs(d, exist_ok=True)
    open(os.path.join(d, name), "wb").write(b)
H = lambda s: bytes(int(t, 16) for t in s.split())
# 1. parsers: every hex string in the BTStream tests
hexes = set()
for f in glob.glob(os.path.join(root, "Tests/BTStreamTests/*.m")):
    hexes |= set(re.findall(r'HEX\(@"([0-9a-fA-F ]+)"\)', open(f).read()))
for h in sorted(hexes):
    b = H(h); put("avdtp_parsers", "seed-" + hashlib.sha1(b).hexdigest()[:12], b)
# 2. session scripts
def msg(hexstr, patch=True): b = H(hexstr); return bytes([0x08 if patch else 0x00, len(b)]) + b
DRAIN = b"\x04"
def app(a): return bytes([0x05, a])
def sinkcmd(sig): return bytes([0x07, sig])
disc3 = msg("12 01 04 08 08 08 0c 08")
caps = [msg("22 02 01 00 07 06 00 00 ff ff 02 35"),
        msg("32 02 01 00 07 08 00 02 c0 01 8c 84 e2 00 04 02 02 00")]
ldac = msg("42 02 01 00 07 0a 00 ff 2d 01 00 00 aa 00 3c 07 04 02 02 00")
aptx = msg("42 02 01 00 07 0d 00 ff d7 00 00 00 24 00 32 00 00 00 00")
acc = lambda: msg("02 00")          # accept of whatever was last sent (label/signal patched in)
rej = lambda: msg("03 00 29")       # reject, error 0x29
setup = lambda last: disc3 + b"".join(caps) + last + acc() + acc() + acc()
put("avdtp_session", "ldac-streaming", b"\x02" + setup(ldac))
put("avdtp_session", "aptxhd-streaming", b"\x03" + setup(aptx))
put("avdtp_session", "ldac-reconfigure", b"\x02" + setup(ldac) + app(2 | (0 << 3)) + acc() + acc() + acc())
put("avdtp_session", "ldac-reconfigure-rejected", b"\x02" + setup(ldac) + app(2) + acc() + rej() + acc() + disc3 + b"".join(caps) + ldac + acc() + acc() + acc())
put("avdtp_session", "ldac-switch-aptx", b"\x02" + setup(ldac) + app(3 | 0x80 | (1 << 3)) + acc() + acc() + msg("12 01 04 08 08 08 0c 08") + b"".join(caps) + aptx + acc() + acc() + acc())
put("avdtp_session", "suspend-resume-stop", b"\x02" + setup(ldac) + app(0) + acc() + app(1) + acc() + sinkcmd(9) + sinkcmd(7) + app(4) + acc() + acc())
put("avdtp_session", "setconfig-rejected-restart", b"\x02" + disc3 + b"".join(caps) + ldac + rej() + DRAIN + DRAIN + disc3 + DRAIN)
put("avdtp_session", "sink-close", b"\x02" + setup(ldac) + sinkcmd(8))
put("avdtp_session", "channel-closed", b"\x02" + disc3 + b"\x06" + DRAIN)
put("avdtp_session", "timeout", b"\x02" + DRAIN + DRAIN)
put("avdtp_session", "no-hires", b"\x02" + msg("12 01 04 08 08 08") + b"".join(caps))
# 3. aptX: [rate][frames i16][cap u16][samples]
import random
r = random.Random(1)
samples = b"".join(struct.pack("<i", (r.randrange(-2**23, 2**23)) << 8) for _ in range(64))
blk = lambda fr, cap, s=samples: struct.pack("<hH", fr, cap) + s
put("aptx_encode", "one-codeword", b"\x00" + blk(4, 6, samples[:32]))
put("aptx_encode", "chunk-1024", b"\x01" + blk(1024, 1536))
put("aptx_encode", "two-chunks", b"\x00" + blk(2048, 3072))
put("aptx_encode", "cap-too-small", b"\x00" + blk(8, 11))
put("aptx_encode", "not-multiple", b"\x00" + blk(6, 100) + blk(-4, 100) + blk(0, 0))
put("aptx_encode", "bad-rate", b"\x06" + blk(4, 6))
ext = struct.pack("<iiii", -2**31, 2**31 - 1, -2**31, 2**31 - 1) * 8
put("aptx_encode", "full-scale", b"\x00" + blk(16, 24, ext) + blk(16, 24, ext))
