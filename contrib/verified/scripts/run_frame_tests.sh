#!/usr/bin/env bash
# Frame-level cases against $ZSTD, on datagen-generated data:
# checksums, multi-frame and skippable frames, empty-input
# strict/loose behaviour, and history clipping. Dictionary
# compression is covered by run_datagen_tests.sh.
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

# History clipping through a whole frame, which the kernel unit
# tests can't reduce in reasonable time. The window is 1 KiB: an
# RLE block fills it with 'a', then a compressed block adds 'X'
# and a 512-byte match. The varying byte sits in the sequence
# bitstream, where 4 encodes offset 1025, the retained window
# plus the literal, and 5 encodes 1026, reaching the dictionary
# the frame loop has dropped.
python3 -c "
frame = lambda b: bytes([0x28,0xb5,0x2f,0xfd,0,0, 2,0x20,0,0x61,
                         0x4d,0,0,8,0x58,1,0,0xfd,b,0xa8,0x59,8])
for name, b in [('ok', 4), ('bad', 5)]:
    open(f'$tmp/clip-{name}.zst','wb').write(frame(b))
open('$tmp/clip.dict','wb').write(b'0123456789abcdef')
open('$tmp/clip.bin','wb').write(b'a'*1024 + b'X' + b'a'*512)"
decoder "$tmp/clip-ok.zst" "$tmp/clip.out" "$tmp/clip.dict" --loose && cmp -s "$tmp/clip.out" "$tmp/clip.bin"
check "clipped history exact bound (loose)" $?
decoder "$tmp/clip-ok.zst" "$tmp/clip.out" "$tmp/clip.dict" 2>"$tmp/clip.err"
[ $? -ne 0 ] && grep -q offsetBeyondWindow "$tmp/clip.err"
check "clipped history exact bound (strict)" $?
clip_bad=0
for loose in "" "--loose"; do
    decoder "$tmp/clip-bad.zst" "$tmp/clip.out" "$tmp/clip.dict" $loose 2>"$tmp/clip.err" && clip_bad=1
    grep -q offsetTooLarge "$tmp/clip.err" || clip_bad=1
done
check "dropped dictionary rejected" $clip_bad

finish "FRAME TESTS"
