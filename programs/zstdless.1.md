## NAME

zstdless - view zstandard-compressed files

## SYNOPSIS

`zstdless` [_flags_] [_file_ ...]

## DESCRIPTION

`zstdless` runs `less`(1) on files or stdin, if no _file_ argument is given, after decompressing them with `zstdcat`(1).

## SEE ALSO

`zstd`(1)
