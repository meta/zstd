#!/bin/sh

set -e

. "$COMMON/platform.sh"

zstd -q -f -D dicts/0 files/0 -o fr0.zst
zstd -q -f -D dicts/1 files/0 -o fr1.zst
cat fr0.zst fr1.zst > multi.zst
zstd -lv multi.zst