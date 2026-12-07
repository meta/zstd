#!/bin/sh

set -e

. "$COMMON/platform.sh"

# symbolic links are not created on Windows
$isWindows && exit 0

# An entry found by -r that cannot be stat()-ed (here, a dangling link
# followed under -f) is reported and skipped. The other files are still
# processed, and the skipped entry is reported in the exit code.
mkdir -p src
echo "a" > src/a.txt
echo "b" > src/b.txt
ln -s missing src/dangling

rc=0
zstd -q -r -f src 2>stderr.log || rc=$?
test -f src/a.txt.zst
test -f src/b.txt.zst
grep -q "can't stat src/dangling" stderr.log
test "$rc" -eq 1

# without -f, links are not followed, and skipped as before
rm src/*.zst
zstd -q -r src
test -f src/a.txt.zst
test -f src/b.txt.zst
