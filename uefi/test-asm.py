#!/usr/bin/env python3
"""Check the live assembler: machine code against NASM, then real execution.

usage: test-asm.py SERIAL_TEST_BUILD.efi
Build the EFI with:  nasm -f bin -DSERIAL_TEST asmos-uefi.asm -o serial.efi
Each instruction is typed at the asm prompt with "?" (assemble only) and the
bytes AsmOS reports on the serial port are compared with NASM's output.
Needs qemu-system-x86_64, OVMF and nasm.
"""
import os, subprocess, sys, tempfile

TESTS = """
mov rax, rbx
mov eax, ebx
mov r8, r15
mov r12d, eax
mov rax, 5
mov rax, -1
mov rax, 0x123456789
mov eax, 0xffffffff
mov r9d, 7
mov r14, 0x7fffffff
mov rcx, [rsp]
mov rcx, [rsp+8]
mov [rsp+16], rdx
mov rax, [rbp]
mov rax, [r13]
mov rax, [r12]
mov rax, [r12+0x200]
mov rax, [rbx+rcx*8+16]
mov rax, [rbx+r9*4-200]
mov r10, [r11+r12*2]
mov rax, [rcx*4+0x10]
mov rax, [0x1000]
mov qword [rsp], 42
mov dword [rax+4], -3
mov [rax], eax
add rax, rbx
add rax, 1
add rax, 1000
add eax, 0xffffffff
sub r10, [rsp+8]
xor ecx, ecx
and rdx, 0xff
or qword [rsp], 1
cmp rax, -5
cmp rsp, rbx
adc r8, r9
sbb rax, 2
test rax, rbx
test rax, 0x10
test [rsp], rcx
xchg rcx, rdx
lea rax, [rbx+rcx*2+5]
lea r15, [rsp-64]
inc rax
dec dword [rsp]
neg rbx
not ecx
mul rbx
imul rbx
imul rax, rbx
imul rax, [rsp+8]
imul rax, rbx, 10
imul rax, rbx, 1000
div rcx
idiv qword [rsp]
shl rax, 1
shl rax, 4
shr rbx, cl
sar rdx, 63
rol eax, 8
ror r11, 3
push rax
push r12
push 5
push 1000
push qword [rsp]
pop rbx
pop r13
pop qword [rsp+8]
bswap rax
bswap r9d
bsf rax, rbx
bsr ecx, edx
cqo
cdq
cpuid
rdtsc
clc
stc
cmc
nop
mov rax, 'A'
""".strip().splitlines()

# (line typed at the prompt, expected outcome): {register: value} or ("fault", vector)
EXEC_TESTS = [
    ("mov rax, 6; mov rbx, 7; imul rax, rbx", {"rax": 42, "rbx": 7}),
    ("push rax; pop rcx", {"rcx": 42}),
    ("mov rax, 100; cqo; mov rbx, 7; idiv rbx", {"rax": 14, "rdx": 2}),
    ("mov rax, -100; cqo; mov rbx, 7; idiv rbx", {"rax": -14, "rdx": -2}),
    ("mov rdx, 0x1122334455667788; bswap rdx", {"rdx": 0x8877665544332211}),
    ("mov eax, 0xffffffff; add eax, 1", {"rax": 0, "ZF": 1, "CF": 1}),
    ("mov qword [rsp-8], 1234; mov rsi, [rsp-8]", {"rsi": 1234}),
    ("mov r8, 5; shl r8, 4; sub r8, 1", {"r8": 79}),
    ("mov rcx, 3; lea rdi, [rcx+rcx*4+1]", {"rdi": 16}),
    ("xor ecx, ecx; div rcx", ("fault", 0)),
    ("mov rax, 0x8000000000000000; mov rbx, [rax]", ("fault", 13)),
    ("mov r9, -1; mov r9d, 5", {"r9": 5}),
]
REGS = ["rax", "rcx", "rdx", "rbx", "rsp", "rbp", "rsi", "rdi",
        "r8", "r9", "r10", "r11", "r12", "r13", "r14", "r15"]
FLAGS = {"CF": 0, "ZF": 6, "SF": 7, "OF": 11}

def boot(efi, lines):
    here = os.path.dirname(os.path.abspath(__file__))
    log = tempfile.mktemp()
    env = dict(os.environ, KEY_DELAY="0.1")
    subprocess.run([sys.executable, os.path.join(here, "test-uefi.py"), efi,
                    tempfile.mktemp(), f"--serial={log}", "asm\n",
                    *[l + "\n" for l in lines], "exit\n", "@wait2"], check=True, env=env)
    return [l for l in open(log, errors="replace").read().splitlines() if l.startswith("@@")]

def exec_tests(efi):
    out = [l for l in boot(efi, [l for l, _ in EXEC_TESTS]) if l[:3] in ("@@R", "@@X", "@@E")]
    fails = 0
    for (line, want), got in zip(EXEC_TESTS, out + ["(missing)"] * len(EXEC_TESTS)):
        if isinstance(want, tuple):
            ok = got.startswith("@@X") and int(got.split()[1], 16) == want[1]
            desc = f"fault {want[1]}"
        else:
            ok = got.startswith("@@R")
            if ok:
                vals = [int(v, 16) for v in got.split()[1:]]
                for name, v in want.items():
                    have = (vals[16] >> FLAGS[name] & 1) if name in FLAGS else vals[REGS.index(name)]
                    ok &= have == v & 0xFFFFFFFFFFFFFFFF
            desc = ", ".join(f"{k}={v}" for k, v in want.items())
        fails += not ok
        print(f"{'ok  ' if ok else 'FAIL'} {line:46} expect {desc}")
    print(f"{len(EXEC_TESTS) - fails}/{len(EXEC_TESTS)} execution tests pass")
    return fails

def nasm_bytes(line):
    with tempfile.TemporaryDirectory() as d:
        src = os.path.join(d, "t.asm"); out = os.path.join(d, "t.bin")
        open(src, "w").write("bits 64\n" + line + "\n")
        subprocess.run(["nasm", "-f", "bin", src, "-o", out], check=True)
        return open(out, "rb").read().hex().upper()

def main(efi):
    got = [l.split()[1] if len(l.split()) > 1 else "ERROR"
           for l in boot(efi, ["? " + l for l in TESTS])
           if l.startswith("@@B") or l.startswith("@@E")]
    fails = 0
    for i, line in enumerate(TESTS):
        want = nasm_bytes(line)
        have = got[i] if i < len(got) else "(missing)"
        ok = want == have
        fails += not ok
        print(f"{'ok  ' if ok else 'FAIL'} {line:32} nasm {want:24} asmos {have}")
    print(f"{len(TESTS) - fails}/{len(TESTS)} encodings match NASM")
    fails += exec_tests(efi)
    sys.exit(1 if fails else 0)

if __name__ == "__main__":
    main(sys.argv[1])
