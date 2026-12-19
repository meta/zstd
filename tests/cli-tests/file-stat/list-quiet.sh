#!/bin/sh

# Regression test for issue #5124.
# `-q -q` (displayLevel 0) is documented to "suppress errors too". --list (-l)
# returned before zstd propagated the verbosity to fileio's global, so list-mode
# diagnostics stayed at the default level and ignored -qq. Check that the error
# paths stay silent on stderr while still failing with the expected exit code.

set -eu

: > empty.txt

# 1. --list on an invalid (empty) file
status=0
zstd -qq -l empty.txt > actual.stdout 2> actual.stderr || status=$?
test "$status" -eq 1 || die "list empty: expected exit 1 under -qq, got $status"
test ! -s actual.stderr || die "list empty: -qq leaked stderr: $(cat actual.stderr)"

# 2. --list on stdin (unsupported)
status=0
printf 'x' | zstd -qq -l > actual.stdout 2> actual.stderr || status=$?
test "$status" -eq 1 || die "list stdin: expected exit 1 under -qq, got $status"
test ! -s actual.stderr || die "list stdin: -qq leaked stderr: $(cat actual.stderr)"
