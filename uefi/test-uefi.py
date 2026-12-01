#!/usr/bin/env python3
"""Boot BOOTX64.EFI from an emulated FAT USB stick under OVMF (UEFI) in QEMU,
type commands and save screenshots.
usage: test-uefi.py EFI_FILE OUT_PREFIX [text | @shot | @waitN] ...
needs: qemu-system-x86_64 and OVMF
"""
import subprocess, socket, time, sys, os, shutil, tempfile
efi, out = sys.argv[1], sys.argv[2]
tmp = tempfile.mkdtemp()
root = os.path.join(tmp, "stick")          # QEMU presents this folder as a FAT drive
os.makedirs(os.path.join(root, "EFI", "BOOT"))
shutil.copy(efi, os.path.join(root, "EFI", "BOOT", "BOOTX64.EFI"))
vars_ = os.path.join(tmp, "vars.fd")
shutil.copy("/usr/share/OVMF/OVMF_VARS_4M.fd", vars_)
sock = os.path.join(tmp, "mon.sock")
p = subprocess.Popen(["qemu-system-x86_64", "-m", "256",
    "-drive", "if=pflash,format=raw,readonly=on,file=/usr/share/OVMF/OVMF_CODE_4M.fd",
    "-drive", f"if=pflash,format=raw,file={vars_}",
    "-device", "qemu-xhci", "-device", "usb-kbd",
    "-drive", f"if=none,id=stick,format=raw,readonly=on,file=fat:{root}", "-device", "usb-storage,drive=stick,removable=on",
    "-net", "none", "-display", "none", "-monitor", f"unix:{sock},server,nowait"])
time.sleep(8)
s = socket.socket(socket.AF_UNIX); s.connect(sock); s.recv(4096)
def mon(c):
    s.send((c + "\n").encode()); time.sleep(0.15); s.recv(65536)
names = {' ': 'spc', '.': 'dot', '-': 'minus', '\n': 'ret', '!': 'shift-1'}
n = 0
for arg in sys.argv[3:]:
    if arg == "@shot":
        mon(f"screendump {out}{n}.ppm"); n += 1; continue
    if arg.startswith("@wait"):
        time.sleep(float(arg[5:])); continue
    for ch in arg:
        k = names.get(ch, ch)
        if ch.isupper(): k = "shift-" + ch.lower()
        mon("sendkey " + k)
mon(f"screendump {out}{n}.ppm")
time.sleep(0.5); p.kill(); shutil.rmtree(tmp)
