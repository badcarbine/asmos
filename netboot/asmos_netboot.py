#!/usr/bin/env python3
"""AsmOS Netboot - start AsmOS on the PCs of this network from this Mac.

Each PC is set to boot from the network (PXE, in its BIOS setup). This program
answers their boot requests next to the router (proxy DHCP: the router still
hands out the addresses), sends them AsmOS (TFTP), and gives each one a list
of files: AsmOS then copies whatever changed onto the AsmOS USB stick left in
that PC (the one with the models), so a new build never needs the stick
carried around. Each PC has its own name and start-up command; any number of
PCs work, and a new one shows up the first time it boots from the network.

    python3 asmos_netboot.py [--root FOLDER] [--open]

The page at http://127.0.0.1:8640/ manages it all. Python 3.9 or newer, no
packages. Ports: 67 and 4011 (proxy DHCP), 69 (TFTP), 41230 (reports from
AsmOS), 8640 (the page, this computer only).
"""
import argparse
import collections
import errno
import json
import os
import socket
import struct
import subprocess
import sys
import threading
import time
import zlib
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

DHCP_PORT, BINL_PORT, TFTP_PORT, REPORT_PORT, HTTP_PORT = 67, 4011, 69, 41230, 8640
BOOT_FILE = "asmos/BOOTX64.EFI"
SYNC_EXT = (".bin", ".sit", ".ids")          # what goes onto the sticks from programs/
UEFI_X64 = (7, 9)                            # PXE client architectures we serve
AUTORUN_CHOICES = [                          # (label, command)
    ("Qwen (chat)", "run /programs/qwen.bin"),
    ("Desktop", "gui"),
    ("Terminal", ""),
    ("Network check (hwpoll net)", "run /programs/hwpoll.bin net"),
]
HERE = os.path.dirname(os.path.abspath(__file__))
# which interface a broadcast came in on, so the answer goes out there too
IP_PKTINFO = getattr(socket, "IP_PKTINFO", 26 if sys.platform == "darwin" else 8)


