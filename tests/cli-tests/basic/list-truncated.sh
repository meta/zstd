#!/bin/sh

set -eu

# A frame cut short anywhere, in its header, a block header, a block or its
# checksum, is reported as truncated, whether or not the frame has a checksum.
datagen -g50000 > file

check_truncated() {
    dd if=file.zst of=truncated.zst bs=1 count="$1" 2>/dev/null
    if zstd -l truncated.zst > list.stdout 2> list.stderr; then
        die "list accepted a frame truncated to $1 bytes"
    fi
    grep -Fq 'is truncated' list.stdout || die "frame truncated to $1 bytes not reported as truncated"
}

for check in --check --no-check; do
    zstd -q -f "$check" file -o file.zst
    size=$(wc -c < file.zst)
    for length in 6 9 100 $((size - 1)); do
        check_truncated "$length"
    done
    zstd -l file.zst > /dev/null
done
