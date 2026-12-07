#!/bin/sh
# split-model.sh MODEL.gguf USB_STICK_FOLDER [NAME]
#
# Copies a GGUF model onto an AsmOS USB stick for qwen.bin. FAT32 can't hold
# a file of 4 GB or more, so the model is written in parts of 4000 MB:
#     USB_STICK_FOLDER/models/NAME.000, NAME.001, ...
# NAME defaults to qwen3coder.gguf. qwen.bin picks by memory among
# qwen3coder-q6k.gguf, qwen3coder-q4k.gguf, qwen3coder-q3k.gguf and
# qwen3coder.gguf, so name each quantisation that way. Works on
# macOS and Linux (plain sh and dd). PART_MB=N changes the part size.
#
# Example (macOS, stick named ASMOS):
#     sh split-model.sh ~/Downloads/Qwen3-Coder-30B-A3B-Instruct-Q3_K_S.gguf /Volumes/ASMOS qwen3coder-q3k.gguf
set -e
if [ $# -lt 2 ]; then
    echo "usage: $0 MODEL.gguf USB_STICK_FOLDER [NAME]" >&2
    exit 1
fi
src=$1
dir=$2/models
name=${3:-qwen3coder.gguf}
part_mb=${PART_MB:-4000}
[ -f "$src" ] || { echo "$src: not found" >&2; exit 1; }
[ -d "$2" ] || { echo "$2: not a folder (is the stick mounted?)" >&2; exit 1; }

size=$(wc -c < "$src" | tr -d ' ')
mb=$(( (size + 1048575) / 1048576 ))
parts=$(( (mb + part_mb - 1) / part_mb ))
echo "$src: $mb MB -> $parts part(s) of up to $part_mb MB in $dir"
mkdir -p "$dir"
rm -f "$dir/$name" "$dir/$name".[0-9][0-9][0-9]

i=0
while [ $i -lt $parts ]; do
    out=$(printf '%s/%s.%03d' "$dir" "$name" $i)
    echo "  $out"
    dd if="$src" of="$out" bs=1048576 skip=$((i * part_mb)) count=$part_mb 2>/dev/null
    i=$((i + 1))
done
sync

# check: the parts add up to the original
total=0
i=0
while [ $i -lt $parts ]; do
    n=$(wc -c < "$(printf '%s/%s.%03d' "$dir" "$name" $i)" | tr -d ' ')
    total=$((total + n))
    i=$((i + 1))
done
if [ "$total" != "$size" ]; then
    echo "error: the parts hold $total bytes, the model $size" >&2
    exit 1
fi
echo "done: $parts part(s), $total bytes. On AsmOS:  run /programs/qwen.bin"