# ---- settings and state ------------------------------------------------------------
class State:
    def __init__(self, home, root_arg):
        if sys.platform == "darwin":
            self.cfg_dir = os.path.join(home, "Library", "Application Support", "AsmOS Netboot")
        else:
            self.cfg_dir = os.path.join(home, ".asmos-netboot")
        self.cfg_path = os.path.join(self.cfg_dir, "config.json")
        self.lock = threading.RLock()
        self.log_lines = collections.deque(maxlen=400)
        self.live = {}          # mac -> {ip, seen, status, stage}
        self.boot_tries = {}    # mac -> {n, last, style, req}: the current network start
        self.errors = {}        # port -> message
        self.cfg = {"root": "", "answer_new": True, "server_ip": "", "machines": {}}
        try:
            with open(self.cfg_path) as f:
                self.cfg.update(json.load(f))
        except (OSError, ValueError):
            pass
        if root_arg:
            self.cfg["root"] = os.path.abspath(root_arg)
        if not self.cfg["root"]:
            self.cfg["root"] = default_root()
        self.crc_cache = {}

    def save(self):
        with self.lock:
            os.makedirs(self.cfg_dir, exist_ok=True)
            tmp = self.cfg_path + ".tmp"
            with open(tmp, "w") as f:
                json.dump(self.cfg, f, indent=2)
            os.replace(tmp, self.cfg_path)

    def log(self, msg):
        line = time.strftime("%H:%M:%S ") + msg
        with self.lock:
            self.log_lines.append(line)
        print(line, flush=True)

    def machine(self, mac, create=True):
        """The settings of a PC (created with defaults the first time)."""
        with self.lock:
            m = self.cfg["machines"].get(mac)
            if m is None and create:
                m = {"name": "PC " + mac[-5:].replace(":", ""), "autorun": AUTORUN_CHOICES[0][1],
                     "netboot": bool(self.cfg["answer_new"])}
                self.cfg["machines"][mac] = m
                self.save()
                self.log(f"new PC {mac}: added as \"{m['name']}\"")
            return m

    def offer_style(self, mac):
        """-> (form of boot offer to send this time, try number)."""
        with self.lock:
            now = time.time()
            t = self.boot_tries.get(mac)
            if not t or now - t["last"] > 90:    # a new start of that PC
                t = self.boot_tries[mac] = {"n": 0, "last": now, "style": "", "req": False}
            t["n"] += 1
            t["last"] = now
            known = self.cfg["machines"].get(mac, {}).get("offer")
            if known in OFFER_STYLES:
                # what worked last time, but switch after two refusals in a row
                i = OFFER_STYLES.index(known) + (t["n"] - 1) // 2
            else:
                i = t["n"] - 1
            t["style"] = OFFER_STYLES[i % len(OFFER_STYLES)]
            return t["style"], t["n"]

    def note_request(self, mac):
        """A PC asked the router for its address: True the first time this start."""
        with self.lock:
            t = self.boot_tries.get(mac)
            if not t or t["req"]:
                return False
            t["req"] = True
            return True

    def boot_worked(self, mac):
        """AsmOS reported in: keep the form of offer that got it started."""
        with self.lock:
            t = self.boot_tries.pop(mac, None)
            m = self.cfg["machines"].get(mac)
            if t and t.get("style") and m is not None and m.get("offer") != t["style"]:
                m["offer"] = t["style"]
                self.save()

    def touch(self, mac, **kw):
        with self.lock:
            d = self.live.setdefault(mac, {"ip": "", "seen": 0, "status": "", "stage": ""})
            d.update(kw)
            d["seen"] = time.time()

    # ---- the files served ----
    def kernel_path(self):
        root = self.cfg["root"]
        for p in ("BOOTX64.EFI", "EFI/BOOT/BOOTX64.EFI"):
            if os.path.isfile(os.path.join(root, p)):
                return os.path.join(root, p)
        return None

    def root_problem(self):
        """Why the AsmOS folder can't be served, or None if it can."""
        root = self.cfg["root"]
        try:
            names = os.listdir(root)
        except FileNotFoundError:
            return f"The AsmOS folder {root} does not exist."
        except PermissionError:
            return (f"macOS is not letting AsmOS Netboot read {root}. Downloads, Desktop and "
                    "Documents are protected: move the AsmOS folder somewhere else (for example "
                    "your home folder) and choose its uefi folder here, or allow access in System "
                    "Settings > Privacy & Security > Files and Folders (or Full Disk Access).")
        except OSError as e:
            return f"Can't read {root}: {e.strerror}."
        if self.kernel_path():
            try:
                open(self.kernel_path(), "rb").close()
            except PermissionError:
                return f"macOS is not letting AsmOS Netboot read BOOTX64.EFI in {root}."
            return None
        if "uefi" in names:
            return f"{root} is the repository folder: choose the uefi folder inside it."
        return (f"No BOOTX64.EFI in {root}: choose the uefi folder of the AsmOS repository "
                "(build it with nasm -f bin uefi/asmos-uefi.asm -o uefi/BOOTX64.EFI).")

    def files(self):
        """Stick path -> local file, for every file that is copied to the sticks."""
        out = {}
        k = self.kernel_path()
        if k:
            out["/EFI/BOOT/BOOTX64.EFI"] = k
        progs = os.path.join(self.cfg["root"], "programs")
        for dirpath, dirnames, filenames in os.walk(progs):
            dirnames[:] = [d for d in dirnames if not d.startswith(".")]
            for fn in filenames:
                if fn.lower().endswith(SYNC_EXT) and not fn.startswith("."):
                    full = os.path.join(dirpath, fn)
                    rel = os.path.relpath(full, progs).replace(os.sep, "/")
                    out["/programs/" + rel] = full
        return out

    def autorun_text(self, mac):
        m = self.machine(mac, create=False) or {}
        return (m.get("autorun", "") + "\r\n").encode()

    def crc(self, path):
        st = os.stat(path)
        key = (path, st.st_size, st.st_mtime)
        c = self.crc_cache.get(key)
        if c is None:
            with open(path, "rb") as f:
                c = zlib.crc32(f.read()) & 0xFFFFFFFF
            self.crc_cache[key] = c
        return st.st_size, c

    def manifest(self, mac):
        lines = ["ASMOS-SYNC 1"]
        for spath, local in sorted(self.files().items()):
            size, c = self.crc(local)
            lines.append(f"F {size} {c:08x} {spath}")
        a = self.autorun_text(mac)
        lines.append(f"F {len(a)} {zlib.crc32(a) & 0xFFFFFFFF:08x} /autorun.txt")
        lines.append("END")
        return ("\r\n".join(lines) + "\r\n").encode()

    def tftp_file(self, name):
        """A TFTP file name -> its bytes, or None."""
        name = name.replace("\\", "/").lstrip("/")
        if name.lower() == BOOT_FILE.lower():
            k = self.kernel_path()
            return open(k, "rb").read() if k else None
        parts = name.split("/")
        if len(parts) == 3 and parts[0] == "asmos" and parts[1] == "sync" and parts[2].endswith(".txt"):
            mac = mac_from_hex(parts[2][:-4])
            return self.manifest(mac) if mac else None
        if len(parts) >= 4 and parts[0] == "asmos" and parts[1] == "f":
            mac = mac_from_hex(parts[2])
            spath = "/" + "/".join(parts[3:])
            if not mac or ".." in parts:
                return None
            if spath.lower() == "/autorun.txt":
                return self.autorun_text(mac)
            local = {k.lower(): v for k, v in self.files().items()}.get(spath.lower())
            return open(local, "rb").read() if local else None
        return None


