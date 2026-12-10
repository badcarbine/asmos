# AsmOS

A tiny x86 operating system written entirely in NASM assembly, in two versions:

| Version | File | For | Size |
|---|---|---|---|
| **UEFI** (64-bit) | `uefi/asmos-uefi.asm` -> `BOOTX64.EFI` | modern PCs, including UEFI-only ones | 56 KB |
| **Legacy BIOS** (32-bit) | `asmos.asm` -> `asmos.img` | older PCs, or newer ones with CSM/Legacy boot | 6 KB |

## UEFI version (use this on UEFI-only PCs)

![uefi](screenshots/uefi-terminal.png)

A complete UEFI application, PE32+ header written by hand in the source, so
NASM is the only tool needed. Display driver on the UEFI Graphics Output
Protocol framebuffer (RGB/BGR pixel formats, mode selection, RAM back buffer);
keyboard, clock, memory map, reboot and shutdown through UEFI services.

### The terminal screen

AsmOS boots to the terminal. Across the top runs the menu bar every AsmOS
screen shares (Syzygy's menu bar: **AsmOS** in bold, the screen's own titles,
status or clock on the right). Under it, on the right, a row of Syzygy push
buttons:

| Button | Key (at an empty prompt) | |
|---|---|---|
| F2:FILE MANAGER | F2 | opens the desktop's file manager (`gui`) |
| F3:SYSMON | F3 | live system monitor (`sysmon`, below) |
| F4:HARDWARE | F4 | the system monitor's hardware page (`sysmon hw`) |
| READY / RUNNING | - | whether a program is running |

The keys type the command for you, so you see what ran.

### Desktop (`gui`)

Type `gui` (or `desktop`) for a graphical desktop with three panels:

- **File Manager**: browse the mounted FAT32 volume. Folders first, then
  files, with sizes; `.bin` programs are shown in green. Enter opens a folder,
  runs a program or shows a text file in a scrollable viewer; Backspace goes
  up a folder.
- **Clock**: a brass pressure-gauge clock with hour, minute and second hands,
  plus the time and date (with the weekday) from the real-time clock. The time
  is also shown in the top bar.
- **Programs**: every AsmOS program found in `/EFI/BOOT/programs`,
  `/programs`, `/EFI/BOOT` and the root (only files that start with
  `ASMOSPRG`), with a short description. Programs run from their own folder,
  so `hwinfo` finds `pci.ids` there.

| Key | |
|---|---|
| Tab | switch between File Manager and Programs |
| arrows, PgUp, PgDn, Home, End | move the selection (scroll in the viewer) |
| Enter | open a folder, view a file, run a program |
| A | run the selected program with arguments |
| Backspace | parent folder (closes the viewer) |
| D | rescan disks |
| F5 | refresh |
| Esc | back to the terminal |

