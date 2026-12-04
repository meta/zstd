#!/bin/sh

set -e

# Files in /proc report a size of 0 but have content.
# zstd must compress their content instead of pledging an empty source.
[ "$(uname -s)" = Linux ] || exit 0
[ -r /proc/self/status ] || exit 0

zstd -q -c /proc/self/status > status.zst
zstd -dcq status.zst > status
[ -s status ] || die 'compressed /proc/self/status is empty'
grep -q '^Name:' status
zstd -q -T2 -c /proc/self/status | zstd -t -q

# Regular files still record their content size, including 0.
touch empty
zstd -q empty
zstd -l -v empty.zst | grep -q '^Decompressed Size: 0 B (0 B)'
cp status small
zstd -q small
zstd -l -v small.zst | grep -q "^Decompressed Size:.*($(wc -c < small | tr -d ' ') B)"