def default_root():
    for p in (os.path.join(HERE, "default_root.txt"),):
        try:
            r = open(p).read().strip()
            if r:
                return r
        except OSError:
            pass
    return os.path.normpath(os.path.join(HERE, "..", "uefi"))


def mac_from_hex(h):
    h = h.lower()
    if len(h) != 12 or any(c not in "0123456789abcdef" for c in h):
        return None
    return ":".join(h[i:i + 2] for i in range(0, 12, 2))


def local_ip(state):
    if state.cfg.get("server_ip"):
        return state.cfg["server_ip"]
    s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    try:
        s.connect(("10.255.255.255", 1))        # no packet is sent
        return s.getsockname()[0]
    except OSError:
        return "0.0.0.0"
    finally:
        s.close()


def udp_socket(port, state, broadcast=False):
    s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    if hasattr(socket, "SO_REUSEPORT"):
        try:
            s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEPORT, 1)
        except OSError:
            pass
    if broadcast:
        s.setsockopt(socket.SOL_SOCKET, socket.SO_BROADCAST, 1)
        try:
            s.setsockopt(socket.IPPROTO_IP, IP_PKTINFO, 1)
        except OSError:
            pass
    try:
        s.bind(("", port))
    except OSError as e:
        if e.errno in (errno.EACCES, errno.EPERM):
            msg = f"port {port}: not allowed (use \"Restart with administrator rights\")"
        elif e.errno == errno.EADDRINUSE:
            msg = f"port {port}: in use by another program (Internet Sharing, or another netboot server?)"
        else:
            msg = f"port {port}: {e}"
        state.errors[port] = msg
        state.log(msg)
        return None
    state.errors.pop(port, None)
    return s


# ---- proxy DHCP ---------------------------------------------------------------------
def parse_dhcp(data):
    if len(data) < 240 or data[236:240] != b"\x63\x82\x53\x63":
        return None
    p = {"op": data[0], "htype": data[1], "hlen": data[2], "xid": data[4:8], "flags": data[10:12],
         "giaddr": data[24:28], "chaddr": data[28:44], "opts": {}}
    i = 240
    while i < len(data):
        code = data[i]
        if code == 255:
            break
        if code == 0:
            i += 1
            continue
        if i + 1 >= len(data):
            break
        n = data[i + 1]
        p["opts"][code] = data[i + 2:i + 2 + n]
        i += 2 + n
    return p


# PC firmware differs in which form of boot offer it accepts. "file" says: the
# file to load is right here (most PCs, and what QEMU/OVMF and the Acer take).
# "server" leaves the PXE options out, so the PC asks again on port 4011 and
# gets the file from that answer (the form Windows deployment servers use,
# which ThinkPads and other business PCs are built for). A PC that keeps
# asking is offered the other form each time; the one that worked is kept.
OFFER_STYLES = ("file", "server")


def dhcp_reply(req, msgtype, my_ip, style="file"):
    ip = socket.inet_aton(my_ip)
    pkt = bytearray(236)
    pkt[0], pkt[1], pkt[2] = 2, req["htype"], req["hlen"]
    pkt[4:8] = req["xid"]
    pkt[10:12] = req["flags"]
    pkt[20:24] = ip                              # siaddr: the TFTP server
    pkt[24:28] = req["giaddr"]
    pkt[28:44] = req["chaddr"]
    pkt[44:44 + len(my_ip)] = my_ip.encode()     # sname
    pkt[108:108 + len(BOOT_FILE)] = BOOT_FILE.encode()
    opts = bytearray(b"\x63\x82\x53\x63")

    def opt(code, val):
        opts.extend(bytes([code, len(val)]) + val)
    opt(53, bytes([msgtype]))
    opt(54, ip)
    opt(60, b"PXEClient")
    if 97 in req["opts"]:
        opt(97, req["opts"][97])
    if style == "file":
        opt(43, bytes([6, 1, 8, 255]))           # PXE: no boot server discovery, use the file
    opt(66, my_ip.encode() + b"\0")             # zero-terminated: some firmware
    opt(67, BOOT_FILE.encode() + b"\0")         # reads these as C strings
    opts.append(255)
    out = bytes(pkt) + bytes(opts)
    return out + bytes(max(0, 300 - len(out)))


