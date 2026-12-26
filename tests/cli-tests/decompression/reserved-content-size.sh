#!/bin/sh

. "$COMMON/platform.sh"

set -e

# A frame whose Frame_Content_Size is 2^64-1 or 2^64-2 is invalid:
# the values are reserved to mean "unknown size" and "error".
printf '\050\265\057\375\300\000\377\377\377\377\377\377\377\377\031\000\000ABC' > reserved-size.zst
printf '\050\265\057\375\300\000\376\377\377\377\377\377\377\377\031\000\000ABC' > error-size.zst
# The same frame without Frame_Content_Size is valid.
printf '\050\265\057\375\000\000\031\000\000ABC' > unknown-size.zst

set -v
zstd -t unknown-size.zst
if zstd -t reserved-size.zst; then die "Must fail"; fi
if zstd -d reserved-size.zst -c; then die "Must fail"; fi
if zstd -t error-size.zst; then die "Must fail"; fi
if zstd -d error-size.zst -c; then die "Must fail"; fi
