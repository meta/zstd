#!/bin/sh

# Regression test for issue #5124.
# `-q -q` (displayLevel 0) is documented to "suppress errors too", and it does
# for compression/decompression. Dictionary training used an unconditional
# DISPLAY() in its EXM_THROW, so training errors leaked to stderr regardless of
# -qq. Check that every trainer stays silent on stderr while still failing with
# the expected non-zero exit code.

set -eu

: > empty

for trainer in --train --train-cover --train-fastcover --train-legacy; do
    status=0
    zstd -qq "$trainer" empty -o dict > actual.stdout 2> actual.stderr || status=$?
    test "$status" -eq 14 || die "$trainer: expected exit 14 under -qq, got $status"
    test ! -s actual.stderr || die "$trainer: -qq leaked stderr: $(cat actual.stderr)"
    test ! -e dict || die "$trainer: a failed training run produced a dictionary"
done
