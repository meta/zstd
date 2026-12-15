#!/usr/bin/env bash
# Frame-level cases against $ZSTD, on datagen-generated data:
# checksums, multi-frame and skippable frames, and empty-input
# strict/loose behaviour. Dictionary compression is covered by
# run_datagen_tests.sh.
set -uo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/common.sh"

setup_tmp
require_exec "$ZSTD" "zstd CLI (\$ZSTD)"
require_exec "$DATAGEN" "datagen (\$DATAGEN)"

gen_data 21 "32KB" 80 "$tmp/plain.bin"

note "== checksum / multiframe / skippable / empty =="
"$ZSTD" -q -f -C "$tmp/plain.bin" -o "$tmp/chk.zst"
decoder "$tmp/chk.zst" "$tmp/chk.out" && cmp -s "$tmp/chk.out" "$tmp/plain.bin"
check "checksum frame" $?

cat "$tmp/plain.bin" "$tmp/plain.bin" > "$tmp/multi.bin"
"$ZSTD" -q -f -3 "$tmp/plain.bin" -o "$tmp/p.zst"
cat "$tmp/p.zst" "$tmp/p.zst" > "$tmp/multi.zst"
decoder "$tmp/multi.zst" "$tmp/multi.out" && cmp -s "$tmp/multi.out" "$tmp/multi.bin"
check "multi-frame" $?

python3 -c "
import struct
z = open('$tmp/p.zst','rb').read()
skip = struct.pack('<II', 0x184D2A50, 5) + b'HELLO'
open('$tmp/skip.zst','wb').write(z + skip + z)"
decoder "$tmp/skip.zst" "$tmp/skip.out" && cmp -s "$tmp/skip.out" "$tmp/multi.bin"
check "skippable frame" $?

: > "$tmp/empty.zst"
decoder "$tmp/empty.zst" "$tmp/e.out" 2>/dev/null
[ $? -ne 0 ]
check "empty input rejected (strict)" $?
decoder "$tmp/empty.zst" "$tmp/e.out" --loose && [ ! -s "$tmp/e.out" ]
check "empty input accepted (loose)" $?

finish "FRAME TESTS"
