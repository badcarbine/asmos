#!/usr/bin/env python3
"""Boot an AsmOS image headless in QEMU, type commands, save screenshots.
usage: test.py IMAGE VGA_CARD OUT_PREFIX [text | @shot | @waitN] ...
"""
import subprocess, socket, time, sys, os
img, vga, out = sys.argv[1], sys.argv[2], sys.argv[3]
sock = out + ".sock"
if os.path.exists(sock): os.remove(sock)
p = subprocess.Popen(["qemu-system-i386", "-drive", f"file={img},format=raw", "-vga", vga,
                      "-display", "none", "-monitor", f"unix:{sock},server,nowait"])
time.sleep(3)
s = socket.socket(socket.AF_UNIX); s.connect(sock); s.recv(4096)
def mon(c):
    s.send((c + "\n").encode()); time.sleep(0.15); s.recv(65536)
names = {' ': 'spc', '.': 'dot', '-': 'minus', '\n': 'ret', '!': 'shift-1'}
n = 0
for arg in sys.argv[4:]:
    if arg == "@shot":
        mon(f"screendump {out}{n}.ppm"); n += 1; continue
    if arg.startswith("@wait"):
        time.sleep(float(arg[5:])); continue
    for ch in arg:
        k = names.get(ch, ch)
        if ch.isupper(): k = "shift-" + ch.lower()
        mon("sendkey " + k)
mon(f"screendump {out}{n}.ppm")
time.sleep(0.5); p.kill(); os.remove(sock)
