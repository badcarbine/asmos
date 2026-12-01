# AsmOS

A tiny x86 operating system written entirely in NASM assembly, in two versions:

| Version | File | For | Size |
|---|---|---|---|
| **UEFI** (64-bit) | `uefi/asmos-uefi.asm` -> `BOOTX64.EFI` | modern PCs, including UEFI-only ones | 28 KB |
| **Legacy BIOS** (32-bit) | `asmos.asm` -> `asmos.img` | older PCs, or newer ones with CSM/Legacy boot | 6 KB |

## UEFI version (use this on UEFI-only PCs)

![uefi](screenshots/uefi-terminal.png)

A complete UEFI application, PE32+ header written by hand in the source, so
NASM is the only tool needed. Display driver on the UEFI Graphics Output
Protocol framebuffer (RGB/BGR pixel formats, mode selection, RAM back buffer);
keyboard, clock, memory map, reboot and shutdown through UEFI services.

### FAT32 file system

![fat32](screenshots/uefi-fat32.png)

AsmOS has its own read-only FAT32 driver. The firmware is only used to read
raw sectors (UEFI Block I/O); the driver itself parses the boot sector, follows
FAT cluster chains, walks directories and decodes long file names (VFAT) as
well as 8.3 names with Windows' lower-case flags. It works on partitioned
drives and on drives with no partition table, and the first FAT32 volume found
is mounted at startup - normally the USB stick AsmOS booted from.

| Command | |
|---|---|
| `ls [path]` / `dir` | list a folder |
| `cd path` | change folder (`..` goes up, `cd` alone goes to the root) |
| `pwd` | show the current folder |
| `cat file` / `type` | print a text file (first 64 KB) |
| `vol` | label, serial, size, cluster size, used and free space |
| `disks` | list FAT32 volumes (rescans, so plug-in drives show up) |
| `mount N` | switch to volume N |

Names are matched without regard to case. Characters outside ASCII are shown
as `?`. Writing files is not supported yet.

Build:

```bash
nasm -f bin uefi/asmos-uefi.asm -o BOOTX64.EFI
```

Put it on a USB stick (no Rufus or DD needed):

1. Format the stick as **FAT32**. (Windows won't offer FAT32 for sticks over
   32 GB; use Rufus with "Non bootable" and file system FAT32 instead.)
2. Create the folders `EFI\BOOT` on the stick.
3. Copy `BOOTX64.EFI` into it, so the path is `EFI\BOOT\BOOTX64.EFI`.
4. In the PC's firmware setup, **disable Secure Boot** (the file isn't signed).
5. Boot the PC and pick the USB stick in the boot menu.

`uefi/test-uefi.py` boots it in QEMU with OVMF firmware and takes screenshots,
and `uefi/mkfat32-test.py` builds FAT32 test disks (long names, nested
folders, a fragmented file, a second drive) checked with `fsck.fat`.
Both are for Linux/macOS:

```bash
python3 uefi/mkfat32-test.py BOOTX64.EFI boot.img data.img
```

```bash
python3 uefi/test-uefi.py - out --disk=boot.img --disk=data.img "ls
" "@shot"
```

## Legacy BIOS version

![terminal](screenshots/terminal.png)

## What it has

- **Boot sector** that loads the rest of the image with BIOS INT 13h (LBA).
- **Real-mode stage 2**: E820 memory map, copies the 8x16 font out of the video BIOS,
  picks a video mode, enables A20, loads a GDT and switches to 32-bit protected mode.
- **Display driver**
  - VESA VBE 2.0+ linear framebuffer: searches the BIOS mode list for
    1024x768 / 800x600 / 640x480 at 32, 24 or 16 bpp.
  - Falls back to VGA mode 13h (320x200, 256 colours, RGB332 palette loaded into the DAC).
  - Per-depth convert/store routines, so the rectangle, font and console code
    above them works at every colour depth.
- **PS/2 keyboard driver** (polled, scancode set 1, Shift and Caps Lock).
- **CMOS real-time clock driver.**
- **Graphical shell**: a desktop with a gradient, a top bar and a terminal window.
  Commands: `help info mandel demo time echo clear about reboot halt`.

## Build and run

```bash
nasm -f bin asmos.asm -o asmos.img
```

```bash
qemu-system-i386 -drive file=asmos.img,format=raw
```

### On Windows

Install NASM (`winget install NASM.NASM` or the installer from nasm.us). If
`nasm` is "not recognized", the installer didn't add it to PATH. Either call it
by its full path:

```bash
& "C:\Program Files\NASM\nasm.exe" -f bin asmos.asm -o asmos.img
```

or add it to PATH for good (PowerShell, then open a new window):

```bash
[Environment]::SetEnvironmentVariable("Path", $env:Path + ";C:\Program Files\NASM", "User")
```

To test the VGA fallback driver, build with `-DFORCE_VGA`.

`test.py` boots an image headless, types commands and saves screenshots, for example:

```bash
python3 test.py asmos.img std out "info
" "@shot" "mandel
" "@wait3"
```

## Real hardware

On Windows, use Rufus: select `asmos.img`, and pick **DD image** mode if asked.
On Linux, write it to a USB stick (this erases the stick; check the device name first):

```bash
sudo dd if=asmos.img of=/dev/sdX bs=512 conv=fsync
```

It needs a PC that boots in **legacy BIOS / CSM** mode (not UEFI-only), with
BIOS support for LBA disk reads, a VBE 2.0 video BIOS for high resolution, and a
PS/2 keyboard or USB keyboard with "legacy USB" emulation turned on.