def pxe_request(state, data, addr, port_name):
    """-> (request, mac) if this is a PXE boot request we should answer."""
    req = parse_dhcp(data)
    if not req or req["op"] != 1 or req["htype"] != 1 or req["hlen"] != 6:
        return None
    vc = req["opts"].get(60, b"")
    if not vc.startswith(b"PXEClient"):
        return None
    mac = ":".join(f"{b:02x}" for b in req["chaddr"][:6])
    arch = struct.unpack(">H", req["opts"][93][:2])[0] if len(req["opts"].get(93, b"")) >= 2 else -1
    if arch not in UEFI_X64:
        state.log(f"{mac}: network boot request for architecture {arch} ignored (AsmOS needs UEFI x64)")
        return None
    m = state.machine(mac)
    if not m.get("netboot", True):
        return None
    return req, mac, m


def recv_if(sock):
    """-> data, sender, interface index (0 = unknown), this computer's address there."""
    try:
        data, anc, _, addr = sock.recvmsg(2048, socket.CMSG_SPACE(12))
    except (AttributeError, OSError):
        data, addr = sock.recvfrom(2048)
        return data, addr, 0, ""
    ifindex, here = 0, ""
    for level, kind, val in anc:
        if level == socket.IPPROTO_IP and kind == IP_PKTINFO and len(val) >= 12:
            ifindex = struct.unpack("I", val[:4])[0]
            ip = socket.inet_ntoa(val[4:8])
            if ip not in ("0.0.0.0", "255.255.255.255"):
                here = ip
    return data, addr, ifindex, here


def send_if(sock, pkt, dest, ifindex, my_ip):
    if ifindex:
        try:
            info = struct.pack("I4s4s", ifindex, socket.inet_aton(my_ip), bytes(4))
            sock.sendmsg([pkt], [(socket.IPPROTO_IP, IP_PKTINFO, info)], 0, dest)
            return
        except OSError:
            pass
    try:
        sock.sendto(pkt, dest)
    except OSError:
        # macOS can refuse 255.255.255.255 ("No route to host") until it has
        # a route for it: send to this network's own broadcast address instead
        if dest[0] != "255.255.255.255" or not my_ip:
            raise
        sock.sendto(pkt, (my_ip.rsplit(".", 1)[0] + ".255", dest[1]))


def dhcp_loop(state, sock):
    while True:
        data, addr, ifindex, here = recv_if(sock)
        r = pxe_request(state, data, addr, "67")
        if not r:
            continue
        req, mac, m = r
        mtype = req["opts"].get(53, b"\0")[0]
        if mtype == 3:                           # REQUESTs go to the router: just note it
            if state.note_request(mac):
                state.log(f"{m['name']}: took its address from the router")
            continue
        if mtype != 1:
            continue
        my_ip = state.cfg.get("server_ip") or here or local_ip(state)
        style, tries = state.offer_style(mac)
        pkt = dhcp_reply(req, 2, my_ip, style)
        dest = ("255.255.255.255", 68)
        send_if(sock, pkt, dest, ifindex, my_ip)
        # once more a moment later: some firmware only takes an offer that
        # arrives after the router's
        threading.Timer(0.8, lambda: send_quiet(sock, pkt, dest, ifindex, my_ip)).start()
        state.touch(mac, stage="booting", status="asked to boot from the network")
        how = " (try %d, %s form)" % (tries, style) if tries > 1 or m.get("offer") else ""
        state.log(f"{m['name']} ({mac}) asks to boot from the network: offered AsmOS from {my_ip}{how}")


def send_quiet(sock, pkt, dest, ifindex, my_ip):
    try:
        send_if(sock, pkt, dest, ifindex, my_ip)
    except OSError:
        pass


def binl_loop(state, sock):
    while True:
        data, addr, ifindex, here = recv_if(sock)
        r = pxe_request(state, data, addr, "4011")
        if not r:
            continue
        req, mac, m = r
        if req["opts"].get(53, b"\0")[0] != 3:
            continue
        style = state.boot_tries.get(mac, {}).get("style", "file")
        sock.sendto(dhcp_reply(req, 5, state.cfg.get("server_ip") or here or local_ip(state), style), addr)
        state.log(f"{m['name']} ({mac}) boot request on port 4011: answered")


# ---- TFTP (read only) ---------------------------------------------------------------
def tftp_loop(state, sock):
    while True:
        data, addr = sock.recvfrom(2048)
        if len(data) < 4 or struct.unpack(">H", data[:2])[0] != 1:
            continue
        threading.Thread(target=tftp_send, args=(state, data, addr), daemon=True).start()


