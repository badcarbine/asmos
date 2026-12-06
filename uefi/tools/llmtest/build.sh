#!/bin/sh
# Build the Linux test harness for the assembly inference engine.
# Needs nasm and gcc. Output: ./llmtest
set -e
here=$(cd "$(dirname "$0")" && pwd)
progs="$here/../../programs"
out=${OUT:-$here}
printf 'bits 64\ndefault rel\n%%include "llm.inc"\nsection .note.GNU-stack noalloc noexec nowrite progbits\n' > "$out/llmcore.asm"
nasm -f elf64 -DELF -I "$progs/" "$out/llmcore.asm" -o "$out/llmcore.o"
gcc -O2 -Wall -no-pie -o "$out/llmtest" "$here/llmtest.c" "$out/llmcore.o" -lpthread
rm -f "$out/llmcore.asm"
