#!/usr/bin/env python3
"""Boot BOOTX64.EFI from an emulated FAT USB stick under OVMF (UEFI) in QEMU,
type commands and save screenshots.
usage: test-uefi.py EFI_FILE OUT_PREFIX [--disk=IMG ...] [--serial=FILE]
                    [text | @shot | @waitN] ...
With --disk, those disk images are attached as USB sticks (the first one is
booted, so it must hold EFI/BOOT/BOOTX64.EFI) and EFI_FILE is ignored.
NO_USB_KBD=1 leaves out the USB keyboard (the PS/2 one is used).
needs: qemu-system-x86_64 and OVMF
"""
import subprocess, socket, time, sys, os, shutil, tempfile, shlex
efi, out = sys.argv[1], sys.argv[2]
disks = [a[7:] for a in sys.argv[3:] if a.startswith("--disk=")]
serial = [a[9:] for a in sys.argv[3:] if a.startswith("--serial=")]
actions = [a for a in sys.argv[3:] if not a.startswith("--")]
tmp = tempfile.mkdtemp()
if disks:
    drives = []
    for i, d in enumerate(disks):
        drives += ["-drive", f"if=none,id=d{i},format=raw,snapshot=on,file={d}",
                   "-device", f"usb-storage,drive=d{i},removable=on"]
else:
    root = os.path.join(tmp, "stick")      # QEMU presents this folder as a FAT drive
    os.makedirs(os.path.join(root, "EFI", "BOOT"))
    shutil.copy(efi, os.path.join(root, "EFI", "BOOT", "BOOTX64.EFI"))
    drives = ["-drive", f"if=none,id=stick,format=raw,readonly=on,file=fat:{root}",
              "-device", "usb-storage,drive=stick,removable=on"]
vars_ = os.path.join(tmp, "vars.fd")
shutil.copy("/usr/share/OVMF/OVMF_VARS_4M.fd", vars_)
sock = os.path.join(tmp, "mon.sock")
extra = shlex.split(os.environ.get("QEMU_ARGS", ""))   # e.g. QEMU_ARGS="-machine q35"
p = subprocess.Popen(["qemu-system-x86_64", "-m", "256", *extra,
    "-drive", "if=pflash,format=raw,readonly=on,file=/usr/share/OVMF/OVMF_CODE_4M.fd",
    "-drive", f"if=pflash,format=raw,file={vars_}",
    "-device", "qemu-xhci", *([] if os.environ.get("NO_USB_KBD") else ["-device", "usb-kbd"]),
    *drives,
    *([] if "-netdev" in extra or "-device e1000" in " ".join(extra) else ["-net", "none"]), *(["-serial", f"file:{serial[0]}"] if serial else []), "-display", "none", "-monitor", f"unix:{sock},server,nowait",
    *shlex.split(os.environ.get("QEMU_DEVS", ""))])   # devices after the USB controller
time.sleep(8)
s = socket.socket(socket.AF_UNIX); s.connect(sock); s.recv(4096)
KEY_DELAY = float(os.environ.get("KEY_DELAY", "0.15"))
def mon(c, delay=0.15):
    s.send((c + "\n").encode()); time.sleep(delay); s.recv(65536)
names = {' ': 'spc', '.': 'dot', '-': 'minus', '\n': 'ret', '!': 'shift-1', '/': 'slash',
         ',': 'comma', ';': 'semicolon', "'": 'apostrophe', '[': 'bracket_left',
         ']': 'bracket_right', '+': 'shift-equal', '*': 'shift-8', '?': 'shift-slash',
         '_': 'shift-minus', '=': 'equal'}
n = 0
for arg in actions:
    if arg == "@shot":
        mon(f"screendump {out}{n}.ppm"); n += 1; continue
    if arg.startswith("@wait"):
        time.sleep(float(arg[5:])); continue
    for ch in arg:
        k = names.get(ch, ch)
        if ch.isupper(): k = "shift-" + ch.lower()
        mon("sendkey " + k + " 30", KEY_DELAY)
mon(f"screendump {out}{n}.ppm")
time.sleep(0.5); p.kill(); shutil.rmtree(tmp)
