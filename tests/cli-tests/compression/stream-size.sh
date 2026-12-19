#!/bin/sh

set -e

# Test stream size & hint
datagen -g7654 | zstd --stream-size=7654 | zstd -t
datagen -g7654 | zstd --size-hint=7000   | zstd -t

# --stream-size=0 is a declared size, not "unset"
# non-empty input must be rejected, like any other incorrect stream size
println hello | zstd --stream-size=0 -c > /dev/null 2>&1 && die "--stream-size=0 must fail on non-empty input"
# empty input matches the declaration, and the size is stored in the frame header
zstd --stream-size=0 -c < /dev/null > empty.zst
zstd -t empty.zst
zstd -lv empty.zst | grep -q "Decompressed Size: 0"