def tftp_send(state, req, addr):
    fields = req[2:].split(b"\0")
    # some firmware (ThinkPads) reads the boot file option one byte too far
    # and asks for "asmos/BOOTX64.EFI\xff": keep only the printable part
    name = fields[0].decode("latin-1", "replace")
    name = name[:next((i for i, c in enumerate(name) if not " " <= c <= "~"), len(name))]
    opts = {}
    for i in range(2, len(fields) - 1, 2):
        opts[fields[i].decode("latin-1").lower()] = fields[i + 1].decode("latin-1")
    s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    s.bind(("", 0))
    try:
        try:
            data = state.tftp_file(name)
        except OSError:
            data = None
        if data is None:
            s.sendto(struct.pack(">HH", 5, 1) + b"File not found\0", addr)
            state.log(f"TFTP {addr[0]}: {name} not found")
            why = state.root_problem()
            if why:
                state.log(why)
            return
        blk, win, tout = 512, 1, 1.0
        oack = []
        if "blksize" in opts:
            blk = max(8, min(int(opts["blksize"] or 512), 1468))
            oack += ["blksize", str(blk)]
        if "tsize" in opts:
            oack += ["tsize", str(len(data))]
        if "timeout" in opts:
            tout = max(1, min(int(opts["timeout"] or 1), 10))
            oack += ["timeout", str(tout)]
        if "windowsize" in opts:
            win = max(1, min(int(opts["windowsize"] or 1), 16))
            oack += ["windowsize", str(win)]
        s.settimeout(tout)
        if oack:
            pkt = struct.pack(">H", 6) + b"".join(x.encode() + b"\0" for x in oack)
            for _ in range(5):
                s.sendto(pkt, addr)
                r = recv_ack(s, addr)
                if r == "error":
                    return                       # a size probe: the client stops here
                if r == 0:
                    break
            else:
                return
        nblocks = len(data) // blk + 1           # the last one is short (maybe empty)
        base = 0                                 # first unacknowledged block (0-based)
        tries = 0
        t0 = time.time()
        while base < nblocks:
            for i in range(base, min(base + win, nblocks)):
                s.sendto(struct.pack(">HH", 3, (i + 1) & 0xFFFF) + data[i * blk:(i + 1) * blk], addr)
            r = recv_ack(s, addr)
            if r is None or r == "error":
                if r == "error":
                    return
                tries += 1
                if tries > 8:
                    state.log(f"TFTP {addr[0]}: {name} timed out")
                    return
                continue
            # the acknowledged block, as an absolute number near base
            got = base + ((r - (base + 1)) & 0xFFFF) + 1
            if base < got <= base + win:
                base = got
                tries = 0
        dt = time.time() - t0
        short = name.split("/")[-1]
        if len(data) > 100000:
            state.log(f"TFTP {addr[0]}: sent {short} ({len(data) // 1024} KB, {len(data) / max(dt, 1e-3) / 1e6:.1f} MB/s)")
        else:
            state.log(f"TFTP {addr[0]}: sent {short}")
    finally:
        s.close()


def recv_ack(s, addr):
    """-> block number acknowledged, "error", or None on a timeout."""
    end = time.time() + s.gettimeout()
    while True:
        left = end - time.time()
        if left <= 0:
            return None
        s.settimeout(left)
        try:
            d, a = s.recvfrom(1024)
        except socket.timeout:
            return None
        if a != addr or len(d) < 4:
            continue
        op = struct.unpack(">H", d[:2])[0]
        if op == 4:
            return struct.unpack(">H", d[2:4])[0]
        if op == 5:
            return "error"


# ---- reports from AsmOS ----------------------------------------------------------------
def report_loop(state, sock):
    while True:
        data, addr = sock.recvfrom(2048)
        t = data.decode("utf-8", "replace").strip("\0\r\n ")
        p = t.split(" ", 2)
        if len(p) < 2 or p[0] != "ASMOS1":
            continue
        mac = p[1].lower()
        if not mac_from_hex(mac.replace(":", "")):
            continue
        mac = mac_from_hex(mac.replace(":", ""))
        text = p[2] if len(p) > 2 else ""
        m = state.machine(mac)
        if text.startswith("boot"):
            state.boot_worked(mac)
            state.touch(mac, ip=addr[0], stage="running", status="AsmOS started (" + text[5:] + ")")
            state.log(f"{m['name']}: AsmOS started, {text[5:]}")
        else:
            state.touch(mac, ip=addr[0], stage="running", status=text)


# ---- Wake-on-LAN ---------------------------------------------------------------------
def wake(mac):
    raw = bytes.fromhex(mac.replace(":", ""))
    pkt = b"\xff" * 6 + raw * 16
    s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    s.setsockopt(socket.SOL_SOCKET, socket.SO_BROADCAST, 1)
    for port in (9, 7):
        s.sendto(pkt, ("255.255.255.255", port))
    s.close()


