#!/bin/sh

set -e

# More inputs than the descriptor limit expose leaks in one CLI invocation.
(ulimit -n 32) 2>/dev/null || exit 0
ulimit -n 32

printf 'directory descriptor lifetime\n' > payload
mkdir same src packed decoded reject-in reject-out
i=1
while [ "$i" -le 64 ]; do
    name=$(printf 'file%03d' "$i")
    cp payload "same/$name"
    cp payload "src/$name"
    cp payload "reject-in/$name"
    printf 'existing output\n' > "reject-out/$name.zst"
    i=$((i + 1))
done

# Source and destination share their parent descriptor. Closing the output
# must leave it available for --rm, and the next input must not inherit it.
zstd -q --rm same/*
for source in src/*; do
    name=${source##*/}
    [ ! -e "same/$name" ] || die 'source remained in the shared directory'
done
zstd -q -d --rm same/*.zst

# Independently opened source and output directories must both be released.
zstd -q --rm --output-dir-flat packed src/*
zstd -q -d --rm --output-dir-flat decoded packed/*.zst
for source in same/*; do
    name=${source##*/}
    cmp payload "$source"
    cmp payload "decoded/$name"
    [ ! -e "src/$name" ] || die 'source remained after compression'
    [ ! -e "packed/$name.zst" ] || die 'source remained after decompression'
done

# Rejected destinations must release both directories too. The last input
# must still succeed after all of the preceding overwrite refusals.
cp payload reject-in/z-good
status=0
zstd -q --output-dir-flat reject-out reject-in/* 2> rejected.stderr || status=$?
[ "$status" -eq 1 ] || die 'existing destinations should have been rejected'
zstd -dcq reject-out/z-good.zst | cmp payload -
for source in reject-in/file*; do
    name=${source##*/}
    cmp payload "$source"
    [ "$(cat "reject-out/$name.zst")" = 'existing output' ] || die 'rejected output was modified'
done

# A source-open failure must also release the already-opened output parent.
# After more failures than the descriptor limit, a valid input must still work.
mkdir missing-src missing-cmp missing-dec
cp payload missing-src/z-good
set --
i=1
while [ "$i" -le 64 ]; do
    name=$(printf 'file%03d' "$i")
    set -- "$@" "missing-src/$name"
    i=$((i + 1))
done
status=0
zstd -q --rm --output-dir-flat missing-cmp "$@" missing-src/z-good 2> missing-cmp.stderr || status=$?
[ "$status" -eq 1 ] || die 'missing compression inputs should have been rejected'
zstd -dcq missing-cmp/z-good.zst | cmp payload -
[ ! -e missing-src/z-good ] || die 'valid compression source remained'

set --
i=1
while [ "$i" -le 64 ]; do
    name=$(printf 'file%03d' "$i")
    set -- "$@" "missing-src/$name.zst"
    [ ! -e "missing-cmp/$name.zst" ] || die 'missing source created a compressed output'
    i=$((i + 1))
done
status=0
zstd -qd --rm --output-dir-flat missing-dec "$@" missing-cmp/z-good.zst 2> missing-dec.stderr || status=$?
[ "$status" -eq 1 ] || die 'missing decompression inputs should have been rejected'
cmp payload missing-dec/z-good
[ ! -e missing-cmp/z-good.zst ] || die 'valid decompression source remained'
for source in "$@"; do
    name=${source##*/}
    [ ! -e "missing-dec/${name%.zst}" ] || die 'missing source created a decompressed output'
done

# Deriving a destination from "dir/.zst" yields "dir/", which has no final
# filename. Its parent-open failure must release the source directory too.
mkdir rejected-parent
zstd -q payload -o rejected-parent/input.zst
set --
i=1
while [ "$i" -le 64 ]; do
    name=$(printf 'dir%03d' "$i")
    mkdir "rejected-parent/$name"
    cp rejected-parent/input.zst "rejected-parent/$name/.zst"
    set -- "$@" "rejected-parent/$name/.zst"
    i=$((i + 1))
done
cp rejected-parent/input.zst rejected-parent/z-good.zst
status=0
zstd -qd --rm "$@" rejected-parent/z-good.zst 2> rejected-parent.stderr || status=$?
[ "$status" -eq 1 ] || die 'invalid destination names should have been rejected'
cmp payload rejected-parent/z-good
[ ! -e rejected-parent/z-good.zst ] || die 'valid decompression source remained'
for source in "$@"; do
    cmp rejected-parent/input.zst "$source"
done

# Recursive expansion must not retain one descriptor per input directory.
# Long directory names also cross several filename-buffer growth thresholds.
mkdir recursive
i=1
while [ "$i" -le 256 ]; do
    name=$(printf 'dir%03d-%0160d' "$i" 0)
    mkdir "recursive/$name"
    cp payload "recursive/$name/job"
    i=$((i + 1))
done
zstd -qr --rm recursive
zstd -qtr recursive
zstd -qlr recursive > recursive.list
zstd -dqr --rm recursive
for source in recursive/*/job; do
    cmp payload "$source"
    [ ! -e "$source.zst" ] || die 'recursive source remained after decompression'
done

# An unreadable directory is skipped without discarding readable inputs.
(
    mkdir -p recursive-perms/closed recursive-perms/open
    cp payload recursive-perms/open/job
    trap 'chmod 700 recursive-perms/closed' 0
    chmod 000 recursive-perms/closed
    if [ ! -r recursive-perms/closed ]; then
        zstd -qrc recursive-perms/closed recursive-perms/open > perms.zst 2> perms.stderr
        grep -Fq "Cannot open directory 'recursive-perms/closed'" perms.stderr
        zstd -dcq perms.zst | cmp payload -
        zstd -qrc recursive-perms > perms.zst 2> perms.stderr
        grep -Fq "Cannot open directory 'recursive-perms/closed'" perms.stderr
        zstd -dcq perms.zst | cmp payload -
    fi
)