A program's output appears in the terminal window; press a key afterwards to
return to the desktop. The volume is found again by its serial number after
each program, so the desktop still works after `cam.bin` hands the USB
controller back. If the firmware offers a mouse (UEFI Simple Pointer, usually
USB mice; laptop touchpads often aren't supported by firmware), a click
selects and a second click opens or runs.

### The look: Syzygy

AsmOS has exactly one theme: **Syzygy**, a **Kaleidoscope scheme** (the Mac
OS 7-9 theme format behind sites such as
[masswerk's schemes](https://www.masswerk.at/schemes.php) and the
[Mac Themes Garden](https://macthemes.garden/)). The scheme file
(`uefi/syzygy.sit`) is built into `BOOTX64.EFI`, so nothing needs to be on the
stick. AsmOS unpacks it at boot, and from the first screen everything wears it:
the terminal window, the desktop, the bars, and the windows of programs that
draw with the `UI_*` calls. Buttons, progress bars and the menu bar are
Syzygy's own pieces, stretched to size, and the menu bar is the same on the
terminal, the desktop, qwen and sysmon. The look can't be changed: there is no `theme`
command any more, and scheme files on the stick are ignored. AsmOS's old
built-in look is only drawn if Syzygy can't be unpacked at all, for example
with too little memory.

![The AsmOS desktop in Syzygy](screenshots/uefi-syzygy-desktop.png)

AsmOS unpacks the scheme itself:

- **StuffIt** 1.5-4 (`SIT!`) and StuffIt 5 archives, with their compression
  methods 13 (LZ77 + Huffman) and 15 ("Arsenic": arithmetic coding,
  Burrows-Wheeler, move-to-front);
- **BinHex 4.0** (`.hqx`), **MacBinary** (`.bin`), **AppleSingle/AppleDouble**
  (including the `._NAME` files macOS leaves on FAT drives) and bare resource
  forks (`.rsrc`), nested in any order (for example a `.sit.hqx`).

From the scheme it takes the window frames, the menu bar, the status bar
(placard), the desktop pattern and the colours, and draws the screen with
them. The terminal's text sits on the scheme's panel colour. Kaleidoscope 2 schemes (window pictures plus a `wnd#` layout) are drawn
piece by piece, with the title-bar and side pieces tiled to each window's size.
Older 1.x schemes (close box and title-bar "racing stripes") get a frame built
around those pieces. The few schemes that draw windows with their own 68k code
get a frame in their colours.

Frames differ a lot in size from scheme to scheme (thin outlines, thick
textured borders, tall title tabs), so the desktop measures the borders of the
look in use (the window picture around its content area, less any edges
that are see-through) and lays the windows out by their outer edges: there are
always exactly 10 pixels between windows and they never overlap.

The unpacker was tested, when AsmOS still loaded any scheme, against every
scheme archive from masswerk and the Mac Themes Garden (about 4,100 archives
and 4,600 schemes): the unpacked resource forks matched The Unarchiver byte
for byte.

The StuffIt tables (fixed Huffman code lengths of method 13 and the Arsenic
randomisation table) are generated by `uefi/tools/gen-sit-tables.py` from
[XADMaster](https://github.com/MacPaw/XADMaster) (The Unarchiver's library,
LGPL-2.1), and the assembly decoders follow its implementation of the formats.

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

### Live assembler (`asm`)

![asm](screenshots/uefi-asm.png)

Type x86-64 instructions and they run immediately. AsmOS contains its own
assembler: each line (several instructions separated by `;`) is encoded to
machine code, shown, and executed with the prompt's own registers and private
stack; the registers that changed and the flags are printed afterwards.

- Instructions: `mov add sub adc sbb and or xor cmp test xchg lea inc dec neg
  not mul imul div idiv shl sal shr sar rol ror rcl rcr push pop bswap bsf bsr
  cqo cdq cpuid rdtsc clc stc cmc nop`
- Operands: `rax`..`r15`, `eax`..`r15d`, numbers (`42`, `-7`, `0xff`, `'A'`)
  and memory such as `[rsp+8]` or `[rbx+rcx*8+16]` (add `qword`/`dword` where
  the size is not clear).
- `? instruction` shows the machine code without running it.
- `regs`, `stack`, `reset`, `help`, `exit`.
- Jumps, calls and labels need a whole program (see `run`); `rsp` can only be
  changed with `push`/`pop`.

The encoder's output matches NASM byte for byte on the 82 instructions in
`uefi/test-asm.py`, which also checks execution results.

### Running programs (`run`)

![run](screenshots/uefi-run.png)

Write a program on your PC, assemble it with NASM, copy the `.bin` to the USB
stick and run it:

```bash
nasm -f bin hello.asm -o hello.bin
```

```
asmos:/> run hello.bin Ada
```

Programs start with `%include "asmos.inc"` (in `uefi/programs/`), which marks
the file as an AsmOS program and defines the system calls. On entry `R15`
points to the API table and `RSI` to the arguments; return with `ret` (`RAX` is
the exit code). Call the system with `api NAME`; every call preserves all
registers except `RAX`:

| Call | Arguments |
|---|---|
| `PUTC`, `PUTS` | `RDI` = character / string address |
| `PRINT_DEC`, `PRINT_HEX` | `RDI` = number |
| `GETKEY` / `KEY` | returns a key in `RAX` (`KEY` returns 0 instead of waiting) |
| `COLOR` | `RDI` = text colour `0xRRGGBB` |
| `PIXEL` | `RDI` = x, `RSI` = y, `RDX` = colour |
| `RECT` | `RDI` = x, `RSI` = y, `RDX` = width, `RCX` = height, `R8` = colour |
| `CLEAR_SCREEN`, `CLEAR_TEXT` | - |
| `SCREEN_SIZE` | returns width in `RAX`, height in `RDX` |
| `SLEEP` | `RDI` = milliseconds |
| `EXIT` | `RDI` = exit code |
| `SYSTEM_TABLE` | returns the UEFI system table (for ACPI, SMBIOS, ...) in `RAX` |
| `TEXT_SIZE` | returns terminal columns in `RAX`, rows in `RDX` |
| `LOAD_FILE` | `RDI` = path; returns the whole file in memory in `RAX` (zero-terminated, freed when the program ends) and its size in `RDX`, or `RAX` = 0 |
| `ALLOC_DMA` | `RDI` = bytes; returns page-aligned memory below 4 GB for device DMA in `RAX` (never freed, so a device still writing to it is harmless) |
| `UI_DESKTOP` | draws the desktop background (Syzygy's desktop pattern) |
| `UI_FRAME` | `RDI` = frame struct: x, y, w, h (dwords), title (qword), focus flag (dword); draws a themed window and writes its content area (x, y, w, h) back at +28 |
| `UI_BAR` | `RDI` = y, `RSI` = height, `RDX` = 0 top / 1 bottom; draws a menu or status bar, returns its text colour |
| `UI_TEXT`, `UI_BIG` | `RDI` = x, `RSI` = y, `RDX` = string, `RCX` = max chars (`UI_BIG`: scale), `R8` = colour, `R9` = background or -1 |
| `UI_FLUSH` | copies the back buffer to the screen (all `UI_*` drawing goes to the back buffer) |
| `UI_COLORS` | `RDI` = 64-byte buffer; fills in Syzygy's colours (text, highlight, dim, ...) |
| `KEY_FULL` | like `KEY`, but returns scan code << 16 | character, so F1-F12, arrows and PgUp/PgDn can be told apart |
| `UI_MENUBAR` | `RDI` = titles after "AsmOS" (strings back to back, an empty one ends them; 0 = none), `RSI` = text on the right; draws the shared menu bar, returns its height in `RAX`, text colour in `RDX`, the x after the titles in `RCX` |
| `UI_BUTTON` | `RDI` = x, `RSI` = y, `RDX` = label, `RCX` = width (0 = fit the label), `R8` = 0 normal / 1 pressed / 2 dimmed, `R9` = height (0 = 20); Syzygy's push button, returns its width |
| `UI_PROGRESS` | `RDI` = x, `RSI` = y, `RDX` = width, `RCX` = filled part 0-1000, `R8` = height (0 = 14); Syzygy's progress bar (also usable from a text program: it is shown at once) |
| `UI_DESKTOP_RECT` | `RDI` = x, `RSI` = y, `RDX` = w, `RCX` = h; the desktop pattern over that rectangle only |
| `TEXT_CURSOR` | returns the text cursor's pixel x in `RAX`, y in `RDX` and the pixels left on the line in `RCX` (to draw a bar inside a line of text) |
| `THEME_LIST` | kept for old programs: always returns `RAX` = 0, `RDX` = 0 (no schemes to choose) |
| `THEME_APPLY` | kept for old programs: always fails, `RAX` = error text (the look is fixed) |

Examples in `uefi/programs/`: `hello` (text and arguments), `primes`
(arithmetic), `bounce` (animation; any key stops it), `crash` (divides by
zero on purpose), `hwinfo` and `sysmon` (below).

### System monitor (`sysmon`)

![sysmon: the SysMon page](screenshots/uefi-sysmon.png)

`sysmon.bin` is what F3 and F4 open from the terminal. It has to be on the
stick in `/programs` or `/EFI/BOOT/programs`. `run /programs/sysmon.bin`
opens the SysMon page, `run /programs/sysmon.bin hw` the Hardware page; F3
and F4 switch between them and Esc (or `q`) goes back to the terminal. The
page refreshes every second.

**SysMon page:**

- **Processor:** how busy core 0 is (the share of time it isn't resting,
  from the APERF/MPERF counters; sysmon itself halts between refreshes, so
  this shows what really runs), the actual clock, the temperature (Intel's
  digital sensor, or the embedded controller) and package power (Intel).
  Programs run on core 0; the other cores sit idle unless a program starts
  them, as qwen.bin does for its engine.
- **Fans:** CPU and GPU fan speed in RPM and who controls them, read (never
  written) from the embedded controller of the Acer Nitro
  AN515-46/-54/-56/-57/-58 and AN517-55. On other computers it says which
  model it found and that its fan registers aren't known.
- **Memory:** in use, total and free, from the firmware's memory map.
- **Network:** each adapter the firmware has a driver for (UEFI Simple
  Network): its address, whether it is running, link state and the bytes in
  and out per second when the driver keeps counters. Most laptop firmware
  loads no network driver unless network boot is on, and then it says so.
  wifi.bin's own Wi-Fi driver is separate.
- **Battery:** what the firmware lists (SMBIOS): maker, name, chemistry,
  design capacity and voltage. Charge level, power draw and whether it is
  plugged in come from ACPI methods, which AsmOS can't run yet, so they
  aren't shown.
- **USB:** every device function the firmware sees (keyboard, mouse,
  storage, hub, camera, ...), with its vendor:product ID and name. Devices
  plugged in while sysmon is open are marked *(new)* for 10 seconds, a removed
  one is named, and the plugged in / removed counts add up.

**Hardware page:** model, BIOS and UEFI firmware versions, processor name,
logical processors, clock and features (AVX, AVX2, FMA, AVX-512, VT-x, AES),
memory, screen resolution, temperatures and fans.

![sysmon: the Hardware page](screenshots/uefi-sysmon-hw.png)

### Hardware information (`hwinfo`)

![hwinfo](screenshots/uefi-hwinfo.png)

One program for everything about the PC's hardware (it replaces the separate
`hwpoll` survey). Whatever it shows is also saved to `\HWINFO.TXT` at the root
of the USB stick AsmOS booted from, through the firmware's FAT driver; the
report is saved again after every section, so a hang still leaves one.

```
run /programs/hwinfo.bin            everything (a minute or two, with speed tests)
run /programs/hwinfo.bin nobench    everything but the speed tests
run /programs/hwinfo.bin cpu        one readable section: cpu, smbios, pci or acpi
run /programs/hwinfo.bin drives     disks, partitions and file systems only
run /programs/hwinfo.bin survey     the detailed survey only
```

Output pauses after each screenful (`q` stops pausing; the report is still
completed and saved).

**Readable sections** (on screen and in the report):

- **CPU**: model name, vendor, family/model/stepping, logical processors and
  common features, from the `cpuid` instruction.
- **System (SMBIOS)**: computer maker, model, family and serial number,
  motherboard, case type, BIOS vendor/version/date, processor sockets (model,
  cores, threads, speed), and every memory slot - size, DDR type, form
  factor, speed, maker and part number - with the total installed and the
  board's maximum.
- **PCI devices**: every function on every bus, read through the standard
  configuration ports `0xCF8`/`0xCFC`: bus address, class, vendor, device and
  subsystem names, revision, memory ranges, I/O ports, IRQ, and the buses
  behind bridges.
- **ACPI**: the RSDP and every table (including the DSDT and FACS pointed to
  by the FADT), plus decoded details: power-management and reset ports
  (FADT), processors, I/O APICs and IRQ routing (MADT), PCI Express
  configuration space (MCFG) and the HPET timer.

Names come from `pci.ids`, the [PCI ID database](https://pci-ids.ucw.cz/)
(GPL-2.0+ or BSD-3-Clause; a copy dated 2026-11-30 is in `uefi/programs/`).
Put it in the folder you run `hwinfo` from, in the root of the stick or in
`/programs`; without it, numeric IDs are shown.

**Drives and file systems** (on screen and in the report): every disk the
firmware can see (USB sticks and drives, SATA, NVMe, SD), with its device
path, model (SATA and USB drives), size, block size and whether it is
removable or read-only; its partition table (GPT, or MBR with logical
partitions); and for each partition its start, size and type, the **file
system found in its data** (not just what the partition type claims) with
its label, and what can read it:

| Found | Access |
|---|---|
| FAT32 | AsmOS reads it (`disks`, `mount`); the firmware reads and writes it |
| FAT12, FAT16 | the firmware reads and writes it |
| exFAT, NTFS, ReFS, ext2/3/4, XFS, Btrfs, APFS, HFS+, ISO 9660 | needs a driver |
| BitLocker, LUKS | encrypted: needs the key |
| Linux swap, LVM, blank, unknown | shown as such |

A disk with no partition table (a "superfloppy" stick, an ISO image) is
recognised too. After the disks it lists the volumes the firmware's FAT
driver has opened, with label, size and free space, and marks the one the
report was written to. Disks are only read (UEFI Block I/O), never written.

**Survey for running a language model** (in the report; a summary on screen),
which a program that runs a large language model on the machine needs to know:

- firmware, every SMBIOS structure (every memory module with type and speed);
- CPU: every `cpuid` leaf, features (AVX2, FMA, AVX-512, VNNI, AMX), caches,
  topology, frequencies, control registers, Intel power and turbo MSRs;
- the UEFI memory map, and how much memory a program can really allocate;
- ACPI tables, PCI devices with their capabilities (power state, PCIe link,
  MSI). An NVIDIA GPU gets more detail: chip ID and BAR sizes;
- screen modes, disk read speed (64 MB from each disk);
- memory bandwidth and AVX2/FMA/int8 throughput, on one core and on all cores
  at once (through the firmware's MP Services);
- a table of how Qwen3-Coder-30B-A3B fits: GGUF quantisations, KV cache for
  8K and 32K context, and an estimate of the best possible tokens per second.

It only reads hardware, with three exceptions: it turns AVX on (CR4.OSXSAVE
and XCR0) when the CPU has it, it sizes the NVIDIA GPU's BARs (with decoding
switched off, and not if the GPU drives the firmware's screen), and it writes
the report file. It does not decode the DSDT's AML bytecode, and it cannot see
devices behind USB or storage controllers beyond what the firmware reports.

### A local coding assistant: Qwen3-Coder on the CPU (`qwen`)

`run /programs/qwen.bin` chats with **Qwen3-Coder-30B-A3B-Instruct**
(Q4_K_M, an 18.6 GB GGUF file) with no operating system underneath: the
inference engine, `uefi/programs/llm.inc`, is about 4000 lines of x86-64
assembly using AVX2, FMA and F16C. It is a mixture-of-experts model: each
token uses 8 of 128 experts per layer, about 3.3 billion of its 30.5 billion
weights, so it runs at roughly 10-17 tokens/s on a laptop such as the Acer
Nitro 5 AN515-54 (i5/i7 9th gen, 32 GB, dual-channel DDR4). Memory bandwidth
sets the speed; the GTX 1050 can't help (no NVIDIA driver, and only 3 GB).

How it works:

- the model is read from the USB stick through the firmware's FAT driver
  into one block of memory (it needs about 22 GB free: 18.6 GB of weights,
  3 GB of KV cache for a 32K context, scratch space);
- every core runs the engine: the boot processor in the program, the others
  started with the firmware's MP Services protocol; idle cores wait with
  MONITOR/MWAIT;
- matrix rows are dotted with the activations quantised to 8 bits (llama.cpp's
  Q4_K / Q6_K / Q8_K layouts, VPMADDUBSW); the KV cache is fp16;
- the tokenizer (byte-level BPE with Qwen2's pre-tokenizer, 151,936 tokens)
  is built from the GGUF file itself;
- sampling uses Qwen's recommended settings: temperature 0.7, top-p 0.8,
  top-k 20, repetition penalty 1.05.

Getting the model onto the stick: FAT32 can't store a file of 4 GB or more,
so `uefi/tools/split-model.sh` (macOS or Linux) copies it in 4000 MB parts to
`\models\qwen3coder.gguf.000`, `.001`, ... on the stick:

```bash
sh uefi/tools/split-model.sh Qwen3-Coder-30B-A3B-Instruct-Q4_K_M.gguf /Volumes/STICK
```

The file is at
huggingface.co/unsloth/Qwen3-Coder-30B-A3B-Instruct-GGUF. A copy pulled with
Ollama (`ollama pull qwen3-coder:30b`) is the largest file in
`~/.ollama/models/blobs`; copy it rather than moving it, or Ollama will lose it.
The stick needs about 20 GB free, and `programs/qwen.bin` on it too.

**Choosing a model:** started without a model path, qwen.bin looks in the
`\models` folder of every drive for `NAME.gguf` files and split models
(`NAME.gguf.000`, `.001`, ..., listed once with their total size). With one
model it loads it straight away. With several it shows a numbered list:
type a number and press Enter, or just Enter for the one marked `(Enter)`
(`qwen3coder.gguf` if it is there, else the first); Esc quits. A path on the
command line (`run /programs/qwen.bin /models/small.gguf`) skips the list.
Only models of the Qwen3 family load; others are listed but refused.

#### The dashboard

![qwen dashboard: HUD](screenshots/uefi-qwen-hud.png)

![qwen dashboard: code blocks and tool calls](screenshots/uefi-qwen-code.png)

The chat opens in a dashboard modelled on the one of
[llm.asm](https://github.com/alesha-pro/llm.asm), drawn in
Syzygy, like the rest of AsmOS: windows, bars and colours all come from it.

**Starting by itself:** AsmOS boots to the terminal; type
`run /programs/qwen.bin` to start the chat. To have it start at boot, put that
command (for example `run /programs/qwen.bin classic`) on the first line of a
file `\autorun.txt` at the root of the stick: AsmOS runs it after a 3-second
pause in which any key keeps you in the terminal. At boot AsmOS mounts the
drive it was started from (not the first FAT32 drive it finds, which on a
laptop is often the internal disk's EFI partition). While the model loads, a
Syzygy progress bar on the "Loading" line shows how much is left.

- **Top bar:** AsmOS's shared menu bar (Qwen, then CPU temperature, clock
  and power, cores, RAM in use and the time on the right), then speed and
  context used, and Syzygy push buttons for the four panels (the open one is
  drawn pressed), which side has the focus, and the engine's state (warming
  up, ready, reading the prompt, answering). The meters are Syzygy progress
  bars.
- **Chat** (left): word-wrapped transcript, code blocks in colour, a stats
  line after each answer (`[tokens | tok/s | ctx=used/size]`), and the input
  line.
- **F1 HUD:** CPU model and features, temperature, clock and package power
  (Intel CPUs, read from the MSRs), a compute-use graph, memory meter (weights,
  KV cache, free), the speed in big digits with its peak and a graph, a context
  meter, turns and runtime.
- **F2 CODE:** every code block from the answers. Enter saves the selected one
  to `\code\blockNN.c` (the extension follows the block's language).
- **F3 SYSMON:** processors (from MP Services), memory, firmware, sensors.
- **F4 HARDWARE:** the computer's name (SMBIOS), temperatures and **fan
  control**. Modes: *temperature curve* (the default: 25 % at 45 C rising to
  100 % at 84 C, faster at once, slower by 3 % a second), *full speed*,
  *fixed speed* (Left/Right in 5 % steps, 20-100 %; it gives way to 100 % at
  90 C) and *firmware* (the laptop decides, as before). Tab to the panel,
  Up/Down and Enter pick a mode; it is kept in `\qwen.cfg` and the fans go
  back to the firmware when qwen exits. This drives the embedded controller
  of the Acer Nitro AN515-46/-54/-56/-57/-58 and AN517-55 (register map from
  [Acer-Nitro-Perfect-Fan](https://github.com/Kaspral1/Acer-Nitro-Perfect-Fan),
  tested there on the AN515-54); on any other computer it only shows the
  temperatures and writes nothing.
- **Tool calls:** the model can call `system_status` itself (Qwen3-Coder's
  own tool-call format), so "how hot is the CPU?" works. `/tools off` turns
  it off.

Keys: type and press Enter to send; Esc stops an answer; Tab moves the focus between the chat and the
panel; F1-F4 pick the panel; PgUp/PgDn and the arrows scroll the side that has
the focus. The system prompt (it describes the tool) is
processed in the background while the dashboard is already up; once done,
its KV cache is saved to `\qwen.kv` (about 45 MB) and loaded in a moment on
later runs and after `/reset`, so only the first run waits for it. Delete the
file to make it start over. Prompt tokens skip the output layer, except the
last one.

Commands: `/reset` forgets the conversation, `/clear` clears the screen,
`/tools on|off`, `/fan curve|max|auto|20-100` sets the fans, `/save` writes the transcript to
`\chat.txt`, `/help`, `/exit`.

Not carried over from llm.asm: the GPU figures (there is no NVIDIA driver),
the HTTP server (AsmOS has no TCP/IP stack), `/effort` (Qwen3-Coder has no
thinking mode) and running the model's code as apps; its code is collected in
F2 and saved to the stick instead.

`run /programs/qwen.bin classic` gives the plain terminal chat instead, where
any key stops an answer. Other options: `run /programs/qwen.bin [model path]
[ctx=N] [threads=N] [greedy] [classic]`. A path to a single file (under 4 GB) works too, for
smaller models. The engine also runs Qwen3 and Qwen2.5-Coder dense models;
weights must be Q4_K, Q6_K or F32. UTF-8 that the console can't draw
becomes `?`; code blocks are shown in green.

`uefi/tools/llmtest/` runs the same engine on Linux (`build.sh`, then
`llmtest MODEL.gguf chat "question"`). It was checked against
`ref_forward.py`, a NumPy implementation of the model: the tokenizer matches
Hugging Face's on every test string, and the final logits agree to a
correlation of 0.9992 with the same top-10 tokens.

If a program - or a typed instruction - faults (divide by zero, bad memory
access, invalid instruction...), AsmOS catches the CPU exception with its own
interrupt handlers and reports it, with the offset in the file for programs,
instead of hanging the machine. Programs run with full privileges, so a
program that deliberately overwrites memory can still crash the PC.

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
`uefi/mkfat32-test.py` builds FAT32 test disks (long names, nested folders, a
fragmented file, a second drive, optionally the example programs) checked with
`fsck.fat`, and `uefi/test-asm.py` tests the live assembler against NASM (it
needs a build made with `-DSERIAL_TEST`).
Both are for Linux/macOS:

```bash
python3 uefi/mkfat32-test.py BOOTX64.EFI boot.img data.img
```

```bash
python3 uefi/test-uefi.py - out --disk=boot.img --disk=data.img "ls
" "@shot"
```

### Wireless: AR9462 network scanner

`uefi/programs/wifi.asm` is a driver for the Qualcomm Atheros AR9462
(PCI ID `168C:0034`) and a Wi-Fi scanner that lists nearby networks.

```
run wifi.bin          live scan with probe requests, press q to stop
run wifi.bin passive  live scan, receive only (transmits nothing)
run wifi.bin test     receive/transmit test with diagnostics (channels 1, 6, 11)
run wifi.bin join NAME  join an open (no password) network, get an IP, ping
```

- **Stage 1 (works on a real AR9462 rev 2.0):** find the card, enable its
  registers, read the chip revision, wake the chip with the ath9k power-on
  sequence, and rebuild its calibration data from OTP or EEPROM.
- **Stage 2 (works on real hardware):** the ath9k chip reset for a channel
  (AR9462 2.0 register tables, board values from the calibration data,
  channel synthesizer, AGC and peak-detector calibration, noise floor), then
  receive DMA (EDMA FIFOs), frame counting and beacon decoding. Kept as
  `run wifi.bin test`.
- **Stage 3 (works on real hardware, both bands):** the scanner. It sweeps 2.4 GHz
  channels 1-13 and the 5 GHz channels 36-64, 100-140 and 149-165 (only the
  bands the card's calibration data enables), about a quarter of a second
  per channel, over and over. A live table shows each network's SSID,
  channel, signal (strongest first), security (Open, WEP, WPA, WPA2, WPA3,
  WPA2/3, from the RSN and WPA elements) and BSSID. Press `q` to stop and
  page through the full list. 5 GHz uses the 5 GHz register tables, the fast
  clock, the 5 GHz synthesizer setting and the 5 GHz calibration values
  (with attenuation interpolated between 5180, 5500 and 5785 MHz, as ath9k
  does).
- **Stage 4 (works on real hardware):** transmitting. Each channel
  visit sends two broadcast probe requests (1 Mbps CCK on 2.4 GHz, 6 Mbps
  OFDM on 5 GHz) through queue 1 with an AR9003 transmit descriptor and the
  EDMA transmit status ring. Transmit power follows ath9k: target powers
  interpolated from the calibration data, open-loop power control with the
  per-chain correction, temperature slope and calibration temperature, and
  capped at 15 dBm. Probes are only sent on 2.4 GHz channels 1-11 and 5 GHz
  channels 36-48, which every region allows without radar detection; other
  channels are listen-only. Networks that answer with a probe response
  addressed to our MAC address are marked `*`: proof that frames really
  went out over the air.
- **Stage 5 (works on real hardware):** joining an open network.
  `join NAME` sweeps every channel for the network (the name is case
  sensitive; the strongest access point wins), tunes to its channel, sends
  an open-system authentication request and then an association request
  (acknowledged unicast frames, up to 8 hardware retries, 4 attempts each),
  and reports each step: whether the access point acknowledged the frame
  and what it answered (status codes are explained). Once associated it
  shows a status screen (time connected, beacons and data frames from the
  access point) and sends a null-data keep-alive every 10 seconds. `q` sends
  a deauthentication and leaves; if the access point disconnects us, the
  reason code is shown. Networks with a password are refused for now
  (WPA2 is a later stage).
- **Stage 6 (new, awaiting a hardware test):** IPv4. Once associated it
  sends 802.11 data frames (LLC/SNAP) and runs DHCP (discover, offer,
  request, acknowledgement) to get an address, netmask, gateway, DNS
  server and lease time; resolves the gateway with ARP and pings it once a
  second, showing replies, round-trip time (timed with the CPU's time stamp
  counter) and TTL. `p` pings another address (via the gateway when it is
  off the local network). It answers ARP requests and pings for its own
  address, so other devices can ping it. The selftest compares every packet
  it builds with packets built independently by `tools/gen-net-selftest.py`.
- The card's interrupt line is switched off at start (the driver polls),
  and on every exit DMA, interrupts and bus mastering are stopped.
- Long output pauses after each screen: `-- more: press a key (q to quit) --`.

The register tables, calibration templates and register constants are
generated from the Linux sources by `uefi/tools/gen-ar9462-tables.py` and
`uefi/tools/gen-ar9462-consts.py`. `nasm -DSELFTEST` builds a version that
checks the template, synthesizer (both bands), delta-slope, attenuation
interpolation, beacon and security parsing, sorting, transmit power
(against a Python port of the ath9k code) and probe descriptor code without
the card, and `nasm -DDRYRUN` runs the whole reset/calibration/
receive sequence against simulated registers in memory, so code paths that
normally need the hardware can be checked for crashes in QEMU (add
`-DPAGE_TEST` for 8-line pages to exercise the pager).

Register addresses and sequences come from the Linux ath9k driver (ISC
licence, Copyright (c) 2008-2011 Atheros Communications Inc.).

### Webcam viewer (in progress)

`uefi/programs/cam.asm` is a USB webcam (UVC) viewer with live filters.

```
run cam.bin          find the camera, report it, try the transfers, show video if possible
run cam.bin info     report only
run cam.bin demo     the video pipeline and filters on an animated test pattern
run cam.bin usb      take over the USB controller and list its devices
```

Keys while video runs: `1` normal, `2` grayscale, `3` negative, `4` wave
(rows and columns slide along moving sine waves), `5` edges (brightness
differences drawn as a cyan glow), `m` mirror, `q` quit.

- **Stage 1 (works on real hardware):** the camera is reached through
  the firmware's USB stack (UEFI USB I/O, the same stack AsmOS uses for the
  boot stick). It lists the USB interfaces (starting every device first if
  the firmware only started the ones it needed to boot), reads the camera's
  descriptors (UVC version, streaming settings and endpoints, formats and
  frame sizes), negotiates YUY2 up to 640x480 with UVC probe/commit, selects
  the streaming setting and tries a real transfer. Bulk cameras, and
  firmware that supports isochronous transfers, go straight to live video:
  UVC payloads are assembled into frames (frame-ID toggles, end-of-frame and
  error flags), converted from YUY2 to RGB, filtered, scaled to fit and
  drawn with the GOP Blt call. Most laptop cameras stream isochronously,
  which many UEFI USB stacks do not support; then stage 2 is an AsmOS xHCI
  (USB controller) driver. `nasm -DSELFTEST` checks the descriptor parser,
  stream choice and frame assembly on a stored camera descriptor.
- **Stage 2 (new, awaiting a hardware test):** AsmOS's own xHCI driver
  (`cam_xhci.inc`), used when the firmware has no isochronous transfers.
  The firmware's drivers are detached from the controller (UEFI
  DisconnectController); the controller is taken from the BIOS (legacy
  support capability), reset and started with a command ring, a 1024-entry
  event ring, scratchpad buffers and device contexts. Root ports are reset
  and enumerated (USB 2 ports by port reset, USB 3 ports by link training),
  with one level of USB 2 hubs (port power, reset, speed, transaction
  translator fields). The camera is configured, the stream negotiated with
  control transfers on endpoint 0 (with stall recovery), the isochronous
  endpoint added with Configure Endpoint and a 1024-entry ring of
  isochronous TDs kept full, one page per buffer; each completion event's
  data goes into the same UVC frame assembly and filters as stage 1. On
  exit the controller is reset and given back to the firmware; then
  `disks` and `mount N` make the stick usable again. The video stops by
  itself after 5 minutes, or after 10 s without a frame, in case the
  keyboard was a USB one. Tested in QEMU (`qemu-xhci`): takeover,
  enumeration through a hub, hand-back, and isochronous streaming
  (`nasm -DISO_TEST`, to QEMU's USB sound card).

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