# ---- the page ---------------------------------------------------------------------------
def snapshot(state):
    with state.lock:
        now = time.time()
        machines = []
        for mac, m in state.cfg["machines"].items():
            lv = state.live.get(mac, {})
            age = now - lv["seen"] if lv.get("seen") else None
            online = age is not None and (age < 30 or lv.get("stage") == "booting" and age < 120)
            machines.append({"mac": mac, "name": m.get("name", mac), "autorun": m.get("autorun", ""),
                             "netboot": m.get("netboot", True), "ip": lv.get("ip", ""),
                             "status": lv.get("status", ""), "online": online,
                             "seen": int(age) if age is not None else None})
        files = state.files()
        k = state.kernel_path()
        return {"ip": local_ip(state), "root": state.cfg["root"], "kernel": k,
                "kernel_time": time.strftime("%Y-%m-%d %H:%M", time.localtime(os.path.getmtime(k))) if k else "",
                "nfiles": len(files), "problem": state.root_problem(), "errors": list(state.errors.values()),
                "answer_new": state.cfg["answer_new"], "choices": AUTORUN_CHOICES,
                "machines": machines, "log": list(state.log_lines)[-120:],
                "root_user": hasattr(os, "geteuid") and os.geteuid() == 0}


class Page(BaseHTTPRequestHandler):
    state = None
    args = None

    def log_message(self, *a):
        pass

    def send(self, code, body, ctype="application/json"):
        b = body if isinstance(body, bytes) else body.encode()
        self.send_response(code)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(b)))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        self.wfile.write(b)

    def do_GET(self):
        if self.path in ("/", "/index.html"):
            self.send(200, PAGE, "text/html; charset=utf-8")
        elif self.path == "/api/state":
            self.send(200, json.dumps(snapshot(self.state)))
        elif self.path == "/api/ping":
            self.send(200, '"asmos-netboot"')
        else:
            self.send(404, "{}")

    def do_POST(self):
        if self.headers.get("Origin") not in (None, f"http://127.0.0.1:{HTTP_PORT}", f"http://localhost:{HTTP_PORT}"):
            return self.send(403, "{}")
        n = int(self.headers.get("Content-Length") or 0)
        try:
            body = json.loads(self.rfile.read(n) or b"{}")
        except ValueError:
            return self.send(400, "{}")
        st = self.state
        if self.path == "/api/machine":
            mac = body.get("mac", "")
            with st.lock:
                m = st.cfg["machines"].get(mac)
                if m is None:
                    return self.send(404, "{}")
                for k in ("name", "autorun"):
                    if isinstance(body.get(k), str):
                        m[k] = body[k].strip()[:200]
                if isinstance(body.get("netboot"), bool):
                    m["netboot"] = body["netboot"]
                st.save()
            st.log(f"settings of {m['name']} ({mac}) changed")
        elif self.path == "/api/forget":
            with st.lock:
                st.cfg["machines"].pop(body.get("mac", ""), None)
                st.live.pop(body.get("mac", ""), None)
                st.save()
        elif self.path == "/api/wake":
            mac = body.get("mac", "")
            if mac_from_hex(mac.replace(":", "")):
                wake(mac)
                st.log(f"sent a wake-up packet to {mac}")
        elif self.path == "/api/settings":
            with st.lock:
                if isinstance(body.get("root"), str) and body["root"].strip():
                    st.cfg["root"] = os.path.expanduser(body["root"].strip())
                if isinstance(body.get("answer_new"), bool):
                    st.cfg["answer_new"] = body["answer_new"]
                st.save()
            st.log(f"AsmOS folder: {st.cfg['root']}")
            why = st.root_problem()
            st.log(why or f"Found AsmOS there: {len(st.files())} files to copy.")
        elif self.path == "/api/admin":
            self.send(200, "{}")
            restart_as_admin(self.args)
            return
        elif self.path == "/api/quit":
            self.send(200, "{}")
            st.log("stopped")
            threading.Timer(0.3, lambda: os._exit(0)).start()
            return
        else:
            return self.send(404, "{}")
        self.send(200, "{}")


def restart_as_admin(args):
    """macOS: start again with administrator rights (asks for the password)."""
    me = os.path.abspath(__file__)
    home = os.path.expanduser("~")
    cmd = (f"'{sys.executable}' '{me}' --home '{home}' --wait-port "
           f">>'{home}/Library/Logs/AsmOS Netboot.log' 2>&1 &")
    script = 'do shell script "' + cmd.replace('"', '\\"') + '" with administrator privileges'
    subprocess.Popen(["osascript", "-e", script])
    threading.Timer(0.5, lambda: os._exit(0)).start()


