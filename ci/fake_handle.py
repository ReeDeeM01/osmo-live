"""Fake Osmo handle for tests: DUML over TCP, modelled on data read from a real X3.
usage: fake_handle.py <port> [roll in 0.1 degree]"""
import re, socket, struct, sys, threading, time
from pathlib import Path

T = re.findall(r"\{(.*?)\}", (Path(__file__).parent.parent / "Core" / "duml_tables.h").read_text(), re.S)
C8, C16 = ([int(x, 16) for x in re.findall(r"0x[0-9a-f]+", t)] for t in T)

def c8(b):
    c = 0x77
    for x in b: c = C8[x ^ c]
    return c

def c16(b):
    c = 0x3692
    for x in b: c = c >> 8 ^ C16[(c ^ x) & 255]
    return c

def build(src, dst, cs, ci, d, seq=0, flags=0):
    n = 13 + len(d)
    h = bytes([0x55, n & 255, n >> 8 | 4])
    b = h + bytes([c8(h), src, dst]) + struct.pack("<HBBB", seq, flags, cs, ci) + bytes(d)
    return b + struct.pack("<H", c16(b))

roll = int(sys.argv[2]) if len(sys.argv) > 2 else 0
st = {k: bytearray.fromhex(v) for k, v in {0x11: "00", 0x19: "0a05010000", 0x1f: "0100", 0x23: "00", 0x29: "01f48100",
      0x2b: "00", 0x2d: "0039", 0x2f: "10", 0x69: "00", 0x43: "00"}.items()}
# Gimbal user parameters exactly as an X3 sent them: id, size, value.
params, _p, _i = {}, bytes.fromhex("0001030102000002026400030264000402000005020500060264000702640008020f0009020f000a01000b01010c0264000d0228000e021e000f021e0010020000110101120101130101140101150100160101"), 0
while _i < len(_p):
    params[_p[_i]] = _p[_i + 2:_i + 2 + _p[_i + 1]]; _i += 2 + _p[_i + 1]
FIXED = len(sys.argv) > 3     # behave as if only profile 0 can be changed
rec_since = 0.0
g = {"yaw": 0.0, "pitch": 0.0, "vy": 0.0, "vp": 0.0, "ty": 0.0, "tp": 0.0}

def physics():
    last = time.time()
    while True:
        time.sleep(0.01)
        now = time.time(); dt, last = now - last, now
        for v, t in (("vy", "ty"), ("vp", "tp")):   # the motor follows the command with a lag
            g[v] += (g[t] - g[v]) * min(1, dt / 0.08)
        g["yaw"] += g["vy"] * dt; g["pitch"] += g["vp"] * dt

def serve(c):
    global rec_since
    lock, alive = threading.Lock(), [True]
    def tx(*a, **k):
        with lock: c.sendall(build(*a, **k))
    def push():
        i = 0
        try:
            while alive[0]:
                rec = int(time.time() - rec_since) if rec_since else 0
                d = bytearray(37); d[0:4] = struct.pack("<I", 0x800200 | (0x80 if rec_since else 0)); d[4] = 1
                d[5:21] = struct.pack("<4I", 121938, 68455 - rec * 8, 18692, 14358 - rec); d[29:31] = struct.pack("<H", rec)
                tx(1, 2, 2, 0x80, d)
                tx(4, 2, 4, 5, struct.pack("<hhh", round(g["pitch"]), roll, round(g["yaw"])) + bytes(6))
                if i % 10 == 0: tx(9, 2, 5, 6, bytes.fromhex("5aaa2a8d02170362170000000000f2fc2b0e550e290e0000000000008801ad48b70b0000000000"))
                if i % 10 == 5: tx(4, 2, 4, 0x24, b"".join(bytes([k, len(v)]) + v for k, v in params.items()))
                i += 1; time.sleep(0.1)
        except OSError: pass
    threading.Thread(target=push, daemon=True).start()
    b = bytearray()
    try:
        while d := c.recv(4096):
            b += d
            while len(b) >= 13 and len(b) >= b[1]:
                p = bytes(b[:b[1]]); del b[:b[1]]
                assert c8(p[:3]) == p[3] and c16(p[:-2]) == struct.unpack("<H", p[-2:])[0], "bad CRC"
                dst, seq, cs, ci, x = p[5], struct.unpack("<H", p[6:8])[0], p[9], p[10], p[11:-2]
                assert (dst, cs) in ((1, 2), (4, 4)), (dst, cs)
                if dst == 4:
                    if ci == 0x0C:
                        y, _, q = struct.unpack("<hhh", x[:6]); g["ty"], g["tp"] = y, -q
                    elif ci == 0x0F:
                        new, k = {}, 0
                        while k < len(x): new[x[k]] = x[k + 2:k + 2 + x[k + 1]]; k += 2 + x[k + 1]
                        if not FIXED or new.get(0, params[0]) == b"\0" or list(new) == [0]: params.update(new)
                        print("gimbal 0f %s" % x.hex(), flush=True)
                        tx(4, 2, 4, ci, b"\0", seq=seq, flags=0x80)
                    elif ci == 0x0A: g.update(yaw=0.0, pitch=0.0, vy=0.0, vp=0.0, ty=0.0, tp=0.0)
                    continue
                r = b"\xe0"
                if ci in st: r = b"\0" + st[ci]
                elif ci + 1 in st:
                    r = b"\0"
                    if (ci == 0x2A and x[0] == 8 and st[0x11][0] == 0) or (ci in (0x2A, 0x28) and st[0x1f][0] != 4): r = b"\xe3"
                    else: st[ci + 1][:len(x)] = x
                elif ci == 1: r = b"\0"
                elif ci == 2:
                    r = b"\0" if st[0x11][0] == 1 else b"\xe3"
                    if r == b"\0": rec_since = time.time() if x[0] else 0.0
                print("cmd %02x %s -> %s" % (ci, x.hex(), r.hex()), flush=True)
                tx(1, 2, 2, ci, r, seq=seq, flags=0x80)
    except OSError: pass
    alive[0] = False; c.close(); print("client left", flush=True)

threading.Thread(target=physics, daemon=True).start()
s = socket.create_server(("127.0.0.1", int(sys.argv[1]))); print("handle ready", flush=True)
while True: threading.Thread(target=serve, args=(s.accept()[0],), daemon=True).start()
