#!/usr/bin/env python3
"""Build FAT32 test disks for AsmOS (needs mkfs.fat and mtools).

usage: mkfat32-test.py BOOTX64.EFI BOOT_DISK.img DATA_DISK.img [PROGRAMS_DIR]

BOOT_DISK: MBR + one FAT32 partition (512-byte clusters, so folders span many
           clusters) holding EFI/BOOT/BOOTX64.EFI and test files: long names,
           a plain 8.3 name, nested folders, a deleted entry and a file whose
           clusters are scattered (fragmented).
DATA_DISK: FAT32 with 4 KB clusters and no partition table ("superfloppy").
Both are checked with fsck.fat. With PROGRAMS_DIR, its *.bin files (assembled
AsmOS programs) are copied to /programs on the boot disk.
"""
import os, struct, subprocess, sys, tempfile

def run(*a):
    subprocess.run(a, check=True, stdout=subprocess.DEVNULL)

def put(img, name, data):
    with tempfile.NamedTemporaryFile(delete=False) as t:
        t.write(data)
    run("mcopy", "-i", img, "-o", t.name, "::" + name)
    os.remove(t.name)

def fragment(img, path):
    """Move every other cluster of a file to the end of the disk (all FAT copies
    updated), so its cluster chain jumps back and forth."""
    out = subprocess.run(["mshowfat", "-i", img, "::" + path], capture_output=True,
                         text=True, check=True).stdout
    chain = []
    for run_ in out.split("<")[1].split(">")[0].split():
        a, _, b = run_.partition("-")
        chain += range(int(a), int(b or a) + 1)
    with open(img, "r+b") as f:
        bs = f.read(512)
        bps, spc, res, nf = struct.unpack_from("<HBHB", bs, 11)
        fatsz, = struct.unpack_from("<I", bs, 36)
        total, = struct.unpack_from("<I", bs, 32)
        data = (res + nf * fatsz) * bps
        cs = spc * bps
        nclus = (total - res - nf * fatsz) // spc
        def fat_rw(c, v=None):
            for k in range(nf):
                f.seek((res + k * fatsz) * bps + c * 4)
                if v is None:
                    return struct.unpack("<I", f.read(4))[0] & 0x0FFFFFFF
                f.write(struct.pack("<I", v))
        free = (c for c in range(nclus - 16, 1, -1) if fat_rw(c) == 0)
        new = list(chain)
        for i in range(1, len(chain), 2):
            dst = next(free)
            f.seek(data + (chain[i] - 2) * cs); blk = f.read(cs)
            f.seek(data + (dst - 2) * cs); f.write(blk)
            fat_rw(chain[i], 0)
            new[i] = dst
        for a, b in zip(new, new[1:]):
            fat_rw(a, b)
        fat_rw(new[-1], 0x0FFFFFFF)
    print(f"{path}: {len(new)} clusters, chain now jumps {len(new) - 1} times")

def fsck(img):
    r = subprocess.run(["fsck.fat", "-n", img], capture_output=True, text=True)
    print(r.stdout.strip().splitlines()[-1])
    if r.returncode:
        sys.exit(r.stdout + r.stderr)

def boot_disk(efi, out, programs=None):
    part = out + ".part"
    open(part, "wb").truncate(48 << 20)
    run("mkfs.fat", "-F", "32", "-s", "1", "-n", "ASMOS BOOT", part)
    run("mmd", "-i", part, "::/EFI", "::/EFI/BOOT", "::/Documents", "::/Documents/Projects")
    run("mcopy", "-i", part, efi, "::/EFI/BOOT/BOOTX64.EFI")
    put(part, "/readme.txt", b"Hello from a FAT32 volume!\r\n"
        b"AsmOS read this file with its own FAT32 driver,\r\n"
        b"written entirely in x86-64 assembly.\r\n")
    put(part, "/NOTES.TXT", b"An old-style 8.3 name with no long-name entry.\r\n")
    put(part, "/Documents/A file with a rather long name.txt",
        b"Long names are stored in extra 13-character directory entries.\r\n")
    put(part, "/Documents/Projects/notes.txt", b"Nested folders work too.\r\n")
    put(part, "/Documents/b.tmp", b"b" * 3000)       # leaves a deleted entry
    lines = "".join(f"Line {i:04d}: this file is fragmented across the disk.\r\n"
                    for i in range(1, 301))
    put(part, "/Documents/fragmented.txt", lines.encode())
    run("mdel", "-i", part, "::/Documents/b.tmp")
    fragment(part, "/Documents/fragmented.txt")
    if programs:
        run("mmd", "-i", part, "::/programs")
        for f in sorted(os.listdir(programs)):
            if f.endswith(".bin"):
                run("mcopy", "-i", part, os.path.join(programs, f), "::/programs/" + f)
    for i in range(40):                                  # make the root folder long
        put(part, f"/file number {i:02d}.txt", f"file {i}\r\n".encode())
    fsck(part)
    start = 2048
    sectors = os.path.getsize(part) // 512
    with open(out, "wb") as f, open(part, "rb") as p:
        mbr = bytearray(512)
        struct.pack_into("<B3sB3sII", mbr, 446, 0, b"\0\0\0", 0x0C, b"\0\0\0", start, sectors)
        mbr[510:] = b"\x55\xAA"
        f.write(mbr)
        f.seek(start * 512)
        f.write(p.read())
    os.remove(part)

def data_disk(out):
    open(out, "wb").truncate(300 << 20)
    run("mkfs.fat", "-F", "32", "-s", "8", "-n", "SECOND", out)
    run("mmd", "-i", out, "::/Photos")
    put(out, "/second drive.txt", b"This file is on the second drive.\r\n")
    fsck(out)

if __name__ == "__main__":
    boot_disk(sys.argv[1], sys.argv[2], sys.argv[4] if len(sys.argv) > 4 else None)
    data_disk(sys.argv[3])
    print("ok")
