#!/bin/sh

set -e

# Test --patch-from with an empty file to patch
datagen -g1000 -P50 > ref
touch empty
zstd --patch-from=ref empty -o empty.zst
zstd -d --patch-from=ref empty.zst -o empty.out
cmp empty empty.out

# A changed, non-empty file still round-trips with a valid --long.
cp ref target
printf 'patch data\n' >> target
zstd -q --patch-from=ref --long=20 target -f -o valid_long.zst
zstd -qd --patch-from=ref valid_long.zst -o valid_long.out
cmp target valid_long.out

# An explicit decompression memory limit takes precedence over --long.
zstd -q ref -o plain.zst
zstd -qd -M64MiB --long=9 plain.zst -o plain.out
cmp ref plain.out

# Out-of-bounds --long=# and --zstd=wlog=# must be rejected even with --patch-from
for flag in --long=9 --long=32 --long=99 --zstd=wlog=9 --zstd=wlog=32; do
    rc=0
    zstd -q --patch-from=ref "$flag" empty -f -o bad.zst 2> err || rc=$?
    test "$rc" -eq 11
    grep -Fq "Parameter is out of bound" err
done
