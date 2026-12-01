#!/bin/sh

# An empty file name is reported and skipped: the other files are still compressed.
echo "file" > file

# bin/zstd passes its arguments unquoted, which drops "": call the binary directly.
println "+ zstd -q --output-dir-mirror dst/ \"\" file"
$EXEC_PREFIX "$ZSTD_SYMLINK_DIR/zstd" -q --output-dir-mirror dst/ "" file && die "an empty file name should be an error"
ls dst/
exit 0
