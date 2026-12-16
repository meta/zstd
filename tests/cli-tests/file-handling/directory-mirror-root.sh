#!/bin/sh

# Mirroring into "/" : the output directory of a top-level file is "/".
# The input is missing, so nothing is written.
zstd -q --output-dir-mirror=/ missing && die "a missing input should be an error"
exit 0