PAGE = r"""<!DOCTYPE html>
<html><head><meta charset="utf-8"><title>AsmOS Netboot</title>
<style>
:root{--bg:#f4f5f7;--card:#fff;--ink:#1d2330;--dim:#6b7383;--line:#e1e4ea;--acc:#2f6fdf;--ok:#1f9d55;--bad:#c2410c}
@media (prefers-color-scheme:dark){:root{--bg:#16181d;--card:#20232a;--ink:#e6e8ec;--dim:#9aa1ad;--line:#2f333c;--acc:#5b93f5;--ok:#3fbf73;--bad:#f0884d}}
*{box-sizing:border-box}body{margin:0;font:14px -apple-system,BlinkMacSystemFont,"Segoe UI",sans-serif;background:var(--bg);color:var(--ink)}
header{display:flex;align-items:center;gap:16px;padding:14px 22px;border-bottom:1px solid var(--line);background:var(--card)}
header h1{font-size:17px;margin:0;font-weight:600}header .sub{color:var(--dim)}header .sp{flex:1}
main{max-width:1100px;margin:0 auto;padding:18px 22px;display:grid;gap:18px}
.card{background:var(--card);border:1px solid var(--line);border-radius:10px;padding:14px 16px}
.card h2{font-size:13px;text-transform:uppercase;letter-spacing:.06em;color:var(--dim);margin:0 0 10px}
table{width:100%;border-collapse:collapse}td,th{text-align:left;padding:8px 6px;border-top:1px solid var(--line);vertical-align:middle}
th{border-top:0;color:var(--dim);font-weight:500;font-size:12px}
input[type=text],select{font:inherit;color:inherit;background:var(--bg);border:1px solid var(--line);border-radius:6px;padding:5px 7px}
input.name{width:140px}select{max-width:230px}
button{font:inherit;border:1px solid var(--line);background:var(--bg);color:var(--ink);border-radius:6px;padding:5px 10px;cursor:pointer}
button.pri{background:var(--acc);border-color:var(--acc);color:#fff}button:hover{filter:brightness(1.08)}
.dot{display:inline-block;width:9px;height:9px;border-radius:50%;background:var(--line);margin-right:6px}.dot.on{background:var(--ok)}
.dim{color:var(--dim)}.mono{font-family:ui-monospace,Menlo,monospace;font-size:12px}
.err{color:var(--bad);margin:4px 0}.row{display:flex;gap:8px;align-items:center;flex-wrap:wrap}
#log{height:220px;overflow:auto;white-space:pre-wrap;margin:0}
.st{max-width:330px}
</style></head><body>
<header><h1>AsmOS Netboot</h1><span class="sub" id="ip"></span><span class="sp"></span>
<button id="admin" style="display:none" onclick="post('/api/admin',{})">Restart with administrator rights</button>
<button onclick="if(confirm('Stop the netboot server? PCs can no longer start from the network until you open the app again.'))post('/api/quit',{})">Stop server</button></header>
<main>
<div id="errs"></div>
<div class="card"><h2>PCs</h2>
<table><thead><tr><th>PC</th><th>Network card</th><th>Starts</th><th>Status</th><th></th></tr></thead><tbody id="pcs"></tbody></table>
<p class="dim" id="nopc" style="display:none">No PC yet. Set a PC to boot from the network (PXE / Network Boot in its BIOS setup, first in the boot order) and turn it on: it appears here.</p>
<div class="row" style="margin-top:8px"><label><input type="checkbox" id="anew" onchange="post('/api/settings',{answer_new:this.checked})"> Start AsmOS on new PCs that boot from the network</label></div>
</div>
<div class="card"><h2>AsmOS files</h2>
<div class="row"><input type="text" id="root" style="flex:1;min-width:320px"><button onclick="post('/api/settings',{root:document.getElementById('root').value})">Use this folder</button></div>
<p class="dim" id="files" style="margin:8px 0 0"></p></div>
<div class="card"><h2>Activity</h2><pre id="log" class="mono"></pre></div>
</main>
<script>
let editing=false, last=null;
async function post(u,b){await fetch(u,{method:'POST',headers:{'Content-Type':'application/json'},body:JSON.stringify(b)});refresh()}
function esc(s){return String(s).replace(/[&<>"]/g,c=>({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;'}[c]))}
function ago(s){if(s==null)return 'never';if(s<60)return s+' s ago';if(s<3600)return Math.floor(s/60)+' min ago';return Math.floor(s/3600)+' h ago'}
function row(m,ch){
 let known=ch.some(c=>c[1]==m.autorun);
 let opts=ch.map(c=>`<option value="${esc(c[1])}" ${c[1]==m.autorun?'selected':''}>${esc(c[0])}</option>`).join('')+`<option value="__custom" ${known?'':'selected'}>Command…</option>`;
 return `<tr data-mac="${m.mac}"><td><input class="name" type="text" value="${esc(m.name)}" onfocus="editing=true" onblur="editing=false;post('/api/machine',{mac:'${m.mac}',name:this.value})"></td>
 <td class="mono">${m.mac}<br><span class="dim">${esc(m.ip||'')}</span></td>
 <td><select onchange="pick('${m.mac}',this)">${opts}</select>${known?'':`<br><input type="text" value="${esc(m.autorun)}" style="margin-top:4px;width:230px" onfocus="editing=true" onblur="editing=false;post('/api/machine',{mac:'${m.mac}',autorun:this.value})">`}
 <br><label class="dim"><input type="checkbox" ${m.netboot?'checked':''} onchange="post('/api/machine',{mac:'${m.mac}',netboot:this.checked})"> boots from here</label></td>
 <td class="st"><span class="dot ${m.online?'on':''}"></span>${esc(m.status||'')}<br><span class="dim">seen ${ago(m.seen)}</span></td>
 <td><button onclick="post('/api/wake',{mac:'${m.mac}'})" title="Wake-on-LAN: turns the PC on if its BIOS allows it">Wake</button>
 <button onclick="if(confirm('Forget ${esc(m.name)}?'))post('/api/forget',{mac:'${m.mac}'})">Forget</button></td></tr>`}
function pick(mac,sel){if(sel.value=='__custom'){let c=prompt('AsmOS command to run at start (for example: run /programs/hwpoll.bin):','');if(c!=null)post('/api/machine',{mac:mac,autorun:c});else refresh()}else post('/api/machine',{mac:mac,autorun:sel.value})}
async function refresh(){
 let s; try{s=await (await fetch('/api/state')).json()}catch(e){document.getElementById('ip').textContent='server stopped';return}
 document.getElementById('ip').textContent='this computer: '+s.ip+(s.root_user?' (administrator)':'');
 document.getElementById('errs').innerHTML=s.errors.map(e=>`<div class="card err">${esc(e)}</div>`).join('');
 document.getElementById('admin').style.display=(s.errors.some(e=>e.includes('not allowed'))&&!s.root_user)?'':'none';
 if(!editing){
  document.getElementById('pcs').innerHTML=s.machines.map(m=>row(m,s.choices)).join('');
  document.getElementById('nopc').style.display=s.machines.length?'none':'';
  if(document.activeElement.id!='root')document.getElementById('root').value=s.root;
 }
 document.getElementById('anew').checked=s.answer_new;
 document.getElementById('files').textContent=s.problem?s.problem:s.kernel?`AsmOS built ${s.kernel_time}; ${s.nfiles} files are copied to each PC's stick when it starts (programs, themes, AsmOS itself) and only when they changed. Models stay on the sticks.`:(s.problem||'No BOOTX64.EFI in this folder: choose the uefi folder of the AsmOS repository.');
 let lg=document.getElementById('log'), atEnd=lg.scrollTop+lg.clientHeight>=lg.scrollHeight-4;
 lg.textContent=s.log.join('\n'); if(atEnd)lg.scrollTop=lg.scrollHeight;
}
refresh(); setInterval(refresh,2000);
</script></body></html>
"""


