#!/bin/sh

set -eu

printf '' > empty

check_quiet_error() {
    expected_rc=$1
    shift
    rc=0
    "$@" > /dev/null 2> err || rc=$?
    test "$rc" -eq "$expected_rc"
    if [ -s err ]; then
        cat err >&2
        die "expected empty stderr for: $*"
    fi
}

# -qq / -q -q must suppress stderr errors in --list (-l)
check_quiet_error 1 zstd -qq -l empty
check_quiet_error 1 zstd -q -q -l empty
check_quiet_error 1 zstd -l --quiet --quiet empty
check_quiet_error 1 zstd -qq -l -
check_quiet_error 1 sh -c 'printf x | zstd -qq -l'

# -qq / -q -q / -qqq must suppress stderr errors in --train*
check_quiet_error 14 zstd -qq --train empty -o dict
check_quiet_error 14 zstd -q -q --train-cover empty -o dict
check_quiet_error 14 zstd -qq --train-fastcover empty -o dict
check_quiet_error 14 zstd -qq --train-legacy empty -o dict
check_quiet_error 14 zstd -qqq --train

# Single -q still reports errors
rc=0
zstd -q -l empty > /dev/null 2> err || rc=$?
test "$rc" -eq 1
test -s err

rc=0
zstd -q --train empty -o dict > /dev/null 2> err || rc=$?
test "$rc" -eq 14
test -s err

# A dictionary save failure keeps its exit status at either quiet level.
datagen -g64K -P50 > samples
rc=0
zstd -q --train --split=2KB --maxdict=4KB samples -o missing/dict > /dev/null 2> err || rc=$?
test "$rc" -eq 3
grep -Fq "cannot open" err
check_quiet_error 3 zstd -qq --train --split=2KB --maxdict=4KB samples -o missing/dict
