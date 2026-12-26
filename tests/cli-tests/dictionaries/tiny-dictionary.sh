#!/bin/sh

. "$COMMON/platform.sh"

set -e

# A raw content dictionary smaller than 8 bytes is valid.
# The frame is a single match of length 6 at offset 1, into the dictionary.
printf 'c' > tiny-dict
printf '\050\265\057\375\040\006\065\000\000\000\001\000\014\016\010' > tiny.zst
printf 'cccccc' > tiny-expected

set -v
zstd -d -D tiny-dict tiny.zst -c > tiny-out
cmp tiny-out tiny-expected
if zstd -t tiny.zst; then die "Must fail"; fi