def main():
    ap = argparse.ArgumentParser(description="Start AsmOS on the PCs of this network.")
    ap.add_argument("--root", help="folder with BOOTX64.EFI and programs/ (the repository's uefi folder)")
    ap.add_argument("--home", help="whose settings to use (when started as administrator)")
    ap.add_argument("--open", action="store_true", help="open the page in the browser")
    ap.add_argument("--wait-port", action="store_true", help="wait until the page's port is free")
    ap.add_argument("--http-port", type=int, default=HTTP_PORT)
    args = ap.parse_args()
    home = args.home or os.path.expanduser("~")
    state = State(home, args.root)
    state.log(f"AsmOS Netboot on {local_ip(state)}, files from {state.cfg['root']}")
    why = state.root_problem()
    if why:
        state.log(why)

    Page.state, Page.args = state, args
    httpd = None
    for _ in range(40 if args.wait_port else 1):
        try:
            httpd = ThreadingHTTPServer(("127.0.0.1", args.http_port), Page)
            break
        except OSError:
            time.sleep(0.25)
    if httpd is None:
        print(f"the page's port {args.http_port} is in use: is AsmOS Netboot already running?")
        sys.exit(1)

    for port, loop, bc in ((DHCP_PORT, dhcp_loop, True), (BINL_PORT, binl_loop, True),
                           (TFTP_PORT, tftp_loop, False), (REPORT_PORT, report_loop, False)):
        s = udp_socket(port, state, bc)
        if s:
            threading.Thread(target=loop_guard, args=(state, loop, s), daemon=True).start()
    if args.open and sys.platform == "darwin":
        subprocess.Popen(["open", f"http://127.0.0.1:{args.http_port}/"])
    try:
        httpd.serve_forever()
    except KeyboardInterrupt:
        pass


def loop_guard(state, loop, sock):
    while True:
        try:
            loop(state, sock)
        except Exception as e:                   # keep serving whatever one packet did
            state.log(f"error: {e!r}")
            time.sleep(0.2)


if __name__ == "__main__":
    main()
