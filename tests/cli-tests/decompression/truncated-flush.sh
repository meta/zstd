#!/bin/sh

# Decompressing a truncated frame must output everything that can be decoded
# from the available input before reporting the error.
# See https://github.com/facebook/zstd/issues/3602

set -e

# Magic number, frame header descriptor, window descriptor (128 KB window).
header() { printf '\050\265\057\375\000\070'; }
# Non-final RLE block regenerating 128 KB of the given character.
block() { printf '\002\000\020%s' "$1"; }

# check <number of complete blocks in trunc.zst>
check() {
    expected=$(($1 * 131072))
    for io in --asyncio --no-asyncio; do
        zstd -dcq $io trunc.zst > out 2> err && die "truncated frame must fail"
        grep -q "premature end" err || die "expected a premature end error"
        test "$(wc -c < out)" -eq "$expected" || die "file $io: wrong output size"

        zstd -dcq $io < trunc.zst > out 2> err && die "truncated frame must fail"
        test "$(wc -c < out)" -eq "$expected" || die "stdin $io: wrong output size"
    done
}

# Nothing follows the last complete block
{ header; block a; block b; } > trunc.zst
check 2
# The output is what the blocks hold, in order
dd if=out bs=131072 skip=1 2> /dev/null | tr -d b | wc -c | grep -qx ' *0' || die "wrong content"

# The next block header is incomplete
{ header; block a; block b; printf '\002\000'; } > trunc.zst
check 2

# The next block is missing its payload
{ header; block a; block b; printf '\002\000\020'; } > trunc.zst
check 2

# Longer frame
{ header; for c in a b c d e f g h; do block "$c"; done; } > trunc.zst
check 8

# zstdcat symlink, as reported in the issue
{ header; block a; block b; } > trunc.zst
zstdcat -q trunc.zst > out 2> err && die "truncated frame must fail"
test "$(wc -c < out)" -eq 262144 || die "zstdcat: wrong output size"

# A truncated second frame keeps the output of the first one
println "first frame" | zstd -q > trunc.zst
{ header; block a; block b; } >> trunc.zst
zstd -dcq trunc.zst > out 2> err && die "truncated frame must fail"
test "$(wc -c < out)" -eq $((12 + 262144)) || die "multi-frame: wrong output size"
